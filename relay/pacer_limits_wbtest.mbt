///|
fn test_sub_route(index~ : Int32 = 0, kind~ : TrackKind = Video) -> SubRoute {
  {
    sub: { track: relay_test_track(index), req_id: index.to_uint64(), },
    tx_alias: index.to_uint64() + 1UL,
    kind,
    sub_priority: 128,
    pub_priority: 128,
    group_order: Ascending,
    delivery_timeout_ms: 0UL,
  }
}

///|
test "a repeated object id is dropped without disturbing the stream or duplicating FIN" {
  let p = PeerPacer::new()
  let r = test_sub_route()
  let obj = relay_test_object(3UL, 2UL)
  assert_eq(p.enqueue_routed(obj, r, 1UL), Enqueued)
  guard p.poll_next(1UL) is SendSubgroupObject(stream_id=before, ..) else {
    fail("before")
  }
  assert_eq(p.enqueue_routed(obj, r, 2UL), DroppedStaleGroup)
  assert_eq(p.poll_next(2UL), Idle)
  p.finish_subgroup(r.sub, 3UL, 0UL, 3UL)
  p.finish_subgroup(r.sub, 3UL, 0UL, 3UL)
  assert_true(
    p.poll_next(3UL) is SendSubgroupObject(fin=true, stream_id~, ..) &&
    stream_id == before,
  )
  assert_eq(p.poll_next(3UL), Idle)
}

///|
test "reset queue de-duplicates and grows across wrap before dropping the oldest reset" {
  let ring = ResetRing::new(20)
  for i in 0..<16 {
    ring.push({ stream_id: i.to_uint64(), code: 5UL, })
  }
  for i in 0..<8 {
    assert_eq(ring.pop_front().stream_id, i.to_uint64())
  }
  for i in 16..<31 {
    ring.push({ stream_id: i.to_uint64(), code: 5UL, })
    ring.push({ stream_id: i.to_uint64(), code: 6UL, })
  }
  assert_eq(ring.length(), 20)
  for i in 11..<31 {
    let entry = ring.pop_front()
    assert_eq(entry.stream_id, i.to_uint64())
    assert_eq(entry.code, 5UL)
  }
  let empty = ChunkRing::new()
  empty.mark_back_fin()
  assert_true(empty.is_empty())
}

///|
test "client-side streams default invalid capacities and count opened streams through ACK and cleanup" {
  let p = PeerPacer::new(
    config={
      ..RelayConfig::default(),
      max_pending_bytes_per_peer: 0,
      max_queued_chunks_per_peer: 0,
      stream_write_watermark_bytes: 0,
      max_active_streams_per_peer: 0,
    },
    is_server_side=false,
  )
  assert_eq(
    (
      p.max_pending_bytes,
      p.max_queued_chunks,
      p.stream_low_watermark,
      p.max_active_streams,
    ),
    (131072, 1024, 20480, 128),
  )
  let r = test_sub_route()
  assert_false(p.has_active_multi_chunk(r.sub, 1UL, 0UL, 0UL))
  assert_eq(
    p.enqueue_routed(
      { ..relay_test_object(1UL, 0UL), default_priority: true, },
      r,
      1UL,
    ),
    Enqueued,
  )
  guard p.poll_next(1UL) is SendSubgroupObject(stream_id~, prefix~, ..) else {
    fail("expected first object")
  }
  assert_eq(stream_id, 6UL)
  assert_true(
    @wire.parse_uni_stream_header(prefix)
    is Some((Subgroup({ default_priority: true, .. }), _)),
  )
  let in_flight = p.stream_in_flight_by_id(stream_id)
  assert_eq(in_flight, prefix.length() + 1)
  p.on_stream_acked(stream_id, 0)
  assert_eq(p.stream_in_flight_by_id(stream_id), in_flight)
  assert_eq(p.subscription_stream_count(r.sub), 1UL)
  p.clear_track(r.sub.track.index())
  assert_eq(p.stream_in_flight_by_id(stream_id), 0)
  assert_eq(p.subscription_stream_count(r.sub), 0UL)
  assert_eq(p.pending_reset_count(), 1)
  let mut resets = 0
  let count = p.drain(2UL, 8, op => {
    if op is ResetStream(stream_id=6UL, ..) {
      resets += 1
    }
  })
  assert_eq((count, resets), (1, 1))
  p.abort_subgroup(r.sub, 1UL, 0UL, 0UL)
  assert_eq(p.pending_reset_count(), 0)
}

///|
test "upstream FIN after an unfinished object drains only complete objects and resets once" {
  let p = PeerPacer::new()
  let r = test_sub_route()
  let head = relay_test_object(1UL, 0UL)
  let partial = { ..relay_test_object(1UL, 1UL), payload_len: 8, }
  assert_eq(p.enqueue_routed(head, r, 1UL), Enqueued)
  assert_eq(p.enqueue_routed(partial, r, 1UL), Enqueued)
  assert_eq(p.enqueue_routed({ ..partial, offset: 1, }, r, 1UL), Enqueued)
  assert_true(p.has_active_multi_chunk(r.sub, 1UL, 0UL, 1UL))
  p.finish_subgroup(r.sub, 1UL, 0UL, 2UL)
  assert_eq(p.queued_objects(), 1)
  guard p.poll_next(2UL)
    is SendSubgroupObject(stream_id~, payload~, fin=false, ..) else {
    fail("missing complete prefix")
  }
  assert_eq(payload.to_owned(), b"v")
  assert_eq(p.pending_reset_count(), 1)
  assert_true(
    p.poll_next(2UL) is ResetStream(stream_id=old, code~) &&
    old == stream_id &&
    code == @wire.reset_delivery_timeout,
  )
  assert_true(p.poll_next(2UL) is Idle)
  assert_eq(p.queued_bytes(), 0)
  assert_eq(p.enqueue_routed({ ..partial, group_id: 2UL, }, r, 3UL), Enqueued)
  p.finish_subgroup(r.sub, 2UL, 0UL, 3UL)
  assert_eq(p.queued_objects(), 0)
  assert_eq(p.streams.length(), 0)
}

///|
test "a newer object supersedes an unsent partial and a queued FIN is idempotent" {
  let p = PeerPacer::new()
  let r = test_sub_route()
  let obj = relay_test_object(1UL, 1UL)
  assert_eq(p.enqueue_routed({ ..obj, payload_len: 8, }, r, 1UL), Enqueued)
  assert_eq(p.enqueue_routed({ ..obj, object_id: 2UL, }, r, 1UL), Enqueued)
  assert_eq(p.queued_objects(), 1)
  p.abort_incomplete_multi_chunk(0)
  p.finish_subgroup(r.sub, 1UL, 0UL, 2UL)
  p.finish_subgroup(r.sub, 1UL, 0UL, 2UL)
  // FIN retires one stream. A later object in this subgroup opens another.
  assert_eq(p.enqueue_routed({ ..obj, object_id: 3UL, }, r, 2UL), Enqueued)
  guard p.poll_next(2UL) is SendSubgroupObject(stream_id=old, fin=true, ..) else {
    fail("first FIN missing")
  }
  assert_true(
    p.poll_next(2UL) is SendSubgroupObject(stream_id=fresh, fin=false, ..) &&
    fresh != old,
  )
  assert_true(p.poll_next(2UL) is Idle)
}

///|
test "datagram scheduling compares both priority levels and ascending groups against streams" {
  for (sub_priority, pub_priority) in [(127, 128), (128, 127), (128, 128)] {
    let p = PeerPacer::new()
    let r = test_sub_route(kind=Data)
    assert_eq(p.enqueue_routed(relay_test_object(2UL, 1UL), r, 1UL), Enqueued)
    let dg = {
      ..relay_test_object(1UL, 0UL, data=b""),
      delivery: @wire.Datagram,
      default_priority: true,
      status: @wire.obj_status_end_of_group,
    }
    assert_eq(
      p.enqueue_routed(
        dg,
        {
          ..r,
          sub_priority: sub_priority.to_byte(),
          pub_priority: pub_priority.to_byte(),
        },
        1UL,
      ),
      Enqueued,
    )
    guard p.poll_next(1UL) is SendDatagram(raw) else {
      fail("datagram priority")
    }
    guard @wire.parse_object_datagram(raw) is Some(ch) else {
      fail("missing status")
    }
    assert_eq(ch.status, @wire.obj_status_end_of_group)
    assert_true(ch.default_priority)
    assert_true(p.poll_next(1UL) is SendSubgroupObject(..))
  }
}

///|
test "datagram queue orders same-priority groups and gives audio the last slot" {
  let p = PeerPacer::new(config={
    ..RelayConfig::default(),
    max_queued_chunks_per_peer: 3,
  })
  let r = { ..test_sub_route(kind=Data), delivery_timeout_ms: 100UL, }
  let dg = { ..relay_test_object(3UL, 1UL), delivery: @wire.Datagram, }
  assert_eq(p.enqueue_routed({ ..dg, payload_len: 2, }, r, 1UL), DroppedOverCap)
  assert_eq(p.enqueue_routed(dg, r, 1UL), Enqueued)
  assert_eq(p.enqueue_routed({ ..dg, group_id: 2UL, }, r, 1UL), Enqueued)
  assert_eq(
    p.enqueue_routed({ ..dg, group_id: 1UL, }, { ..r, pub_priority: 1, }, 1UL),
    Enqueued,
  )
  for want in [1UL, 2UL, 3UL] {
    guard p.poll_next(1UL) is SendDatagram(data) else {
      fail("missing datagram")
    }
    assert_eq(@wire.parse_object_datagram(data).unwrap().group_id, want)
  }
  let full = PeerPacer::new(config={
    ..RelayConfig::default(),
    max_queued_chunks_per_peer: 1,
  })
  assert_eq(full.enqueue_routed(dg, r, 1UL), Enqueued)
  assert_eq(
    full.enqueue_routed({ ..dg, group_id: 4UL, }, { ..r, kind: Audio, }, 1UL),
    Enqueued,
  )
  guard full.poll_next(1UL) is SendDatagram(data) else { fail("missing audio") }
  assert_eq(@wire.parse_object_datagram(data).unwrap().group_id, 4UL)
  assert_eq(full.queued_bytes(), 0)
}
