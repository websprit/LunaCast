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
