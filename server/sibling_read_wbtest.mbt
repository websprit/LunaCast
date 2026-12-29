///|
async test "QMUX revalidates the subscriber after a sibling cache read and never sends revoked bytes" {
  let track = repair_test_track
  let origin = fetch_test_worker(b'\x01')
  let publisher = origin.relay.add_peer().unwrap()
  ignore(
    origin.relay
    .register_publisher(publisher, track, 3UL, cache_mode=Windowed)
    .unwrap(),
  )
  ignore(origin.relay.on_object_chunk(publisher, repair_test_chunk(), 1UL))
  for revoke in [false, true] {
    let rt = session_test_worker(b'\x00', mode=Relay)
    let ctx = new_mirror_ctx()
    let socket = QmuxTestSocket::new()
    let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer listener.close()
    rt.register_sibling_loop(b'\x01', listener.addr.to_string())
    rt.record_sibling_ns(track.track_ns, b'\x01')
    @async.with_timeout(8000, () => {
      @async.with_task_group(group => {
        let peer = socket.open(rt, ctx, group)
        let rx = group.spawn(() => {
          let (tcp, _) = listener.accept()
          defer tcp.close()
          let sender = @cascade.perform_loop_server_handshake(
            tcp,
            b'\x01',
            effective_l2_secret(rt.cfg)[:],
          )
          assert_eq(sender, b'\x00')
          let (hdr, _, _) = @cascade.read_loop_frame(tcp)
          let req = read_sibling_fetch_control(tcp, hdr.track_slot)
          guard req is Fetch(params~, ..) else { fail("expected FETCH") }
          assert_false(
            params.any(p => p.ptype == @wire.param_authorization_token),
          )
          assert_eq(rt.sibling_fetches.per_peer[peer.peer_id], 1)
          let reply = origin.answer_sibling_fetch(req, 40UL)
          assert_true(reply is Cached(objects=1, ..))
          if revoke {
            rt.auth.revoke_jti("limit-fixture")
          }
          write_sibling_fetch_reply(tcp, reply)
        })
        socket.request(
          Fetch(
            request_id=0UL,
            track~,
            params=viewer_auth_params() + repair_test_params(),
          ),
        )
        rx.wait()
        if revoke {
          let msg = socket.response()
          assert_true(
            msg is RequestError(error_code~, ..) &&
            error_code == @wire.req_err_unauthorized,
          )
          assert_true(socket.outgoing.try_get() is None)
        } else {
          let frames = [socket.next(), socket.next()]
          let mut confirmed = false
          let mut body = false
          for f in frames {
            guard f is StreamData(stream_id~, data~, fin=true) else {
              fail("expected one complete stream")
            }
            if stream_id == 0UL {
              confirmed = @wire.decode_control_msg(data[:])
                is Some((RequestOk(..), _))
            } else {
              assert_eq(stream_id, 7UL)
              assert_true(
                @wire.parse_uni_stream_header(data[:])
                is Some((FetchStream(0UL), _)),
              )
              body = data.has_suffix(b"ciphertext")
            }
          }
          assert_true(confirmed && body)
        }
        assert_eq(rt.sibling_fetches.outbound, 0)
        assert_true(rt.sibling_fetches.per_peer.is_empty())
        socket.finish()
      })
    })
  }
}

///|
async test "QUIC sibling reads reserve credit before yielding, wake live peers and discard cancelled replies" {
  let edge = fetch_test_worker(b'\x00')
  let dst = fetch_test_worker(b'\x01')
  let q = fetch_test_query()
  let peer = edge.relay.add_peer().unwrap()
  let src = dst.relay.add_peer().unwrap()
  ignore(
    dst.relay
    .register_publisher(src, q.track, 3UL, cache_mode=Windowed)
    .unwrap(),
  )
  let req = @wire.ControlMsg::Fetch(
    request_id=q.request_id,
    track=q.track,
    params=q.params,
  )
  assert_true(
    dst.answer_sibling_fetch(req, 1UL) is Refused(code, _) &&
    code == @wire.req_err_not_supported,
  )
  assert_true(
    dst.answer_sibling_fetch(Setup([]), 1UL) is Refused(code, _) &&
    code == @wire.req_err_unauthorized,
  )
  ignore(dst.relay.on_object_chunk(src, repair_test_chunk(), 1UL))
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let slot = dst.cfg.worker_slot
  let mut wakes = 0
  let ctx = { ..new_mirror_ctx(), kick_quic_tx: () => wakes += 1, }
  let answers = []
  let reply = fn(result : FetchReply, _ : Int64) { answers.push(result) }
  @async.with_timeout(8000, () => {
    @async.with_task_group(group => {
      let owner_ctx = new_mirror_ctx()
      group.spawn_bg(no_wait=true, () => {
        listener.run_forever(
          (tcp, _) => dst.handle_l2_loop_conn(owner_ctx, tcp, _ => ()),
          allow_failure=false,
        )
      })
      assert_false(edge.start_sibling_fetch(ctx, group, peer, q, reply))
      edge.register_sibling_loop(slot, listener.addr.to_string())
      edge.record_sibling_ns(q.track.track_ns, slot)
      edge.peer_to_cid[peer] = b"subscriber"
      for _ in 0..<4 {
        assert_true(edge.sibling_fetches.acquire(peer))
      }
      assert_true(edge.start_sibling_fetch(ctx, group, peer, q, reply))
      assert_true(
        answers is [Refused(code, _)] && code == @wire.req_err_excessive_load,
      )
      assert_true(
        edge.fetch_from_siblings(peer, q, [slot]) is Refused(code, _) &&
        code == @wire.req_err_excessive_load,
      )
      assert_eq(wakes, 0)
      for _ in 0..<4 {
        edge.sibling_fetches.release(peer)
      }
      answers.clear()
      assert_true(edge.start_sibling_fetch(ctx, group, peer, q, reply))
      assert_eq(edge.sibling_fetches.outbound, 1)
      while edge.sibling_fetches.outbound > 0 {
        @async.sleep(1)
      }
      assert_eq(wakes, 1)
      assert_true(
        answers is [Cached(objects=1, stream~, ..)] &&
        stream.has_suffix(b"ciphertext"),
      )
      assert_true(edge.start_sibling_fetch(ctx, group, peer, q, reply))
      edge.peer_to_cid.remove(peer)
      while edge.sibling_fetches.outbound > 0 {
        @async.sleep(1)
      }
      assert_eq(wakes, 1)
      assert_eq(answers.length(), 1)
      assert_true(edge.sibling_fetches.per_peer.is_empty())
      let missing = { ..q, track: { ..q.track, name: b"unknown", }, }
      assert_true(
        edge.fetch_from_siblings(peer, missing, [slot]) is Refused(code, _) &&
        code == @wire.req_err_does_not_exist,
      )
      assert_true(
        edge.fetch_from_siblings(peer, missing, [slot, b'\x03'])
        is Refused(code, _) &&
        code == @wire.req_err_unavailable,
      )
      edge.register_sibling_loop(b'\x02', listener.addr.to_string())
      assert_true(
        edge.fetch_from_siblings(peer, q, [b'\x02']) is Refused(code, _) &&
        code == @wire.req_err_unavailable,
      )
      assert_eq(dst.sibling_fetches.inbound, 0)
    })
  })
}
