///|
test "rtmp AMF0: round-trip and recursion depth > 8 DoS rejection" {
  let msg = @rtmp.encode_amf0_values([
    Str("connect"),
    Number(1.0),
    Obj(Map([("app", Str("live")), ("flashVer", Str("OBS"))])),
    Null,
  ])
  let dec = @rtmp.decode_amf0_values(msg[:])
  assert_eq(dec.length(), 4)
  assert_eq(dec[0], Str("connect"))
  assert_eq(dec[1], Number(1.0))

  // Craft 10-level nested AMF0 object -> MUST reject (> max depth 8)!
  let deep = Buffer()
  for _i = 0; _i < 10; _i = _i + 1 {
    deep.write_bytesview(b"\x03\x00\x01a"[:])
  }
  deep.write_byte(b'\x05')
  for _i = 0; _i < 10; _i = _i + 1 {
    deep.write_bytesview(b"\x00\x00\x09"[:])
  }
  let deep_res : Result[Array[@rtmp.Amf0Value], @rtmp.RtmpError] = Ok(
    @rtmp.decode_amf0_values(deep.to_bytes()[:]),
  ) catch {
    e => Err(e)
  }
  assert_true(deep_res is Err(_))
}

///|
test "rtmp chunk stream: handshake, multi-chunk reassembly, and SetChunkSize > 64KiB DoS rejection" {
  let c01 = @rtmp.build_rtmp_c0_c1()
  assert_eq(c01.length(), 1537)
  let s012 = @rtmp.build_rtmp_s0_s1_s2(c01[1:])
  assert_eq(s012.length(), 1 + 1536 + 1536)

  let reader = @rtmp.RtmpChunkReader::new()
  let msgs : Array[@rtmp.RtmpMessage] = []
  let big_pay = Bytes::make(300, b'\x42')
  let wire = @rtmp.encode_rtmp_chunks(
    4,
    @rtmp.rtmp_msg_video,
    120U,
    1,
    big_pay[:],
    chunk_size=128,
  )
  reader.feed(wire[:], fn(m) { msgs.push(m) })
  assert_eq(msgs.length(), 1)
  assert_eq(msgs[0].payload, big_pay)
  assert_eq(msgs[0].timestamp, 120U)

  // Oversized SetChunkSize (65537 > 64 KiB) MUST fail!
  let bad_cs = @rtmp.build_set_chunk_size(65_537)
  let cs_res : Result[Unit, @rtmp.RtmpError] = Ok(
    reader.feed(bad_cs[:], _ => ()),
  ) catch {
    e => Err(e)
  }
  assert_true(cs_res is Err(_))

  // SetChunkSize on non-control CSID (!= 2) MUST fail!
  let bad_cs_csid = @rtmp.encode_rtmp_chunks(
    3,
    @rtmp.rtmp_msg_set_chunk_size,
    0U,
    0,
    b"\x00\x00\x04\x00"[:],
  )
  let csid_res : Result[Unit, @rtmp.RtmpError] = Ok(
    reader.feed(bad_cs_csid[:], _ => ()),
  ) catch {
    e => Err(e)
  }
  assert_true(csid_res is Err(_))

  // Non-continuation Type 0 chunk mid-incomplete-message MUST fail!
  let r2 = @rtmp.RtmpChunkReader::new()
  // Start a 200-byte message on CSID 4 (first 128 bytes arrive), then send another fmt=0 on CSID 4.
  let partial = @rtmp.encode_rtmp_chunks(
    4,
    @rtmp.rtmp_msg_video,
    0U,
    1,
    Bytes::make(200, b'\x11')[:],
    chunk_size=128,
  )
  r2.feed(partial[0:12 + 128], _ => ())
  let collide = @rtmp.encode_rtmp_chunks(
    4,
    @rtmp.rtmp_msg_video,
    10U,
    1,
    b"\x01\x02"[:],
  )
  let mid_res : Result[Unit, @rtmp.RtmpError] = Ok(r2.feed(collide[:], _ => ())) catch {
    e => Err(e)
  }
  assert_true(mid_res is Err(_))

  // OBS `releaseStream`/`FCPublish` `_result` helper decodes cleanly.
  let r3 = @rtmp.RtmpChunkReader::new()
  let res_msgs : Array[@rtmp.RtmpMessage] = []
  r3.feed(@rtmp.build_simple_result(4.0)[:], m => res_msgs.push(m))
  assert_eq(res_msgs.length(), 1)
  assert_eq(
    @rtmp.decode_amf0_values(res_msgs[0].payload[:])[0],
    @rtmp.Str("_result"),
  )
}

///|
test "RTMP type 3 inherits type 0 timing only at message boundaries" {
  let first = @rtmp.encode_rtmp_chunks(
    4,
    @rtmp.rtmp_msg_audio,
    20U,
    1,
    b"ab"[:],
  )
  // Same chunk stream, message size and type. The next two messages
  // inherit the 20 ms interval. Type 2 then sets a new interval of 5 ms.
  let wire = first + b"\xc4cd\xc4ef\x84\x00\x00\x05gh\xc4ij"
  for cut in 0..<=wire.length() {
    let reader = @rtmp.RtmpChunkReader::new()
    let got : Array[(UInt32, Bytes)] = []
    reader.feed(wire[:cut], msg => got.push((msg.timestamp, msg.payload)))
    reader.feed(wire[cut:], msg => got.push((msg.timestamp, msg.payload)))
    assert_eq(got, [
      (20U, b"ab"),
      (40U, b"cd"),
      (60U, b"ef"),
      (65U, b"gh"),
      (70U, b"ij"),
    ])
  }
}

///|
test "RTMP writer and reader agree on negotiated chunk sizes below 128 bytes" {
  let payload = Bytes::make(257, b'\x42')
  for size in [1, 64, 127, 128] {
    let reader = @rtmp.RtmpChunkReader::new()
    let messages : Array[@rtmp.RtmpMessage] = []
    reader.feed(@rtmp.build_set_chunk_size(size)[:], m => messages.push(m))
    assert_eq(reader.chunk_size(), size)
    let wire = @rtmp.encode_rtmp_chunks(
      4,
      @rtmp.rtmp_msg_video,
      20U,
      1,
      payload[:],
      chunk_size=size,
    )
    for i in 0..<wire.length() {
      reader.feed(wire[i:i + 1], m => messages.push(m))
    }
    assert_eq(messages.length(), 1)
    assert_eq(messages[0].timestamp, 20U)
    assert_eq(messages[0].payload, payload)
  }
  // Each one-byte continuation repeats the extended timestamp. Only a new
  // message advances time, even when its header is also type 3.
  let reader = @rtmp.RtmpChunkReader::new()
  reader.feed(@rtmp.build_set_chunk_size(1)[:], _ => ())
  let first = @rtmp.encode_rtmp_chunks(
    4,
    @rtmp.rtmp_msg_video,
    0x0100_0000U,
    1,
    b"ab"[:],
    chunk_size=1,
  )
  let wire = first + b"\xc4\x01\x00\x00\x00c\xc4\x01\x00\x00\x00d"
  let got : Array[(UInt32, Bytes)] = []
  for i in 0..<wire.length() {
    reader.feed(wire[i:i + 1], m => got.push((m.timestamp, m.payload)))
  }
  assert_eq(got, [(0x0100_0000U, b"ab"), (0x0200_0000U, b"cd")])
}

///|
test "Enhanced RTMP HEVC injects parameter sets once and preserves signed CTS" {
  let demux = @rtmp.FlvVideoDemuxer::new()
  // Four-byte lengths, three arrays. NAL contents are opaque to the demuxer.
  let cfg = b"\x01\x01\x60\x00\x00\x00\xb0\x00\x00\x00\x00\x00\x78\xf0\x00\xfc\xfd\xf8\xf8\x00\x00\x0f\x03" +
    b"\xa0\x00\x01\x00\x03\x40\x01\x0c" +
    b"\xa1\x00\x01\x00\x03\x42\x01\x01" +
    b"\xa2\x00\x01\x00\x03\x44\x01\xc0"
  assert_eq(demux.demux(0U, (b"\x90hvc1" + cfg)[:]), None)
  let key_tag = b"\x93hvc1\x00\x00\x00\x03\x26\x01\xaf"
  let key = demux.demux(40U, key_tag[:]).unwrap()
  assert_true(key.is_keyframe)
  assert_eq(key.config_bytes, cfg)
  assert_eq(key.pts_us, 40_000UL)
  assert_eq(
    key.annexb_payload,
    b"\x00\x00\x00\x01\x40\x01\x0c\x00\x00\x00\x01\x42\x01\x01" +
    b"\x00\x00\x00\x01\x44\x01\xc0\x00\x00\x00\x01\x26\x01\xaf",
  )
  let delta = demux
    .demux(60U, b"\xa1hvc1\xff\xff\xfe\x00\x00\x00\x03\x02\x01\xab"[:])
    .unwrap()
  assert_false(delta.is_keyframe)
  assert_eq(delta.config_bytes, b"")
  assert_eq(delta.annexb_payload, b"\x00\x00\x00\x01\x02\x01\xab")
  assert_eq(delta.pts_us, 58_000UL)

  // Reject an incomplete array header as well as a truncated NAL body.
  for end in 23..<cfg.length() {
    let tag = b"\x90hvc1" + cfg[:end].to_owned()
    assert_true((Ok(demux.demux(80U, tag[:])) catch { e => Err(e) }) is Err(_))
    assert_eq(demux.demux(40U, key_tag[:]), Some(key))
  }
}

///|
test "FLV video keeps the last valid decoder configuration after a rejected update" {
  let demux = @rtmp.FlvVideoDemuxer::new()
  let initial = b"\x17\x00\x00\x00\x00\x01\x64\x00\x1f\xff\xe1\x00\x04\x67\x64\x00\x1f\x01\x00\x03\x68\xee\x3c"
  let frame = b"\x17\x01\x00\x00\x00\x00\x00\x00\x03\x65\x88\x84"
  assert_eq(demux.demux(0U, initial[:]), None)
  let expected = demux.demux(40U, frame[:]).unwrap()
  // Both proposed configurations change the NAL length width and end early.
  let bad_avc = b"\x17\x00\x00\x00\x00\x01\x42\xe0\x1e\xfc\xe1\x00\x04\x67"
  let bad_hevc = b"\x90hvc1\x01\x01\x60\x00\x00\x00\xb0\x00\x00\x00\x00\x00\x78" +
    b"\xf0\x00\xfc\xfd\xf8\xf8\x00\x00\x0c\x01\xa0\x00\x01\x00\x03\x40"
  for update in [bad_avc, bad_hevc] {
    assert_true(
      (Ok(demux.demux(50U, update[:])) catch { e => Err(e) }) is Err(_),
    )
    assert_eq(demux.codec(), expected.codec)
    assert_eq(demux.demux(40U, frame[:]), Some(expected))
  }
}

///|
test "FLV video rejects an incomplete trailing NAL unit without returning a partial frame" {
  let demux = @rtmp.FlvVideoDemuxer::new()
  let first = b"\x27\x01\x00\x00\x00\x00\x00\x00\x02\x41\x01"
  let next = b"\x00\x00\x00\x02\x41\x02"
  for cut in 1..<next.length() {
    let partial = first + next[:cut].to_owned()
    assert_true(
      (Ok(demux.demux(30U, partial[:])) catch { e => Err(e) }) is Err(_),
    )
  }
  let oversized = first + b"\x7f\xff\xff\xff"
  assert_true(
    (Ok(demux.demux(30U, oversized[:])) catch { e => Err(e) }) is Err(_),
  )
  let frame = demux.demux(40U, (first + next)[:]).unwrap()
  assert_eq(
    frame.annexb_payload,
    b"\x00\x00\x00\x01\x41\x01\x00\x00\x00\x01\x41\x02",
  )
}

///|
test "rtmp FLV demux: H.264 avcC -> Annex-B SPS+PPS injection, AAC-LC, Opus, and path escape guard" {
  // 1. H.264 avcC sequence header + IDR frame -> Annex-B has SPS + PPS + IDR!
  let vdemux = @rtmp.FlvVideoDemuxer::new()
  // FLV H.264 seq hdr: 0x17 0x00 0x00 0x00 0x00 | avcC(ver=1, 64 00 1f, ff, e1, len=4 [67 64 00 1f], 01, len=3 [68 ee 3c])
  let avcc_tag = b"\x17\x00\x00\x00\x00\x01\x64\x00\x1f\xff\xe1\x00\x04\x67\x64\x00\x1f\x01\x00\x03\x68\xee\x3c"
  assert_eq(vdemux.demux(0U, avcc_tag[:]), None)
  assert_eq(vdemux.codec(), "avc1.64001f")

  // FLV H.264 IDR NALU: length=3, payload [65 88 84]
  let idr_tag = b"\x17\x01\x00\x00\x00\x00\x00\x00\x03\x65\x88\x84"
  let vf = vdemux.demux(40U, idr_tag[:]).unwrap()
  assert_true(vf.is_keyframe)
  assert_eq(vf.pts_us, 40_000UL)
  assert_eq(
    vf.annexb_payload,
    b"\x00\x00\x00\x01\x67\x64\x00\x1f\x00\x00\x00\x01\x68\xee\x3c\x00\x00\x00\x01\x65\x88\x84",
  )

  // 2. AAC-LC AudioSpecificConfig (48kHz stereo: 0x11 0x90) + raw frame
  let ademux = @rtmp.FlvAudioDemuxer::new()
  assert_eq(ademux.demux(0U, b"\xAF\x00\x11\x90"[:]), None)
  assert_eq(ademux.codec(), "mp4a.40.2")
  assert_eq(ademux.sample_rate(), 48_000)
  assert_eq(ademux.channels(), 2)
  let af = ademux.demux(21U, b"\xAF\x01\x21\x10\x04"[:]).unwrap()
  assert_eq(af.payload, b"\x21\x10\x04")
  assert_eq(af.audio_config, b"\x11\x90")

  // 3. Enhanced RTMP Opus
  let odemux = @rtmp.FlvAudioDemuxer::new()
  let of = odemux.demux(20U, b"\x91Opus\xF8\xFF\xFE"[:]).unwrap()
  assert_eq(of.codec, "opus")
  assert_eq(of.payload, b"\xF8\xFF\xFE")

  // 4. Stream Key sanitization rejects `..` and reserved `lunacast` namespace!
  let (ok_ns, ok_jwt) = @rtmp.parse_rtmp_publish_target(
    "room/live1", "obs?token=my.jwt.tok",
  )
  assert_eq(ok_ns.parts, [b"room", b"live1", b"obs"])
  assert_eq(ok_jwt, Some("my.jwt.tok"))
  assert_true(
    (Ok(@rtmp.parse_rtmp_publish_target("room", "../etc/passwd")) catch {
      e => Err(e)
    })
    is Err(_),
  )
  assert_true(
    (Ok(@rtmp.parse_rtmp_publish_target("lunacast", "v1/room/x/catalog")) catch {
      e => Err(e)
    })
    is Err(_),
  )
}
