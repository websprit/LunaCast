///|
test "media kind, namespace and LOC preserve clock units, level and keyframe flags" {
  let kinds : Array[@client.MediaKind] = [Video, Audio, Data]
  assert_eq(kinds.map(k => k.as_str()), ["video", "audio", "data"])
  assert_true(@client.parse_track_namespace("") is None)
  assert_true(@client.parse_track_namespace("///") is None)
  assert_eq(@client.parse_track_namespace("/room//cam/").unwrap().parts, [
    b"room", b"cam",
  ])
  for kind in kinds {
    let props = @client.build_loc_properties(kind, 87654321UL, true)
    let meta = @loc.parse_loc_properties(props[:])
    assert_eq(meta.timestamp, 87654321UL)
    assert_eq(meta.timescale, 1_000_000UL)
    assert_false(meta.has_audio_level())
    assert_eq(meta.has_video_marking(), kind is Video)
  }
  let audio = @client.build_loc_properties(
    Audio,
    123UL,
    false,
    audio_level=b'\x8f',
  )
  let level = @loc.parse_loc_properties(audio[:])
  assert_true(level.has_audio_level())
  assert_eq(level.audio_level_dbov(), b'\x0f')
}

///|
test "raw framing preserves bytes, line framing joins chunks and normalizes CRLF" {
  let raw = @client.FrameSplitter::new(Raw)
  assert_eq(raw.feed(b""[:]), [])
  for chunk in [b"\xff\x00", b"ab\nc"] {
    assert_eq(raw.feed(chunk[:]), [(chunk, true)])
    assert_eq(@client.encode_framed_output(Raw, chunk[:]), chunk)
  }
  assert_eq(raw.flush(), [])
  let line = @client.FrameSplitter::new(Line)
  assert_eq(line.feed(b"ab\r"[:]), [])
  assert_eq(line.feed(b"\n\ncd\n"[:]), [
    (b"ab", true),
    (b"", true),
    (b"cd", true),
  ])
  assert_eq(line.flush(), [])
  assert_eq(@client.encode_framed_output(Line, b"cd"[:]), b"cd\n")
}

///|
test "HEVC Annex B finds a split start code and retains VPS with the IDR" {
  let splitter = @client.FrameSplitter::new(AnnexB)
  let vps = b"\x00\x00\x01\x40\x01v"
  let idr = b"\x00\x00\x01\x28\x01i"
  let delta = b"\x00\x00\x01\x02\x01d"
  assert_eq(splitter.feed(b"junk\x00"[:]), [])
  assert_eq(splitter.feed(vps[1:]), [])
  assert_eq(splitter.feed(idr[:]), [])
  assert_eq(splitter.feed(delta[:]), [(vps + idr, true)])
  assert_eq(splitter.flush(), [(delta, false)])
  assert_eq(splitter.flush(), [])
  let idr_w_radl = b"\x00\x00\x00\x01\x26\x01r"
  assert_eq(splitter.feed((idr_w_radl + delta)[:]), [(idr_w_radl, true)])
  assert_eq(splitter.flush(), [(delta, false)])
  let pps = b"\x00\x00\x01\x28\xce\x06"
  let avc = b"\x00\x00\x01\x65\x80"
  assert_eq(splitter.feed((pps + avc)[:]), [])
  assert_eq(splitter.flush(), [(pps + avc, true)])
  assert_eq(@client.encode_framed_output(AnnexB, delta[:]), delta)
  for split in [1, 2] {
    let prefix = @client.FrameSplitter::new(AnnexB)
    assert_eq(prefix.feed(vps[:split]), [])
    assert_eq(prefix.feed(vps[split:]), [])
    assert_eq(prefix.flush(), [(vps, true)])
  }
}
