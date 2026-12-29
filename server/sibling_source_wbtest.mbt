///|
async test "local namespace owners compete with sibling probes and release their waiters on either response" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let tr = repair_test_track
  for found in [true, false] {
    let rt = fetch_test_worker(b'\x00')
    let ctx = new_mirror_ctx()
    let source = RepairTestPeer::new(rt.relay, cert)
    let owner = source.pc.peer_id
    rt.peer_to_cid[owner] = source.sess.cid
    rt.conns[source.sess.cid] = source.pc
    rt.sess_refs[source.sess.cid] = source.sess
    assert_true(rt.relay.publish_namespace(owner, tr.track_ns, _ => ()))
    let pending = fresh_sibling_candidates()
    let req = rt.alloc_loop_sub_req()
    assert_true(rt.needs_sibling_subscription(tr))
    @async.with_timeout(5000, () => {
      @async.with_task_group(group => {
        group.spawn_bg(() => {
          while source.pc.upstream_pulls.is_empty() {
            @async.sleep(1)
          }
          let sid = source.pc.upstream_pulls[0].srv_bsid
          assert_true(
            source.control_replies(sid, 50000L) is [Subscribe(track~, ..)] &&
            track == tr,
          )
          let answer : @wire.ControlMsg = if found {
            SubscribeOk(track_alias=8UL, params=[], track_properties=[])
          } else {
            RequestError(
              error_code=@wire.req_err_does_not_exist,
              retry_interval_ms=0UL,
              reason=b"missing",
              details=[],
            )
          }
          ignore(
            source.exchange_control(rt.relay, sid, answer, 60000L, fin=!found),
          )
        })
        // An unavailable sibling must not suppress a local response.
        rt.select_sibling_source(ctx, pending, b'\x01', 51U, tr, req)
      })
    })
    assert_eq(pending.local_ready, found)
    assert_eq(pending.authoritative, !found)
    assert_true(pending.selected is None)
    assert_eq(rt.relay.is_publisher_bound(tr), found)
    assert_true(source.pc.upstream_pulls.is_empty())
    assert_true(rt.selecting_sources.is_empty())
    rt.release_sibling_subscription(req, 70000L)
    assert_false(rt.relay.is_publisher_bound(tr))
    assert_true(rt.relay.find_track(tr) is None)
  }
}

///|
async test "sibling miss waits for actual mesh publication and terminates promptly on shutdown" {
  let tr = repair_test_track
  let key = @relay.encode_track_key(tr)
  for action in ["absent", "bind", "stop"] {
    let rt = fetch_test_worker(b'\x01')
    let ctx = new_mirror_ctx()
    let req = rt.alloc_loop_sub_req()
    if action != "absent" {
      rt.active_l3_pulls[key] = {
        track: tr,
        origin_node: 9,
        opened_ms: 0UL,
        candidates: [],
        next_cand_idx: 0,
        saw_frame: false,
      }
    }
    @async.with_task_group(group => {
      let resolving = group.spawn(() => {
        rt.establish_sibling_subscription(ctx, tr, req)
      })
      if action != "absent" {
        @async.sleep(15)
        assert_true(resolving.try_wait() is None)
        if action == "bind" {
          ignore(
            rt.relay.register_publisher(rt.loop_pub_peer, tr, 1UL).unwrap(),
          )
        } else {
          rt.stop()
        }
      }
      let reply = resolving.wait()
      match action {
        "bind" => assert_true(reply is Ok(_))
        "stop" => assert_eq(reply, Err(@wire.req_err_timeout))
        _ => assert_eq(reply, Err(@wire.req_err_does_not_exist))
      }
    })
    rt.release_sibling_subscription(req, ctx.clock.now_us())
  }
  assert_eq(
    sibling_refusal(@wire.req_err_unsupported_extension),
    @wire.req_err_internal_error,
  )
}

///|
async test "a direct publication supersedes a silent remote probe and preserves the local publisher" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let tr = repair_test_track
  let slot = b'\x01'
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  rt.register_sibling_loop(slot, listener.addr.to_string())
  let origin = rt.relay.add_peer().unwrap()
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        ignore(accept_candidate_request(rt, tcp, slot))
        ignore(rt.relay.register_publisher(origin, tr, 0UL).unwrap())
        rt.new_subscription_source(tr.track_ns)
        assert_true(tcp.read_some() is None)
      })
      rt.pull_track_from_sibling(ctx, slot, 51U, tr)
    })
  })
  assert_true(rt.relay.is_publisher_bound(tr))
  assert_false(rt.needs_sibling_subscription(tr))
  assert_true(rt.active_l2_pulls.is_empty())
  assert_true(rt.selecting_sources.is_empty())
}

///|
async test "unavailable sibling sources leave neither a subscription nor a pending selection" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let tr = repair_test_track
  let slot = b'\x01'
  let (slot_id, _) = rt.loop_pulls.acquire(tr, slot).unwrap()
  rt.pull_track_from_sibling(ctx, slot, slot_id, tr)
  assert_false(rt.loop_pulls.has_track(tr))
  assert_true(rt.relay.find_track(tr) is None)
  let invalid = { ..tr, name: b"", }
  let candidates = fresh_sibling_candidates()
  rt.select_sibling_source(
    ctx,
    candidates,
    slot,
    51U,
    invalid,
    rt.alloc_loop_sub_req(),
  )
  assert_true(candidates.selected is None)
  assert_eq(candidates.error, @wire.req_err_internal_error)
  assert_true(rt.selecting_sources.is_empty())
}
