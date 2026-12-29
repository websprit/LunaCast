///|
test "remote SFU ladders skip incompatible codecs and protected variants without losing the base" {
  let rt = session_test_worker(b'\x01')
  let ns = "room/studio/alice"
  let base = @msf.MsfTrack::video(
    "video-180p",
    codec="avc1.42E01F",
    bitrate=150000L,
    framerate=30.0,
    track_ns=ns,
    alt_group=2L,
  )
  let variants = [base]
  for name in ["video-720p", "video-360p-hevc", "video-1080p-sframe"] {
    let fields = base.fields()
    fields["name"] = Json::string(name)
    // LOC video requires a codec. With no declared role the remote
    // catalog reader may infer a conservative profile from the name.
    fields.remove("role")
    fields.remove("codec")
    fields.remove("bitrate")
    variants.push(@msf.MsfTrack::from_fields(fields))
  }
  let catalog = @msf.MsfCatalog::new(variants)
  let publish = fn(gid, bytes) raise {
    rt.publish_room_catalog_update(
      {
        room_id: "studio",
        catalog_track: @msf.room_catalog_track(b"studio"),
        group_id: gid,
        snapshot_json: bytes,
        delta_json: None,
      },
      10UL * gid,
    )
  }
  let layers = fn() {
    rt.resolve_alt_group_from_cached_catalog("studio", "alice", "video-180p")
  }
  assert_true(
    rt.resolve_alt_group_from_cached_catalog("", "alice", "video") is None,
  )
  publish(
    1UL,
    @msf.encode_catalog_bytes(
      Delta({ generated_at_ms: 1L, ops: [Add(variants)], }),
    ),
  )
  assert_true(layers() is None)
  assert_true(rt.parsed_room_catalogs.is_empty())
  for i in 0..<256 {
    rt.parsed_room_catalogs["old\{i}"] = (1UL, catalog)
  }
  publish(2UL, @msf.encode_catalog_bytes(Independent(catalog)))
  guard layers() is Some((_, selected)) else {
    fail("compatible video ladder missing")
  }
  assert_eq(selected.map(x => x.layer_id), ["video-180p", "video-720p"])
  assert_eq(selected[0].bitrate_bps, 150000L)
  assert_eq(
    selected[1].bitrate_bps,
    @sfu.infer_simulcast_video_profile("video-720p").0,
  )
  assert_eq(rt.parsed_room_catalogs.length(), 1)
  assert_eq(rt.parsed_room_catalogs["studio"].0, 2UL)
}

///|
test "a sibling name is not enough for SFU fallback across codecs or protection modes" {
  let rt = session_test_worker(b'\x01')
  let owner = rt.relay.add_peer().unwrap()
  let base = { ..repair_test_track, name: b"video-180p", }
  for
    i, name in [
      base.name,
      b"video-360p",
      b"video-540p-hevc",
      b"video-720p-sframe",
      b"screen",
    ] {
    let track = { ..base, name, }
    assert_true(
      rt.relay.register_publisher(owner, track, (i + 1).to_uint64(), kind=Video)
      is Some(_),
    )
  }
  let (_, layers) = rt.resolve_simulcast_demand_layers(base)
  assert_eq(layers.map(l => l.layer_id), ["video-180p", "video-360p"])
}

///|
test "resetting one server-initiated child leaves its SUBSCRIBE_TRACKS watch live" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let source = relay.add_peer().unwrap()
  let tid = relay.register_publisher(source, repair_test_track, 3UL).unwrap()
  let viewer = RepairTestPeer::new(relay, cert)
  let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
  assert_true(
    viewer.exchange_control(
      relay,
      0UL,
      SubscribeTracks(request_id=0UL, prefix~, params=[]),
      100000L,
    )
    is [RequestOk(..)],
  )
  assert_true(viewer.control_replies(1UL, 110000L) is [Publish(..)])
  guard viewer.pc.find_req_stream(0UL) is Some(SubTracks(_, _, children)) else {
    fail("missing parent watch")
  }
  assert_true(children.contains(1UL))
  viewer.pc.moqt.on_stream_reset(1UL)
  viewer.dispatch(relay, [viewer], us=130000L)
  assert_true(children.is_empty())
  assert_true(viewer.pc.find_req_stream(0UL) is Some(SubTracks(_, _, _)))
  assert_eq(relay.track_subscriber_count(tid), 0)
  viewer.pc.moqt.on_stream_reset(0UL)
  viewer.dispatch(relay, [viewer], us=140000L)
  assert_true(viewer.pc.req_streams.is_empty())
}
