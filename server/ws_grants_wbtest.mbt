///|
async test "QMUX expiry retires the revoked generation and leaves the replacement peer active" {
  let rt = session_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let pc = session_test_peer(rt)
  let claims = latest_grant_claims(pc.stream_grants).unwrap()
  let old = QmuxTestSocket::new()
  let replacement = QmuxTestSocket::new()
  @async.with_task_group(group => {
    let wp = old.open(rt, ctx, group)
    let next = replacement.open(rt, ctx, group)
    assert_true(latest_grant_claims(wp.stream_grants) is None)
    assert_true(
      record_grant_in_list(wp.stream_grants, 0UL, {
        ..claims,
        generation: 2L,
        jti: "ws-expired",
        exp_sec: Some(1L),
      }),
    )
    assert_true(
      record_grant_in_list(next.stream_grants, 0UL, {
        ..claims,
        generation: 3L,
        jti: "ws-fresh",
      }),
    )
    let key = encode_room_revocation_key("test", claims.subject)
    assert_eq(rt.max_live_generation_for(key), 3L)
    assert_eq(
      rt.max_live_generation_for(
        encode_room_revocation_key("other", claims.subject),
      ),
      0L,
    )
    rt.sweep_expired_auth_sessions(ctx.clock.now_us())
    assert_false(rt.ws_peers.contains(wp.peer_id))
    assert_true(rt.ws_peers.contains(next.peer_id))
    assert_false(pc.closed)
    assert_true(
      old.next() is Close(code~, ..) && code == @wire.err_unauthorized,
    )
    rt.auth.revoke_jti("ws-fresh")
    rt.sweep_expired_auth_sessions(ctx.clock.now_us())
    assert_eq(rt.max_live_generation_for(key), 1L)
    assert_true(
      replacement.next() is Close(code~, ..) && code == @wire.err_unauthorized,
    )
  })
  assert_eq(old.closed, 1)
  assert_eq(replacement.closed, 1)
  assert_true(rt.ws_peers.is_empty())
  assert_true(rt.admission.peers.is_empty())
}

///|
async test "QMUX reports grant exhaustion on the request without evicting another stream" {
  let rt = session_test_worker(b'\x00')
  let pc = session_test_peer(rt)
  let original = latest_grant_claims(pc.stream_grants).unwrap()
  let socket = QmuxTestSocket::new()
  let params = viewer_auth_params()
  let watch = fn(id) {
    @wire.SubscribeNamespace(
      request_id=id,
      prefix=repair_test_track.track_ns,
      params~,
    )
  }
  @async.with_task_group(group => {
    let wp = socket.open(rt, new_mirror_ctx(), group)
    for i in 0..<max_req_streams_per_conn {
      assert_true(
        record_grant_in_list(
          wp.stream_grants,
          8UL + 4UL * i.to_uint64(),
          original,
        ),
      )
    }
    socket.request(watch(0UL))
    guard socket.response() is RequestError(error_code~, ..) else {
      fail("full grant table accepted a new watch")
    }
    assert_eq(error_code, @wire.req_err_excessive_load)
    assert_eq(wp.stream_grants.length(), max_req_streams_per_conn)
    assert_eq(wp.stream_grants[0].stream_id, 8UL)
    remove_grant_from_list(wp.stream_grants, 8UL)
    socket.request(watch(4UL), sid=4UL)
    assert_true(socket.response(sid=4UL) is RequestOk(..))
    assert_eq(latest_grant_claims(wp.stream_grants).unwrap().subject, "viewer")
    socket.finish()
  })
}

///|
test "room role mutes isolate sources, stay bounded and honor explicit unmute" {
  let rt = session_test_worker(b'\x00')
  let camera = { ..repair_test_track, name: b"camera-hd", }
  rt.set_participant_role_muted("", "source", "camera", true)
  assert_true(rt.muted_participant_roles.is_empty())
  for i in 0..<4096 {
    rt.set_participant_role_muted("test", "u\{i}", "camera", true)
  }
  rt.set_participant_role_muted("test", "source", "camera", true)
  assert_eq(rt.muted_participant_roles.length(), 4096)
  assert_true(rt.is_track_role_muted(camera))
  assert_false(rt.is_track_role_muted({ ..camera, name: b"audio", }))
  assert_false(
    rt.is_track_role_muted({ ..camera, track_ns: { parts: [b"live"], }, }),
  )
  assert_true(rt.is_track_role_muted({ ..camera, name: b"\xff", }))
  rt.set_participant_role_muted("test", "source", "camera", false)
  assert_false(rt.is_track_role_muted(camera))
}
