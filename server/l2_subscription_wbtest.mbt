///|
test "shutdown clears pending sibling requests on every publisher without sending resets" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let track = repair_test_track
  for stopping in [false, true] {
    let rt = fetch_test_worker(b'\x00')
    let sources = []
    for cid in [b"first", b"second"] {
      let source = RepairTestPeer::new(rt.relay, cert)
      let publisher = source.pc.peer_id
      rt.peer_to_cid[publisher] = cid
      rt.conns[cid] = source.pc
      rt.sess_refs[cid] = source.sess
      assert_true(
        rt.relay.publish_namespace(publisher, track.track_ns, _ => ()),
      )
      sources.push(source)
    }
    let reply = rt.subscribe_sibling(track, 7UL, 10000L).unwrap().unwrap()
    assert_true(reply.try_get() is None)
    for source in sources {
      assert_eq(source.pc.upstream_pulls.length(), 1)
      assert_eq(source.pc.moqt.open_request_streams(), 1)
    }
    if stopping {
      rt.stop()
    }
    rt.release_sibling_subscription(7UL, 13000L)
    for source in sources {
      assert_true(source.pc.upstream_pulls.is_empty())
      assert_eq(
        source.pc.moqt.open_request_streams(),
        if stopping {
          1
        } else {
          0
        },
      )
    }
    assert_true(rt.relay.find_track(track) is None)
  }
}

///|
fn live_sibling_pull_fixture(
  cert : @driver.ServerCert,
) -> (WorkerRuntime, RepairTestPeer, UInt64) raise {
  let rt = fetch_test_worker(b'\x01')
  let source = RepairTestPeer::new(rt.relay, cert)
  let owner = source.pc.peer_id
  rt.peer_to_cid[owner] = b"source"
  rt.conns[b"source"] = source.pc
  rt.sess_refs[b"source"] = source.sess
  let track = repair_test_track
  assert_true(rt.relay.publish_namespace(owner, track.track_ns, _ => ()))
  let result = rt.subscribe_sibling(track, 8UL, 10000L).unwrap().unwrap()
  let sid = source.pc.upstream_pulls[0].srv_bsid
  let ok = @wire.encode_control_msg(
    SubscribeOk(track_alias=8UL, params=[], track_properties=[]),
  )
  source.pc.moqt.on_bidi_stream_data(sid, ok[:], false)
  source.pull_dispatch(rt.relay, [source], 12UL, [])
  assert_true(result.try_get() is Some(Ok(_)))
  (rt, source, sid)
}

///|
test "node shutdown releases L2 pulls without resetting a draining publisher" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for mode in ["stop", "cancel", "admin"] {
    let stopping = mode != "admin"
    let (rt, source, sid) = live_sibling_pull_fixture(cert)
    let track = repair_test_track
    let before = source.pc.moqt.open_request_streams()
    assert_true(before > 0)
    if mode == "stop" {
      rt.stop()
    }
    ignore(rt.trigger_local_goaway("", 13000L))
    rt.release_sibling_subscription(8UL, 14000L, cancelled=mode == "cancel")
    assert_eq(
      source.pc.moqt.open_request_streams(),
      if stopping {
        before
      } else {
        before - 1
      },
    )
    assert_false(rt.relay.is_publisher_bound(track))
    assert_false(source.pc.req_streams.any(entry => entry.0 == sid))
  }
}

///|
async test "an L2 EOF before owner shutdown must not reset the publisher" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for mode in ["stop after EOF", "cancel after EOF", "EOF", "unsubscribe"] {
    let (owner, source, sid) = live_sibling_pull_fixture(cert)
    let before = source.pc.moqt.open_request_streams()
    let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer listener.close()
    @async.with_timeout(3000, () => {
      @async.with_task_group(group => {
        group.spawn_bg(no_wait=true, () => {
          owner.run_l2_loop_server(new_mirror_ctx(), listener, _ => ())
        })
        let tcp = @socket.Tcp::connect(listener.addr)
        let sink = {
          defer tcp.close()
          assert_eq(
            @cascade.perform_loop_client_handshake(
              tcp,
              b'\x02',
              effective_l2_secret(owner.cfg)[:],
            ),
            b'\x01',
          )
          tcp.write(sibling_request_frame(repair_test_track, 9U, false))
          let (ack, _, _) = @cascade.read_loop_frame(tcp)
          assert_eq(ack.flags, b'\x01')
          // Only the remote viewer now owns the upstream request.
          owner.release_sibling_subscription(8UL, 14000L)
          assert_eq(source.pc.moqt.open_request_streams(), before)
          let key = @relay.encode_track_key(repair_test_track)
          let active = owner.sibling_sinks[key][0]
          assert_true(active.active)
          if mode == "unsubscribe" {
            tcp.write(
              encode_l2_ctrl_frame(@cascade.loop_op_unsub_track, 9U, b""[:]).unwrap(),
            )
          }
          active
        }
        // Wait for the owner to observe the peer's close before signalling
        // the owner. No assumption about how long the TCP handshake takes.
        while sink.active {
          @async.sleep(1)
        }
        if mode == "stop after EOF" {
          owner.stop()
        } else if mode == "cancel after EOF" {
          group.return_immediately(())
        }
        while owner.sibling_sink_count != 0 {
          @async.sleep(1)
        }
      })
    })
    let shutting_down = mode == "stop after EOF" || mode == "cancel after EOF"
    assert_eq(
      source.pc.moqt.open_request_streams(),
      if shutting_down {
        before
      } else {
        before - 1
      },
    )
    assert_eq(owner.sibling_sink_count, 0)
    assert_false(owner.relay.is_publisher_bound(repair_test_track))
    assert_false(source.pc.req_streams.any(entry => entry.0 == sid))
  }
}

///|
test "sibling viewers share the publisher response and release the last upstream alias" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for mode in ["ok", "missing", "disconnect", "timeout", "cancel"] {
    let rt = fetch_test_worker(b'\x00')
    let source = RepairTestPeer::new(rt.relay, cert)
    let publisher = source.pc.peer_id
    rt.peer_to_cid[publisher] = b"source"
    rt.conns[b"source"] = source.pc
    rt.sess_refs[b"source"] = source.sess
    let tr = repair_test_track
    assert_true(rt.relay.publish_namespace(publisher, tr.track_ns, _ => ()))
    let one = rt.subscribe_sibling(tr, 8UL, 10000L).unwrap().unwrap()
    let two = rt.subscribe_sibling(tr, 9UL, 11000L).unwrap().unwrap()
    assert_true(rt.relay.find_track(tr) is Some(_))
    assert_false(rt.relay.is_publisher_bound(tr))
    assert_true(one.try_get() is None && two.try_get() is None)
    assert_eq(source.pc.upstream_pulls.length(), 1)
    let sid = source.pc.upstream_pulls[0].srv_bsid
    let find = fn(peer) { rt.find_conn_by_peer(peer) }
    match mode {
      "cancel" => {
        rt.release_sibling_subscription(8UL, 12000L)
        rt.release_sibling_subscription(9UL, 14000L)
        assert_true(source.pc.upstream_pulls.is_empty())
        assert_false(rt.relay.is_publisher_bound(tr))
        assert_true(rt.relay.find_track(tr) is None)
        continue
      }
      "timeout" =>
        source.pc.tick_upstream_pulls(source.sess, rt.relay, 2600000L, find)
      "disconnect" => source.pc.fail_all_upstream_pulls(rt.relay, 14000L, find)
      _ => {
        let raw = @wire.encode_control_msg(
          if mode == "ok" {
            SubscribeOk(track_alias=8UL, params=[], track_properties=[])
          } else {
            RequestError(
              error_code=@wire.req_err_does_not_exist,
              retry_interval_ms=0UL,
              reason=b"missing",
              details=[],
            )
          },
        )
        source.pc.moqt.on_bidi_stream_data(sid, raw[:], mode == "missing")
        source.pull_dispatch(rt.relay, [source], 18UL, [])
      }
    }
    let a = one.try_get().unwrap()
    let b = two.try_get().unwrap()
    assert_eq(a, b)
    assert_eq(rt.relay.is_publisher_bound(tr), mode == "ok")
    assert_true(source.pc.upstream_pulls.is_empty())
    if mode == "ok" {
      assert_true(a is Ok(_))
      assert_true(rt.needs_sibling_subscription(tr))
      // The explicit sibling sinks own live delivery and cache replays.
      // A second, undrained copy in the control peer would retain payloads.
      let data = { ..repair_test_chunk(), track_alias: 8UL, object_id: 0UL, }
      let mut ingested = 0
      ignore(
        rt.relay.on_object_chunk(publisher, data, 18UL, on_ingested=(_, _) => {
          ingested += 1
        }),
      )
      assert_eq(ingested, 1)
      assert_true(rt.subscribe_sibling(tr, 10UL, 19000L) is Ok(None))
      let stats = rt.relay.peer_stats(rt.loop_sub_peer).unwrap()
      assert_eq(stats.enqueued, 0UL)
      assert_eq(stats.queued_bytes, 0)
      rt.release_sibling_subscription(8UL, 20000L)
      rt.release_sibling_subscription(9UL, 21000L)
      assert_true(rt.relay.is_publisher_bound(tr))
      rt.release_sibling_subscription(10UL, 22000L)
    } else {
      assert_true(a is Err(_))
      if mode == "missing" {
        assert_eq(a, Err(@wire.req_err_does_not_exist))
      }
      if mode == "timeout" {
        assert_eq(a, Err(@wire.req_err_timeout))
      }
    }
    assert_false(rt.relay.is_publisher_bound(tr))
    assert_true(rt.relay.find_track(tr) is None)
  }
}

///|
async test "a sibling stream cannot outlive a retired track after alias reuse" {
  let owner = fetch_test_worker(b'\x01')
  let peer = owner.relay.add_peer().unwrap()
  let track = repair_test_track
  let next = { ..track, name: b"next", }
  assert_true(owner.relay.register_publisher(peer, track, 5UL) is Some(_))
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(3000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        owner.run_l2_loop_server(new_mirror_ctx(), listener, _ => ())
      })
      let tcp = @socket.Tcp::connect(listener.addr)
      defer tcp.close()
      assert_eq(
        @cascade.perform_loop_client_handshake(
          tcp,
          b'\x02',
          effective_l2_secret(owner.cfg)[:],
        ),
        b'\x01',
      )
      tcp.write(sibling_request_frame(track, 9U, false))
      let (ack, _, _) = @cascade.read_loop_frame(tcp)
      assert_eq(ack.flags, b'\x01')
      // A silent live publisher must survive a full idle interval.
      @async.sleep(320)
      assert_eq(owner.sibling_sink_count, 1)
      // The engine unbinds the old alias without a peer PUBLISH_DONE.
      assert_true(owner.relay.register_publisher(peer, next, 5UL) is Some(_))
      assert_true(owner.relay.find_track(track) is None)
      let (done, _, value) = @cascade.read_loop_frame(tcp)
      assert_eq(done.op, loop_op_publish_done)
      assert_eq(done.track_slot, 9U)
      assert_eq(
        @wire.decode_varint(value[:]),
        Some((@wire.pub_done_track_ended, value.length())),
      )
      assert_true(owner.relay.is_publisher_bound(next))
    })
  })
  assert_eq(owner.sibling_sink_count, 0)
}

///|
test "an incoming sibling miss cannot wait on the same pending L2 route" {
  let worker = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let track = repair_test_track
  assert_true(worker.loop_pulls.acquire(track, b'\x01') is Some((_, true)))
  assert_true(worker.handle_sub_miss(ctx, track))
  assert_false(worker.handle_sub_miss(ctx, track, from_sibling=true))
  assert_true(worker.pending_loop_reqs.try_get() is None)
}

///|
test "sibling refusal distinguishes exhausted upstream credit from a missing track" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let tr = repair_test_track
  for mode in ["all busy", "first busy", "second busy", "none busy"] {
    let rt = fetch_test_worker(b'\x00')
    let peers = []
    for (cid, label) in [(b"first", "first busy"), (b"second", "second busy")] {
      let peer = RepairTestPeer::new(
        rt.relay,
        cert,
        credit=if mode == label || mode == "all busy" { 0UL } else { 16UL },
      )
      peers.push(peer)
      let publisher = peer.pc.peer_id
      rt.peer_to_cid[publisher] = cid
      rt.conns[cid] = peer.pc
      rt.sess_refs[cid] = peer.sess
      assert_true(rt.relay.publish_namespace(publisher, tr.track_ns, _ => ()))
    }
    let response = rt.subscribe_sibling(tr, 8UL, 10000L)
    if mode == "all busy" {
      assert_true(response is Err(code) && code == @wire.req_err_excessive_load)
    } else {
      let reply = response.unwrap().unwrap()
      let error = @wire.encode_control_msg(
        RequestError(
          error_code=@wire.req_err_does_not_exist,
          retry_interval_ms=0UL,
          reason=b"absent",
          details=[],
        ),
      )
      for source in peers {
        if source.pc.upstream_pulls.is_empty() {
          continue
        }
        let sid = source.pc.upstream_pulls[0].srv_bsid
        assert_true(reply.try_get() is None)
        source.pc.moqt.on_bidi_stream_data(sid, error[:], true)
        source.pull_dispatch(rt.relay, peers, 18UL, [])
      }
      assert_eq(
        reply.try_get().unwrap(),
        Err(
          if mode == "none busy" {
            @wire.req_err_does_not_exist
          } else {
            @wire.req_err_excessive_load
          },
        ),
      )
    }
    rt.release_sibling_subscription(8UL, 25000L)
    assert_true(rt.relay.find_track(tr) is None)
    for peer in peers {
      assert_true(peer.pc.upstream_pulls.is_empty())
    }
  }
}
