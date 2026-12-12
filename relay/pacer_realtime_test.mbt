///|
test "video waiting for delivery expires at the requested deadline even after FIN" {
  let route = large_video_route(timeout_ms=40UL)
  let pacer = @relay.PeerPacer::new()
  let queued = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"late", 10UL)
  assert_eq(pacer.enqueue_routed(queued, route, 10UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 10UL)
  let fresh = {
    ..queued,
    group_id: 2UL,
    arrival_ms: 30UL,
    payload: b"live"[:],
  }
  assert_eq(pacer.enqueue_routed(fresh, route, 30UL), Enqueued)
  pacer.finish_subgroup(route.sub, 2UL, 0UL, 30UL)
  assert_true(pacer.poll_reset_only(now_ms=49UL) is Idle)
  assert_eq(pacer.queued_objects(), 2)
  assert_true(pacer.poll_reset_only(now_ms=50UL) is Idle)
  assert_eq(pacer.queued_objects(), 1)
  assert_eq(pacer.ttl_dropped(), 1UL)
  assert_eq(pacer.stats().l2_dropped, 1UL)
  guard pacer.poll_next(50UL) is SendSubgroupObject(payload~, fin=true, ..) else {
    fail("expected the live group")
  }
  assert_eq(payload, b"live"[:])
  assert_true(pacer.poll_next(50UL) is Idle)
  assert_eq(pacer.queued_bytes(), 0)
}

///|
test "an expired tail carrying FIN resets an open stream exactly once" {
  let route = large_video_route(timeout_ms=40UL)
  let pacer = @relay.PeerPacer::new()
  let first = video_head(route, 1UL, 10UL)
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("missing first fragment")
  }
  let tail = {
    ..first,
    offset: 20_480,
    payload: make_payload(4520, b'\x02')[:],
    arrival_ms: 12UL,
  }
  assert_eq(pacer.enqueue_routed(tail, route, 12UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 13UL)
  assert_true(pacer.poll_next(49UL) is Idle)
  assert_eq(
    pacer.poll_next(50UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
  assert_true(pacer.poll_next(50UL) is Idle)
  assert_eq(pacer.stats().l2_resets, 1UL)
  assert_eq(pacer.stats().active_streams, 0)
  assert_eq(pacer.queued_bytes(), 0)
}

///|
test "a request update can expire a queued keyframe within the same poll tick" {
  let route = large_video_route()
  let pacer = @relay.PeerPacer::new()
  let old = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"late", 10UL)
  assert_eq(pacer.enqueue_routed(old, route, 10UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 11UL)
  let fresh = { ..old, group_id: 2UL, arrival_ms: 40UL, }
  assert_eq(pacer.enqueue_routed(fresh, route, 40UL), Enqueued)
  assert_true(pacer.poll_next(50UL) is SendSubgroupObject(..))
  pacer.update_subscription_priority(route.sub, route.sub_priority, 40UL)
  assert_true(pacer.poll_next(50UL) is Idle)
  assert_eq(pacer.ttl_dropped(), 1UL)
}

///|
test "only stale audio is discarded and the live suffix resumes on a fresh stream" {
  let route = { ..large_video_route(timeout_ms=20UL), kind: Audio, }
  let pacer = @relay.PeerPacer::new()
  let first = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"opus", 10UL)
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("missing audio")
  }
  let old = {
    ..first,
    object_id: 1UL,
    arrival_ms: 20UL,
    subgroup_first_object: false,
  }
  let fresh = { ..old, object_id: 2UL, arrival_ms: 35UL, payload: b"live"[:], }
  assert_eq(pacer.enqueue_routed(old, route, 20UL), Enqueued)
  assert_eq(pacer.enqueue_routed(fresh, route, 35UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 36UL)
  assert_eq(
    pacer.poll_next(40UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
  assert_eq(pacer.ttl_dropped(), 1UL)
  guard pacer.poll_next(40UL)
    is SendSubgroupObject(stream_id=live_sid, prefix~, payload~, fin=true) else {
    fail("no live audio")
  }
  assert_true(live_sid != sid)
  assert_eq(payload, b"live"[:])
  let (hdr, _) = (try! @wire.parse_uni_stream_header(prefix)).unwrap()
  guard hdr is @wire.Subgroup(sh) else { fail("missing subgroup header") }
  assert_false(sh.first_object)
  assert_eq(pacer.queued_bytes(), 0)
}

///|
test "datagram deadlines include dynamic updates, rate limits, and equal timestamps" {
  let route = { ..large_video_route(), kind: Audio, }
  let pacer = @relay.PeerPacer::new()
  let old = mk_fast_obj(
    route.sub.track,
    1UL,
    0UL,
    0UL,
    b"",
    b"opus",
    10UL,
    delivery=Datagram,
  )
  let fresh = { ..old, group_id: 2UL, arrival_ms: 24UL, }
  assert_eq(pacer.enqueue_routed(old, route, 10UL), Enqueued)
  assert_eq(pacer.enqueue_routed(fresh, route, 24UL), Enqueued)
  pacer.update_subscription_priority(route.sub, route.sub_priority, 20UL)
  assert_true(pacer.poll_reset_only(now_ms=30UL) is Idle)
  assert_eq(pacer.queued_objects(), 1)
  assert_eq(pacer.ttl_dropped(), 1UL)
  guard pacer.poll_next(30UL) is SendDatagram(dg) else {
    fail("expected fresh audio")
  }
  assert_eq((try! @wire.parse_object_datagram(dg)).unwrap().group_id, 2UL)
  let timed = { ..route, delivery_timeout_ms: 20UL, }
  assert_eq(pacer.enqueue_routed(old, timed, 30UL), DroppedLevel2)
  assert_true(pacer.poll_next(30UL) is Idle)
  assert_eq(pacer.ttl_dropped(), 2UL)
  assert_eq(pacer.queued_bytes(), 0)
}

///|
test "real-time audio wins priority ties across datagrams and subgroups" {
  let video = large_video_route(timeout_ms=40UL)
  let audio = {
    ..video,
    sub: { ..video.sub, req_id: 1UL, },
    tx_alias: 2UL,
    kind: Audio,
  }
  let modes : Array[@wire.Delivery] = [Subgroup, Datagram]
  for vd in modes {
    for ad in modes {
      let pacer = @relay.PeerPacer::new()
      let picture = mk_fast_obj(
        video.sub.track,
        1UL,
        0UL,
        0UL,
        b"",
        b"video",
        10UL,
        delivery=vd,
      )
      let voice = mk_fast_obj(
        audio.sub.track,
        1UL,
        0UL,
        0UL,
        b"",
        b"audio",
        11UL,
        delivery=ad,
      )
      assert_eq(pacer.enqueue_routed(picture, video, 10UL), Enqueued)
      assert_eq(pacer.enqueue_routed(voice, audio, 11UL), Enqueued)
      match pacer.poll_next(12UL) {
        SendSubgroupObject(payload~, ..) => assert_eq(payload, b"audio"[:])
        SendDatagram(view) =>
          assert_eq(
            (try! @wire.parse_object_datagram(view)).unwrap().data,
            b"audio"[:],
          )
        _ => fail("audio not scheduled")
      }
    }
  }
}

///|
test "a timely independent video frame can start ahead of another track's delta" {
  let delta = large_video_route(timeout_ms=100UL)
  let sync = { ..delta, sub: { ..delta.sub, req_id: 2UL, }, tx_alias: 2UL, }
  let modes : Array[@wire.Delivery] = [Subgroup, Datagram]
  for d in modes {
    for k in modes {
      let pacer = @relay.PeerPacer::new()
      let old = mk_fast_obj(
        delta.sub.track,
        9UL,
        0UL,
        1UL,
        mk_loc_video_props(1UL, false, false, b'\x00'),
        b"delta",
        10UL,
        delivery=d,
      )
      let key = mk_fast_obj(
        sync.sub.track,
        1UL,
        0UL,
        0UL,
        mk_loc_video_props(2UL, true, false, b'\x00'),
        b"key",
        12UL,
        delivery=k,
      )
      assert_eq(pacer.enqueue_routed(old, delta, 10UL), Enqueued)
      assert_eq(pacer.enqueue_routed(key, sync, 12UL), Enqueued)
      match pacer.poll_next(13UL) {
        SendSubgroupObject(payload~, ..) => assert_eq(payload, b"key"[:])
        SendDatagram(view) =>
          assert_eq(
            (try! @wire.parse_object_datagram(view)).unwrap().data,
            b"key"[:],
          )
        _ => fail("missing independent frame")
      }
    }
  }
}

///|
test "a frame already outside its deadline cannot evict a fresh queued keyframe" {
  let pacer = @relay.PeerPacer::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 32,
  })
  let route = large_video_route(timeout_ms=20UL)
  let fresh = mk_fast_obj(route.sub.track, 2UL, 0UL, 0UL, b"", b"live", 30UL)
  let late = { ..fresh, group_id: 1UL, arrival_ms: 10UL, }
  assert_eq(pacer.enqueue_routed(fresh, route, 30UL), Enqueued)
  assert_eq(pacer.enqueue_routed(late, route, 30UL), DroppedLevel2)
  assert_eq(pacer.ttl_dropped(), 1UL)
  guard pacer.poll_next(30UL) is SendSubgroupObject(payload~, ..) else {
    fail("missing fresh frame")
  }
  assert_eq(payload, b"live"[:])
}

///|
test "the live tiebreak respects reliable FIFO and explicit track priorities" {
  let video = large_video_route()
  let voice = {
    ..video,
    sub: { ..video.sub, req_id: 1UL, },
    tx_alias: 2UL,
    kind: Audio,
  }
  for timeout in [0UL, 90UL] {
    let pacer = @relay.PeerPacer::new()
    let first = mk_fast_obj(video.sub.track, 1UL, 0UL, 0UL, b"", b"video", 10UL)
    let second = { ..first, arrival_ms: 11UL, payload: b"audio"[:], }
    let audio = {
      ..voice,
      delivery_timeout_ms: timeout,
      sub_priority: if timeout == 0UL {
        b'\x80'
      } else {
        b'\x81'
      },
    }
    assert_eq(pacer.enqueue_routed(first, video, 10UL), Enqueued)
    assert_eq(pacer.enqueue_routed(second, audio, 11UL), Enqueued)
    guard pacer.poll_next(12UL) is SendSubgroupObject(payload~, ..) else {
      fail("no video")
    }
    assert_eq(payload, b"video"[:])
  }
}

///|
test "a FIN-only control operation survives an expired media deadline" {
  let route = large_video_route(timeout_ms=40UL)
  let pacer = @relay.PeerPacer::new()
  let frame = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"live", 10UL)
  assert_eq(pacer.enqueue_routed(frame, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 12UL)
  guard pacer.poll_next(70UL)
    is SendSubgroupObject(stream_id~, payload~, fin=true, ..) else {
    fail("missing FIN")
  }
  assert_eq(stream_id, sid)
  assert_eq(payload.length(), 0)
  assert_eq(pacer.ttl_dropped(), 0UL)
}

///|
test "a priority update reorders timed datagrams already waiting in the ring" {
  let video = large_video_route(timeout_ms=100UL)
  let audio = { ..video, sub: { ..video.sub, req_id: 1UL, }, kind: Audio, }
  let pacer = @relay.PeerPacer::new()
  let picture = mk_fast_obj(
    video.sub.track,
    1UL,
    0UL,
    0UL,
    b"",
    b"video",
    10UL,
    delivery=Datagram,
  )
  let voice = { ..picture, payload: b"audio"[:], }
  assert_eq(pacer.enqueue_routed(voice, audio, 10UL), Enqueued)
  assert_eq(pacer.enqueue_routed(picture, video, 10UL), Enqueued)
  pacer.update_subscription_priority(video.sub, b'\x01', 80UL)
  guard pacer.poll_next(11UL) is SendDatagram(out) else { fail("no datagram") }
  assert_eq((try! @wire.parse_object_datagram(out)).unwrap().data, b"video"[:])
}

///|
test "a fresh keyframe evicted for the byte cap is not a timeout drop" {
  let pacer = @relay.PeerPacer::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 32,
  })
  let route = large_video_route(timeout_ms=40UL)
  let first = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"base", 10UL)
  let next = { ..first, group_id: 2UL, arrival_ms: 12UL, }
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  assert_eq(pacer.enqueue_routed(next, route, 12UL), Enqueued)
  assert_eq(pacer.stats().l2_dropped, 1UL)
  assert_eq(pacer.ttl_dropped(), 0UL)
}

///|
test "a current group with queued FIN keeps its requested deadline beyond default lag" {
  let route = large_video_route(timeout_ms=500UL)
  let pacer = @relay.PeerPacer::new()
  let first = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"live", 10UL)
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 11UL)
  assert_true(pacer.poll_reset_only(now_ms=460UL) is Idle)
  assert_eq(pacer.queued_objects(), 1)
  assert_true(pacer.poll_reset_only(now_ms=509UL) is Idle)
  assert_eq(pacer.queued_objects(), 1)
  assert_true(pacer.poll_next(510UL) is Idle)
  assert_eq(pacer.ttl_dropped(), 1UL)
}

///|
test "an expired gap rotates the open stream before the live suffix carrying FIN" {
  let pacer = @relay.PeerPacer::new()
  let route = large_video_route(timeout_ms=40UL)
  let first = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"base", 10UL)
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL)
    is SendSubgroupObject(stream_id=sid, prefix~, payload~, ..) else {
    fail("missing base")
  }
  pacer.on_stream_acked(sid, prefix.length() + payload.length())
  let expired = {
    ..first,
    object_id: 1UL,
    arrival_ms: 20UL,
    subgroup_first_object: false,
  }
  let live = {
    ..expired,
    object_id: 2UL,
    arrival_ms: 61UL,
    payload: b"live"[:],
  }
  assert_eq(pacer.enqueue_routed(expired, route, 60UL), DroppedLevel2)
  assert_eq(pacer.enqueue_routed(live, route, 61UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 62UL)
  assert_eq(
    pacer.poll_next(62UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
  guard pacer.poll_next(62UL)
    is SendSubgroupObject(
      stream_id=live_sid,
      prefix=hdr,
      payload=data,
      fin=true,
    ) else {
    fail("missing final continuation")
  }
  assert_true(live_sid != sid)
  assert_eq(data, b"live"[:])
  let (parsed, _) = (try! @wire.parse_uni_stream_header(hdr)).unwrap()
  guard parsed is @wire.Subgroup(sh) else {
    fail("missing continuation header")
  }
  assert_false(sh.first_object)
  assert_eq(pacer.stats().l2_resets, 1UL)
  assert_eq(pacer.ttl_dropped(), 1UL)
  assert_true(pacer.poll_next(63UL) is Idle)
}

///|
test "late discardable frames before queued FIN leave a gap in either drain mode" {
  for rate_limited in [false, true] {
    let pacer = @relay.PeerPacer::new()
    let route = large_video_route()
    let first = mk_fast_obj(route.sub.track, 1UL, 0UL, 0UL, b"", b"base", 10UL)
    assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
    guard pacer.poll_next(10UL)
      is SendSubgroupObject(stream_id=sid, prefix~, payload~, ..) else {
      fail("missing base")
    }
    pacer.on_stream_acked(sid, prefix.length() + payload.length())
    let discardable = mk_fast_obj(
      route.sub.track,
      1UL,
      0UL,
      1UL,
      mk_loc_video_props(100UL, false, true, b'\x01'),
      b"old",
      20UL,
    )
    let live = mk_fast_obj(route.sub.track, 1UL, 0UL, 2UL, b"", b"live", 180UL)
    assert_eq(pacer.enqueue_routed(discardable, route, 20UL), Enqueued)
    assert_eq(pacer.enqueue_routed(live, route, 180UL), Enqueued)
    pacer.finish_subgroup(route.sub, 1UL, 0UL, 180UL)
    if rate_limited {
      assert_true(pacer.poll_reset_only(now_ms=181UL) is Idle)
    }
    assert_eq(
      pacer.poll_next(181UL),
      @relay.PacerOp::ResetStream(
        stream_id=sid,
        code=@wire.reset_delivery_timeout,
      ),
    )
    assert_true(
      pacer.poll_next(181UL)
      is SendSubgroupObject(stream_id=other, fin=true, ..) &&
      other != sid,
    )
    assert_eq(pacer.stats().l1_dropped, 1UL)
  }
}
