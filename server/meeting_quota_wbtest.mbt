///|
test "meeting quotas: catalog-only viewers consume room and peer capacity until disconnect" {
  let cfg = LunaCastConfig::default().with_overrides(
    allow_unauthenticated=true,
    auto_room_catalog=true,
    max_rooms_per_node=1,
    max_participants_per_room=2,
  )
  let rt = WorkerRuntime::new(cfg)
  let a = rt.relay.add_peer().unwrap()
  let b = rt.relay.add_peer().unwrap()
  let c = rt.relay.add_peer().unwrap()
  let catalog : @wire.TrackNamespace = {
    parts: [b"lunacast", b"v1", b"room", b"team"],
  }
  let cam : @wire.TrackNamespace = { parts: [b"room", b"team", b"alice"], }
  let other : @wire.TrackNamespace = { parts: [b"room", b"other", b"carol"], }
  assert_true(rt.admission.reserve(a, catalog))
  assert_true(rt.admission.reserve(a, cam))
  assert_true(rt.admission.reserve(b, catalog))
  assert_false(rt.admission.reserve(c, cam))
  assert_false(rt.admission.reserve(c, other))
  rt.admission.release(b)
  rt.admission.release(b)
  assert_true(rt.admission.reserve(c, cam))
  rt.admission.release(c)
  rt.admission.release(a)
  assert_true(rt.admission.reserve(c, other))
  assert_eq(cfg.public_connection_limit(), 256)
  assert_eq(cfg.public_ingress_bps(), 12_000_000)
  assert_eq(rt.track_rate_limiter.max_ops_per_sec, 120)
}

///|
test "meeting quotas: aggregate QUIC stream, datagram and QMUX ingress at a per-peer rate" {
  let rx = IngressBudget::new(8_000_000)
  assert_true(
    rx.allow_event(Readable(0UL, Bytes::make(900000, b'a'), false), 0UL),
  )
  assert_true(rx.allow_event(Datagram(Bytes::make(100000, b'b')), 0UL))
  assert_false(rx.allow(1, 0UL))
  assert_true(rx.allow(1000, 1UL))
  assert_false(rx.allow(1, 0UL))
  assert_true(rx.allow(1000000, 50000UL))
  assert_false(rx.allow(1, 50000UL))
  assert_true(IngressBudget::new(0).allow(99999999, 0UL))
}

///|
test "meeting quotas: supervisor and CLI propagate ingress and connection limits" {
  let args = ["--max-client-connections=9", "--max-ingress-bps=4000000"]
  guard parse_cli_args(args[:]) is Ok(cfg) else {
    fail("invalid quota configuration")
  }
  let tail = []
  append_worker_tail_args(cfg, 1, "127.0.0.1:4433", tail)
  assert_true(tail.contains(args[0]))
  assert_true(tail.contains(args[1]))
  assert_eq(cfg.public_connection_limit(), 9)
  assert_eq(cfg.public_ingress_bps(), 4000000)
  assert_true(parse_cli_args(["--max-client-connections=65536"][:]) is Err(_))
  assert_true(parse_cli_args(["--max-ingress-bps=-1"][:]) is Err(_))
}
