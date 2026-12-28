///|
test "event timelines never consume speaker video slots or the audio/video budget" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(allow_unauthenticated=true),
  )
  let publisher = rt.relay.add_peer().unwrap()
  let subscriber = rt.relay.add_peer().unwrap()
  let ns : @wire.TrackNamespace = { parts: [b"room", b"demo", b"alice"], }
  let streams : Array[(UInt64, SubStreamKind)] = []
  // Publish enough timelines to exhaust the observer's eight video slots
  // before the custom-named camera if non-audio is mistaken for video.
  let names = [
    b"events-lc-fec-v1-720p", b"events-audio", b"video-events", b"EVENTS-sidecar",
    b"captions", b"event", b"transcript", b"chat", b"e2ee-ctrl", b"audio-sframe",
    b"lectern-avc",
  ]
  for i, name in names {
    let track : @wire.FullTrackName = { track_ns: ns, name, }
    let id = i.to_uint64()
    let (kind, _) = @relay.classify_track_kind_and_cache(track)
    ignore(rt.relay.register_publisher(publisher, track, id, kind~).unwrap())
    rt.on_sfu_track_published(publisher, track, 1_000L)
    assert_true(rt.relay.subscribe(subscriber, id, track) is Ok(..))
    streams.push((id, SubSubscribe(id)))
  }
  let props = Buffer()
  @wire.encode_kvps(props, [IntPair(0x0CUL, 0x85UL)])
  let sample : @wire.ObjectChunk = {
    delivery: Subgroup,
    track_alias: 9UL,
    request_id: 0UL,
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x80',
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: props.to_bytes()[:],
    payload_len: 1,
    offset: 0,
    data: b"x"[:],
  }
  for i in 1..<=12 {
    let now = i.to_uint64() * 20UL
    ignore(
      rt.relay.on_object_chunk(
        publisher,
        { ..sample, object_id: i.to_uint64(), },
        now,
        on_ingested=(tr, obj) => {
          rt.on_sfu_media_ingested(tr, obj, now.reinterpret_as_int64() * 1000L)
        },
      ),
    )
  }
  let snap = rt.room_speakers["demo"].evaluate(240UL)
  assert_eq(snap.dominant, Some("alice"))
  assert_eq(snap.priority_updates.map(u => u.video_track.name), [b"lectern-avc"])
  let (audio, demands, index) = rt.collect_sfu_demands(
    subscriber,
    streams,
    Map([]),
  )
  assert_eq(audio, 64_000L)
  assert_eq(demands.length(), 1)
  assert_true(demands[0].is_active_speaker)
  assert_eq(index[demands[0].alt_group].2.name, b"lectern-avc")
}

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
test "BBR resumes a paused camera with audio and requests one keyframe per restart" {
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
  let step = fn(sample : @sfu.TransportCongestion) {
    now_us += 100_000L
    ignore(
      rt.schedule_sfu_peer(
        peer,
        streams,
        switcher,
        bwe,
        sample,
        Map([]),
        now_us,
        _ => (),
        probe_idle_base=true,
      ),
    )
  }
  let tick = fn(rate : Int64) {
    step(@sfu.TransportCongestion::unconstrained(rate))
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

  // A second pause leaves BBR sampling just audio. Keep the reservation
  // throughout the bounded base-layer probe, including on fresh loss.
  let sparse : @sfu.TransportCongestion = {
    pacing_rate_bps: 136_000L,
    cwnd_bytes: 14_650L,
    in_flight_bytes: 1_850L,
    rtt_ms: 320L,
    pto_count: 0,
    jwt_rate_cap_bps: 0L,
  }
  for _ in 0..<3 {
    step(sparse)
    assert_eq(rt.relay.active_unpaused_subscribers(video), 0)
    assert_eq(rt.relay.active_unpaused_subscribers(audio), 1)
    assert_true(rt.pending_room_syncs.try_get() is None)
  }
  for _ in 0..<4 {
    step(sparse)
    assert_eq(rt.relay.active_unpaused_subscribers(video), 1)
    assert_eq(rt.relay.active_unpaused_subscribers(audio), 1)
  }
  let resumed = rt.pending_room_syncs.try_get().unwrap()
  let next = @cluster.decode_utf8_strict(resumed[:])
  guard @json.parse(next[:]) is Object(obj) else {
    fail("expected probe keyframe request")
  }
  assert_eq(json_str_field(obj, "op"), "keyframe")
  assert_eq(json_str_field(obj, "track"), "video-720p-sframe")
  step({ ..sparse, pto_count: 1, })
  step(sparse)
  assert_eq(rt.relay.active_unpaused_subscribers(video), 0)
  assert_eq(rt.relay.active_unpaused_subscribers(audio), 1)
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
