///|
test "seek resolves timeline dependencies independently of catalog order" {
  let timeline = fn(name : String, media : String) raise {
    @msf.MsfTrack::from_fields({
      "name": Json::string(name),
      "packaging": Json::string("mediatimeline"),
      "role": Json::string("mediatimeline"),
      "isLive": Json::boolean(false),
      "depends": Json::array([Json::string(media)]),
    })
  }
  let cat = @msf.MsfCatalog::new([
    @msf.MsfTrack::video(
      "video",
      codec="avc1.42e01e",
      bitrate=800000L,
      framerate=24.0,
      is_live=false,
    ),
    @msf.MsfTrack::audio(
      "audio",
      codec="opus",
      bitrate=32000L,
      samplerate=48000L,
      channel_config="1",
      is_live=false,
    ),
    timeline("audio-index", "audio"),
    timeline("video-index", "video"),
  ])
  assert_eq(catalog_timeline(cat, "video"), Some("video-index"))
  assert_eq(catalog_timeline(cat, "audio"), Some("audio-index"))
  assert_eq(catalog_timeline(cat, "unknown"), None)
}

///|
test "FETCH last group is inclusive even for a single group and UInt64 maximum" {
  assert_eq(parse_u64_flag("18446744073709551616"), None)
  assert_eq(
    parse_u64_flag("18446744073709551615"),
    Some(0xFFFF_FFFF_FFFF_FFFFUL),
  )
  let top = 0xFFFF_FFFF_FFFF_FFFFUL
  for (start, last) in [(0UL, 0UL), (1UL, 1UL), (1UL, 3UL), (top, top)] {
    let f = fetch_groups(start, Some(last))
    assert_eq(f.filter_type, @wire.loc_filter_absolute_group_end)
    assert_eq(f.start_group + f.end_group_delta, last)
  }
  assert_eq(
    fetch_groups(2UL, None).filter_type,
    @wire.loc_filter_absolute_start,
  )
  assert_true((Some(fetch_groups(3UL, Some(2UL))) catch { _ => None }) is None)
  assert_true(
    parse_cli_opts(
      ["--addr=127.0.0.1:4433", "--start-group=5", "--end-group=2"][:],
    )
    is Err(_),
  )
}
