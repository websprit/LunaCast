///|
test "SFU per-tick ladder cache preserves the first subscription and each peer's UI order" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(allow_unauthenticated=true),
  )
  let publisher = rt.relay.add_peer().unwrap()
  let one = rt.relay.add_peer().unwrap()
  let two = rt.relay.add_peer().unwrap()
  let ns : @wire.TrackNamespace = { parts: [b"room", b"demo", b"alice"], }
  let high : @wire.FullTrackName = { track_ns: ns, name: b"video-720p", }
  let low : @wire.FullTrackName = { track_ns: ns, name: b"video-180p", }
  let screen : @wire.FullTrackName = { track_ns: ns, name: b"screen", }
  let audio : @wire.FullTrackName = { track_ns: ns, name: b"audio", }
  for i, tr in [high, low, screen, audio] {
    let req = i.to_uint64()
    assert_true(rt.relay.register_publisher(publisher, tr, req) is Some(_))
    assert_true(rt.relay.subscribe(one, req, tr) is @relay.Ok(..))
    assert_true(rt.relay.subscribe(two, req, tr) is @relay.Ok(..))
  }
  let cache : Map[@relay.TrackId, @sfu.VideoTrackDemand] = Map([])
  let (reserved, first, first_index) = rt.collect_sfu_demands(
    one,
    [
      (1UL, PubNamespace(ns)),
      (2UL, SubSubscribe(99UL)),
      (3UL, SubSubscribe(3UL)),
      (4UL, SubSubscribe(0UL)),
      (5UL, SubSubscribe(1UL)),
      (6UL, SubSubscribe(2UL)),
    ],
    cache,
  )
  assert_eq(reserved, 64_000L)
  assert_eq(first.length(), 2)
  assert_eq(first[0].layers.length(), 2)
  assert_eq(first[0].ui_priority, 0)
  assert_eq(first[1].ui_priority, 1)
  assert_true(first[1].is_screen_share)
  assert_eq(first_index[first[0].alt_group].0, 0UL)
  assert_eq(first_index[first[0].alt_group].2, high)
  let (other_reserved, second, second_index) = rt.collect_sfu_demands(
    two,
    [
      (1UL, SubSubscribe(2UL)),
      (2UL, SubSubscribe(1UL)),
      (3UL, SubSubscribe(0UL)),
    ],
    cache,
  )
  assert_eq(cache.length(), 3)
  assert_eq(other_reserved, 0L)
  assert_eq(second.length(), 2)
  assert_true(second[0].is_screen_share)
  assert_eq(second[0].ui_priority, 0)
  assert_eq(second[1].ui_priority, 1)
  assert_eq(second[1].alt_group, first[0].alt_group)
  assert_eq(second_index[second[1].alt_group].2, low)
  assert_eq(first[0].ui_priority, 0)
}

///|
test "BBR resumes one video track promptly after a transient pause with audio" {
  // A remote publisher makes the keyframe request observable on the L2 queue.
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
    name: b"video-720p-sframe",
  }
  let audio : @wire.FullTrackName = { track_ns: ns, name: b"audio-sframe", }
  let streams : Array[(UInt64, SubStreamKind)] = []
  for i, track in [audio, video] {
    let req = (2 * i).to_uint64()
    assert_true(rt.relay.register_publisher(source, track, req) is Some(_))
    assert_true(rt.relay.subscribe(peer, req, track) is @relay.Ok(..))
    streams.push((req, SubSubscribe(req)))
  }
  let switcher = @sfu.SimulcastSwitcher::new()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let mut now_us = 0L
  let tick = fn(rate : Int64) {
    now_us += 100_000L
    ignore(
      rt.schedule_sfu_peer(
        peer,
        streams,
        switcher,
        bwe,
        @sfu.TransportCongestion::unconstrained(rate),
        Map([]),
        now_us,
        _ => (),
        probe_idle_base=true,
      ),
    )
  }
  tick(500_000L)
  assert_eq(rt.relay.active_unpaused_subscribers(video), 1)
  tick(173_000L)
  assert_eq(rt.relay.active_unpaused_subscribers(video), 0)
  assert_eq(rt.relay.active_unpaused_subscribers(audio), 1)
  assert_true(rt.pending_room_syncs.try_get() is None)
  tick(500_000L)
  tick(500_000L)
  assert_eq(rt.relay.active_unpaused_subscribers(video), 1)
  assert_eq(rt.relay.active_unpaused_subscribers(audio), 1)
  let raw = rt.pending_room_syncs.try_get().unwrap()
  let msg = @cluster.decode_utf8_strict(raw[:])
  guard @json.parse(msg[:]) is Object(obj) else {
    fail("expected keyframe request")
  }
  assert_eq(json_str_field(obj, "op"), "keyframe")
  assert_eq(json_str_field(obj, "track"), "video-720p-sframe")
  assert_true(rt.pending_room_syncs.try_get() is None)
}

///|
/// Run "moon bench --target native server/sfu_schedule_wbtest.mbt".
/// One sample schedules a whole room, one camera per publisher. Connection
/// setup, wire I/O, active speaker evaluation and keyframe arrival are excluded.
test "SFU all-to-all video scheduling per tick" (it : @bench.T) {
  for n in [6, 16, 32, 64] {
    let rt = try! WorkerRuntime::new(
      LunaCastConfig::default().with_overrides(allow_unauthenticated=true),
    )
    let peers = Array::makei(n, _ => rt.relay.add_peer().unwrap())
    let videos : Array[@wire.FullTrackName] = Array::makei(n, i => {
      track_ns: {
        parts: [b"room", b"bench", @cluster.string_to_utf8_bytes("p\{i}")],
      },
      name: b"video",
    })
    for i in 0..<n {
      ignore(rt.relay.register_publisher(peers[i], videos[i], 1UL).unwrap())
    }
    let subscribers = Array::makei(n, i => {
      let streams : Array[(UInt64, SubStreamKind)] = []
      for j in 0..<n {
        if i == j {
          continue
        }
        let req_id = (j * 2).to_uint64()
        guard rt.relay.subscribe(peers[i], req_id, videos[j]) is @relay.Ok(..) else {
          abort("benchmark subscription failed")
        }
        streams.push((req_id, SubSubscribe(req_id)))
      }
      (
        peers[i],
        streams,
        @sfu.SimulcastSwitcher::new(),
        @sfu.PeerBandwidthAllocator::new(),
      )
    })
    let congestion = @sfu.TransportCongestion::unconstrained(25_000_000L)
    let mut now_us = 0L
    let schedule = fn() {
      let tick_cache : Map[@relay.TrackId, @sfu.VideoTrackDemand] = Map([])
      now_us += 100_000L
      for sub in subscribers {
        let (peer, streams, switcher, bwe) = sub
        ignore(
          rt.schedule_sfu_peer(
            peer,
            streams,
            switcher,
            bwe,
            congestion,
            tick_cache,
            now_us,
            _ => (),
          ),
        )
      }
      it.keep(tick_cache.length())
    }
    schedule()
    for sub in subscribers {
      if sub.2.group_count() != n - 1 {
        abort("incomplete SFU benchmark room")
      }
    }
    it.bench(name="\{n} participants, \{n * (n - 1)} subscriptions", schedule)
  }
}
