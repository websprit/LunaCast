///|
test "retired peer and track handles cannot change a replacement publication" {
  let e = RelayEngine::new()
  let tr = engine_test_name()
  let old = e.add_peer().unwrap()
  let stale = e.register_publisher(old, tr, 0UL).unwrap()
  assert_true(e.remove_peer(old))
  assert_false(e.has_active_subs(tr))
  let src = e.add_peer().unwrap()
  let live = e.register_publisher(src, tr, 0UL).unwrap()
  assert_true(live != stale)
  assert_true(e.track_stats(stale) is None)
  assert_true(e.track_cache_bytes(stale) is None)
  assert_eq(e.track_subscriber_count(stale), 0)
  assert_true(e.track_properties(stale).is_empty())
  assert_false(e.is_dynamic_groups(stale))
  assert_false(e.is_upstream_paused(stale))
  assert_eq(e.on_fast_object(relay_test_object(1UL, 0UL, track=stale), 1UL), 0)
  assert_eq(e.query_track_status(tr), Some(None))
  assert_eq(e.peer_audio_drains(old), 0UL)
  assert_true(
    e.subscribe(old, 0UL, tr) is Rejected(code~, ..) &&
    code == @wire.req_err_internal_error,
  )
  assert_false(e.set_subscription_priority(old, 0UL, 5))
  assert_eq(e.subscription_active_max_lid(old, 0UL, live), 0xff)
  assert_eq(e.track_subscriber_count(live), 0)
}

///|
test "published and cached positions stay monotonic during upstream pause and resume" {
  let e = RelayEngine::new()
  let src = e.add_peer().unwrap()
  let dst = e.add_peer(is_server_side=false).unwrap()
  let tr = engine_test_name()
  let tid = e
    .register_publisher(src, tr, 4UL, cache_mode=Windowed, track_properties=[
      IntPair(@wire.prop_dynamic_groups, 1UL),
    ])
    .unwrap()
  let hub = e.tracks.get(tid.key).unwrap()
  let changes : Array[DownstreamControl] = []
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_largest_object,
      value: Loc({ group: 3UL, object: 1UL, }),
    },
    { ptype: @wire.param_paused, value: U8(1), },
  ]
  e.on_upstream_publish_state_notify(tr, params, msg => changes.push(msg))
  assert_true(changes.is_empty())
  assert_true(e.is_upstream_paused(tid))
  e.record_upstream_largest(tid, 3UL, 0UL)
  e.record_upstream_largest(tid, 2UL, 9UL)
  assert_eq(e.query_track_status(tr), Some(Some((3UL, 1UL))))
  let actions : Array[UpstreamAction] = []
  maybe_forward_new_group_request(tid, hub, 3UL, msg => actions.push(msg))
  assert_true(actions.is_empty())
  ignore(e.on_fast_object(relay_test_object(2UL, 0UL, track=tid), 1UL))
  maybe_forward_new_group_request(tid, hub, 0UL, msg => actions.push(msg))
  assert_true(actions is [RequestNewGroupUpstream(requested_group=4UL, ..)])
  assert_true(e.subscribe(dst, 0UL, tr) is Ok(largest=Some((3UL, 1UL)), ..))
  assert_true(e.has_active_subs(tr))
  assert_eq(e.peers.get(dst.key).unwrap().alloc_local_sub_req_id(), 2UL)
  assert_true(e.subscribed_tracks(tr.track_ns, 0).is_empty())
  assert_false(e.set_subscription_priority(dst, 2UL, 3))
  assert_true(e.set_subscription_priority(dst, 0UL, 3))
  assert_eq(hub.subs[0].sub_priority, 3)
  let active = e.subscription_active_max_lid(dst, 0UL, tid)
  e.set_subscription_max_tid(dst, 0UL, tid, 1)
  assert_eq(e.subscription_active_max_lid(dst, 0UL, tid), active)
  e.set_subscription_max_layers(dst, 0UL, tid, 1, 1)
  assert_eq(e.subscription_active_max_lid(dst, 0UL, tid), 1)
  e.on_upstream_publish_state_notify(
    tr,
    [{ ptype: @wire.param_paused, value: U8(0), }],
    msg => changes.push(msg),
  )
  assert_false(e.is_upstream_paused(tid))
  assert_true(
    changes
    is [PublishStateChanged(peer~, req_id=0UL, params=[{ value: U8(0), .. }])] &&
    peer == dst,
  )
  for i in 0..<=2 {
    ignore(
      e.on_fast_object(
        relay_test_object(
          3UL,
          i.to_uint64(),
          track=tid,
          data=if i == 2 { b"last" } else { b"piece" },
        ),
        2UL,
      ),
    )
  }
  assert_eq(e.query_track_status(tr), Some(Some((3UL, 2UL))))
  assert_eq(e.latest_cached_object(tr), Some((3UL, 2UL, b"last")))
  let late = e.add_peer(is_internal=true).unwrap()
  assert_true(e.subscribe(late, 0UL, tr) is Ok(largest=Some((3UL, 2UL)), ..))
  assert_true(e.remove_peer(late))
  assert_false(
    e.rebind_subscription_track(dst, 0UL, {
      ..tr,
      track_ns: { parts: [b"."], },
    }),
  )
  assert_false(e.rebind_subscription_track(dst, 8UL, tr))
  assert_true(e.rebind_subscription_track(dst, 0UL, tr))
  assert_eq(e.track_subscriber_count(tid), 1)
}

///|
test "namespace queries deduplicate announcements and exclude unbound tracks" {
  let e = RelayEngine::new(config={
    ..RelayConfig::default(),
    max_tracks: 3,
    audio_cache_enabled: true,
  })
  let src = e.add_peer().unwrap()
  let dst = e.add_peer().unwrap()
  let tr = engine_test_name()
  let ns = tr.track_ns
  let other = { ..tr, track_ns: { parts: [b"other"], }, }
  let sys = { ..tr, track_ns: { parts: [b"lunacast", b"v1"], }, }
  assert_true(classify_track_kind_and_cache(sys) is (Data, Some(KeyframeOnly)))
  assert_true(
    classify_track_kind_and_cache(engine_test_name(name=b"v")) is (Video, None),
  )
  assert_true(e.register_publisher(src, sys, 0UL) is None)
  assert_true(e.publish_namespace(src, ns, _ => ()))
  let tid = e.register_publisher(src, tr, 1UL, kind=Audio).unwrap()
  let hub = e.tracks.get(tid.key).unwrap()
  assert_true(hub.cache.mode() is KeyframeOnly)
  assert_true(e.register_publisher(src, other, 2UL) is Some(_))
  let pending = engine_test_name(name=b"pending")
  let waiting = e
    .get_or_create_track(pending, Data, 128, Ascending, None, None)
    .unwrap()
  let waiting_hub = e.tracks.get(waiting.key).unwrap()
  assert_true(e.query_track_status(pending) is None)
  assert_true(
    e.subscribe(dst, 0UL, pending, require_bound=true) is Rejected(code~, ..) &&
    code == @wire.req_err_does_not_exist,
  )
  let filter = bounded_filter(@wire.loc_filter_none, 0UL, 0UL)
  assert_false(
    e.sync_upstream_subscription(waiting, waiting_hub, dst, filter, _ => ()),
  )
  e.ns_tracks_add(ns, tid)
  assert_eq(e.list_announced_namespaces(prefix={ parts: [b"room"], }), [ns])
  assert_eq(e.list_published_tracks_in_namespace(ns), [tr])
  let missing = engine_test_name(name=b"overflow")
  assert_true(
    e.subscribe(dst, 0UL, missing) is Rejected(code~, ..) &&
    code == @wire.req_err_excessive_load,
  )
  assert_true(e.find_track(missing) is None)
  let actions : Array[UpstreamAction] = []
  assert_true(
    e.subscribe(dst, 0UL, pending, on_upstream=act => actions.push(act))
    is Ok(..),
  )
  assert_true(actions is [SubscribeUpstream(peer~, ..)] && peer == src)
}

///|
test "live audio hint disables past replay once and preserves non-cache properties" {
  let e = RelayEngine::new()
  let src = e.add_peer().unwrap()
  let tr = engine_test_name()
  let order = @wire.IntPair(@wire.prop_default_pub_group_order, 1UL)
  let tid = e
    .register_publisher(src, tr, 2UL, track_properties=[
      order,
      IntPair(@wire.prop_max_cache_duration, 500UL),
    ])
    .unwrap()
  let hub = e.tracks.get(tid.key).unwrap()
  ignore(e.on_fast_object(relay_test_object(1UL, 0UL, track=tid), 1UL))
  assert_true(hub.cache.bytes_used() > 0L)
  for _ in 0..<2 {
    e.apply_live_audio_hint(tid, hub)
  }
  assert_true(hub.kind is Audio)
  assert_true(hub.cache.mode() is Disabled)
  assert_eq(hub.cache.bytes_used(), 0L)
  assert_eq(e.track_properties(tid), [
    order,
    IntPair(@wire.prop_max_cache_duration, 0UL),
    @wire.lunacast_audio_track,
  ])
  let events = engine_test_name(name=b"e2ee-ctrl")
  let event_id = e
    .register_publisher(src, events, 3UL, kind=Data, cache_mode=Disabled)
    .unwrap()
  let event_hub = e.tracks.get(event_id.key).unwrap()
  e.apply_live_audio_hint(event_id, event_hub)
  assert_true(event_hub.kind is Data)
  assert_true(e.track_properties(event_id).is_empty())
}

///|
fn relay_header(rx_alias : UInt64) -> @wire.SubgroupHeader {
  {
    has_properties: false,
    subgroup_id_mode: Explicit,
    end_of_group: false,
    default_priority: true,
    first_object: true,
    track_alias: rx_alias,
    group_id: 1UL,
    subgroup_id: 0UL,
    priority: 128,
  }
}

///|
test "re-registering a sparse alias leaves other receive streams alone" {
  let e = RelayEngine::new()
  let src = e.add_peer().unwrap()
  let a = engine_test_name()
  let b = engine_test_name(name=b"second")
  let aid = e.register_publisher(src, a, 4096UL).unwrap()
  let bid = e.register_publisher(src, b, 8192UL).unwrap()
  assert_eq(e.register_publisher(src, b, 8192UL), Some(bid))
  e.on_subgroup_header(src, relay_header(4096UL), stream_id=2UL)
  e.on_subgroup_header(src, relay_header(8192UL), stream_id=6UL)
  let p = e.peers.get(src.key).unwrap()
  assert_eq(p.rx_subgroups.length(), 2)
  e.unregister_publisher(src, 8192UL)
  assert_eq(p.rx_subgroups.length(), 1)
  assert_eq(p.rx_subgroups[0].stream_id, 2UL)
  assert_eq(p.lookup_rx_track(4096UL), aid)
  assert_false(p.lookup_rx_track(8192UL).is_valid())
}

///|
test "reusing an alias ends only its original publication and notifies subscribers once" {
  let e = RelayEngine::new()
  let src = e.add_peer().unwrap()
  let dst = e.add_peer().unwrap()
  let tr = engine_test_name()
  let tid = e.register_publisher(src, tr, 2UL).unwrap()
  e.record_upstream_largest(tid, 1UL, 0UL)
  assert_true(e.subscribe(dst, 0UL, tr) is Ok(largest=Some((1UL, 0UL)), ..))
  let sent : Array[DownstreamControl] = []
  let replacement = engine_test_name(name=b"new")
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_default_pub_priority, 27UL),
  ]
  let next = e
    .register_publisher(src, replacement, 2UL, track_properties=props, on_downstream=msg => {
      sent.push(msg)
    })
    .unwrap()
  assert_true(
    sent is [PublishDone(peer~, req_id=0UL, reason=b"alias rebound", ..)] &&
    peer == dst,
  )
  assert_false(e.is_publisher_bound(tr))
  assert_true(e.is_publisher_bound(replacement))
  assert_eq(e.tracks.get(next.key).unwrap().default_priority, 27)
  assert_eq(e.peers.get(src.key).unwrap().lookup_rx_track(2UL), next)
}
