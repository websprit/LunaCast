///|
fn replay_fixture(
  cap~ : Int32 = 2 * late_join_slice_bytes,
) -> (RelayEngine, PeerId, PeerId, TrackId) {
  let e = RelayEngine::new(config={
    ..RelayConfig::default(),
    max_pending_bytes_per_peer: cap,
  })
  let src = e.add_peer().unwrap()
  let dst = e.add_peer().unwrap()
  let tr = engine_test_name()
  let id = e
    .register_publisher(src, tr, 7UL, kind=Video, cache_mode=Windowed, track_properties=[
      IntPair(@wire.prop_max_cache_duration, 100UL),
    ])
    .unwrap()
  let large = Bytes::make(3 * late_join_slice_bytes, 0x41)
  for (oid, data) in [(0UL, b"intro"), (1UL, large), (2UL, b"end")] {
    ignore(e.on_fast_object(relay_test_object(1UL, oid, track=id, data~), 1UL))
  }
  e.on_subgroup_finished(src, 7UL, 1UL, true)
  (e, src, dst, id)
}

///|
test "late replay keeps the direct prefix and staged pieces on one stream through FIN" {
  let (e, src, dst, id) = replay_fixture()
  let p = e.peers.get(dst.key).unwrap()
  assert_true(
    e.subscribe(dst, 0UL, engine_test_name(), now_ms=2UL)
    is Ok(late_join_objects=2, ..),
  )
  assert_eq(p.staged_replay_subs, 1)
  let other = engine_test_name(name=b"second")
  assert_true(e.register_publisher(src, other, 8UL) is Some(_))
  assert_true(e.subscribe(dst, 2UL, other) is Ok(..))
  let out : Array[PacerOp] = []
  ignore(e.drain_peer(dst, 3UL, 16, op => out.push(op)))
  assert_eq(p.staged_replay_subs, 1)
  assert_eq(e.poll_peer_next(dst, 3UL), Idle)
  for op in out {
    guard op is SendSubgroupObject(stream_id~, prefix~, payload~, ..) else {
      fail("blocked stream")
    }
    e.on_peer_stream_acked(dst, stream_id, prefix.length() + payload.length())
  }
  ignore(e.drain_peer(dst, 4UL, 16, op => out.push(op)))
  assert_eq(p.staged_replay_subs, 0)
  let data = Buffer()
  let mut sid = 0UL
  let mut fins = 0
  for i, op in out {
    guard op is SendSubgroupObject(stream_id~, payload~, fin~, ..) else {
      fail("unexpected replay operation")
    }
    if i == 0 {
      sid = stream_id
    }
    assert_eq(stream_id, sid)
    data.write_bytesview(payload)
    if fin {
      fins += 1
      assert_eq(i, out.length() - 1)
    }
  }
  assert_eq(fins, 1)
  let expected = Buffer()
  expected.write_bytesview(b"intro"[:])
  expected.write_bytesview(Bytes::make(3 * late_join_slice_bytes, 0x41)[:])
  expected.write_bytesview(b"end"[:])
  assert_eq(data.to_bytes(), expected.to_bytes())
  assert_eq(e.track_subscriber_count(id), 1)
}

///|
test "late replay completes a partially sent object but skips an expired staged successor" {
  let (e, _, dst, _) = replay_fixture()
  assert_true(e.subscribe(dst, 0UL, engine_test_name(), now_ms=2UL) is Ok(..))
  let p = e.peers.get(dst.key).unwrap()
  assert_eq(p.staged_replay_subs, 1)
  let mut bytes = 0
  let resets : Array[UInt64] = []
  ignore(
    e.drain_peer(dst, 103UL, 16, op => {
      match op {
        SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
          bytes += payload.length()
          e.on_peer_stream_acked(
            dst,
            stream_id,
            prefix.length() + payload.length(),
          )
        }
        ResetStream(code~, ..) => resets.push(code)
        _ => ()
      }
    }),
  )
  assert_eq(resets, [@wire.reset_delivery_timeout])
  assert_eq(bytes, 5 + 3 * late_join_slice_bytes)
  assert_eq(p.staged_replay_subs, 0)
  assert_eq(e.poll_peer_next(dst, 104UL), Idle)
}

///|
test "rebind, unsubscribe, new filter and publisher withdrawal each retire a pending replay" {
  let (e, src, dst, id) = replay_fixture()
  let p = e.peers.get(dst.key).unwrap()
  let tr = engine_test_name()
  let other = engine_test_name(name=b"second")
  assert_true(e.register_publisher(src, other, 8UL) is Some(_))
  for req in [0UL, 2UL, 4UL, 6UL] {
    assert_true(e.subscribe(dst, req, tr, now_ms=2UL) is Ok(..))
    assert_eq(p.staged_replay_subs, 1)
    match req {
      0UL => {
        assert_true(e.rebind_subscription_track(dst, req, other))
        assert_eq(e.subscription_track(dst, req), Some(other))
      }
      2UL => assert_true(e.unsubscribe(dst, req))
      4UL => {
        assert_true(
          e.update_subscription(dst, req, [
            filter_param(@wire.param_objectid_filter, 1),
          ]),
        )
        assert_true(e.unsubscribe(dst, req))
      }
      _ => e.unregister_publisher(src, 7UL)
    }
    assert_eq(p.staged_replay_subs, 0)
    assert_eq(e.track_subscriber_count(id), 0)
  }
}

///|
test "late subscriptions apply the same object filter to cached and live media" {
  let (e, _, dst, id) = replay_fixture()
  let tr = engine_test_name()
  let params = [filter_param(@wire.param_objectid_filter, 1)]
  assert_true(
    e.subscribe(dst, 0UL, tr, now_ms=2UL, params~)
    is Ok(late_join_objects=1, ..),
  )
  assert_true(
    e.poll_peer_next(dst, 2UL) is SendSubgroupObject(payload~, ..) &&
    payload == b"end"[:],
  )
  let next = {
    ..relay_test_object(2UL, 0UL, track=id),
    default_priority: true,
  }
  assert_eq(e.on_fast_object(next, 3UL), 0)
  assert_eq(e.on_fast_object({ ..next, object_id: 2UL, }, 3UL), 1)
  e.set_track_muted(tr, true)
  assert_eq(e.on_fast_object({ ..next, object_id: 3UL, }, 4UL), 0)
}

///|
test "replay adapts slices to a peer queue smaller than the default slice" {
  let (e, _, dst, _) = replay_fixture(cap=8192)
  assert_true(e.subscribe(dst, 0UL, engine_test_name(), now_ms=2UL) is Ok(..))
  let p = e.peers.get(dst.key).unwrap()
  let mut bytes = 0
  let mut fins = 0
  ignore(
    e.drain_peer(dst, 2UL, 32, op => {
      if op is SendSubgroupObject(stream_id~, prefix~, payload~, fin~) {
        e.on_peer_stream_acked(
          dst,
          stream_id,
          prefix.length() + payload.length(),
        )
        bytes += payload.length()
        if fin {
          fins += 1
        }
      }
    }),
  )
  assert_eq(bytes, 8 + 3 * late_join_slice_bytes)
  assert_eq(fins, 1)
  assert_eq(p.staged_replay_subs, 0)
}

///|
test "an impossibly small queue releases staged object references without spinning" {
  let (e, _, dst, _) = replay_fixture(cap=chunk_overhead_bytes)
  assert_true(
    e.subscribe(dst, 0UL, engine_test_name(), now_ms=2UL)
    is Ok(late_join_objects=0, ..),
  )
  assert_eq(e.poll_peer_next(dst, 2UL), Idle)
  assert_eq(e.peers.get(dst.key).unwrap().staged_replay_subs, 0)
}

///|
test "muting a staged replay releases the queue and retains opened stream accounting" {
  let (e, src, dst, id) = replay_fixture()
  let tr = engine_test_name()
  let p = e.peers.get(dst.key).unwrap()
  assert_true(e.subscribe(dst, 0UL, tr, now_ms=2UL) is Ok(..))
  guard e.poll_peer_next(dst, 2UL) is SendSubgroupObject(stream_id~, ..) else {
    fail("missing prefix")
  }
  assert_eq(p.staged_replay_subs, 1)
  e.set_track_muted(tr, true)
  e.set_track_muted(tr, true)
  assert_eq(p.staged_replay_subs, 0)
  assert_eq(e.track_cache_bytes(id), Some(0L))
  assert_eq(
    e.poll_peer_next(dst, 3UL),
    ResetStream(stream_id~, code=@wire.reset_delivery_timeout),
  )
  assert_eq(e.poll_peer_next(dst, 3UL), Idle)
  let sent : Array[DownstreamControl] = []
  e.unregister_publisher(src, 7UL, on_downstream=msg => sent.push(msg))
  assert_true(sent is [PublishDone(stream_count=1UL, ..)])
}
