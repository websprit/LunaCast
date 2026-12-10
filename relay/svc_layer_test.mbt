///|
fn svc_meta(
  independent~ : Bool = false,
  discardable~ : Bool = false,
  base_layer_sync~ : Bool = false,
  tid~ : Byte = b'\x00',
  lid~ : Byte = b'\x00',
) -> @loc.LocFastMeta {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent~,
    discardable~,
    base_layer_sync~,
    temporal_id=tid,
  )
  let raw = Bytes::from_array([b0, lid])
  try! @loc.LocFastMeta::build(marking=raw[:])
}

///|
test "relay SVC single-track LID + TID shedding drops TID first, then LID, and gates upgrade on I=1/B=1" {
  let p = @relay.PeerPacer::new(config={
    ..@relay.RelayConfig::default(),
    max_pending_bytes_per_peer: 8192,
    level1_lag_ms: 50UL,
    level1_drop_min_tid: b'\x01',
  })
  let tid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  let sub : @relay.SubKey = { req_id: 1UL, track: tid, }
  let route : @relay.SubRoute = {
    sub,
    tx_alias: 1UL,
    kind: Video,
    sub_priority: b'\x80',
    pub_priority: b'\x80',
    group_order: Descending,
    delivery_timeout_ms: 0UL,
  }
  let mk = fn(
    gid : UInt64,
    oid : UInt64,
    meta : @loc.LocFastMeta,
    arr : UInt64,
  ) -> @relay.FastObjectRef {
    {
      track_id: tid,
      delivery: @wire.Subgroup,
      group_id: gid,
      subgroup_id: 0UL,
      object_id: oid,
      priority: b'\x80',
      default_priority: false,
      status: @wire.obj_status_normal,
      subgroup_first_object: oid == 0UL,
      subgroup_end_of_group: false,
      meta,
      raw_props: b""[:],
      payload_len: 8,
      offset: 0,
      payload: b"12345678"[:],
      arrival_ms: arr,
    }
  }

  // 1. Base spatial keyframe (LID=0, TID=0, I=1) always passes.
  assert_eq(
    p.enqueue_routed(
      mk(1UL, 0UL, svc_meta(independent=true, tid=b'\x00', lid=b'\x00'), 100UL),
      route,
      100UL,
    ),
    Enqueued,
  )
  // 2. Mild congestion sheds TID=1 FIRST (LID remains uncapped 0xFF).
  assert_eq(
    p.enqueue_routed(
      mk(1UL, 1UL, svc_meta(tid=b'\x01', lid=b'\x01'), 100UL),
      route,
      200UL,
    ),
    DroppedLevel1,
  )
  assert_eq(p.subscription_active_max_tid(sub), b'\x00')
  assert_eq(p.subscription_active_max_lid(sub), b'\xFF')

  // 3. Sustained congestion at TID=0 sheds upper spatial layer LID=1 -> caps LID to 0!
  assert_eq(
    p.enqueue_routed(
      mk(1UL, 2UL, svc_meta(tid=b'\x00', lid=b'\x01'), 100UL),
      route,
      200UL,
    ),
    DroppedLevel1,
  )
  assert_eq(p.subscription_active_max_lid(sub), b'\x00')

  // 4. Base layer L0T0 still passes even under congestion!
  assert_eq(
    p.enqueue_routed(
      mk(1UL, 3UL, svc_meta(tid=b'\x00', lid=b'\x00'), 100UL),
      route,
      200UL,
    ),
    Enqueued,
  )

  // 5. Congestion clears, but non-sync LID=1 frame MUST stay dropped (preventing reference corruption)!
  assert_eq(
    p.enqueue_routed(
      mk(1UL, 4UL, svc_meta(tid=b'\x00', lid=b'\x01'), 210UL),
      route,
      210UL,
    ),
    DroppedLevel1,
  )

  // 6. Calm load + B=1 on LID=0 ONLY upgrades TID (NEVER unlocks LID=1 prematurely!).
  assert_eq(
    p.enqueue_routed(
      mk(
        1UL,
        5UL,
        svc_meta(base_layer_sync=true, tid=b'\x01', lid=b'\x00'),
        220UL,
      ),
      route,
      220UL,
    ),
    Enqueued,
  )
  assert_eq(p.subscription_active_max_tid(sub), b'\x07')
  assert_eq(p.subscription_active_max_lid(sub), b'\x00')
  // Non-sync LID=1 frame right after LID=0 B=1 MUST still be dropped!
  assert_eq(
    p.enqueue_routed(
      mk(1UL, 6UL, svc_meta(tid=b'\x00', lid=b'\x01'), 225UL),
      route,
      225UL,
    ),
    DroppedLevel1,
  )
  // Now LID=1 itself carries B=1 -> unlocks LID up to 1 (while keeping higher LID=2 gated until synced)!
  assert_eq(
    p.enqueue_routed(
      mk(
        1UL,
        7UL,
        svc_meta(base_layer_sync=true, tid=b'\x01', lid=b'\x01'),
        230UL,
      ),
      route,
      230UL,
    ),
    Enqueued,
  )
  assert_eq(p.subscription_active_max_lid(sub), b'\x01')
  assert_eq(
    p.enqueue_routed(
      mk(1UL, 8UL, svc_meta(tid=b'\x00', lid=b'\x02'), 235UL),
      route,
      235UL,
    ),
    DroppedLevel1,
  )
  // Base-layer keyframe (LID=0, I=1) restores LID all the way to target (0xFF).
  assert_eq(
    p.enqueue_routed(
      mk(2UL, 0UL, svc_meta(independent=true, tid=b'\x00', lid=b'\x00'), 240UL),
      route,
      240UL,
    ),
    Enqueued,
  )
  assert_eq(p.subscription_active_max_lid(sub), b'\xFF')

  // 7. Explicit SFU target cap `max_lid = 0` MUST shed even an independent enhancement keyframe (LID=1, I=1)!
  p.set_subscription_max_layers(sub, b'\x00', b'\x00')
  assert_eq(
    p.enqueue_routed(
      mk(3UL, 0UL, svc_meta(independent=true, tid=b'\x00', lid=b'\x00'), 300UL),
      route,
      300UL,
    ),
    Enqueued,
  )
  assert_eq(
    p.enqueue_routed(
      mk(3UL, 1UL, svc_meta(independent=true, tid=b'\x00', lid=b'\x01'), 300UL),
      route,
      300UL,
    ),
    DroppedLevel1,
  )

  // 8. Dequeue-time secondary Level-1 lag drop MUST also lower `active_max_lid` so dependent frames stay gated!
  p.set_subscription_max_layers(sub, b'\xFF', b'\x07')
  assert_eq(
    p.enqueue_routed(
      mk(4UL, 0UL, svc_meta(independent=true, tid=b'\x00', lid=b'\x00'), 400UL),
      route,
      400UL,
    ),
    Enqueued,
  )
  // Enqueue LID=1, TID=0 under calm load (t=405), then poll after lag >= 50ms (t=500) -> dropped at dequeue!
  assert_eq(
    p.enqueue_routed(
      mk(4UL, 1UL, svc_meta(tid=b'\x00', lid=b'\x01'), 405UL),
      route,
      405UL,
    ),
    Enqueued,
  )
  while p.poll_next(500UL)
        is SendSubgroupObject(stream_id~, prefix~, payload~, ..) {
    p.on_stream_acked(stream_id, prefix.length() + payload.length())
  }
  assert_eq(p.subscription_active_max_lid(sub), b'\x00')
}
