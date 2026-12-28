///|
test "fast local writes cannot hide a delayed browser or acknowledge later frames" {
  let link = WsDelivery::new()
  link.written(1_000L, 10L, 0L)
  link.ping(0L)
  link.pong(40_000L)
  let initial = link.rate_bps
  for _ in 0..<25 {
    link.written(1_000L, 10L, 0L)
  }
  assert_eq(link.rate_bps, initial)
  link.ping(250_000L)
  for _ in 0..<50 {
    link.written(1_000L, 10L, 0L)
  }
  let congested = link.sample(800_000L, 0L, 420_000L)
  assert_true(link.hold_video)
  assert_eq(congested.in_flight_bytes, 75_000L)
  assert_true(congested.pacing_rate_bps < 1_500_000L)
  assert_eq(congested.jwt_rate_cap_bps, 420_000L)
  // A delayed pong covers only the prefix sent before this ping.
  link.pong(930_000L)
  assert_eq(link.sample(950_000L, 0L, 0L).in_flight_bytes, 50_000L)
  assert_true(link.hold_video)
  link.ping(1_150_000L)
  link.pong(1_191_000L)
  assert_false(link.hold_video)
  assert_eq(link.sample(1_200_000L, 0L, 0L).in_flight_bytes, 0L)
  assert_true(link.rate_bps < initial)
  for i in 1..<32 {
    let now = 1_200_000L + i.to_int64() * 300_000L
    link.written(1_500L, 10L, 0L)
    link.ping(now)
    link.pong(now + 41_000L)
  }
  assert_true(link.rate_bps >= initial)
}

///|
test "a long stable WebSocket RTT and sparse sends are not a delivery queue" {
  let link = WsDelivery::new()
  for i in 0..<12 {
    let now = i.to_int64() * 1_250_000L
    link.written(3_500L, 30L, 0L)
    link.ping(now)
    let c = link.sample(now + 980_000L, 200L, 0L)
    assert_false(link.hold_video)
    assert_eq(c.in_flight_bytes, 3_700L)
    assert_true(c.pacing_rate_bps >= 6_000_000L)
    link.pong(now + 1_000_000L)
  }
  assert_false(link.needs_ping())
  assert_eq(link.sample(16_000_000L, 0L, 0L).rtt_ms, 1000L)
}

///|
test "blocked large socket writes lower the rate even before a pong" {
  let link = WsDelivery::new()
  let initial = link.rate_bps
  link.written(300L, 12_000L, 0L)
  assert_eq(link.rate_bps, initial)
  link.written(24_000L, 300_000L, 32_768L)
  assert_true(link.rate_bps < initial)
  let reduced = link.rate_bps
  link.written(200L, 10L, 0L)
  assert_eq(link.rate_bps, reduced)
}

///|
test "a large proxy backlog shortens the wait only on an overdue marker" {
  let link = WsDelivery::new()
  link.written(1_000L, 10L, 0L)
  link.ping(0L)
  link.pong(20_000L)
  link.written(320_000L, 100L, 0L)
  link.ping(270_000L)
  ignore(link.sample(290_000L, 0L, 0L))
  assert_false(link.hold_video)
  ignore(link.sample(360_000L, 0L, 0L))
  assert_true(link.hold_video)
  link.pong(700_000L)
  assert_true(link.needs_ping())
  link.ping(950_000L)
  link.pong(970_000L)
  assert_false(link.hold_video)
  assert_false(link.needs_ping())
}

///|
test "a proxy stall pauses only video and one fresh pong requests one keyframe" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      workers=2,
      cluster_secret=Bytes::make(32, b'\x55'),
      allow_unauthenticated=true,
    ),
  )
  let source = rt.relay.add_peer().unwrap()
  let peer = rt.relay.add_peer().unwrap()
  let ns : @wire.TrackNamespace = { parts: [b"room", b"demo", b"alice"], }
  let video : @wire.FullTrackName = {
    track_ns: ns,
    name: b"video-360p-sframe",
  }
  let audio : @wire.FullTrackName = { track_ns: ns, name: b"audio-sframe", }
  let streams : Array[(UInt64, SubStreamKind)] = []
  for i, track in [audio, video] {
    let req = (2 * i).to_uint64()
    assert_true(rt.relay.register_publisher(source, track, req) is Some(_))
    assert_true(rt.relay.subscribe(peer, req, track) is @relay.Ok(..))
    streams.push((req, SubSubscribe(req)))
  }
  let link = WsDelivery::new()
  let switcher = @sfu.SimulcastSwitcher::new()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(now : Int64, expected : Int32) raise {
    let sample = link.sample(now, 0L, 0L)
    ignore(
      rt.schedule_sfu_peer(
        peer,
        streams,
        switcher,
        bwe,
        sample,
        Map([]),
        now,
        _ => (),
        hold_video=link.hold_video,
      ),
    )
    assert_eq(rt.relay.active_unpaused_subscribers(audio), 1)
    assert_eq(rt.relay.active_unpaused_subscribers(video), expected)
  }
  link.written(2_000L, 100L, 0L)
  link.ping(0L)
  link.pong(20_000L)
  tick(100_000L, 1)
  link.written(24_000L, 100L, 0L)
  link.ping(200_000L)
  tick(800_000L, 0)
  link.pong(900_000L)
  tick(1_000_000L, 0)
  assert_true(rt.pending_room_syncs.try_get() is None)
  link.ping(1_100_000L)
  link.pong(1_120_000L)
  tick(1_200_000L, 1)
  tick(1_300_000L, 1)
  assert_true(rt.pending_room_syncs.try_get() is Some(_))
  assert_true(rt.pending_room_syncs.try_get() is None)
}
