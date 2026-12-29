///|
fn engine_test_name(name~ : Bytes = b"video") -> @wire.FullTrackName {
  { track_ns: { parts: [b"room", b"alice"], }, name, }
}

///|
test "SUBSCRIBE rejects malformed parameter types before attaching a subscriber" {
  let engine = RelayEngine::new()
  let src = engine.add_peer().unwrap()
  let dst = engine.add_peer().unwrap()
  let tr = engine_test_name()
  let tid = engine.register_publisher(src, tr, 0UL).unwrap()
  let malformed : Array[@wire.MessageParam] = [
    { ptype: @wire.param_subscriber_priority, value: VarInt(7UL), },
    { ptype: @wire.param_group_order, value: U8(0xff), },
    { ptype: @wire.param_group_order, value: VarInt(1UL), },
    { ptype: @wire.param_paused, value: U8(2), },
    { ptype: @wire.param_paused, value: VarInt(0UL), },
    {
      ptype: @wire.param_location_filter,
      value: LocFilter(bounded_filter(0xffUL, 0UL, 0UL)),
    },
    { ptype: @wire.param_location_filter, value: U8(0), },
    { ptype: @wire.param_object_delivery_timeout, value: U8(0), },
    { ptype: @wire.param_subgroup_delivery_timeout, value: U8(0), },
    { ptype: @wire.param_include_properties, value: U8(2), },
    { ptype: @wire.param_fill_parameters, value: U8(0), },
    { ptype: @wire.param_new_group_request, value: U8(0), },
  ]
  for p in malformed {
    assert_true(
      engine.subscribe(dst, 0UL, tr, params=[p]) is ProtocolError(code~, ..) &&
      code == @wire.err_invalid_parameter,
    )
  }
  assert_eq(engine.track_subscriber_count(tid), 0)
  for
    (obj, sg, expected) in [
      (10UL, 20UL, 10UL),
      (20UL, 10UL, 10UL),
      (0UL, 30UL, 30UL),
      (5UL, 0UL, 5UL),
      (0UL, 0UL, 0UL),
    ] {
    guard validate_and_parse_params(
        [
          { ptype: @wire.param_object_delivery_timeout, value: VarInt(obj), },
          { ptype: @wire.param_subgroup_delivery_timeout, value: VarInt(sg), },
        ],
        0,
        Ascending,
        ObjLocation::none(),
        init_timeout_ms=9UL,
      )
      is Ok(parsed) else {
      fail("timeouts")
    }
    assert_eq(parsed.delivery_timeout_ms, expected)
  }
  assert_true(engine.subscribe(dst, 0UL, tr) is Ok(..))
  assert_eq(engine.track_subscriber_count(tid), 1)
}

///|
test "namespace registration rejects duplicates and limits without leaking quota" {
  let engine = RelayEngine::new(config={
    ..RelayConfig::default(),
    max_namespaces_per_peer: 2,
  })
  let src = engine.add_peer().unwrap()
  let dst = engine.add_peer().unwrap()
  let ns = engine_test_name().track_ns
  let dot : @wire.TrackNamespace = { parts: [b"."], }
  let noop = fn(_ : NamespaceNotify) { () }
  assert_false(engine.subscribe_namespace(dst, 0UL, dot, noop))
  assert_false(engine.subscribe_namespace(dst, 0UL, { parts: [], }, noop))
  assert_true(
    engine.subscribe_tracks(dst, 0UL, dot) is Rejected(code~, ..) &&
    code == @wire.req_err_does_not_exist,
  )
  assert_true(
    engine.subscribe_tracks(PeerId::invalid(), 0UL, ns) is Rejected(code~, ..) &&
    code == @wire.req_err_internal_error,
  )
  assert_true(engine.publish_namespace(src, ns, noop))
  assert_false(engine.publish_namespace(src, ns, noop))
  assert_true(engine.subscribe_namespace(dst, 0UL, ns, noop))
  assert_false(engine.subscribe_namespace(dst, 0UL, ns, noop))
  assert_true(engine.subscribe_tracks(dst, 2UL, ns) is Ok(..))
  assert_false(engine.subscribe_namespace(dst, 4UL, ns, noop))
  assert_true(
    engine.subscribe_tracks(dst, 4UL, ns) is Rejected(code~, ..) &&
    code == @wire.req_err_excessive_load,
  )
  assert_true(engine.unsubscribe_namespace(dst, 0UL, ns))
  assert_true(
    engine.subscribe_tracks(dst, 2UL, ns) is ProtocolError(code~, ..) &&
    code == @wire.err_invalid_request_id,
  )
  assert_true(engine.unsubscribe_tracks(dst, 2UL))
  assert_true(engine.unpublish_namespace(src, ns, noop))
  assert_false(engine.unpublish_namespace(src, ns, noop))
  assert_false(engine.has_namespace_publisher(ns, dst))
}

///|
test "SUBSCRIBE_TRACKS separates filter errors from parameter errors and omits properties on late publish" {
  let engine = RelayEngine::new()
  let src = engine.add_peer().unwrap()
  let a = engine.add_peer().unwrap()
  let b = engine.add_peer().unwrap()
  let tr = engine_test_name()
  let ns = tr.track_ns
  assert_true(
    engine.subscribe_tracks(a, 0UL, ns, params=[
      { ptype: @wire.param_include_properties, value: U8(9), },
    ])
    is ProtocolError(code~, ..) &&
    code == @wire.err_invalid_parameter,
  )
  assert_true(
    engine.subscribe_tracks(a, 0UL, ns, params=[
      { ptype: @wire.param_objectid_filter, value: U8(3), },
    ])
    is Rejected(code~, ..) &&
    code == @wire.req_err_invalid_filter,
  )
  assert_true(
    engine.subscribe_tracks(a, 0UL, ns, params=[
      { ptype: @wire.param_include_properties, value: U8(0), },
    ])
    is Ok(..),
  )
  assert_true(
    engine.subscribe_tracks(b, 0UL, ns, params=[
      { ptype: @wire.param_include_properties, value: U8(1), },
    ])
    is Ok(..),
  )
  assert_true(engine.remove_peer(b))
  let sent : Array[DownstreamControl] = []
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_default_pub_group_order, 1UL),
  ]
  let tid = engine
    .register_publisher(src, tr, 7UL, track_properties=props, on_downstream=msg => {
      sent.push(msg)
    })
    .unwrap()
  guard sent is [InitiatePublish(peer~, track_properties~, params~, ..)] else {
    fail("late announcement")
  }
  assert_eq(peer, a)
  assert_true(track_properties.is_empty())
  assert_true(params.is_empty())
  assert_eq(engine.track_properties(tid), props)
  let hub = engine.tracks.get(tid.key).unwrap()
  assert_eq(hub.default_group_order, Ascending)
  apply_track_properties(hub, [IntPair(@wire.prop_default_pub_group_order, 2UL)])
  assert_eq(hub.default_group_order, Descending)
  assert_true(engine.unsubscribe_tracks(a, 0UL))
  assert_eq(engine.track_subscriber_count(tid), 0)
}
