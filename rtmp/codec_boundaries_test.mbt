///|
test "AMF0 strict arrays preserve nested values and long UTF-8 strings" {
  let args : Array[@rtmp.Amf0Value] = [
    Str("publish"),
    Number(2.5),
    Arr([Bool(true), Bool(false), Arr([Undefined, Null])]),
  ]
  let encoded = @rtmp.encode_amf0_values(args)
  assert_eq(@rtmp.decode_amf0_values(encoded[:]), args)
  assert_eq(@rtmp.decode_amf0_values(b"\x0c\x00\x00\x00\x03\xe4\xbc\x9a"[:]), [
    Str("会"),
  ])
}

///|
test "AMF0 rejects partial bodies, invalid UTF-8 and oversized collections" {
  for
    raw in [
      b"\x00\x01",
      b"\x01",
      b"\x02\x00",
      b"\x02\x00\x02a",
      b"\x02\x00\x01\xff",
      b"\x08\x00",
      b"\x03\x00",
      b"\x03\x00\x04k",
      b"\x03\x00\x01\xff\x05",
      b"\x0a\x00",
      b"\x0a\x00\x00\x01\x01",
      b"\x0a\x00\x00\x00\x01",
      b"\x0c\x00",
      b"\x0c\x00\x01\x00\x00",
      b"\x0c\x00\x00\x00\x01\xff",
      b"\xff",
      Bytes::make(257, b'\x05'),
    ] {
    let rejected = try {
      ignore(@rtmp.decode_amf0_values(raw[:]))
      false
    } catch {
      @rtmp.RtmpError(message) => !message.is_empty()
    }
    assert_true(rejected)
  }
}

///|
test "Enhanced RTMP audio carries AAC config across frames and switches to mono Opus" {
  let demux = @rtmp.FlvAudioDemuxer::new()
  let rates = [
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025,
    8000,
  ]
  for index, rate in rates {
    let asc = Bytes::makei(2, i => {
      if i == 0 {
        (0x10 | (index >> 1)).to_byte()
      } else {
        (0x10 | ((index & 1) << 7)).to_byte()
      }
    })
    let header = b"\x90mp4a" + asc
    assert_true(demux.demux(0U, header[:]) is None)
    assert_eq(demux.audio_config(), asc)
    guard demux.demux(42U, b"\x91mp4aunit"[:]) is Some(frame) else {
      fail("AAC payload missing")
    }
    assert_eq(frame.codec, "mp4a.40.2")
    assert_eq(frame.pts_us, 42000UL)
    assert_eq(frame.channels, 2)
    assert_eq(frame.sample_rate, rate)
    assert_eq(frame.audio_config, asc)
    assert_eq(frame.payload, b"unit")
  }
  let opus = b"OpusHead\x01\x01\x00\x00\x80\xbb\x00\x00\x00\x00\x00"
  assert_true(demux.demux(50U, (b"\x90Opus" + opus)[:]) is None)
  assert_eq(demux.codec(), "opus")
  assert_eq(demux.sample_rate(), 48000)
  assert_eq(demux.channels(), 1)
  assert_eq(demux.audio_config(), opus)
  assert_true(demux.demux(0U, b""[:]) is None)
  let truncated = try {
    ignore(demux.demux(0U, b"\x91Opu"[:]))
    false
  } catch {
    @rtmp.RtmpError(reason) => reason.contains("truncated")
  }
  assert_true(truncated)
}

///|
test "RTMP publish target accepts the jwt query key and rejects control characters" {
  let (ns, token) = @rtmp.parse_rtmp_publish_target(
    "live", "alpha/cam?jwt=ticket",
  )
  assert_eq(ns.parts, [b"live", b"alpha", b"cam"])
  assert_eq(token, Some("ticket"))
  let (_, empty) = @rtmp.parse_rtmp_publish_target("", "cam?jwt=")
  assert_eq(empty, None)
  let rejected = try {
    ignore(@rtmp.parse_rtmp_publish_target("live", "camera\n"))
    false
  } catch {
    @rtmp.RtmpError(_) => true
  }
  assert_true(rejected)
}
