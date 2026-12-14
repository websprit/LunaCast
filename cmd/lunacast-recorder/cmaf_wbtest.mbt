///|
test "recorder media roles use the final track name and preserve the publisher identity" {
  let screen = TrackCmafState::new(
    "room/audio-lab/michelle/screen-sframe",
    "out",
    None,
  )
  assert_eq(screen.publisher, "michelle")
  assert_eq(screen.kind, "screen")
  assert_eq(media_kind("desktop-share", None), "screen")
  assert_eq(media_kind("video-sframe", None), "video")
  assert_eq(media_kind("audio-sframe", None), "audio")
  let cam = TrackCmafState::new("room/screen/test/video", "out", None)
  assert_eq(cam.kind, "video")
}

///|
test "CMAF uses variable LOC deltas, retaining the last valid duration across gaps and at EOF" {
  let track = TrackCmafState::new("vod/screen", "out", None)
  assert_eq(track.sample_duration(Some(1_000_000UL)), 3000U)
  assert_eq(track.sample_duration(Some(1_066_667UL)), 6000U)
  assert_eq(track.sample_duration(Some(1_133_333UL)), 6000U)
  assert_eq(track.sample_duration(Some(1_200_000UL)), 6000U)
  assert_eq(track.sample_duration(Some(1_241_667UL)), 3750U)
  assert_eq(track.sample_duration(Some(1_241_667UL)), 3750U)
  assert_eq(track.sample_duration(Some(0UL)), 3750U)
  assert_eq(track.sample_duration(Some(0xFFFF_FFFF_FFFF_FFFFUL)), 3750U)
  assert_eq(track.sample_duration(None), 3750U)
  let audio = TrackCmafState::new("vod/audio", "out", None)
  assert_eq(audio.sample_duration(Some(0UL)), 960U)
  assert_eq(audio.sample_duration(Some(10_000UL)), 480U)
  assert_eq(audio.sample_duration(None), 480U)
}

///|
test "H.264 dimensions use baseline and cropped high-profile SPS, rejecting truncation" {
  let vga = b"\x67\x42\x00\x1e\xf4\x05\x01\xec\x80"
  assert_eq(h264_dimensions(vga), Some((640, 480)))
  let hd = b"\x67\x64\x00\x28\xac\xe8\x07\x80\x22\x7e\x54"
  assert_eq(h264_dimensions(hd), Some((1920, 1080)))
  for
    raw in [
      b"", b"\x67\x64\x00\x1f", b"\x67\x64\x00\x1f\x00\x00\x03\x00\x00\x00",
    ] {
    assert_eq(h264_dimensions(raw), None)
  }
}
