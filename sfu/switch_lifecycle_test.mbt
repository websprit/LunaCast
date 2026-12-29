///|
test "pending switch replacement, cancellation and timeout keep the active layer and release both holds" {
  let dc = @sfu.DynacastController::new()
  let sw = @sfu.SimulcastSwitcher::new(cfg={
    ..@sfu.SwitcherConfig::default(),
    switch_timeout_ms: 100UL,
  })
  let a = mk_tr([b"alice"], b"a")
  let b = mk_tr([b"alice"], b"b")
  let c = mk_tr([b"alice"], b"c")
  assert_eq(sw.pending_track("g"), None)
  ignore(sw.request_switch("g", a, dc, 0UL))
  ignore(sw.request_switch("g", b, dc, 1UL))
  let replaced = sw.request_switch("g", c, dc, 2UL)
  assert_true(replaced.contains(AbortOverlap(alt_group="g", pending_track=b)))
  assert_eq(sw.pending_track("g"), Some(c))
  let cancelled = sw.request_switch("g", a, dc, 3UL)
  assert_eq(cancelled, [AbortOverlap(alt_group="g", pending_track=c)])
  assert_eq(sw.pending_track("g"), None)
  ignore(sw.request_switch("g", b, dc, 4UL))
  assert_eq(sw.tick(dc, 103UL), [])
  assert_eq(sw.tick(dc, 104UL), [AbortOverlap(alt_group="g", pending_track=b)])
  assert_eq(sw.active_track("g"), Some(a))
  assert_false(sw.has_pending_switches())
  let paused = dc.tick(5000UL)
  for track in [a, b, c] {
    assert_true(paused.contains(PauseUpstream(track~)))
    assert_eq(@sfu.dynacast_action_params(PauseUpstream(track~)), [
      { ptype: @wire.param_paused, value: U8(b'\x01'), },
    ])
  }
}

///|
test "missing video marking switches only on first object of a nonzero group in both APIs" {
  let dc = @sfu.DynacastController::new()
  let sw = @sfu.SimulcastSwitcher::new()
  let low = mk_tr([b"r"], b"low")
  let high = mk_tr([b"r"], b"high")
  let unrelated = mk_tr([b"r"], b"other")
  let empty = @loc.LocFastMeta::empty()
  assert_true(sw.on_track_object_meta(low, empty, dc, 0UL).is_empty())
  ignore(sw.request_switch("g", low, dc, 1UL))
  assert_true(
    sw
    .on_track_object_meta(low, mk_video_meta(90000UL, true), dc, 1UL)
    .is_empty(),
  )
  ignore(sw.request_switch("g", high, dc, 2UL))
  assert_false(
    sw.on_object_meta("g", high, empty, dc, 3UL, group_id=1UL, object_id=1UL).0,
  )
  assert_true(sw.on_object_meta("g", high, empty, dc, 4UL, group_id=1UL).0)
  assert_eq(sw.active_track("g"), Some(high))
  ignore(sw.request_switch("g", low, dc, 5UL))
  assert_true(sw.on_track_object_meta(unrelated, empty, dc, 6UL).is_empty())
  assert_true(
    sw.on_track_object_meta(low, empty, dc, 7UL, group_id=0UL).is_empty(),
  )
  assert_eq(sw.on_track_object_meta(low, empty, dc, 8UL, group_id=2UL), [
    CommitSwitch(alt_group="g", old_track=Some(high), new_track=low),
  ])
}

///|
test "removing a layer aborts affected overlaps, then disconnect clears the remainder" {
  let dc = @sfu.DynacastController::new()
  let sw = @sfu.SimulcastSwitcher::new()
  let a = mk_tr([b"r"], b"a")
  let b = mk_tr([b"r"], b"b")
  let c = mk_tr([b"r"], b"c")
  for (group, target) in [("cam", b), ("screen", c)] {
    ignore(sw.request_switch(group, a, dc, 1UL))
    ignore(sw.request_switch(group, target, dc, 2UL))
  }
  assert_eq(sw.remove_track(b, dc, 3UL), [
    AbortOverlap(alt_group="cam", pending_track=b),
  ])
  assert_eq(sw.group_count(), 1)
  assert_true(sw.has_pending_track(c))
  assert_eq(sw.clear(dc, 4UL), [
    AbortOverlap(alt_group="screen", pending_track=c),
  ])
  assert_true(sw.watched_tracks().is_empty())
}

///|
test "VAD gating, unlinked video and minimum speaker interval suppress spurious changes" {
  let cfg = {
    ..@sfu.ActiveSpeakerConfig::default(),
    require_vad: true,
    min_change_interval_ms: 5000UL,
  }
  let obs = @sfu.ActiveSpeakerObserver::new(cfg~)
  obs.bind_participant_video("a", Some(mk_tr([b"r"], b"v")))
  obs.bind_participant_video("a", None)
  obs.bind_participant_video("b", None)
  obs.on_audio_meta("ghost", @loc.LocFastMeta::empty(), 1000UL)
  for i in 0..<20 {
    let t = 1000UL + i.to_uint64() * 20UL
    obs.on_audio_meta("a", mk_audio_meta(20, true), t)
    obs.on_audio_meta("b", mk_audio_meta(5, false), t)
  }
  let first = obs.evaluate(1400UL)
  assert_eq(first.dominant, Some("a"))
  assert_eq(first.priority_updates.length(), 0)
  for i in 0..<60 {
    obs.on_audio_meta(
      "b",
      mk_audio_meta(10, true),
      1400UL + i.to_uint64() * 20UL,
    )
  }
  let next = obs.evaluate(2600UL)
  assert_eq(next.ranked[0].0, "b")
  assert_eq(next.dominant, Some("a"))
  assert_false(next.changed)
}

///|
test "allocation funds the screen ahead of the camera and skips an empty layer list" {
  let cam = recovery_video()
  let screen = { ..cam, alt_group: "screen", is_screen_share: true, }
  let missing = { ..cam, alt_group: "gone", layers: [], }
  let alloc = @sfu.PeerBandwidthAllocator::new()
  let chosen = alloc.allocate(
    @sfu.TransportCongestion::unconstrained(300000L),
    64000L,
    [cam, screen, missing],
    100UL,
  )
  assert_eq(chosen.map(c => c.layer_index), [-1, 0, -1])
}

///|
test "layer backoff is capped, reset after stability and discarded on group removal" {
  let cfg = {
    ..@sfu.AllocatorConfig::default(),
    initial_backoff_ms: 100UL,
    max_backoff_ms: 150UL,
    backoff_reset_ms: 500UL,
  }
  let alloc = @sfu.PeerBandwidthAllocator::new(cfg~)
  let cam = recovery_video()
  let tick = fn(t, rate) {
    alloc.allocate(
      @sfu.TransportCongestion::unconstrained(rate),
      64000L,
      [cam],
      t,
      probe_idle_base=true,
    )[0].layer_index
  }
  assert_eq(tick(100UL, 500000L), 0)
  assert_eq(tick(200UL, 173000L), -1)
  assert_eq(tick(210UL, 500000L), -1)
  alloc.remove_group(cam.alt_group)
  assert_eq(tick(220UL, 500000L), 0)
  assert_eq(tick(230UL, 173000L), -1)
  assert_eq(tick(800UL, 4000000L), 1)
}

///|
test "two congestion reports at the same time cannot open an audio recovery probe early" {
  let (video, sample) = long_rtt_pair()
  let a = @sfu.PeerBandwidthAllocator::new()
  for _ in 0..<2 {
    let result = a.allocate(
      sample,
      64000L,
      [video],
      100UL,
      probe_idle_base=true,
      audio_drains=3UL,
    )
    assert_eq(result[0].layer_index, -1)
  }
  let disabled = @sfu.PeerBandwidthAllocator::new(cfg={
    ..@sfu.AllocatorConfig::default(),
    pacing_utilization: -0.1,
  })
  assert_eq(disabled.allocate(sample, 0L, [video], 100UL)[0].allocated_bps, 0L)
  assert_eq(disabled.last_budget_bps(), 0L)
}
