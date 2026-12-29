///|
async fn QmuxTestSocket::open(
  self : QmuxTestSocket,
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  group : @async.TaskGroup[Unit],
) -> ActiveWsPeer {
  let previous = rt.ws_peers.keys().to_array()
  group.spawn_bg(no_wait=true, () => {
    handle_ws_qmux_session_core(rt, ctx, self.adapter())
  })
  self.expect_setup()
  for _ in 0..<500 {
    for pid, active in rt.ws_peers {
      if !previous.contains(pid) && active.moqt.state() == Established {
        return active
      }
    }
    @async.sleep(1)
  }
  fail("QMUX setup did not finish")
}

///|
async fn QmuxTestSocket::finish(self : QmuxTestSocket) -> Unit {
  if self.closed == 0 {
    self.send(Close(code=0UL, reason=b""))
    for _ in 0..<500 {
      if self.closed > 0 {
        break
      }
      @async.sleep(1)
    }
  }
  assert_eq(self.closed, 1)
}

///|
async test "QMUX hands pending subscriptions to a new owner after timeout, refusal or disconnect" {
  let track = repair_test_track
  for mode in ["timeout", "silent", "refused", "disconnected"] {
    let rt = fetch_test_worker(b'\x00')
    let ctx = new_mirror_ctx()
    let owner = QmuxTestSocket::new()
    let viewer = QmuxTestSocket::new()
    let next = QmuxTestSocket::new()
    @async.with_task_group(group => {
      let first = owner.open(rt, ctx, group)
      let announce = @wire.PublishNamespace(
        request_id=0UL,
        prefix=track.track_ns,
        params=[],
      )
      owner.request(announce)
      assert_true(owner.response() is RequestOk(..))
      let sub = viewer.open(rt, ctx, group)
      viewer.request(Subscribe(request_id=0UL, track~, params=[]))
      assert_true(owner.response(sid=1UL) is Subscribe(..))
      let pending = first.upstream_pulls[0]
      if mode == "timeout" {
        first.tick_pulls(rt, pending.deadline_ms.reinterpret_as_int64() * 1000L)
        guard viewer.response() is RequestError(error_code~, ..) else {
          fail("expected timeout")
        }
        assert_eq(error_code, @wire.req_err_timeout)
        assert_true(rt.relay.subscription_track(sub.peer_id, 0UL) is None)
      } else {
        let replacement = next.open(rt, ctx, group)
        next.request(announce)
        assert_true(next.response() is RequestOk(..))
        if mode == "silent" {
          first.tick_pulls(
            rt,
            pending.routes.retry_ms.reinterpret_as_int64() * 1000L,
          )
        } else if mode == "refused" {
          owner.request(
            RequestError(
              error_code=@wire.req_err_unavailable,
              retry_interval_ms=0UL,
              reason=b"busy",
              details=[],
            ),
            sid=1UL,
          )
        } else {
          owner.finish()
        }
        assert_true(next.response(sid=1UL) is Subscribe(..))
        assert_eq(replacement.upstream_pulls.length(), 1)
        assert_eq(
          replacement.upstream_pulls[0].deadline_ms,
          pending.deadline_ms,
        )
        next.request(
          SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
          sid=1UL,
        )
        assert_true(viewer.response() is SubscribeOk(..))
        assert_true(rt.relay.is_publisher_bound(track))
        assert_eq(rt.relay.subscription_track(sub.peer_id, 0UL), Some(track))
        viewer.finish()
        next.finish()
      }
      assert_true(first.upstream_pulls.is_empty())
      viewer.finish()
      owner.finish()
    })
    assert_true(rt.ws_peers.is_empty())
    assert_eq(rt.relay.external_peer_count(), 0)
  }
}

///|
async test "QMUX refuses a full relay without installing session state" {
  let config = { ..@relay.RelayConfig::default(), max_peers: 1, }
  let rt = {
    ..fetch_test_worker(b'\x00'),
    relay: @relay.RelayEngine::new(config~),
  }
  let socket = QmuxTestSocket::new()
  let peer = rt.relay.add_peer().unwrap()
  handle_ws_qmux_session_core(rt, new_mirror_ctx(), socket.adapter())
  assert_eq(socket.close_reason, Some("peer capacity full"))
  assert_true(rt.ws_peers.is_empty())
  assert_eq(socket.closed, 1)
  assert_false(rt.deliver_pull_ok_any(peer, 0UL, 0UL, [], []))
}

///|
async test "QMUX rejects over-budget publications, namespace watches and unresolved FETCH" {
  let config = {
    ..@relay.RelayConfig::default(),
    max_published_tracks_per_peer: 1,
    max_namespaces_per_peer: 1,
  }
  let rt = {
    ..fetch_test_worker(b'\x00'),
    relay: @relay.RelayEngine::new(config~),
  }
  let ctx = new_mirror_ctx()
  let socket = QmuxTestSocket::new()
  let track = repair_test_track
  let missing = { ..track, name: b"missing", }
  @async.with_task_group(group => {
    let peer = socket.open(rt, ctx, group)
    socket.request(
      Publish(request_id=0UL, track~, track_alias=1UL, params=[], track_properties=[]),
    )
    assert_true(socket.response() is RequestOk(..))
    socket.request(
      Publish(request_id=4UL, track=missing, track_alias=2UL, params=[], track_properties=[]),
      sid=4UL,
    )
    assert_true(
      socket.response(sid=4UL) is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_excessive_load,
    )
    assert_eq(peer.published_tracks, [track])
    socket.request(
      Fetch(request_id=8UL, track=missing, params=repair_test_params()),
      sid=8UL,
    )
    assert_true(socket.response(sid=8UL) is RequestError(..))
    socket.request(
      Fetch(request_id=12UL, track~, params=repair_test_params()),
      sid=12UL,
    )
    assert_true(socket.response(sid=12UL) is RequestError(..))
    let ns : @wire.TrackNamespace = { parts: [b"other"], }
    socket.request(
      PublishNamespace(request_id=16UL, prefix=ns, params=[]),
      sid=16UL,
    )
    assert_true(socket.response(sid=16UL) is RequestOk(..))
    socket.request(
      PublishNamespace(request_id=20UL, prefix=track.track_ns, params=[]),
      sid=20UL,
    )
    assert_true(socket.response(sid=20UL) is RequestError(..))
    socket.request(
      SubscribeNamespace(request_id=24UL, prefix=track.track_ns, params=[]),
      sid=24UL,
    )
    assert_true(socket.response(sid=24UL) is RequestError(..))
    assert_eq(peer.published_prefixes, [ns])
    socket.send(StopSending(stream_id=16UL, code=@wire.reset_cancelled))
    socket.finish()
  })
  assert_false(rt.relay.is_publisher_bound(track))
  assert_true(rt.ws_peers.is_empty())
}

///|
async test "QMUX rejects an uncached remote FETCH and an update on a namespace announcement" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let owner = QmuxTestSocket::new()
  let viewer = QmuxTestSocket::new()
  let track = repair_test_track
  @async.with_task_group(group => {
    let publisher = owner.open(rt, ctx, group)
    owner.request(
      PublishNamespace(request_id=0UL, prefix=track.track_ns, params=[]),
    )
    assert_true(owner.response() is RequestOk(..))
    let sub = viewer.open(rt, ctx, group)
    assert_true(rt.relay.has_namespace_publisher(track.track_ns, sub.peer_id))
    viewer.request(Fetch(request_id=0UL, track~, params=repair_test_params()))
    assert_true(
      viewer.response() is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_invalid_range,
    )
    assert_true(publisher.upstream_pulls.is_empty())
    assert_true(rt.relay.find_track(track) is None)
    owner.request(RequestUpdate(request_id=4UL, params=[]))
    assert_true(
      owner.response() is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_not_supported,
    )
    owner.finish()
    assert_false(rt.relay.has_namespace_publisher(track.track_ns, sub.peer_id))
    viewer.finish()
  })
  assert_eq(rt.relay.external_peer_count(), 0)
}

///|
async test "QMUX cancels a pending rendezvous and sends deduplicated external namespace updates" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let socket = QmuxTestSocket::new()
  let track = repair_test_track
  let suffix : @wire.TrackNamespace = { parts: [b"camera"], }
  let remote : @wire.TrackNamespace = {
    parts: track.track_ns.parts + suffix.parts,
  }
  @async.with_task_group(group => {
    let active = socket.open(rt, ctx, group)
    socket.request(
      Subscribe(request_id=0UL, track~, params=[
        { ptype: @wire.param_rendezvous_timeout, value: VarInt(5000UL), },
      ]),
    )
    for _ in 0..<500 {
      if !active.pending_rendezvous.is_empty() {
        break
      }
      @async.sleep(1)
    }
    assert_eq(active.pending_rendezvous.length(), 1)
    assert_true(rt.has_cascade_consumers(track))
    socket.send(ResetStream(stream_id=0UL, code=@wire.reset_cancelled))
    socket.request(
      SubscribeNamespace(request_id=4UL, prefix=track.track_ns, params=[]),
      sid=4UL,
    )
    for _ in 0..<5 {
      if socket.next() is StreamData(stream_id=4UL, data~, ..) &&
        @wire.decode_control_msg(data[:]) is Some((RequestOk(..), _)) {
        break
      }
    }
    assert_true(active.pending_rendezvous.is_empty())
    assert_false(rt.has_cascade_consumers(track))
    for announcement in [true, true, false] {
      (active.ext_ns_fn)(remote, announcement)
    }
    (active.wake_rx_fn)()
    assert_true(
      socket.response(sid=4UL) is Namespace(suffix=ns, ..) && ns == suffix,
    )
    assert_true(
      socket.response(sid=4UL) is NamespaceDone(suffix=ns) && ns == suffix,
    )
    socket.finish()
  })
}
