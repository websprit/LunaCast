///|
test "a remote SFU uses the same bitrate ladder as the owner and refreshes after catalog replacement" {
  let owner = session_test_worker(b'\x00')
  let viewer = session_test_worker(b'\x01')
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"studio", b"alice"], },
    name: b"video-720p",
  }
  let caps = @sfu.ParticipantCapabilities::standard()
  let layers = fn(rt : WorkerRuntime) {
    let (_, variants) = rt.resolve_simulcast_demand_layers(track)
    variants.map(v => (v.layer_id, v.bitrate_bps))
  }
  assert_true(
    viewer.resolve_alt_group_from_cached_catalog(
      "studio", "alice", "video-720p",
    )
    is None,
  )
  for
    (ms, name) in [
      (10UL, "video-720p"),
      (20UL, "video-180p"),
      (30UL, "video-360p"),
    ] {
    guard owner.rooms.auto_register_published_track(
        "studio", "alice", name, caps, ms,
      )
      is Some(update) else {
      fail("cannot register \{name}")
    }
    viewer.publish_room_catalog_update(update, ms)
    if ms > 10UL {
      // Query twice to exercise both the cold decode and the memoized catalog.
      let sorted = layers(owner)
      assert_eq(layers(viewer), sorted)
      assert_eq(layers(viewer), sorted)
      assert_true(sorted[0].1 < sorted[1].1)
      assert_eq(viewer.parsed_room_catalogs["studio"].0, update.group_id)
    }
  }
  assert_false(viewer.rooms.has_room("studio"))
  assert_eq(layers(viewer).map(l => l.0), [
    "video-180p", "video-360p", "video-720p",
  ])
  assert_true(
    viewer.resolve_alt_group_from_cached_catalog(
      "studio", "other", "video-720p",
    )
    is None,
  )
  let update = owner.rooms
    .auto_unregister_published_track("studio", "alice", "video-180p", 40UL)
    .unwrap()
  viewer.publish_room_catalog_update(update, 40UL)
  assert_eq(layers(viewer).map(l => l.0), ["video-360p", "video-720p"])
  assert_eq(layers(viewer), layers(owner))
}
