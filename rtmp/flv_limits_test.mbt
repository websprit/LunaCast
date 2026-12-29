///|
test "incomplete parameter sets do not replace the current AVC sample description" {
  let demux = @rtmp.FlvVideoDemuxer::new()
  let avcc = b"\x01\x64\x00\x29\xfc\xe1\x00\x01\x67\x01\x00\x01\x68"
  assert_true(demux.demux(0U, (b"\x90avc1" + avcc)[:]) is None)
  let updates = [
    (b"\x90avc", "truncated Enhanced RTMP video header"),
    (b"\x91avc1\x00", "truncated Enhanced RTMP CodedFrames"),
    (b"\x90hvc1", "invalid HEVCDecoderConfigurationRecord (hvcC)"),
    (b"\x90avc1", "invalid AVCDecoderConfigurationRecord (avcC)"),
    (b"\x90avc1\x01\x42\x00\x1e\xff\xe1\x00", "truncated SPS in avcC"),
    (b"\x90avc1\x01\x42\x00\x1e\xff\xe1\x00\x01g", "missing PPS count in avcC"),
    (b"\x90avc1\x01\x42\x00\x1e\xff\xe0\x01\x00", "truncated PPS in avcC"),
    (
      b"\x90avc1\x01\x42\x00\x1e\xff\xe0\x01\x00\x02h", "truncated PPS body in avcC",
    ),
  ]
  for (tag, expected) in updates {
    let reason = try {
      ignore(demux.demux(1U, tag[:]))
      ""
    } catch {
      @rtmp.RtmpError(msg) => msg
    }
    assert_eq(reason, expected)
    guard demux.demux(5U, b"\x91avc1\x00\x00\x02\x01\x65"[:]) is Some(frame) else {
      fail("old config lost")
    }
    assert_eq(frame.codec, "avc1.640029")
    assert_eq(frame.pts_us, 7000UL)
    assert_eq(frame.config_bytes, avcc)
    assert_eq(
      frame.annexb_payload,
      b"\x00\x00\x00\x01\x67\x00\x00\x00\x01\x68\x00\x00\x00\x01\x65",
    )
  }
}

///|
test "FLV and Enhanced RTMP ignore unsupported and empty video packets and clamp negative PTS" {
  let d = @rtmp.FlvVideoDemuxer::new()
  for
    tag in [
      b"", b"\x90", b"\x91vp09", b"\x92avc1", b"\xa3avc1", b"\x16\x00\x00\x00\x00",
      b"\x17\x01", b"\x17\x02\x00\x00\x00", b"\x27\x01\x00\x00\x00",
    ] {
    assert_true(d.demux(0U, tag[:]) is None)
  }
  let body = b"\xff\xff\xfd\x00\x00\x00\x01\x41"
  for prefix in [b"\x27\x01", b"\xa1avc1"] {
    let tag = prefix + body
    for (ts, pts) in [(1U, 0UL), (3U, 0UL), (4U, 1000UL)] {
      guard d.demux(ts, tag[:]) is Some(frame) else {
        fail("missing coded frame")
      }
      assert_eq(frame.pts_us, pts)
      assert_false(frame.is_keyframe)
      assert_eq(frame.annexb_payload, b"\x00\x00\x00\x01\x41")
    }
  }
  let audio = @rtmp.FlvAudioDemuxer::new()
  ignore(audio.demux(0U, b"\xaf\x00\x16\x90"[:]))
  assert_eq(audio.sample_rate(), 48000)
}

///|
test "object field count includes repeated keys and namespace depth includes the application" {
  let raw = Buffer()
  raw.write_byte(3)
  for _ in 0..<256 {
    raw.write_bytesview(b"\x00\x01a\x05"[:])
  }
  let end = b"\x00\x00\x09"
  assert_true(@rtmp.decode_amf0_values((raw.to_bytes() + end)[:]) is [Obj(_)])
  raw.write_bytesview(b"\x00\x01a\x05"[:])
  let msg = try {
    ignore(@rtmp.decode_amf0_values((raw.to_bytes() + end)[:]))
    ""
  } catch {
    @rtmp.RtmpError(msg) => msg
  }
  assert_eq(msg, "AMF0 object exceeds max key count")
  let allowed = Array::make(31, "part").join("/")
  let (ns, _) = @rtmp.parse_rtmp_publish_target("app", allowed)
  assert_eq(ns.parts.length(), 32)
  let reason = try {
    ignore(@rtmp.parse_rtmp_publish_target("app", allowed + "/extra"))
    ""
  } catch {
    @rtmp.RtmpError(reason) => reason
  }
  assert_eq(reason, "invalid RTMP stream namespace depth")
}
