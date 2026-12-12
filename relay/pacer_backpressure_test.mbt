///|
test "one subscriber can finish a fragmented object without relaxing another's watermark" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let wider = relay.add_peer(stream_write_watermark_bytes=32_768).unwrap()
  let normal = relay.add_peer().unwrap()
  let track = mk_track([b"live"], b"video")
  assert_true(relay.register_publisher(publisher, track, 0UL) is Some(_))
  for peer in [wider, normal] {
    assert_true(relay.subscribe(peer, 0UL, track) is Ok(..))
  }
  let first = mk_chunk(0UL, 1UL, 0UL, 0UL, b"", make_payload(20_480, b'a'))
  let head = { ..first, payload_len: 25_000, }
  let tail = { ..head, offset: 20_480, data: make_payload(4520, b'b')[:], }
  ignore(relay.on_object_chunk(publisher, head, 10UL))
  for peer in [wider, normal] {
    assert_true(relay.poll_peer_next(peer, 10UL) is SendSubgroupObject(..))
  }
  ignore(relay.on_object_chunk(publisher, tail, 11UL))
  assert_true(relay.poll_peer_next(normal, 11UL) is Idle)
  guard relay.poll_peer_next(wider, 11UL) is SendSubgroupObject(payload~, ..) else {
    fail("a 25 KB object should fit in the larger stream window")
  }
  assert_eq(payload.length(), 4520)
  assert_eq(relay.config().stream_write_watermark_bytes, 20_480)
}

///|
fn large_video_route(timeout_ms~ : UInt64 = 0UL) -> @relay.SubRoute {
  let tid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  {
    sub: { req_id: 0UL, track: tid, },
    tx_alias: 1UL,
    kind: Video,
    sub_priority: b'\x80',
    pub_priority: b'\x80',
    group_order: Descending,
    delivery_timeout_ms: timeout_ms,
  }
}

///|
fn video_head(
  route : @relay.SubRoute,
  gid : UInt64,
  at : UInt64,
) -> @relay.FastObjectRef {
  let piece = mk_fast_obj(
    route.sub.track,
    gid,
    0UL,
    0UL,
    mk_loc_video_props(gid * 1800UL, true, false, b'\x00'),
    make_payload(20_480, b'\x01'),
    at,
  )
  { ..piece, payload_len: 25_000, }
}

///|
test "new keyframes do not reset a fragmented frame waiting one RTT for ACKs" {
  let pacer = @relay.PeerPacer::new()
  let route = large_video_route()
  let head = video_head(route, 1UL, 100UL)
  assert_eq(pacer.enqueue_routed(head, route, 100UL), Enqueued)
  guard pacer.poll_next(100UL)
    is SendSubgroupObject(stream_id=sid, prefix~, payload~, fin=false) else {
    fail("missing first fragment")
  }
  let written = prefix.length() + payload.length()
  let next = video_head(route, 2UL, 120UL)
  assert_eq(pacer.enqueue_routed(next, route, 120UL), Enqueued)
  let tail = {
    ..head,
    offset: 20_480,
    payload: make_payload(4520, b'\x02')[:],
    arrival_ms: 125UL,
  }
  assert_eq(pacer.enqueue_routed(tail, route, 125UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 125UL)
  assert_true(
    pacer.poll_next(126UL) is SendSubgroupObject(stream_id=other, ..) &&
    other != sid,
  )
  // The stream watermark still blocks the tail until ACK feedback arrives.
  assert_true(pacer.poll_next(127UL) is Idle)
  pacer.on_stream_acked(sid, written)
  guard pacer.poll_next(140UL)
    is SendSubgroupObject(stream_id~, prefix~, payload~, fin=true) else {
    fail("did not complete first keyframe")
  }
  assert_eq(stream_id, sid)
  assert_eq(prefix.length(), 0)
  assert_eq(payload.length(), 4520)
  assert_eq(pacer.stats().stale_dropped, 0UL)
}

///|
test "fragmented video still resets at the explicit or default stall deadline" {
  for deadline in [40UL, 450UL] {
    let route = large_video_route(
      timeout_ms=if deadline == 40UL { deadline } else { 0UL },
    )
    let pacer = @relay.PeerPacer::new()
    assert_eq(
      pacer.enqueue_routed(video_head(route, 1UL, 100UL), route, 100UL),
      Enqueued,
    )
    guard pacer.poll_next(100UL) is SendSubgroupObject(stream_id=sid, ..) else {
      fail("missing head")
    }
    if deadline == 450UL {
      assert_eq(
        pacer.enqueue_routed(video_head(route, 2UL, 120UL), route, 120UL),
        Enqueued,
      )
      assert_true(pacer.poll_next(120UL) is SendSubgroupObject(..))
    }
    assert_true(pacer.poll_next(99UL + deadline) is Idle)
    assert_eq(
      pacer.poll_next(100UL + deadline),
      @relay.PacerOp::ResetStream(
        stream_id=sid,
        code=@wire.reset_delivery_timeout,
      ),
    )
  }
}

///|
test "waiting on upstream fragments with available write credit is not downstream congestion" {
  let route = large_video_route()
  let pacer = @relay.PeerPacer::new()
  let first = video_head(route, 1UL, 10UL)
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  pacer.on_stream_acked(sid, 16000)
  // QUIC delivered the header of the following group ahead of the tail.
  assert_eq(
    pacer.enqueue_routed(video_head(route, 2UL, 500UL), route, 500UL),
    Enqueued,
  )
  let tail = {
    ..first,
    offset: 20_480,
    payload: make_payload(4520, b'\x02')[:],
    arrival_ms: 550UL,
  }
  assert_eq(pacer.enqueue_routed(tail, route, 550UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 550UL)
  assert_true(pacer.poll_next(550UL) is SendSubgroupObject(..))
  assert_true(
    pacer.poll_next(550UL) is SendSubgroupObject(stream_id=s, fin=true, ..) &&
    s == sid,
  )
}

///|
test "an explicit delivery timeout still expires despite partial acknowledgements" {
  let route = large_video_route(timeout_ms=40UL)
  let pacer = @relay.PeerPacer::new()
  assert_eq(
    pacer.enqueue_routed(video_head(route, 1UL, 10UL), route, 10UL),
    Enqueued,
  )
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  pacer.on_stream_acked(sid, 16000)
  assert_true(pacer.poll_next(49UL) is Idle)
  assert_eq(
    pacer.poll_next(50UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
}

///|
test "queue pressure evicts queued data without resetting an empty upstream stream" {
  let route = large_video_route()
  let pacer = @relay.PeerPacer::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 25_000,
  })
  let first = video_head(route, 1UL, 10UL)
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  pacer.on_stream_acked(sid, 16000)
  assert_eq(
    pacer.enqueue_routed(video_head(route, 2UL, 20UL), route, 20UL),
    Enqueued,
  )
  assert_true(pacer.poll_next(20UL) is SendSubgroupObject(..))
  let tail = {
    ..first,
    offset: 20_480,
    payload: make_payload(4520, b'\x02')[:],
    arrival_ms: 25UL,
  }
  assert_eq(pacer.enqueue_routed(tail, route, 25UL), Enqueued)
}

///|
test "evicting a queued group preserves an older stream's matching continuation only" {
  let route = large_video_route()
  let pacer = @relay.PeerPacer::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 25_000,
  })
  let first = video_head(route, 1UL, 10UL)
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  pacer.on_stream_acked(sid, 16000)
  // Only group two occupies the queue. Its eviction must not strand group one.
  let second = video_head(route, 2UL, 20UL)
  assert_eq(pacer.enqueue_routed(second, route, 20UL), Enqueued)
  assert_eq(
    pacer.enqueue_routed(video_head(route, 3UL, 30UL), route, 30UL),
    Enqueued,
  )
  assert_eq(pacer.stats().l2_dropped, 1UL)
  assert_true(pacer.poll_next(30UL) is SendSubgroupObject(..))
  let tail = {
    ..first,
    offset: 20_480,
    payload: make_payload(4520, b'\x02')[:],
    arrival_ms: 40UL,
  }
  assert_eq(pacer.enqueue_routed(second, route, 40UL), DroppedStaleGroup)
  assert_eq(
    pacer.enqueue_routed({ ..tail, group_id: 2UL, }, route, 40UL),
    DroppedStaleGroup,
  )
  assert_eq(
    pacer.enqueue_routed({ ..tail, offset: 20_479, }, route, 40UL),
    DroppedStaleGroup,
  )
  assert_eq(pacer.enqueue_routed(tail, route, 40UL), Enqueued)
  pacer.finish_subgroup(route.sub, 1UL, 0UL, 40UL)
  assert_true(
    pacer.poll_next(40UL) is SendSubgroupObject(stream_id=s, fin=true, ..) &&
    s == sid,
  )
}

///|
test "a deadline added after a partial ACK still expires outstanding bytes" {
  let route = large_video_route()
  let pacer = @relay.PeerPacer::new()
  assert_eq(
    pacer.enqueue_routed(video_head(route, 1UL, 10UL), route, 10UL),
    Enqueued,
  )
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  pacer.on_stream_acked(sid, 16000)
  pacer.update_subscription_priority(route.sub, route.sub_priority, 40UL)
  assert_true(pacer.poll_next(49UL) is Idle)
  assert_eq(
    pacer.poll_next(50UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
}

///|
test "unacknowledged fragments below the watermark cannot retain an old group indefinitely" {
  let route = large_video_route()
  let pacer = @relay.PeerPacer::new()
  let first = { ..video_head(route, 1UL, 10UL), payload: b"small"[:], }
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  assert_eq(
    pacer.enqueue_routed(video_head(route, 2UL, 30UL), route, 30UL),
    Enqueued,
  )
  assert_true(pacer.poll_next(30UL) is SendSubgroupObject(..))
  assert_true(pacer.poll_next(460UL) is Idle)
  assert_eq(
    pacer.poll_next(1810UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
}

///|
test "a late continuation can drain before FIN while write credit remains" {
  let pacer = @relay.PeerPacer::new()
  let route = large_video_route()
  let head = video_head(route, 1UL, 10UL)
  assert_eq(pacer.enqueue_routed(head, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  pacer.on_stream_acked(sid, 16000)
  assert_eq(
    pacer.enqueue_routed(video_head(route, 2UL, 500UL), route, 500UL),
    Enqueued,
  )
  assert_true(pacer.poll_next(500UL) is SendSubgroupObject(..))
  for off in [20_480, 22_740] {
    let now = if off == 20_480 { 550UL } else { 570UL }
    let piece = {
      ..head,
      offset: off,
      payload: make_payload(2260, b'\x02')[:],
      arrival_ms: now,
    }
    assert_eq(pacer.enqueue_routed(piece, route, now), Enqueued)
    assert_true(
      pacer.poll_next(now) is SendSubgroupObject(stream_id=s, fin=false, ..) &&
      s == sid,
    )
    assert_true(pacer.poll_next(now + 1UL) is Idle)
  }
  // Explicit FIN has yet to arrive. The stale group is still bounded.
  assert_true(pacer.poll_next(1019UL) is Idle)
  assert_eq(
    pacer.poll_next(1020UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
}

///|
test "partial ACK progress refreshes only the implicit fragmented stall clock" {
  let pacer = @relay.PeerPacer::new()
  let route = large_video_route()
  let first = { ..video_head(route, 1UL, 10UL), payload: b"small"[:], }
  assert_eq(pacer.enqueue_routed(first, route, 10UL), Enqueued)
  guard pacer.poll_next(10UL) is SendSubgroupObject(stream_id=sid, ..) else {
    fail("no stream")
  }
  assert_eq(
    pacer.enqueue_routed(video_head(route, 2UL, 30UL), route, 30UL),
    Enqueued,
  )
  assert_true(pacer.poll_next(30UL) is SendSubgroupObject(..))
  assert_true(pacer.poll_next(1300UL) is Idle)
  pacer.on_stream_acked(sid, 1)
  assert_true(pacer.poll_next(1810UL) is Idle)
  assert_true(pacer.poll_next(3099UL) is Idle)
  assert_eq(
    pacer.poll_next(3100UL),
    @relay.PacerOp::ResetStream(
      stream_id=sid,
      code=@wire.reset_delivery_timeout,
    ),
  )
}
