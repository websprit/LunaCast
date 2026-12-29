///|
fn marked_delta(
  tid : Byte,
  lid~ : Byte = 0,
  sync~ : Bool = false,
) -> FastObjectRef raise {
  let mark = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=false,
    discardable=false,
    base_layer_sync=sync,
    temporal_id=tid,
  )
  let meta = @loc.LocFastMeta::build(marking=Bytes::from_array([mark, lid])[:])
  { ..relay_test_object(1UL, 1UL), meta, }
}

///|
test "limited send credit sheds aged temporal layers before and after the stream opens" {
  let r = test_sub_route()
  let delta = marked_delta(3)
  for opened in [false, true] {
    for finish in [false, true] {
      let p = PeerPacer::new(config={
        ..RelayConfig::default(),
        level1_lag_ms: 10UL,
        level1_drop_min_tid: 2,
      })
      if opened {
        assert_eq(
          p.enqueue_routed(relay_test_object(1UL, 0UL), r, 1UL),
          Enqueued,
        )
        assert_true(p.poll_next(1UL) is SendSubgroupObject(..))
      }
      assert_eq(p.enqueue_routed(delta, r, 1UL), Enqueued)
      if finish {
        p.finish_subgroup(r.sub, 1UL, 0UL, 1UL)
      }
      let op = p.poll_reset_only(now_ms=11UL)
      if opened && finish {
        assert_true(op is ResetStream(stream_id=7UL, ..))
      } else {
        assert_true(op is Idle)
      }
      assert_eq(p.queued_objects(), 0)
      if finish {
        assert_true(p.streams.is_empty())
      } else {
        assert_true(p.streams[0].gap_pending)
      }
    }
  }
}

///|
test "layer ceilings clamp synchronized upgrades and zero temporal thresholds without underflow" {
  let config = {
    ..RelayConfig::default(),
    level1_drop_min_tid: 0,
    level1_lag_ms: 10UL,
  }
  let p = PeerPacer::new(config~)
  let r = test_sub_route()
  p.set_subscription_max_lid(r.sub, 0)
  p.set_subscription_max_lid(r.sub, 2)
  assert_eq(
    p.enqueue_routed(marked_delta(1, lid=2, sync=true), r, 1UL),
    Enqueued,
  )
  assert_eq(p.subscription_active_max_lid(r.sub), 2)
  assert_true(p.poll_next(11UL) is Idle)
  assert_eq(p.subscription_active_max_tid(r.sub), 0)
  assert_true(p.streams[0].gap_pending)
  let late = PeerPacer::new(config~)
  assert_eq(late.enqueue_routed(marked_delta(1), r, 11UL), DroppedLevel1)
  assert_eq(late.subscription_active_max_tid(r.sub), 0)
}

///|
test "stream caps favor a finished stream, otherwise queued video, and preserve live audio" {
  let cfg = { ..RelayConfig::default(), max_active_streams_per_peer: 2, }
  let audio = test_sub_route(kind=Audio)
  let video = test_sub_route(index=1)
  let next = test_sub_route(index=2, kind=Data)
  for finished in [false, true] {
    let p = PeerPacer::new(config=cfg)
    assert_eq(
      p.enqueue_routed(relay_test_object(2UL, 0UL, data=b"a"), audio, 1UL),
      Enqueued,
    )
    if finished {
      p.finish_subgroup(audio.sub, 2UL, 0UL, 1UL)
      assert_true(p.poll_next(1UL) is SendSubgroupObject(fin=true, ..))
    }
    assert_eq(
      p.enqueue_routed(relay_test_object(5UL, 0UL, data=b"v"), video, 2UL),
      Enqueued,
    )
    assert_eq(
      p.enqueue_routed(relay_test_object(6UL, 0UL, data=b"d"), next, 3UL),
      Enqueued,
    )
    assert_eq(p.streams.length(), 2)
    assert_eq(p.streams[0].sub, if finished { video.sub } else { audio.sub })
    assert_eq(p.streams[1].sub, next.sub)
  }
}

///|
test "subscriber priority selects the eviction victim while publisher priority breaks send ties" {
  let p = PeerPacer::new()
  let a = test_sub_route()
  let b = { ..test_sub_route(index=1), pub_priority: 1, }
  let c = { ..test_sub_route(index=2), sub_priority: 244, }
  let high = 0xffffffffffffffffUL
  for (r, data) in [(a, b"a"), (b, b"b"), (c, b"c")] {
    assert_eq(
      p.enqueue_routed(relay_test_object(high, 0UL, data~), r, 1UL),
      Enqueued,
    )
  }
  assert_eq(
    p.find_oldest_video_group(false, false, a.sub, 0UL, 2UL, false),
    Some((c.sub, high, false)),
  )
  ignore(p.reset_video_group(c.sub, high, false))
  assert_eq(
    p.enqueue_routed(relay_test_object(1UL, 0UL), c, 2UL),
    DroppedStaleGroup,
  )
  guard p.poll_next(2UL) is SendSubgroupObject(payload~, ..) else {
    fail("missing winner")
  }
  assert_eq(payload.to_owned(), b"b")
}

///|
test "a live audio deadline clears a partially queued object or queued FIN" {
  let r = { ..test_sub_route(kind=Audio), delivery_timeout_ms: 10UL, }
  for finished in [false, true] {
    let p = PeerPacer::new()
    let frame = relay_test_object(1UL, 0UL)
    let obj = if finished { frame } else { { ..frame, payload_len: 4, } }
    assert_eq(p.enqueue_routed(obj, r, 1UL), Enqueued)
    if finished {
      p.finish_subgroup(r.sub, 1UL, 0UL, 2UL)
    }
    assert_true(p.poll_next(11UL) is Idle)
    assert_eq(p.ttl_dropped(), 1UL)
    assert_false(p.has_active_multi_chunk(r.sub, 1UL, 0UL, 0UL))
    assert_eq(p.queued_objects(), 0)
    assert_eq(p.streams.is_empty(), finished)
  }
}
