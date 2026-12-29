///|
async test "L2 owner announcements return matches over one authenticated channel only to the live generation" {
  let edge = fetch_test_worker(b'\x01')
  let home = fetch_test_worker(b'\x02')
  let ctx = new_mirror_ctx()
  let origin = edge.relay.add_peer().unwrap()
  let sub = edge.relay.add_peer().unwrap()
  let video = repair_test_track
  let audio = { ..video, name: b"audio", }
  for i, tr in [video, audio] {
    ignore(edge.relay.register_publisher(origin, tr, i.to_uint64()).unwrap())
    assert_true(edge.relay.subscribe(sub, i.to_uint64() * 2UL, tr) is Ok(..))
  }
  let old = home.relay.add_peer().unwrap()
  ignore(home.relay.remove_peer(old))
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let owner = RepairTestPeer::new(home.relay, cert)
  let id = owner.pc.peer_id
  assert_eq(id.index(), old.index())
  assert_true(id != old)
  let cid = owner.sess.cid
  home.peer_to_cid[id] = cid
  home.conns[cid] = owner.pc
  home.sess_refs[cid] = owner.sess
  let prefix = video.track_ns
  assert_true(
    owner.exchange_control(
      home.relay,
      0UL,
      PublishNamespace(request_id=0UL, prefix~, params=[]),
      50000L,
    )
    is [RequestOk(..)],
  )
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr.to_string()
  edge.sibling_loops.push((b'\x02', addr))
  let ns = encode_ns_body(prefix).unwrap()
  let slot = id.key.idx.reinterpret_as_uint()
  let old_claim = announcement_body(old, ns)
  let claim = announcement_body(id, ns)
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let rx = group.spawn(() => {
        let (tcp, _) = listener.accept()
        home.handle_l2_loop_conn(ctx, tcp, _ => ())
      })
      defer (for _, conn in edge.l2_ctrl_conns {
        conn.close()
      })
      dispatch_l2_frames(edge, ctx, b'\x02', [
        (loop_op_announce_owner, slot, old_claim),
        (loop_op_announce_owner, slot, claim),
        (loop_op_announce_owner, slot, claim),
      ])
      guard edge.l2_ctrl_conns.remove_and_get(addr) is Some(tcp) else {
        fail("no channel for match replies")
      }
      tcp.close()
      rx.wait()
    })
  })
  assert_eq(owner.pc.upstream_pulls.length(), 2)
  for tr in [audio, video] {
    assert_true(owner.pc.upstream_pulls.any(p => p.track == tr && p.additional))
  }
  let first = owner.control_replies(1UL, 200000L)
  let second = owner.control_replies(5UL, 200000L)
  assert_true(first is [Subscribe(..)] && second is [Subscribe(..)])
  assert_true(owner.control_replies(9UL, 200000L).is_empty())
  for sid in [1UL, 5UL] {
    let answer : @wire.ControlMsg = if sid == 1UL {
      SubscribeOk(track_alias=8UL, params=[], track_properties=[])
    } else {
      RequestError(
        error_code=@wire.req_err_does_not_exist,
        retry_interval_ms=0UL,
        reason=b"no track",
        details=[],
      )
    }
    assert_true(
      owner
      .exchange_control(
        home.relay,
        sid,
        answer,
        210000L + sid.reinterpret_as_int64() * 1000L,
        fin=sid == 5UL,
      )
      .is_empty(),
    )
  }
  assert_true(owner.pc.upstream_pulls.is_empty())
  let endpoint = owner.pc.pull_endpoint(owner.sess, 230000L)
  for track in [audio, video] {
    assert_false(home.relay.is_publisher_bound(track))
    endpoint.request_additional(home.relay, track, 230UL, flush=true)
  }
  assert_true(owner.pc.upstream_pulls.is_empty())
}

///|
test "an additional upstream requires a covering announcement and skips an existing track in either direction" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let owner = RepairTestPeer::new(relay, cert)
  let publisher = relay.add_peer().unwrap()
  let track = repair_test_track
  let endpoint = owner.pc.pull_endpoint(owner.sess, 50000L)
  let ask = fn() { endpoint.request_additional(relay, track, 50UL, flush=true) }
  ask()
  assert_true(owner.pc.upstream_pulls.is_empty())
  owner.pc.req_streams.push((0UL, PubNamespace(track.track_ns)))
  owner.pc.req_streams.push((4UL, PubTrack(track, 5UL)))
  ask()
  assert_true(owner.pc.upstream_pulls.is_empty())
  ignore(owner.pc.req_streams.pop())
  ignore(relay.register_publisher(publisher, track, 3UL).unwrap())
  assert_true(relay.subscribe(owner.pc.peer_id, 8UL, track) is Ok(..))
  owner.pc.req_streams.push((4UL, SubSubscribe(8UL)))
  ask()
  assert_true(owner.pc.upstream_pulls.is_empty())
  assert_true(relay.unsubscribe(owner.pc.peer_id, 8UL))
  ignore(owner.pc.req_streams.pop())
  ask()
  assert_eq(owner.pc.upstream_pulls.length(), 1)
}
