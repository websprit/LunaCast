///|
async test "a QMUX subscriber receives the QUIC owner's timeout or disconnect and a single namespace withdrawal" {
  let track = repair_test_track
  let ns = track.track_ns
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for timeout in [true, false] {
    let rt = fetch_test_worker(b'\x00')
    let ctx = new_mirror_ctx()
    let owner = RepairTestPeer::new(rt.relay, cert)
    owner.attach_worker(rt)
    let pc = owner.pc
    let announcement = owner.exchange_control(
      rt.relay,
      0UL,
      PublishNamespace(request_id=0UL, prefix=ns, params=[]),
      50000L,
    )
    assert_true(announcement is [RequestOk(..)])
    rt.notify_local_publish(ctx, ns, owner=pc.peer_id)
    let watch = QmuxTestSocket::new()
    let viewer = QmuxTestSocket::new()
    @async.with_timeout(8000, () => {
      @async.with_task_group(group => {
        ignore(watch.open(rt, ctx, group))
        watch.request(
          SubscribeNamespace(
            request_id=0UL,
            prefix={ parts: [b"room", b"test"], },
            params=[],
          ),
        )
        assert_true(watch.response() is RequestOk(..))
        assert_true(
          watch.response() is Namespace(suffix={ parts: [b"source"], }, ..),
        )
        let ws = viewer.open(rt, ctx, group)
        pc.ws_peers[ws.peer_id] = ws
        viewer.request(Subscribe(request_id=0UL, track~, params=[]))
        while pc.upstream_pulls.is_empty() {
          @async.sleep(1)
        }
        let pull = pc.upstream_pulls[0]
        assert_eq(pull.waiters.length(), 1)
        assert_eq(rt.relay.track_subscriber_count(pull.track_id), 1)
        let end_us = pull.deadline_ms.reinterpret_as_int64() * 1000L
        if timeout {
          pc.tick_upstream_pulls(owner.sess, rt.relay, end_us, p => {
            rt.find_conn_by_peer(p)
          })
          assert_true(pc.upstream_pulls.is_empty())
          assert_true(
            viewer.response() is RequestError(error_code~, ..) &&
            error_code == @wire.req_err_timeout,
          )
        }
        pc.closed = true
        rt.peer_to_cid.remove(pc.peer_id)
        rt.conns.remove(owner.sess.cid)
        rt.sess_refs.remove(owner.sess.cid)
        rt.cleanup_dead_peer(ctx, pc, end_us)
        if !timeout {
          assert_true(
            viewer.response() is RequestError(error_code~, ..) &&
            error_code == @wire.req_err_internal_error,
          )
        }
        assert_true(
          watch.response() is NamespaceDone(suffix={ parts: [b"source"], }),
        )
        assert_true(rt.relay.subscription_track(ws.peer_id, 0UL) is None)
        assert_true(ws.req_streams.is_empty())
        assert_eq(ctx.pending_ns_withdraws.try_get(), Some(ns))
        assert_true(ctx.pending_ns_withdraws.try_get() is None)
        viewer.finish()
        watch.finish()
      })
    })
    assert_eq(rt.relay.external_peer_count(), 0)
  }
}
