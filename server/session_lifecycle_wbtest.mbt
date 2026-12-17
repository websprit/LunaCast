///|
fn session_test_worker(
  slot : Byte,
  mode~ : ServerMode = Sfu,
) -> WorkerRuntime raise {
  WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      workers=2,
      worker_slot=slot,
      server_mode=mode,
      auto_room_catalog=true,
      auth_jwt_secret=b"session-local-test-fixture-32bytes",
    ),
  )
}

///|
fn session_test_peer(
  rt : WorkerRuntime,
  is_admin~ : Bool = false,
  recorder~ : Bool = false,
  expiry~ : Int64 = @async.now() / 1000L + 3600L,
) -> ActivePeerConn {
  let pid = rt.relay.add_peer().unwrap()
  let pc = ActivePeerConn::new(pid, ws_peers=rt.ws_peers, auth=rt.auth)
  let c : AuthClaims = {
    subject: "alice",
    jti: "fixture",
    root: "room/test",
    pub_prefixes: ["alice"],
    sub_prefixes: [""],
    generation: 1L,
    max_bitrate_bps: 0L,
    hidden: recorder,
    recorder,
    is_admin,
    can_publish_sources: [],
    exp_sec: Some(expiry),
  }
  ignore(record_grant_in_list(pc.stream_grants, 4UL, c))
  rt.conns[b"peer"] = pc
  rt.peer_to_cid[pid] = b"peer"
  pc
}

///|
test "a full grant list preserves live requests and permits in-place reauthorization" {
  let pc = session_test_peer(session_test_worker(b'\x00'))
  let grants = pc.stream_grants
  let other = { ..latest_grant_claims(grants).unwrap(), subject: "other", }
  for i in 2..<=max_req_streams_per_conn {
    assert_true(record_grant_in_list(grants, i.to_uint64() * 4UL, other))
  }
  let next = (max_req_streams_per_conn + 1).to_uint64() * 4UL
  assert_false(record_grant_in_list(grants, next, other))
  assert_true(list_matches_revoked_subject(grants, "alice", 2L))
  assert_eq(grants.length(), max_req_streams_per_conn)
  assert_true(record_grant_in_list(grants, 8UL, { ..other, generation: 5L, }))
  assert_eq(list_max_gen_for_subject(grants, "other"), 5L)
  remove_grant_from_list(grants, 8UL)
  assert_true(record_grant_in_list(grants, next, other))
  assert_eq(grants.length(), max_req_streams_per_conn)
  assert_true(list_matches_revoked_subject(grants, "alice", 2L))
}

///|
test "JWT expiry uses wall time on both SFU and relay control ticks" {
  let wall = @async.now() / 1000L
  for mode in [Sfu, Relay] {
    let rt = session_test_worker(b'\x00', mode~)
    let pc = session_test_peer(rt, expiry=wall - rt.auth.leeway_sec - 60L)
    assert_true(rt.auth.is_enabled())
    rt.tick_worker_controllers(new_mirror_ctx(), 1_000_000L)
    assert_true(pc.closed)
    let active = session_test_worker(b'\x00', mode~)
    let valid = session_test_peer(active, expiry=wall + 300L)
    active.tick_worker_controllers(new_mirror_ctx(), 1_000_000L)
    assert_false(valid.closed)
    let end = wall + 300L + active.auth.leeway_sec
    assert_false(
      list_has_expired_or_revoked_grant(valid.stream_grants, active.auth, end),
    )
    assert_true(
      list_has_expired_or_revoked_grant(
        valid.stream_grants,
        active.auth,
        end + 1L,
      ),
    )
  }
}

///|
test "nonzero worker publishes control track to the room owner" {
  let src = session_test_worker(b'\x01')
  let dst = session_test_worker(b'\x00')
  let pc = session_test_peer(src, is_admin=true)
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"test", b"alice"], },
    name: b"e2ee-ctrl",
  }
  pc.published_tracks.push(tr)
  pc.req_streams.push((4UL, PubTrack(tr, 1UL)))
  ignore(src.relay.register_publisher(pc.peer_id, tr, 1UL).unwrap())
  src.on_sfu_track_published(pc.peer_id, tr, 1_000_000L)
  assert_eq(
    src.rooms.resolve_participant_tracks("test", "alice", "").length(),
    1,
  )
  let raw = src.pending_room_syncs.try_get().unwrap()
  let ctx = new_mirror_ctx()
  dst.apply_incoming_room_sync(ctx, b'\x01', raw[:], 1_000_000L)
  // A subsequent, unprivileged subscription must not change a publication.
  let other = {
    ..latest_grant_claims(pc.stream_grants).unwrap(),
    is_admin: false,
  }
  assert_true(record_grant_in_list(pc.stream_grants, 8UL, other))
  assert_eq(src.snapshot_local_room_syncs(), [raw])
  let increment = dst.rooms
    .resolve_participant_tracks("test", "alice", "")
    .length()
  for line in src.snapshot_local_room_syncs() {
    dst.apply_incoming_room_sync(ctx, b'\x01', line[:], 2_000_000L)
  }
  assert_eq(
    dst.rooms.resolve_participant_tracks("test", "alice", "").length(),
    1,
  )
  assert_eq(increment, 1)
}

///|
test "room state replay preserves subscription-only recorder" {
  let src = session_test_worker(b'\x01')
  let dst = session_test_worker(b'\x00')
  let pc = session_test_peer(src, recorder=true)
  assert_true(pc.published_tracks.is_empty())
  src.tick_sfu_recorders(1000UL)
  let first = src.pending_room_syncs.try_get().unwrap()
  dst.apply_incoming_room_sync(new_mirror_ctx(), b'\x01', first[:], 1_000_000L)
  assert_true(dst.rooms.has_active_recorder("test"))
  // A later normal request and another recorder subscription on this
  // connection must not erase or duplicate the active recorder.
  let recorder = latest_grant_claims(pc.stream_grants).unwrap()
  assert_true(record_grant_in_list(pc.stream_grants, 8UL, recorder))
  assert_true(
    record_grant_in_list(pc.stream_grants, 12UL, {
      ..recorder,
      subject: "viewer",
      jti: "viewer",
      recorder: false,
    }),
  )
  src.tick_sfu_recorders(1100UL)
  assert_true(src.pending_room_syncs.try_get() is None)
  assert_eq(src.snapshot_local_room_syncs().length(), 1)
  let restarted = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  for line in src.snapshot_local_room_syncs() {
    restarted.apply_incoming_room_sync(ctx, b'\x01', line[:], 2_000_000L)
  }
  src.tick_sfu_recorders(2000UL)
  while src.pending_room_syncs.try_get() is Some(line) {
    restarted.apply_incoming_room_sync(ctx, b'\x01', line[:], 2_000_000L)
  }
  assert_true(restarted.rooms.has_active_recorder("test"))
  for line in src.snapshot_local_room_syncs() {
    restarted.apply_incoming_room_sync(ctx, b'\x01', line[:], 3_000_000L)
  }
  assert_eq(restarted.sibling_recorders.length(), 1)
  ignore(pc.remove_req_stream(4UL))
  src.tick_sfu_recorders(3500UL)
  assert_true(src.pending_room_syncs.try_get() is None)
  ignore(pc.remove_req_stream(8UL))
  src.tick_sfu_recorders(4000UL)
  let left = src.pending_room_syncs.try_get().unwrap()
  restarted.apply_incoming_room_sync(ctx, b'\x01', left[:], 4_000_000L)
  assert_false(restarted.rooms.has_active_recorder("test"))
  assert_true(src.snapshot_local_room_syncs().is_empty())
  assert_true(src.has_local_session_for_subject("viewer"))
  assert_false(src.has_local_session_for_subject("alice"))
  src.auth.revoke_jti("fixture")
  src.sweep_expired_auth_sessions(5_000_000L)
  assert_false(pc.closed)
  src.auth.revoke_jti("viewer")
  src.sweep_expired_auth_sessions(6_000_000L)
  assert_true(pc.closed)
}

///|
/// A local adapter drives the production WS/QMUX loop. Each step waits for the
/// previous outbound acknowledgement. No sockets or wall-clock sleeps needed.
async fn run_ws_retirement() -> (Int32, UInt64?) {
  let rt = session_test_worker(b'\x00')
  let cli = @session.MoqtSession::new(Client, transport=WebTransport)
  let setup = cli.build_setup()
  let claims = build_jwt_claims(
    subject="viewer",
    jti="local-ws-check",
    root="room/test",
    sub_prefixes=["*"],
    generation=1L,
    exp_sec=@async.now() / 1000L + 60L,
  )
  let token = @cluster.string_to_utf8_bytes(
    sign_hs256_jwt(claims, b"session-local-test-fixture-32bytes"[:]),
  )
  let auth = @wire.encode_auth_token(
    UseValue(token_type=0UL, token_value=token),
  )
  let req = @wire.encode_control_msg(
    SubscribeNamespace(
      request_id=0UL,
      prefix={ parts: [b"room", b"test", b"alice"], },
      params=[
        { ptype: @wire.param_authorization_token, value: LenBytes(auth), },
      ],
    ),
  )
  let q : @async.Queue[WsRxEvent] = @async.Queue(kind=Blocking(8))
  let feed = fn(frame : QmuxFrame) {
    ignore(q.try_put(Frame(encode_qmux_frame(frame))) catch { _ => false })
  }
  feed(StreamData(stream_id=2UL, fin=false, data=setup))
  let mut observed_open = false
  let mut after = -1
  let mut close_code : UInt64? = None
  let adapter : WsTransportAdapter = {
    recv_ev: () => q.get(),
    send_binary: buf => {
      match decode_qmux_frame(buf) {
        Some(StreamData(stream_id=3UL, ..)) =>
          feed(StreamData(stream_id=0UL, fin=false, data=req))
        Some(StreamData(stream_id=0UL, ..)) => {
          for _, wp in rt.ws_peers {
            observed_open = wp.req_streams.length() == 1 &&
              wp.stream_grants.length() == 1
          }
          feed(ResetStream(stream_id=0UL, code=@wire.reset_cancelled))
        }
        Some(ResetStream(stream_id=0UL, ..)) => {
          for _, wp in rt.ws_peers {
            if wp.req_streams.is_empty() {
              after = wp.stream_grants.length()
            }
          }
          feed(ResetStream(stream_id=2UL, code=@wire.reset_cancelled))
        }
        Some(Close(code~, ..)) => close_code = Some(code)
        _ => ()
      }
      true
    },
    send_close: (_, _) => (),
    ping: () => true,
    close: () => (),
  }
  @async.with_timeout(2000, () => {
    handle_ws_qmux_session_core(rt, new_mirror_ctx(), adapter)
  })
  assert_true(observed_open)
  assert_true(after >= 0)
  (after, close_code)
}

///|
async test "WS request cleanup removes the closed stream grant" {
  let (after, _) = run_ws_retirement()
  assert_eq(after, 0)
}

///|
async test "QMUX forwards the MOQT close reason before teardown" {
  let (_, code) = run_ws_retirement()
  assert_eq(code, Some(@wire.err_closed_control_stream))
}
