///|
/// Stage C1 SFU Intelligence & Room Governance Verification Tests (Native + Wasm-GC):
/// 1. `ActiveSpeakerObserver`: zero-decryption 31-entry LUT multi-scale LLR + hysteresis + auto video priority
/// 2. `DynacastController`: 0ms wakeup + exponential keyframe seeding + 4s pause debounce + transition holds
/// 3. `PeerBandwidthAllocator`: audio hard reservation + water-filling + 1.2x cushion + 3s->120s backoff
/// 4. `SimulcastSwitcher`: dual-track overlap + IDR & -50ms timestamp alignment gate + timeout rollback
/// 5. `RoomManager`: `msf.CatalogAggregator` virtual track synthesis + `can_publish_sources` +
///    `hidden`/`recorder` + Kick revocation generation + one-way Mute privacy redline

///|
fn mk_tr(ns : Array[Bytes], name : Bytes) -> @wire.FullTrackName {
  { track_ns: { parts: ns, }, name, }
}

///|
fn mk_audio_meta(dbov : Byte, vad : Bool) -> @loc.LocFastMeta {
  let raw_lvl = ((if vad { 0x80 } else { 0 }) | (dbov.to_int() & 0x7F)).to_byte()
  try! @loc.LocFastMeta::build(
    timescale=48_000UL,
    timestamp=0UL,
    audio_level=raw_lvl,
  )
}

///|
fn mk_video_meta(ts_90k : UInt64, independent : Bool) -> @loc.LocFastMeta {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent~,
    discardable=!independent,
    base_layer_sync=independent,
    temporal_id=b'\x00',
  )
  let mark = Bytes::from_array([b0])
  try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=ts_90k,
    marking=mark[:],
  )
}

///|
test "SFU ActiveSpeakerObserver detects dominant speaker via 31-entry LUT and boosts video priority" {
  let obs = @sfu.ActiveSpeakerObserver::new()
  let alice_vid = mk_tr([b"room", b"r1", b"alice"], b"video")
  let bob_vid = mk_tr([b"room", b"r1", b"bob"], b"video")
  obs.bind_participant_video("alice", Some(alice_vid))
  obs.bind_participant_video("bob", Some(bob_vid))

  // Alice speaks continuously for 400ms (-20 dBov) while Bob is silent (-127 dBov).
  let loud_alice = mk_audio_meta(b'\x14', true)
  let silent_bob = mk_audio_meta(b'\x7F', false)
  for step = 0UL; step < 20UL; step = step + 1UL {
    let t = 1_000UL + step * 20UL
    obs.on_audio_meta("alice", loud_alice, t)
    obs.on_audio_meta("bob", silent_bob, t)
  }
  let snap1 = obs.evaluate(1_400UL)
  assert_eq(snap1.dominant, Some("alice"))
  assert_true(snap1.changed)
  assert_eq(snap1.priority_updates.length(), 1)
  assert_eq(snap1.priority_updates[0].video_track, alice_vid)
  assert_eq(snap1.priority_updates[0].priority, b'\x20')

  // Bob bursts louder for 100ms inside the 800ms anti-flicker window -> Alice holds dominant!
  let loud_bob = mk_audio_meta(b'\x0A', true)
  for step = 0UL; step < 5UL; step = step + 1UL {
    obs.on_audio_meta("bob", loud_bob, 1_500UL + step * 20UL)
  }
  let snap_hold = obs.evaluate(1_600UL)
  assert_eq(snap_hold.dominant, Some("alice"))
  assert_false(snap_hold.changed)

  // After >800ms Bob sustains speech while Alice falls silent -> dominant switches cleanly to Bob
  // and demotes Alice's video track back to normal priority!
  for step = 0UL; step < 30UL; step = step + 1UL {
    obs.on_audio_meta("bob", loud_bob, 2_000UL + step * 20UL)
  }
  let snap2 = obs.evaluate(2_600UL)
  assert_eq(snap2.dominant, Some("bob"))
  assert_true(snap2.changed)
  assert_eq(snap2.priority_updates.length(), 2)
  assert_eq(snap2.priority_updates[0].video_track, alice_vid)
  assert_eq(snap2.priority_updates[0].priority, b'\x80')
  assert_eq(snap2.priority_updates[1].video_track, bob_vid)
  assert_eq(snap2.priority_updates[1].priority, b'\x20')
}

///|
test "SFU Dynacast enforces 0ms wakeup, exponential keyframe seeding, 4s pause debounce, and switch holds" {
  let dc = @sfu.DynacastController::new()
  let hd = mk_tr([b"room", b"r1", b"alice"], b"video_hd")
  assert_true(dc.is_paused(hd))

  // 0 -> 1: 0ms immediate ResumeUpstream(NEW_GROUP_REQUEST=0).
  let wake = dc.set_subscriber_count(hd, 1, 1_000UL)
  assert_eq(wake, [ResumeUpstream(track=hd, new_group_request=0UL)])
  assert_false(dc.is_paused(hd))

  // No keyframe yet -> exponential keyframe seeding fires at +200ms (`1200`) then +400ms (`1600`).
  assert_eq(dc.tick(1_200UL), [SeedKeyframe(track=hd, attempt=1)])
  assert_true(dc.tick(1_500UL).is_empty())
  assert_eq(dc.tick(1_600UL), [SeedKeyframe(track=hd, attempt=2)])
  // Keyframe arrives -> seeding stops permanently!
  dc.on_keyframe_observed(hd)
  assert_true(dc.tick(5_000UL).is_empty())

  // 1 -> 0 while switch hold is active: MUST NOT pause even after 10 seconds!
  ignore(dc.acquire_switch_hold(hd, 5_100UL))
  assert_true(dc.set_subscriber_count(hd, 0, 5_200UL).is_empty())
  assert_true(dc.tick(15_000UL).is_empty())
  assert_false(dc.is_paused(hd))

  // Release switch hold -> arms 4,000ms debounce timer; pauses cleanly at +4,000ms!
  assert_true(dc.release_switch_hold(hd, 15_000UL).is_empty())
  assert_true(dc.tick(18_999UL).is_empty())
  assert_eq(dc.tick(19_000UL), [PauseUpstream(track=hd)])
  assert_true(dc.is_paused(hd))

  // Newly published zero-viewer rendition (`on_track_published` with count=0) MUST start unpaused
  // and emit `PauseUpstream` after the 4s debounce even if no viewer ever subscribed!
  let sd = mk_tr([b"room", b"r1", b"alice"], b"video_sd")
  assert_true(dc.on_track_published(sd, 0, 20_000UL).is_empty())
  assert_false(dc.is_paused(sd))
  assert_true(dc.tick(23_999UL).is_empty())
  assert_eq(dc.tick(24_000UL), [PauseUpstream(track=sd)])
  assert_true(dc.is_paused(sd))
}

///|
test "SFU PeerBandwidthAllocator preserves audio, water-fills active speaker first, and prevents ping-pong" {
  let alloc = @sfu.PeerBandwidthAllocator::new()
  let mk_layers = fn(_uid : String) -> Array[@sfu.SimulcastLayer] {
    [
      {
        layer_id: "low",
        track: mk_tr([b"r", b"1"], b"low"),
        bitrate_bps: 200_000L,
        max_tid: b'\x02',
      },
      {
        layer_id: "mid",
        track: mk_tr([b"r", b"1"], b"mid"),
        bitrate_bps: 600_000L,
        max_tid: b'\x02',
      },
      {
        layer_id: "high",
        track: mk_tr([b"r", b"1"], b"high"),
        bitrate_bps: 1_500_000L,
        max_tid: b'\x02',
      },
    ]
  }
  let v_speaker : @sfu.VideoTrackDemand = {
    alt_group: "alice_cam",
    participant_id: "alice",
    is_active_speaker: true,
    is_screen_share: false,
    ui_priority: 1,
    layers: mk_layers("alice"),
  }
  let v_other : @sfu.VideoTrackDemand = {
    alt_group: "bob_cam",
    participant_id: "bob",
    is_active_speaker: false,
    is_screen_share: false,
    ui_priority: 2,
    layers: mk_layers("bob"),
  }
  let videos = [v_speaker, v_other]

  // Abundant bandwidth (4 Mbps * 0.85 = 3.4 Mbps; audio = 100 kbps) -> both reach High (layer 2)!
  let a1 = alloc.allocate(
    @sfu.TransportCongestion::unconstrained(4_000_000L),
    100_000L,
    videos,
    1_000UL,
  )
  assert_eq(a1[0].layer_index, 2)
  assert_eq(a1[1].layer_index, 2)

  // Congestion drops pacing rate to 1.2 Mbps (effective 1.02 Mbps, video = 920 kbps) ->
  // Active speaker gets Mid (600 kbps) while non-speaker drops to Low (200 kbps)!
  let a2 = alloc.allocate(
    @sfu.TransportCongestion::unconstrained(1_200_000L),
    100_000L,
    videos,
    2_000UL,
  )
  assert_eq(a2[0].layer_index, 1)
  assert_eq(a2[1].layer_index, 0)

  // Bandwidth briefly spikes back to 4 Mbps 1s later (`3_000UL`) -> INSIDE 3s exponential backoff,
  // MUST NOT ping-pong back up yet!
  let a3 = alloc.allocate(
    @sfu.TransportCongestion::unconstrained(4_000_000L),
    100_000L,
    videos,
    3_000UL,
  )
  assert_eq(a3[0].layer_index, 1)
  assert_eq(a3[1].layer_index, 0)

  // Once 3s backoff expires (`5_100UL`), both upgrade cleanly back to High!
  let a4 = alloc.allocate(
    @sfu.TransportCongestion::unconstrained(4_000_000L),
    100_000L,
    videos,
    5_100UL,
  )
  assert_eq(a4[0].layer_index, 2)
  assert_eq(a4[1].layer_index, 2)
}

///|
test "SFU SimulcastSwitcher overlaps dual tracks and cuts atomically on IDR within -50ms timestamp skew" {
  let dc = @sfu.DynacastController::new()
  let sw = @sfu.SimulcastSwitcher::new()
  let low = mk_tr([b"room", b"1", b"alice"], b"vid_low")
  let high = mk_tr([b"room", b"1", b"alice"], b"vid_high")

  // Initial attach binds immediately to `low`.
  let init = sw.request_switch("alice_cam", low, dc, 1_000UL)
  assert_eq(init, [
    CommitSwitch(alt_group="alice_cam", old_track=None, new_track=low),
  ])
  // Feed frames on `low` up to t = 1.000s (90_000 ticks @ 90kHz).
  let (fwd_low, _) = sw.on_object_meta(
    "alice_cam",
    low,
    mk_video_meta(90_000UL, true),
    dc,
    1_050UL,
  )
  assert_true(fwd_low)

  // Request upgrade to `high` -> starts overlap AND wakes `high` via Dynacast transition hold!
  let req = sw.request_switch("alice_cam", high, dc, 1_100UL)
  assert_eq(sw.active_track("alice_cam"), Some(low))
  assert_eq(sw.pending_track("alice_cam"), Some(high))
  assert_true(
    req.contains(OverlapSubscribe(alt_group="alice_cam", target_track=high)),
  )

  // 1. Delta (non-IDR) frame on `high` is suppressed!
  let (fwd_delta, acts_delta) = sw.on_object_meta(
    "alice_cam",
    high,
    mk_video_meta(93_000UL, false),
    dc,
    1_120UL,
  )
  assert_false(fwd_delta)
  assert_true(acts_delta.is_empty())

  // 2. Stale IDR on `high` lagging by -100ms (81_000 ticks = 900ms < 1000ms - 50ms) is rejected!
  let (fwd_stale, acts_stale) = sw.on_object_meta(
    "alice_cam",
    high,
    mk_video_meta(81_000UL, true),
    dc,
    1_130UL,
  )
  assert_false(fwd_stale)
  assert_true(acts_stale.is_empty())

  // 3. Qualifying IDR at 970ms (87_300 ticks, skew = -30ms >= -50ms) commits atomic cutover!
  let (fwd_ok, acts_ok) = sw.on_object_meta(
    "alice_cam",
    high,
    mk_video_meta(87_300UL, true),
    dc,
    1_150UL,
  )
  assert_true(fwd_ok)
  assert_eq(sw.active_track("alice_cam"), Some(high))
  assert_eq(sw.pending_track("alice_cam"), None)
  assert_true(
    acts_ok.contains(
      CommitSwitch(alt_group="alice_cam", old_track=Some(low), new_track=high),
    ),
  )
}

///|
test "SFU RoomManager aggregates MSF catalog, enforces capabilities, Kick revocation, and forbids remote Unmute" {
  let rm = @sfu.RoomManager::new()
  // Alice can only publish microphone; Bob is a hidden observer; Rec is a recorder bot.
  let alice_caps : @sfu.ParticipantCapabilities = {
    can_publish_sources: ["microphone"],
    hidden: false,
    recorder: false,
    is_admin: false,
  }
  let hidden_caps : @sfu.ParticipantCapabilities = {
    can_publish_sources: [],
    hidden: true,
    recorder: false,
    is_admin: false,
  }
  let rec_caps : @sfu.ParticipantCapabilities = {
    can_publish_sources: [],
    hidden: true,
    recorder: true,
    is_admin: false,
  }
  assert_true(
    rm.join_participant(
      "demo",
      "alice",
      caps=alice_caps,
      token_generation=3L,
      now_ms=100UL,
    )
    is Ok(_),
  )
  assert_true(
    rm.join_participant("demo", "lurker", caps=hidden_caps, now_ms=110UL)
    is Ok(_),
  )
  assert_true(
    rm.join_participant("demo", "egress-1", caps=rec_caps, now_ms=120UL)
    is Ok(_),
  )
  assert_true(rm.has_active_recorder("demo"))

  // Alice trying to publish camera MUST be rejected by `can_publish_sources=["microphone"]`!
  let cam_tr = try! @msf.MsfTrack::video(
    "alice_cam",
    codec="avc1.42e01e",
    bitrate=1_500_000L,
    framerate=30.0,
    track_ns="room/demo/alice",
    width=1280L,
    height=720L,
  )
  assert_true(
    rm.upsert_participant_tracks("demo", "alice", [cam_tr], 150UL) is Err(_),
  )

  // Alice publishing microphone succeeds and emits aggregated `lunacast/v1/room/demo/catalog`!
  let mic_tr = try! @msf.MsfTrack::audio(
    "alice_mic",
    codec="opus",
    bitrate=48_000L,
    samplerate=48_000L,
    channel_config="2",
    track_ns="room/demo/alice",
  )
  let upd_res = rm.upsert_participant_tracks("demo", "alice", [mic_tr], 200UL)
  guard upd_res is Ok(Some(cat_upd)) else { fail("expected catalog update") }
  assert_eq(
    cat_upd.catalog_track,
    mk_tr([b"lunacast", b"v1", b"room", b"demo"], b"catalog"),
  )
  assert_eq(cat_upd.group_id, 1UL)
  assert_true(cat_upd.delta_json is Some(_))

  // Privacy redline: remote Mute succeeds, remote Unmute MUST be rejected by default!
  assert_true(
    rm.set_track_muted("demo", "alice", "alice_mic", true, 300UL) is Ok(_),
  )
  assert_true(rm.is_track_muted("demo", "alice", "alice_mic"))
  assert_true(
    rm.set_track_muted("demo", "alice", "alice_mic", false, 350UL) is Err(_),
  )
  assert_true(rm.is_track_muted("demo", "alice", "alice_mic"))

  // Admin Kick removes Alice, returns `revoke_below_gen = 4`, and emits catalog removal delta!
  let kick_res = rm.kick_participant("demo", "alice", 400UL)
  guard kick_res is Ok(k) else { fail("expected kick success") }
  assert_eq(k.revoke_below_gen, 4L)
  assert_true(k.catalog_update is Some(_))

  // Verify structured webhooks captured lifecycle + recorder + kick events (hidden lurker omitted).
  let hooks = rm.take_webhooks()
  let types = hooks.map(h => h.event_type)
  assert_true(types.contains("room_started"))
  assert_true(types.contains("participant_joined"))
  assert_true(types.contains("recorder_joined"))
  assert_true(types.contains("track_muted"))
  assert_true(types.contains("participant_kicked"))

  // Batch 3A: ActiveSpeaker first-second slot 0 MUST NOT wrap-count 49 times;
  // Switcher `remove_group` MUST release Dynacast switch holds immediately!
  let obs0 = @sfu.ActiveSpeakerObserver::new()
  let loud_meta = try! @loc.LocFastMeta::build(audio_level=b'\x94') // VAD=1, -20 dBov
  obs0.on_audio_meta("u1", loud_meta, 0UL)
  let snap0 = obs0.evaluate(0UL)
  // Only 1 active 20ms slot at t=0ms -> score MUST stay below multi-window saturation (< 480)!
  assert_eq(snap0.dominant, None)

  let dc2 = @sfu.DynacastController::new()
  let sw2 = @sfu.SimulcastSwitcher::new()
  let l0 = mk_tr([b"room", b"r", b"u"], b"low")
  let l1 = mk_tr([b"room", b"r", b"u"], b"high")
  ignore(dc2.set_subscriber_count(l0, 1, 100UL))
  ignore(sw2.request_switch("cam", l0, dc2, 100UL))
  ignore(sw2.request_switch("cam", l1, dc2, 200UL))
  // Drop subscriber count on `l1` to 0: while overlap is in flight, `l1` is protected by switch hold;
  // once `remove_group` runs and debounce elapses, `l1` MUST pause cleanly!
  ignore(dc2.set_subscriber_count(l0, 0, 250UL))
  ignore(dc2.set_subscriber_count(l1, 0, 250UL))
  ignore(sw2.remove_group("cam", dc2, 300UL))
  let pause_acts = dc2.tick(5_000UL)
  assert_true(pause_acts.contains(PauseUpstream(track=l1)))
}

///|
test "SimulcastSwitcher pruning keeps live groups and aborts stale overlaps in switcher order" {
  let dc = @sfu.DynacastController::new()
  let sw = @sfu.SimulcastSwitcher::new()
  let low = mk_tr([b"room", b"r", b"a"], b"video-180p")
  let high = mk_tr([b"room", b"r", b"a"], b"video-720p")
  for i in 0..<16 {
    ignore(sw.request_switch("g\{i}", low, dc, 10UL))
  }
  for i in [2, 7] {
    ignore(sw.request_switch("g\{i}", high, dc, 20UL))
  }
  let active = ["g8", "g8", "g6", "g5", "g4", "g3", "g1", "g0", "g13", "g11"]
  let aborted : Array[String] = []
  for action in sw.prune_groups_not_in(active, dc, 30UL) {
    if action is @sfu.AbortOverlap(alt_group~, ..) {
      aborted.push(alt_group)
    }
  }
  assert_eq(aborted, ["g2", "g7"])
  assert_eq(sw.group_count(), 9)
  for key in active {
    assert_eq(sw.active_track(key), Some(low))
  }
  ignore(sw.prune_groups_not_in(["g13"], dc, 40UL))
  assert_eq(sw.group_count(), 1)
  assert_eq(sw.active_track("g13"), Some(low))
}

///|
test "SimulcastSwitcher: has_pending_track, watched_tracks, group_count, and on_track_object_meta_each" {
  let dc = @sfu.DynacastController::new()
  let sw = @sfu.SimulcastSwitcher::new()
  let tr_hi = mk_tr([b"room", b"r2", b"u"], b"video-720p")
  let tr_lo = mk_tr([b"room", b"r2", b"u"], b"video-180p")
  assert_eq(sw.group_count(), 0)
  assert_false(sw.has_pending_switches())
  assert_false(sw.has_pending_track(tr_lo))
  assert_true(sw.watched_tracks().is_empty())

  ignore(sw.request_switch("cam", tr_hi, dc, 100UL))
  assert_eq(sw.group_count(), 1)
  assert_eq(sw.watched_tracks(), [tr_hi])
  assert_false(sw.has_pending_switches())
  assert_false(sw.has_pending_track(tr_lo))

  let hi_ts_meta = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=9_000UL,
  )
  sw.update_active_track_ts(tr_hi, hi_ts_meta)

  ignore(sw.request_switch("cam", tr_lo, dc, 200UL))
  assert_true(sw.has_pending_switches())
  assert_true(sw.has_pending_track(tr_lo))
  assert_false(sw.has_pending_track(tr_hi))
  assert_eq(sw.watched_tracks().length(), 2)

  // Non-keyframe delta on `tr_lo` emits zero actions via callback hook.
  let delta_b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=false,
    discardable=true,
    base_layer_sync=false,
    temporal_id=b'\x01',
  )
  let delta_meta = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=18_000UL,
    marking=Bytes::from_array([delta_b0])[:],
  )
  let mut emitted = 0
  assert_false(
    sw.on_track_object_meta_each(
      tr_lo,
      delta_meta,
      dc,
      250UL,
      _ => emitted += 1,
      group_id=1UL,
      object_id=1UL,
    ),
  )
  assert_eq(emitted, 0)
  assert_true(sw.has_pending_track(tr_lo))

  // Clean IDR keyframe triggers CommitSwitch and clears pending track!
  let kf_b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=true,
    discardable=false,
    base_layer_sync=true,
    temporal_id=b'\x00',
  )
  let kf_meta = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=27_000UL,
    marking=Bytes::from_array([kf_b0])[:],
  )
  let mut committed = false
  assert_true(
    sw.on_track_object_meta_each(
      tr_lo,
      kf_meta,
      dc,
      300UL,
      act => {
        if act
          is CommitSwitch(
            alt_group="cam",
            old_track=Some(old_t),
            new_track=new_t,
          ) &&
          old_t == tr_hi &&
          new_t == tr_lo {
          committed = true
        }
      },
      group_id=2UL,
      object_id=0UL,
    ),
  )
  assert_true(committed)
  assert_false(sw.has_pending_switches())
  assert_false(sw.has_pending_track(tr_lo))
  assert_eq(sw.watched_tracks(), [tr_lo])

  ignore(sw.remove_group("cam", dc, 350UL))
  assert_eq(sw.group_count(), 0)
  assert_true(sw.watched_tracks().is_empty())
}

///|
test "SFU RoomManager isolates H.264/H.265 altGroups, preserves monotonic catalog group_id across recreate, and enforces screen/share bounds" {
  let rm = @sfu.RoomManager::new()
  let full_caps : @sfu.ParticipantCapabilities = {
    can_publish_sources: [],
    hidden: false,
    recorder: false,
    is_admin: false,
  }

  ignore(
    rm.auto_register_published_track(
      "hd", "alice", "video-360p", full_caps, 100UL,
    ),
  )
  ignore(
    rm.auto_register_published_track(
      "hd", "alice", "video-1080p", full_caps, 110UL,
    ),
  )
  ignore(
    rm.auto_register_published_track(
      "hd", "alice", "video-360p-h265", full_caps, 115UL,
    ),
  )
  ignore(
    rm.auto_register_published_track(
      "hd", "alice", "video-720p-h265", full_caps, 120UL,
    ),
  )
  let last_upd = rm.auto_register_published_track(
    "hd", "alice", "screen-1080p", full_caps, 130UL,
  )

  // H.264 camera tracks (`altGroup=1`) MUST be isolated from H.265 camera tracks (`altGroup=11`)!
  match rm.resolve_alt_group_layers("hd", "alice", "video-1080p") {
    Some((ag_h264, layers)) => {
      assert_eq(ag_h264, "room/hd/alice#alt1")
      assert_eq(layers.length(), 2)
      assert_eq(layers[0].layer_id, "video-360p")
      assert_eq(layers[1].layer_id, "video-1080p")
    }
    None => fail("expected H.264 camera simulcast altGroup layers")
  }
  match rm.resolve_alt_group_layers("hd", "alice", "video-720p-h265") {
    Some((ag_hevc, layers)) => {
      assert_eq(ag_hevc, "room/hd/alice#alt11")
      assert_eq(layers.length(), 2)
      assert_eq(layers[0].layer_id, "video-360p-h265")
      assert_eq(layers[1].layer_id, "video-720p-h265")
    }
    None => fail("expected H.265 camera simulcast altGroup layers")
  }
  assert_true(
    rm.resolve_alt_group_layers("hd", "alice", "screen-1080p") is None,
  )

  guard last_upd is Some(upd) else { fail("expected catalog publish update") }
  let prev_gid = upd.group_id
  let doc = try! @msf.decode_catalog_bytes(upd.snapshot_json[:])
  guard doc is Independent(cat) else {
    fail("expected independent catalog snapshot")
  }
  let codecs : Map[String, String] = Map([])
  for tr in cat.tracks() {
    if tr.get_string("codec") is Some(c) {
      codecs[tr.name()] = c
    }
  }
  assert_eq(codecs.get("video-360p"), Some("avc1.42001f"))
  assert_eq(codecs.get("video-1080p"), Some("avc1.420028"))
  assert_eq(codecs.get("video-720p-h265"), Some("hev1.1.6.L120.B0"))
  assert_eq(codecs.get("screen-1080p"), Some("avc1.420028"))

  // Empty-room destroy + recreate MUST strictly advance `group_id` above `prev_gid`!
  let leave_upd = rm.remove_participant("hd", "alice", 200UL).unwrap()
  assert_true(leave_upd.group_id > prev_gid)
  let rejoin_upd = rm
    .auto_register_published_track(
      "hd", "alice", "video-720p", full_caps, 250UL,
    )
    .unwrap()
  assert_true(rejoin_upd.group_id > leave_upd.group_id)

  // `can_publish_sources` MUST block `screen`/`share` under `camera` only, and allow `screen` under `screen`!
  let cam_only : @sfu.ParticipantCapabilities = {
    can_publish_sources: ["camera"],
    hidden: false,
    recorder: false,
    is_admin: false,
  }
  assert_true(
    rm.auto_register_published_track(
      "hd", "bob", "screen-1080p", cam_only, 300UL,
    )
    is None,
  )
  assert_true(
    rm.auto_register_published_track("hd", "bob", "desk-share", cam_only, 305UL)
    is None,
  )
  assert_true(
    rm.auto_register_published_track("hd", "bob", "video-720p", cam_only, 310UL)
    is Some(_),
  )

  let screen_only : @sfu.ParticipantCapabilities = {
    can_publish_sources: ["screen"],
    hidden: false,
    recorder: false,
    is_admin: false,
  }
  assert_true(
    rm.auto_register_published_track(
      "hd", "carol", "video-720p", screen_only, 320UL,
    )
    is None,
  )
  assert_true(
    rm.auto_register_published_track(
      "hd", "carol", "screen-1080p", screen_only, 325UL,
    )
    is Some(_),
  )
}

///|
test "SFU RoomManager auto-registers RFC 9605 SFrame tracks with MSF encryptionScheme and isolated altGroup" {
  let rm = @sfu.RoomManager::new()
  let caps = @sfu.ParticipantCapabilities::standard()
  assert_true(@sfu.is_sframe_track_name("video-720p-sframe"))
  assert_true(@sfu.is_sframe_track_name("audio_sframe"))
  assert_false(@sfu.is_sframe_track_name("video-720p"))

  // Register both cleartext and SFrame Simulcast renditions -> altGroups MUST stay isolated (1 vs 101)!
  assert_true(
    rm.auto_register_published_track("e2ee", "alice", "video-720p", caps, 10UL)
    is Some(_),
  )
  assert_true(
    rm.auto_register_published_track(
      "e2ee", "alice", "video-360p-sframe", caps, 20UL,
    )
    is Some(_),
  )
  assert_true(
    rm.auto_register_published_track(
      "e2ee", "alice", "video-720p-sframe", caps, 30UL,
    )
    is Some(_),
  )
  let upd = match
    rm.auto_register_published_track(
      "e2ee", "alice", "audio-sframe", caps, 40UL,
    ) {
    Some(u) => u
    None => fail("expected SFrame audio catalog update")
  }
  let doc = try! @msf.decode_catalog_bytes(upd.snapshot_json[:])
  match doc {
    Independent(cat) => {
      let mut sframe_count = 0
      for tr in cat.tracks() {
        if @sfu.is_sframe_track_name(tr.name()) {
          assert_eq(tr.get_string("encryptionScheme"), Some("sframe"))
          assert_eq(
            tr.get_string("cipherSuite"),
            Some("AES_128_GCM_SHA256_128"),
          )
          sframe_count = sframe_count + 1
        } else {
          assert_eq(tr.get_string("encryptionScheme"), None)
        }
      }
      assert_eq(sframe_count, 3)
    }
    Delta(_) => fail("expected independent snapshot")
  }
  match rm.resolve_alt_group_layers("e2ee", "alice", "video-720p-sframe") {
    Some((ag, layers)) => {
      assert_true(ag.has_suffix("#alt101"))
      assert_eq(layers.length(), 2)
      assert_eq(layers[0].layer_id, "video-360p-sframe")
      assert_eq(layers[1].layer_id, "video-720p-sframe")
    }
    None => fail("expected isolated SFrame altGroup=101 layers")
  }
}

///|
test "PeerBandwidthAllocator: progressive single-track SVC shedding (TID first on pto=1, LID on pto>=2)" {
  let bwe = @sfu.PeerBandwidthAllocator::new()
  let svc_track = mk_tr([b"room", b"demo", b"alice"], b"svc")
  let demand : @sfu.VideoTrackDemand = {
    alt_group: "alice#svc",
    participant_id: "alice",
    is_active_speaker: true,
    is_screen_share: false,
    ui_priority: 10,
    layers: [
      {
        layer_id: "svc-base",
        track: svc_track,
        bitrate_bps: 300_000L,
        max_tid: b'\x02',
      },
    ],
  }
  // Calm -> full TID + uncapped LID (0xFF).
  let r0 = bwe.allocate(
    @sfu.TransportCongestion::unconstrained(1_000_000L),
    0L,
    [demand],
    100UL,
  )
  assert_eq(r0[0].max_tid, b'\x02')
  assert_eq(r0[0].max_lid, b'\xFF')

  // pto_count == 1 -> clips TID to 0 while preserving spatial LID (0xFF).
  let r1 = bwe.allocate(
    { ..@sfu.TransportCongestion::unconstrained(1_000_000L), pto_count: 1, },
    0L,
    [demand],
    200UL,
  )
  assert_eq(r1[0].max_tid, b'\x00')
  assert_eq(r1[0].max_lid, b'\xFF')

  // pto_count >= 2 -> clips BOTH TID=0 and spatial LID=0!
  let r2 = bwe.allocate(
    { ..@sfu.TransportCongestion::unconstrained(1_000_000L), pto_count: 2, },
    0L,
    [demand],
    300UL,
  )
  assert_eq(r2[0].max_tid, b'\x00')
  assert_eq(r2[0].max_lid, b'\x00')

  // Security regression: RoomManager::upsert_participant_tracks MUST reject `trackBaseKey` in public room catalogs!
  let rm = @sfu.RoomManager::new()
  assert_true(rm.join_participant("sec-room", "alice", now_ms=20UL) is Ok(_))
  let leaky_tr = try! @msf.MsfTrack::from_fields(
    Map([
      ("name", Json::string("v-leak")),
      ("packaging", Json::string("loc")),
      ("isLive", Json::boolean(true)),
      ("role", Json::string("video")),
      ("codec", Json::string("avc1.42e01e")),
      ("bitrate", Json::number(800000.0)),
      ("framerate", Json::number(30.0)),
      ("encryptionScheme", Json::string("moq-secure-objects")),
      ("cipherSuite", Json::string("aes-128-gcm-sha256")),
      ("keyId", Json::string("k1")),
      ("trackBaseKey", Json::string("WlpZWlpZWlpZWlpZWlpZWg==")),
    ]),
  )
  assert_true(
    rm.upsert_participant_tracks("sec-room", "alice", [leaky_tr], 30UL)
    is Err(_),
  )
}

///|
test "Stage 7 compliance: sync_recorder_catalog_marker publishes and clears recording-status eventtimeline track" {
  let rm = @sfu.RoomManager::new()
  assert_true(rm.join_participant("rec-room", "alice", now_ms=90UL) is Ok(_))
  let rec_caps : @sfu.ParticipantCapabilities = {
    can_publish_sources: [],
    hidden: true,
    recorder: true,
    is_admin: false,
  }
  assert_true(
    rm.join_participant("rec-room", "bot-1", caps=rec_caps, now_ms=100UL)
    is Ok(_),
  )
  assert_true(rm.has_active_recorder("rec-room"))
  guard rm.sync_recorder_catalog_marker("rec-room", 110UL) is Some(on_upd) else {
    fail("expected catalog update when recorder becomes active")
  }
  // Idempotent second call produces None.
  assert_true(rm.sync_recorder_catalog_marker("rec-room", 120UL) is None)
  let on_doc = try! @msf.decode_catalog_bytes(on_upd.snapshot_json[:])
  guard on_doc is @msf.Independent(on_cat) else {
    fail("expected independent snapshot")
  }
  let mut found_marker = false
  for tr in on_cat.tracks() {
    if tr.name() == "recording-status" &&
      tr.get_string("eventType") == Some("com.lunacast.recording.active.v1") {
      found_marker = true
    }
  }
  assert_true(found_marker)

  // Removing the last recorder clears the marker track cleanly.
  ignore(rm.remove_participant("rec-room", "bot-1", 200UL))
  assert_false(rm.has_active_recorder("rec-room"))
  guard rm.sync_recorder_catalog_marker("rec-room", 210UL) is Some(off_upd) else {
    fail("expected catalog update when last recorder leaves")
  }
  let off_doc = try! @msf.decode_catalog_bytes(off_upd.snapshot_json[:])
  guard off_doc is @msf.Independent(off_cat) else {
    fail("expected independent snapshot")
  }
  assert_eq(off_cat.tracks().length(), 0)
}

///|
test "idle single-track probe cannot exceed flow, recovery or authorization limits" {
  let track = mk_tr([b"room", b"stage7", b"alice"], b"video-720p")
  let base : @sfu.SimulcastLayer = {
    layer_id: "base",
    track,
    bitrate_bps: 150_000L,
    max_tid: b'\x00',
  }
  let demand : @sfu.VideoTrackDemand = {
    alt_group: "alice",
    participant_id: "alice",
    is_active_speaker: false,
    is_screen_share: false,
    ui_priority: 0,
    layers: [
      base,
      { ..base, layer_id: "full", bitrate_bps: 1_200_000L, max_tid: b'\x07', },
    ],
  }
  // Measured after a sparse catalog and one small video frame.
  let idle = @sfu.TransportCongestion::unconstrained(111_995L)
  let bwe = @sfu.PeerBandwidthAllocator::new()
  assert_eq(bwe.allocate(idle, 0L, [demand], 100UL)[0].layer_index, -1)
  assert_eq(bwe.last_budget_bps(), 95_195L)
  assert_eq(
    bwe.allocate(idle, 0L, [demand], 200UL, probe_idle_base=true)[0].layer_index,
    0,
  )
  assert_eq(bwe.last_budget_bps(), 150_000L)
  let probe = fn(
    c : @sfu.TransportCongestion,
    audio : Int64,
    videos : Array[@sfu.VideoTrackDemand],
  ) {
    @sfu.PeerBandwidthAllocator::new().allocate(
      c,
      audio,
      videos,
      100UL,
      probe_idle_base=true,
    )[0].layer_index
  }
  assert_eq(probe({ ..idle, jwt_rate_cap_bps: 150_000L, }, 0L, [demand]), 0)
  for
    c in [
      { ..idle, jwt_rate_cap_bps: 149_999L, },
      { ..idle, in_flight_bytes: 1L, },
      { ..idle, pto_count: 1, },
      { ..idle, cwnd_bytes: 1200L, rtt_ms: 100L, },
    ] {
    assert_eq(probe(c, 0L, [demand]), -1)
  }
  assert_eq(probe(idle, 64_000L, [demand]), -1)
  assert_eq(probe(idle, 0L, [demand, { ..demand, alt_group: "other", }]), -1)
  let other = mk_tr([b"room", b"stage7", b"alice"], b"video-1080p")
  let alternatives = {
    ..demand,
    layers: [base, { ..base, track: other, bitrate_bps: 500_000L, }],
  }
  assert_eq(probe(idle, 0L, [alternatives]), -1)
}
