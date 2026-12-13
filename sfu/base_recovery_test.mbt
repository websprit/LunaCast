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
