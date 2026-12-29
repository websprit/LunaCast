///|
fn feed_controller_sample(
  rt : WorkerRuntime,
  source : @relay.PeerId,
  alias_id : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  property : @wire.KeyValuePair,
  now_ms : UInt64,
) -> Unit raise {
  let properties = Buffer()
  @wire.encode_kvps(properties, [property])
  let chunk : @wire.ObjectChunk = {
    delivery: Subgroup,
    track_alias: alias_id,
    request_id: 0UL,
    group_id,
    subgroup_id: 0UL,
    object_id,
    priority: b'\x80',
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: properties.to_bytes()[:],
    payload_len: 1,
    offset: 0,
    data: b"x"[:],
  }
  let mut observed = false
  ignore(
    rt.relay.on_object_chunk(source, chunk, now_ms, on_ingested=(tr, obj) => {
      observed = true
      rt.on_sfu_media_ingested(tr, obj, now_ms.reinterpret_as_int64() * 1000L)
    }),
  )
  assert_true(observed)
}

///|
async test "QUIC and QMUX subscribers cut over together on the next independent video object" {
  let rt = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let primary = session_test_peer(rt)
  let source = rt.relay.add_peer().unwrap()
  let high = repair_test_track
  let low = { ..high, name: b"video-180p-sframe", }
  let low_id = rt.relay
    .register_publisher(source, low, 1UL, kind=Video)
    .unwrap()
  let viewer = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let wp = viewer.open(rt, ctx, group)
    viewer.request(
      Subscribe(request_id=0UL, track=low, params=viewer_auth_params()),
    )
    assert_true(viewer.response() is SubscribeOk(..))
    assert_true(rt.relay.subscribe(primary.peer_id, 4UL, low) is Ok(..))
    primary.req_streams.push((4UL, SubSubscribe(4UL)))
    let name = "source"
    // The missing layer is retained as an upstream consumer during overlap.
    for target in [low, high] {
      for act in wp.switcher.request_switch(name, target, rt.dynacast, 10UL) {
        rt.apply_ws_switch_action(wp, act, 10000L, ctx=Some(ctx))
      }
      assert_true(rt.has_cascade_consumers(target))
      for
        act in primary.switcher.request_switch(name, target, rt.dynacast, 10UL) {
        rt.apply_peer_switch_action(primary, act, 10000L, ctx=Some(ctx))
      }
      rt.sync_peer_switcher_watches(primary)
    }
    let second = ActivePeerConn::new(
      rt.relay.add_peer().unwrap(),
      ws_peers=rt.ws_peers,
      auth=rt.auth,
    )
    ignore(second.switcher.request_switch(name, high, rt.dynacast, 11UL))
    rt.sync_peer_switcher_watches(second)
    second.closed = true
    let high_id = rt.relay
      .register_publisher(source, high, 2UL, kind=Video)
      .unwrap()
    feed_controller_sample(
      rt,
      source,
      2UL,
      1UL,
      0UL,
      BytesPair(9UL, b"\xc0"),
      20UL,
    )
    assert_eq(rt.relay.track_subscriber_count(low_id), 2)
    assert_eq(rt.relay.track_subscriber_count(high_id), 0)
    feed_controller_sample(
      rt,
      source,
      2UL,
      2UL,
      0UL,
      BytesPair(9UL, b"\xe0"),
      40UL,
    )
    assert_eq(rt.relay.track_subscriber_count(low_id), 0)
    assert_eq(rt.relay.track_subscriber_count(high_id), 2)
    assert_eq(rt.relay.subscription_track(primary.peer_id, 4UL), Some(high))
    assert_eq(rt.relay.subscription_track(wp.peer_id, 0UL), Some(high))
    assert_eq(wp.switcher.active_track(name), Some(high))
    assert_eq(primary.switcher.active_track(name), Some(high))
    rt.sync_peer_switcher_watches(second)
    assert_false(rt.switcher_peer_keys.contains(second.peer_id))
    assert_eq(
      rt.switcher_watch_by_name[@relay.encode_track_key(high)].length(),
      1,
    )
    rt.on_sfu_track_unpublished(high, 50UL)
    assert_true(rt.switcher_watch_by_name.is_empty())
    assert_false(wp.switcher.has_pending_switches())
    viewer.finish()
  })
}

///|
async test "speaker priority and budget feedback cover both transports and kick only the named viewer" {
  let rt = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let pc = session_test_peer(rt)
  let source = rt.relay.add_peer().unwrap()
  let video = repair_test_track
  let audio = { ..video, name: b"audio", }
  let stray : @wire.FullTrackName = {
    track_ns: { parts: [b"outside"], },
    name: b"audio",
  }
  let vid = rt.relay.register_publisher(source, video, 1UL, kind=Video).unwrap()
  ignore(rt.relay.register_publisher(source, audio, 2UL, kind=Audio).unwrap())
  ignore(rt.relay.register_publisher(source, stray, 3UL, kind=Audio).unwrap())
  let viewer = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let wp = viewer.open(rt, ctx, group)
    viewer.request(
      Subscribe(request_id=0UL, track=video, params=viewer_auth_params()),
    )
    assert_true(viewer.response() is SubscribeOk(..))
    assert_true(rt.relay.subscribe(pc.peer_id, 4UL, video) is Ok(..))
    pc.req_streams.push((4UL, SubSubscribe(4UL)))
    assert_eq(rt.relay.track_subscriber_count(vid), 2)
    feed_controller_sample(
      rt,
      source,
      3UL,
      1UL,
      0UL,
      IntPair(0x0CUL, 0x85UL),
      1UL,
    )
    assert_true(rt.room_speakers.is_empty())
    for i in 0..<12 {
      feed_controller_sample(
        rt,
        source,
        2UL,
        1UL,
        i.to_uint64(),
        IntPair(0x0CUL, 0x85UL),
        (i + 1).to_uint64() * 20UL,
      )
    }
    rt.room_speakers["test"].bind_participant_video("source", Some(video))
    rt.tick_worker_controllers(ctx, 250000L)
    assert_eq(rt.dominant_speaker("test"), Some("source"))
    assert_eq(rt.peer_last_bwe_bps(pc.peer_id), pc.bwe.last_budget_bps())
    assert_eq(rt.peer_last_bwe_bps(wp.peer_id), wp.bwe.last_budget_bps())
    assert_true(rt.peer_last_bwe_bps(wp.peer_id) > 0L)
    let rev = encode_room_revocation_key("test", "viewer")
    assert_true(rt.has_local_session_for_subject(rev))
    assert_eq(rt.enforce_local_subject_revocation(rev, 1L, 300000L), 0)
    assert_eq(rt.enforce_local_subject_revocation(rev, 2L, 310000L), 1)
    assert_false(rt.has_local_session_for_subject(rev))
    assert_false(pc.closed)
    guard viewer.next() is Close(code~, ..) else {
      fail("viewer did not receive a close")
    }
    assert_eq(code, @wire.err_unauthorized)
    viewer.finish()
    assert_eq(rt.relay.track_subscriber_count(vid), 1)
  })
}

///|
async test "QMUX publisher snapshots preserve the publishing grant and receive upstream keyframe requests" {
  let rt = session_test_worker(b'\x01')
  let owner = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let socket = QmuxTestSocket::new()
  let tr = repair_test_track
  let claims = build_jwt_claims(
    subject="source",
    jti="snapshot",
    root="room/test",
    pub_prefixes=["source"],
    generation=5L,
    exp_sec=@async.now() / 1000L + 3600L,
  )
  let signed = sign_hs256_jwt(claims, b"session-local-test-fixture-32bytes"[:])
  let token = @wire.encode_auth_token(
    UseValue(token_type=0UL, token_value=@cluster.string_to_utf8_bytes(signed)),
  )
  @async.with_task_group(group => {
    let wp = socket.open(rt, ctx, group)
    socket.request(
      Publish(
        request_id=0UL,
        track=tr,
        track_alias=1UL,
        params=[
          { ptype: @wire.param_authorization_token, value: LenBytes(token), },
        ],
        track_properties=[],
      ),
    )
    assert_true(socket.response() is RequestOk(..))
    assert_eq(rt.published_track_caps(wp.peer_id, tr).1, 5L)
    let snapshots = rt.snapshot_local_room_syncs()
    assert_eq(snapshots.length(), 1)
    owner.apply_incoming_room_sync(ctx, b'\x01', snapshots[0][:], 1000000L)
    assert_eq(owner.rooms.participant_generation("test", "source"), Some(5L))
    rt.dispatch_dynacast_action(SeedKeyframe(track=tr, attempt=0), 1005000L)
    assert_true(socket.response() is RequestUpdate(..))
    rt.tick_worker_controllers(ctx, 1100000L)
    socket.finish()
    assert_true(rt.snapshot_local_room_syncs().is_empty())
    assert_eq(rt.published_track_caps(wp.peer_id, tr).1, 1L)
  })
}
