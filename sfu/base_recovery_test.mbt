///|
fn recovery_video() -> @sfu.VideoTrackDemand {
  let track = mk_tr([b"room", b"demo", b"sender"], b"video-720")
  {
    alt_group: "camera",
    participant_id: "sender",
    is_active_speaker: false,
    is_screen_share: false,
    ui_priority: 0,
    layers: [
      { layer_id: "base", track, bitrate_bps: 150_000L, max_tid: b'\x00', },
      { layer_id: "full", track, bitrate_bps: 1_200_000L, max_tid: b'\x07', },
    ],
  }
}

///|
test "BBR resumes a paused camera after two funded ticks, keeping high-layer backoff" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let video = recovery_video()
  let tick = fn(ms, rate) {
    bwe.allocate(
      @sfu.TransportCongestion::unconstrained(rate),
      64_000L,
      [video],
      ms,
      probe_idle_base=true,
    )[0].layer_index
  }
  assert_eq(tick(100UL, 500_000L), 0)
  assert_eq(tick(200UL, 173_000L), -1)
  assert_eq(tick(300UL, 500_000L), -1)
  assert_eq(tick(400UL, 500_000L), 0)
  assert_eq(tick(500UL, 4_000_000L), 0)
  assert_eq(tick(3_200UL, 4_000_000L), 1)
}

///|
test "base recovery needs consecutive headroom after audio, JWT limits and congestion" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let video = recovery_video()
  let ample = @sfu.TransportCongestion::unconstrained(4_000_000L)
  let tick = fn(ms, sample) {
    bwe.allocate(sample, 64_000L, [video], ms, probe_idle_base=true)[0].layer_index
  }
  assert_eq(tick(100UL, ample), 1)
  assert_eq(tick(200UL, { ..ample, jwt_rate_cap_bps: 213_999L, }), -1)
  let enough = { ..ample, jwt_rate_cap_bps: 244_000L, }
  assert_eq(tick(300UL, enough), -1)
  assert_eq(tick(400UL, { ..ample, jwt_rate_cap_bps: 243_999L, }), -1)
  assert_eq(tick(500UL, enough), -1)
  assert_eq(tick(600UL, { ..ample, pto_count: 1, }), -1)
  assert_eq(tick(700UL, enough), -1)
  assert_eq(tick(800UL, { ..ample, in_flight_bytes: ample.cwnd_bytes, }), -1)
  assert_eq(tick(900UL, enough), -1)
  assert_eq(tick(1_000UL, enough), 0)
  assert_eq(tick(1_100UL, ample), 0)
  assert_eq(tick(3_200UL, ample), 1)
}

///|
test "base recovery cannot reuse a sample across missing or replaced tracks" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let video = recovery_video()
  let replacement = mk_tr([b"room", b"demo", b"sender"], b"video-360")
  let other = {
    ..video,
    layers: video.layers.map(l => { ..l, track: replacement, }),
  }
  let tick = fn(ms, rate, videos) {
    bwe.allocate(
      @sfu.TransportCongestion::unconstrained(rate),
      64_000L,
      videos,
      ms,
      probe_idle_base=true,
    )
  }
  assert_eq(tick(100UL, 500_000L, [video])[0].layer_index, 0)
  assert_eq(tick(200UL, 173_000L, [video])[0].layer_index, -1)
  assert_eq(tick(300UL, 500_000L, [video])[0].layer_index, -1)
  assert_true(tick(400UL, 500_000L, []).is_empty())
  assert_eq(tick(500UL, 500_000L, [video])[0].layer_index, -1)
  assert_eq(tick(600UL, 500_000L, [other])[0].layer_index, -1)
  assert_eq(tick(700UL, 500_000L, [other])[0].layer_index, 0)
}

///|
test "base recovery keeps normal cooldown for other transports and competing tracks" {
  let video = recovery_video()
  let multi = { ..video, alt_group: "other", }
  let alternate = { ..video.layers[1], track: mk_tr([b"room"], b"hi"), }
  let ladder = { ..video, layers: [video.layers[0], alternate], }
  let check = fn(
    demands : Array[@sfu.VideoTrackDemand],
    probe : Bool,
  ) -> Unit raise {
    let bwe = @sfu.PeerBandwidthAllocator::new()
    let tick = fn(ms, rate) {
      bwe.allocate(
        @sfu.TransportCongestion::unconstrained(rate),
        64_000L,
        demands,
        ms,
        probe_idle_base=probe,
      )[0].layer_index
    }
    assert_eq(tick(100UL, 4_000_000L), 1)
    assert_eq(tick(200UL, 100_000L), -1)
    assert_eq(tick(300UL, 4_000_000L), -1)
    assert_eq(tick(400UL, 4_000_000L), -1)
    assert_eq(tick(3_200UL, 4_000_000L), 1)
  }
  check([video], false)
  check([video, multi], true)
  check([ladder], true)
}

///|
fn recovery_ladder() -> @sfu.VideoTrackDemand {
  let v = recovery_video()
  let low = mk_tr([b"room", b"demo", b"sender"], b"video-180p-sframe")
  {
    ..v,
    layers: [{ ..v.layers[0], track: low, bitrate_bps: 180_000L, }, v.layers[1]],
  }
}

///|
fn audio_only_delivery() -> @sfu.TransportCongestion {
  // 320 ms encrypted two-party call. Audio keeps the connection non-idle
  // but cannot supply a full video delivery-rate sample on its own.
  {
    pacing_rate_bps: 136_000L,
    cwnd_bytes: 14_650L,
    in_flight_bytes: 1_850L,
    rtt_ms: 320L,
    pto_count: 0,
    jwt_rate_cap_bps: 0L,
  }
}

///|
test "BBR audio can restart one paused simulcast base without funding HD" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let video = recovery_ladder()
  let sparse = audio_only_delivery()
  let tick = fn(ms, sample) {
    bwe.allocate(sample, 64_000L, [video], ms, probe_idle_base=true)[0]
  }
  let fast = @sfu.TransportCongestion::unconstrained(3_000_000L)
  assert_eq(tick(100UL, fast).layer_index, 1)
  assert_eq(tick(200UL, sparse).layer_index, -1)
  assert_eq(tick(300UL, sparse).layer_index, -1)
  assert_eq(tick(400UL, sparse).layer_index, -1)
  let base = tick(500UL, sparse)
  assert_eq(base.layer_index, 0)
  assert_eq(base.target_track, Some(video.layers[0].track))
  assert_eq(bwe.last_budget_bps(), 244_000L)
  assert_false(tick(600UL, sparse).changed)
  assert_eq(tick(700UL, fast).layer_index, 0)
  assert_eq(tick(3200UL, fast).layer_index, 1)
}

///|
test "audio recovery probe is short, backs off and stops on new pressure" {
  let sparse = audio_only_delivery()
  let video = recovery_ladder()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(ms, sample) {
    bwe.allocate(sample, 64_000L, [video], ms, probe_idle_base=true)[0].layer_index
  }
  let starts : Array[Int32] = []
  let mut previous = -1
  for i in 0..<160 {
    let layer = tick(i.to_uint64() * 100UL, sparse)
    if layer == 0 && previous < 0 {
      starts.push(i)
    }
    if i == 23 {
      assert_eq(layer, -1)
    }
    previous = layer
  }
  assert_true(starts.length() >= 3)
  assert_true(starts[2] - starts[1] > starts[1] - starts[0])
  for
    bad in [
      { ..sparse, pto_count: 1, },
      { ..sparse, in_flight_bytes: 14_000L, },
      { ..sparse, cwnd_bytes: 7_500L, },
      { ..sparse, jwt_rate_cap_bps: 243_999L, },
      { ..sparse, pacing_rate_bps: 70_000L, },
    ] {
    bwe.clear()
    for i in 0..<5 {
      ignore(tick(i.to_uint64() * 100UL, sparse))
    }
    assert_eq(tick(500UL, sparse), 0)
    assert_eq(tick(600UL, bad), -1)
    assert_eq(tick(700UL, sparse), -1)
  }
}

///|
test "ongoing video drains sustain a sparse base, stale feedback and real congestion cannot" {
  let video = recovery_ladder()
  let sparse = audio_only_delivery()
  for loss in [false, true] {
    let bwe = @sfu.PeerBandwidthAllocator::new()
    let tick = fn(i : Int32, count, sample) {
      bwe.allocate(
        sample,
        64_000L,
        [video],
        i.to_uint64() * 100UL,
        probe_idle_base=true,
        base_video_drains=count,
      )[0].layer_index
    }
    for i in 0..<4 {
      ignore(tick(i, 100UL, sparse))
    }
    for i in 4..<50 {
      assert_eq(tick(i, (i + 100).to_uint64(), sparse), 0)
    }
    if loss {
      assert_eq(tick(50, 154UL, { ..sparse, pto_count: 1, }), -1)
    } else {
      for i in 50..<60 {
        ignore(tick(i, 149UL, sparse))
      }
      assert_eq(tick(60, 149UL, sparse), -1)
    }
  }
}

///|
test "video feedback crosses a funded gain cycle and clears failed-probe backoff" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let sparse = audio_only_delivery()
  let video = recovery_ladder()
  let tick = fn(i : Int32, sample) {
    bwe.allocate(
      sample,
      64_000L,
      [video],
      i.to_uint64() * 100UL,
      probe_idle_base=true,
      base_video_drains=(i * 2).to_uint64(),
    )[0].layer_index
  }
  for i in 0..<3 {
    ignore(tick(i, sparse))
  }
  for i in 3..<24 {
    let rate = if i >= 7 && i < 16 { 600_000L } else { 136_000L }
    assert_eq(tick(i, { ..sparse, pacing_rate_bps: rate, }), 0)
  }
  assert_eq(tick(24, { ..sparse, cwnd_bytes: 1_800L, }), -1)
  assert_eq(tick(25, sparse), -1)
  assert_eq(tick(26, sparse), -1)
  assert_eq(tick(27, sparse), 0)
}

///|
test "audio probes respect disabled transport, user cap, window, demand and identity" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let video = recovery_ladder()
  let second = { ..video, alt_group: "second", }
  let other = { ..video, layers: [recovery_video().layers[0]], }
  let sparse = audio_only_delivery()
  let tick = fn(ms, sample, demands, probe) {
    bwe.allocate(sample, 64_000L, demands, ms, probe_idle_base=probe)
  }
  let stays_paused = fn(sample, demands, enabled) raise {
    bwe.clear()
    for i in 0..<10 {
      let ms = i.to_uint64() * 100UL
      for alloc in tick(ms, sample, demands, enabled) {
        assert_eq(alloc.layer_index, -1)
      }
    }
  }
  for
    sample in [
      { ..sparse, jwt_rate_cap_bps: 243_999L, },
      { ..sparse, cwnd_bytes: 7_500L, },
      { ..sparse, in_flight_bytes: 11_500L, },
      { ..sparse, pto_count: 1, },
      { ..sparse, pacing_rate_bps: 70_000L, },
      { ..sparse, rtt_ms: 0L, },
      { ..sparse, in_flight_bytes: -1L, },
    ] {
    stays_paused(sample, [video], true)
  }
  stays_paused(sparse, [video], false)
  stays_paused(sparse, [video, second], true)
  stays_paused(sparse, [{ ..video, is_screen_share: true, }], true)
  stays_paused(sparse, [{ ..video, layers: [video.layers[1]], }], true)
  bwe.clear()
  assert_eq(tick(1000UL, sparse, [video], true)[0].layer_index, -1)
  assert_eq(tick(1100UL, sparse, [video], true)[0].layer_index, -1)
  assert_eq(tick(1200UL, sparse, [other], true)[0].layer_index, -1)
  assert_true(tick(1300UL, sparse, [], true).is_empty())
  assert_eq(tick(1400UL, sparse, [other], true)[0].layer_index, -1)
  assert_eq(tick(1500UL, sparse, [other], true)[0].layer_index, -1)
  bwe.remove_group(video.alt_group)
  assert_eq(tick(1600UL, sparse, [other], true)[0].layer_index, -1)
}

///|
test "a delayed tick restarts the probe and equal prices never promote its layer" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let v = recovery_ladder()
  let later = { ..v.layers[1], bitrate_bps: v.layers[0].bitrate_bps, }
  let video = { ..v, layers: [v.layers[0], later], }
  let tick = fn(t) {
    bwe.allocate(
      audio_only_delivery(),
      64_000L,
      [video],
      t,
      probe_idle_base=true,
    )[0].layer_index
  }
  assert_eq(tick(0UL), -1)
  assert_eq(tick(100UL), -1)
  assert_eq(tick(700UL), -1)
  assert_eq(tick(800UL), -1)
  assert_eq(tick(900UL), 0)
  assert_eq(tick(1000UL), 0)
  assert_eq(tick(2000UL), -1)
}

///|
test "the 360p base of a paused HD pair needs both window and rate headroom" {
  let v = recovery_ladder()
  let low = mk_tr([b"room", b"demo", b"sender"], b"video-360p-sframe")
  let sample = {
    ..audio_only_delivery(),
    pacing_rate_bps: 390_000L,
    cwnd_bytes: 35_672L,
  }
  let check = fn(price, sparse, expected) raise {
    let base = { ..v.layers[0], track: low, bitrate_bps: price, }
    let bwe = @sfu.PeerBandwidthAllocator::new()
    let tick = fn(t, c) {
      let video = { ..v, layers: [base, v.layers[1]], }
      bwe.allocate(c, 64_000L, [video], t, probe_idle_base=true)[0].layer_index
    }
    assert_eq(
      tick(100UL, @sfu.TransportCongestion::unconstrained(3_000_000L)),
      1,
    )
    assert_eq(tick(200UL, sparse), -1)
    assert_eq(tick(300UL, sparse), -1)
    assert_eq(tick(400UL, sparse), -1)
    assert_eq(tick(500UL, sparse), expected)
  }
  check(500_000L, sample, 0)
  check(500_000L, { ..sample, cwnd_bytes: 20_000L, }, -1)
  check(500_000L, { ..sample, jwt_rate_cap_bps: 563_999L, }, -1)
  check(500_001L, sample, -1)
}

///|
fn long_rtt_pair() -> (@sfu.VideoTrackDemand, @sfu.TransportCongestion) {
  let video = recovery_ladder()
  let base = {
    ..video.layers[0],
    track: mk_tr([b"room", b"demo", b"sender"], b"video-360p-sframe"),
    bitrate_bps: 500_000L,
  }
  let sample = {
    ..audio_only_delivery(),
    pacing_rate_bps: 146_184L,
    cwnd_bytes: 19_910L,
    in_flight_bytes: 2_528L,
    rtt_ms: 441L,
  }
  ({ ..video, layers: [base, video.layers[1]], }, sample)
}

///|
test "long RTT audio ACKs can bootstrap one BBR base below the nominal voice rate" {
  let (video, sparse) = long_rtt_pair()
  // An encrypted call with 1.2 s of emulated RTT bottomed out at this
  // pacing rate even though packets kept arriving and the window was 32% full.
  let path = {
    ..sparse,
    rtt_ms: 1177L,
    pacing_rate_bps: 44_480L,
    cwnd_bytes: 16_682L,
    in_flight_bytes: 5_340L,
  }
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(i : Int32, sample, count, frames) {
    bwe.allocate(
      sample,
      64_000L,
      [video],
      i.to_uint64() * 100UL,
      probe_idle_base=true,
      audio_drains=count,
      base_video_drains=frames,
    )[0]
  }
  for i in 0..<40 {
    // One burst or a large historical count is not continued delivery.
    assert_eq(tick(i, path, 1000UL, 0UL).layer_index, -1)
  }
  for i in 40..<60 {
    ignore(tick(i, path, 1000UL + (i - 39).to_uint64() * 4UL, 0UL))
  }
  let grant = tick(60, path, 1084UL, 0UL)
  assert_eq(grant.layer_index, 0)
  assert_eq(grant.max_tid, b'\x00')
  assert_true(grant.allocated_bps > 0L && grant.allocated_bps <= 32_400L)
  assert_true(bwe.last_budget_bps() <= 96_400L)
  // Do not renew an exploratory trial from audio alone.
  for i in 61..<101 {
    ignore(tick(i, path, 1084UL + (i - 60).to_uint64() * 4UL, 0UL))
  }
  assert_eq(tick(101, path, 1248UL, 0UL).layer_index, -1)
}

///|
test "voice feedback never bypasses window, delay, loss or authorization guards" {
  let (video, sparse) = long_rtt_pair()
  let path = {
    ..sparse,
    rtt_ms: 1200L,
    pacing_rate_bps: 44_000L,
    cwnd_bytes: 17_000L,
    in_flight_bytes: 5_300L,
  }
  let check = fn(sample : @sfu.TransportCongestion, expected : Int32) raise {
    let bwe = @sfu.PeerBandwidthAllocator::new()
    for i in 0..<26 {
      let grant = bwe.allocate(
          sample,
          64_000L,
          [video],
          i.to_uint64() * 100UL,
          probe_idle_base=true,
          audio_drains=(i * 4).to_uint64(),
        )[0]
      if i == 25 {
        assert_eq(grant.layer_index, expected)
      } else if expected < 0 {
        assert_eq(grant.layer_index, -1)
      }
    }
  }
  check(path, 0)
  check({ ..path, in_flight_bytes: 8_501L, }, -1)
  check({ ..path, in_flight_bytes: 0L, }, -1)
  check({ ..path, cwnd_bytes: 14_000L, }, -1)
  check({ ..path, pto_count: 1, }, -1)
  check({ ..path, jwt_rate_cap_bps: 563_999L, }, -1)
  check({ ..path, pacing_rate_bps: 23_999L, }, -1)
  check({ ..path, rtt_ms: 599L, }, -1)
  for reason in ["delay", "pause", "full", "stale", "loss", "reset"] {
    let bwe = @sfu.PeerBandwidthAllocator::new()
    let tick = fn(i : Int32, current, count) {
      bwe.allocate(
        current,
        64_000L,
        [video],
        i.to_uint64() * 100UL,
        probe_idle_base=true,
        audio_drains=count,
        base_video_drains=(i * 3).to_uint64(),
      )[0].layer_index
    }
    for i in 0..<36 {
      let layer = tick(i, path, (4 * i).to_uint64())
      if i >= 18 {
        assert_eq(layer, 0)
      }
    }
    let after = match reason {
      "delay" =>
        tick(36, { ..path, rtt_ms: 1450L, cwnd_bytes: 24_000L, }, 144UL)
      "full" => tick(36, { ..path, in_flight_bytes: 12_751L, }, 144UL)
      "stale" => tick(40, path, 160UL)
      "loss" => tick(36, { ..path, pto_count: 1, }, 144UL)
      "reset" => tick(36, path, 1UL)
      _ => {
        for i in 36..<39 {
          ignore(tick(i, path, 140UL))
        }
        tick(39, path, 140UL)
      }
    }
    assert_eq(after, -1)
  }
}

///|
test "an audio-limited long RTT call can restart a 360p camera below its nominal rate" {
  let (video, sparse) = long_rtt_pair()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(i : Int32, sample, drains) {
    bwe.allocate(
      sample,
      64_000L,
      [video],
      i.to_uint64() * 100UL,
      probe_idle_base=true,
      base_video_drains=drains,
    )[0].layer_index
  }
  assert_eq(
    tick(0, @sfu.TransportCongestion::unconstrained(3_000_000L), 0UL),
    1,
  )
  for i in 1..<11 {
    assert_eq(tick(i, sparse, 0UL), -1)
  }
  for i in 11..<50 {
    assert_eq(tick(i, sparse, (i - 10).to_uint64()), 0)
  }
  // An audio-only BBR sample can no longer sustain the grant after feedback stops.
  for i in 50..<65 {
    ignore(tick(i, sparse, 39UL))
  }
  assert_eq(tick(65, sparse, 39UL), -1)
}

///|
test "long RTT bootstrap never borrows a user limit, voice budget or congested window" {
  let (video, sparse) = long_rtt_pair()
  for
    bad in [
      { ..sparse, jwt_rate_cap_bps: 563_999L, },
      { ..sparse, pacing_rate_bps: 70_000L, },
      { ..sparse, pacing_rate_bps: 0L, },
      { ..sparse, pto_count: 1, },
      { ..sparse, cwnd_bytes: 10_000L, },
      { ..sparse, in_flight_bytes: 9_500L, },
      { ..sparse, in_flight_bytes: 4_978L, },
      { ..sparse, in_flight_bytes: 0L, },
    ] {
    let bwe = @sfu.PeerBandwidthAllocator::new()
    for i in 0..<50 {
      let alloc = bwe.allocate(
        bad,
        64_000L,
        [video],
        i.to_uint64() * 100UL,
        probe_idle_base=true,
      )
      assert_eq(alloc[0].layer_index, -1)
    }
  }
}

///|
test "a constrained probe qualifies separately and never reports the nominal rate as measured capacity" {
  let (video, sparse) = long_rtt_pair()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(i : Int32, sample) {
    bwe.allocate(
      sample,
      64_000L,
      [video],
      i.to_uint64() * 100UL,
      probe_idle_base=true,
    )[0]
  }
  let roomy = { ..sparse, cwnd_bytes: 56_000L, in_flight_bytes: 25_000L, }
  assert_eq(tick(0, roomy).layer_index, -1)
  assert_eq(tick(1, roomy).layer_index, -1)
  for i in 2..<11 {
    assert_eq(tick(i, sparse).layer_index, -1)
  }
  // The initial deadline is bounded even without any video feedback.
  for i in 11..<31 {
    let result = tick(i, sparse)
    assert_eq(result.layer_index, 0)
    let window = (sparse.cwnd_bytes * 8000L / sparse.rtt_ms).to_double() * 0.85
    assert_eq(bwe.last_budget_bps(), window.to_int64())
    assert_eq(result.allocated_bps, window.to_int64() - 64_000L)
  }
  assert_eq(tick(31, sparse).layer_index, -1)
  for i in 32..<51 {
    assert_eq(tick(i, sparse).layer_index, -1)
  }
}

///|
test "a paused HD base retains the upgrade cushion even with a sparse long RTT window" {
  let (video, sparse) = long_rtt_pair()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(i : Int32, sample) {
    bwe.allocate(
      sample,
      64_000L,
      [video],
      i.to_uint64() * 100UL,
      probe_idle_base=true,
    )[0].layer_index
  }
  assert_eq(tick(0, @sfu.TransportCongestion::unconstrained(3_000_000L)), 1)
  for i in 1..<30 {
    assert_eq(tick(i, { ..sparse, jwt_rate_cap_bps: 663_999L, }), -1)
  }
  for i in 30..<39 {
    assert_eq(tick(i, { ..sparse, jwt_rate_cap_bps: 664_000L, }), -1)
  }
  assert_eq(tick(39, { ..sparse, jwt_rate_cap_bps: 664_000L, }), 0)
  assert_eq(tick(40, { ..sparse, pto_count: 1, }), -1)
}

///|
test "stale high pacing cannot keep video running through sustained queue growth" {
  let (video, sparse) = long_rtt_pair()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let normal = {
    ..sparse,
    rtt_ms: 334L,
    cwnd_bytes: 90_000L,
    pacing_rate_bps: 967_211L,
  }
  let queued = { ..normal, rtt_ms: 1_495L, }
  let tick = fn(i : Int32, c) {
    bwe.allocate(
      c,
      64_000L,
      [video],
      i.to_uint64() * 100UL,
      probe_idle_base=true,
      base_video_drains=(i * 3).to_uint64(),
    )[0].layer_index
  }
  assert_eq(tick(0, normal), 0)
  assert_eq(tick(1, queued), 0)
  assert_eq(tick(2, normal), 0)
  assert_eq(tick(3, queued), 0)
  assert_eq(tick(4, queued), 0)
  assert_eq(tick(5, queued), -1)
  assert_eq(bwe.last_budget_bps(), 64_000L)
  for i in 6..<25 {
    assert_eq(tick(i, queued), -1)
  }
  // The path recovered. Permit a new base trial after the guard clears.
  for i in 25..<27 {
    assert_eq(tick(i, normal), -1)
  }
  assert_eq(tick(27, normal), 0)
  assert_true(bwe.last_budget_bps() >= 564_000L)
}

///|
test "a high stable RTT, stale samples and a changed path do not latch an audio hold" {
  let (video, sparse) = long_rtt_pair()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(t, rtt, flight, probe) {
    let sample = {
      ..sparse,
      rtt_ms: rtt,
      in_flight_bytes: flight,
      pacing_rate_bps: 1_000_000L,
    }
    bwe.allocate(sample, 64_000L, [video], t, probe_idle_base=probe)[0].layer_index
  }
  // A high RTT on its own is never a reason to pause a funded base.
  for i in 0..<15 {
    assert_eq(tick(i.to_uint64() * 100UL, 900L, 3_000L, true), 0)
  }
  assert_eq(tick(1500UL, 300L, 3_000L, true), 0)
  assert_eq(tick(1600UL, 900L, 3_000L, true), 0)
  assert_eq(tick(1700UL, 900L, 3_000L, true), 0)
  assert_eq(tick(1800UL, 900L, 0L, true), 0)
  assert_eq(tick(1900UL, 900L, 3_000L, true), 0)
  assert_eq(tick(2000UL, 900L, 3_000L, true), 0)
  assert_eq(tick(3000UL, 900L, 3_000L, true), 0)
  assert_eq(tick(3100UL, 900L, 3_000L, true), 0)
  assert_eq(tick(3200UL, 900L, 3_000L, true), 0)
  assert_eq(tick(3300UL, 300L, 3_000L, true), 0)
  for i in 34..<41 {
    assert_eq(tick(i.to_uint64() * 100UL, 900L, 3_000L, false), 0)
  }
  assert_eq(tick(4100UL, 900L, 3_000L, true), 0)
  assert_eq(tick(4200UL, 300L, 3_000L, true), 0)
  for i in 43..<45 {
    assert_eq(tick(i.to_uint64() * 100UL, 900L, 3_000L, true), 0)
  }
  assert_eq(tick(4500UL, 900L, 3_000L, true), -1)
  // A path that settles at a different RTT eventually gets a new baseline.
  for i in 46..<130 {
    ignore(tick(i.to_uint64() * 100UL, 900L, 3_000L, true))
  }
  assert_eq(tick(13000UL, 900L, 3_000L, true), 0)
}

///|
test "a small BBR window can carry a camera at its encoder floor on a stable long path" {
  let (video, sparse) = long_rtt_pair()
  let path = {
    ..sparse,
    rtt_ms: 900L,
    cwnd_bytes: 19_800L,
    in_flight_bytes: 4_950L,
  }
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let tick = fn(i : Int32, sample, drains) {
    bwe.allocate(
      sample,
      64_000L,
      [video],
      i.to_uint64() * 100UL,
      probe_idle_base=true,
      base_video_drains=drains,
    )[0]
  }
  for i in 0..<10 {
    assert_eq(tick(i, path, 0UL).layer_index, -1)
  }
  // 19,800 bytes / 900 ms at 85% leaves 85,600 bps after voice.
  for i in 10..<36 {
    let grant = tick(i, path, (i - 10).to_uint64())
    assert_eq(grant.layer_index, 0)
    assert_eq(grant.allocated_bps, 85_600L)
  }
  // Even recent drains cannot extend the trial above 75% occupancy.
  assert_eq(
    tick(36, { ..path, in_flight_bytes: 14_851L, }, 30UL).layer_index,
    -1,
  )
}

///|
test "a small-window camera probe rejects a short path, a full window or a queue surge" {
  let (video, sparse) = long_rtt_pair()
  let path = {
    ..sparse,
    rtt_ms: 900L,
    cwnd_bytes: 19_800L,
    in_flight_bytes: 4_000L,
  }
  let check = fn(sample : @sfu.TransportCongestion, expect : Int32) raise {
    let bwe = @sfu.PeerBandwidthAllocator::new()
    let tick = fn(i : Int32, current) {
      bwe.allocate(
        current,
        64_000L,
        [video],
        i.to_uint64() * 100UL,
        probe_idle_base=true,
      )[0].layer_index
    }
    for i in 0..<10 {
      assert_eq(tick(i, sample), -1)
    }
    assert_eq(tick(10, sample), expect)
    // A 300 ms increase still leaves over 80 kbps after voice. It must
    // stop this smaller probe before the general RTT doubling threshold.
    let queued = { ..path, rtt_ms: 1200L, cwnd_bytes: 26_000L, }
    assert_eq(tick(11, queued), -1)
  }
  check(path, 0)
  check(
    { ..path, rtt_ms: 600L, cwnd_bytes: 13_000L, in_flight_bytes: 2000L, },
    0,
  )
  check(
    { ..path, rtt_ms: 599L, cwnd_bytes: 13_000L, in_flight_bytes: 2000L, },
    -1,
  )
  // The two window sizes leave 80,001 and 79,993 bps after audio.
  check({ ..path, cwnd_bytes: 19_059L, }, 0)
  check({ ..path, cwnd_bytes: 19_058L, }, -1)
  check({ ..path, in_flight_bytes: 4_951L, }, -1)
  check({ ..path, jwt_rate_cap_bps: 563_999L, }, -1)
  check({ ..path, pto_count: 1, }, -1)
  check({ ..path, pacing_rate_bps: 70_000L, }, -1)
}

///|
test "a temporary RTT rise cannot qualify a shorter path for a smaller camera budget" {
  let (video, sparse) = long_rtt_pair()
  let bwe = @sfu.PeerBandwidthAllocator::new()
  for i in 0..<12 {
    // The current RTT and remaining window qualify for a whole second,
    // but the recent floor is still below 600 ms.
    let sample = {
      ..sparse,
      rtt_ms: if i == 0 {
        500L
      } else {
        680L
      },
      cwnd_bytes: if i == 0 {
        11_000L
      } else {
        15_000L
      },
      in_flight_bytes: 2_000L,
    }
    let grant = bwe.allocate(
        sample,
        64_000L,
        [video],
        i.to_uint64() * 100UL,
        probe_idle_base=true,
      )[0]
    assert_eq(grant.layer_index, -1)
  }
}
