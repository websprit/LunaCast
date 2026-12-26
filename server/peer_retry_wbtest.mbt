///|
/// Drive real MOQT request streams against the in-memory QUIC test endpoints.
fn RepairTestPeer::pull_dispatch(
  self : RepairTestPeer,
  relay : @relay.RelayEngine,
  peers : Array[RepairTestPeer],
  ms : UInt64,
  samples : Array[UInt64],
  upstream~ : Array[UInt64] = [],
  ws? : WorkerRuntime,
) -> Unit {
  self.pc.dispatch_moqt_events(
    self.sess,
    1U.to_uint16(),
    relay,
    ms.reinterpret_as_int64() * 1000L,
    ms,
    _ => (),
    (_, _) => (),
    _ => (),
    _ => (),
    _ => false,
    (_, _, _, _) => (),
    p => repair_test_find(peers, p),
    tid => {
      for peer in peers {
        if peer.pc.find_inflight_pull(tid) is Some(sid) {
          return Some((peer.pc, sid))
        }
      }
      None
    },
    on_ws_pull_ok=(peer, sid, alias_id, params, props) => {
      ws is Some(rt) &&
      rt.deliver_pull_ok_any(peer, sid, alias_id, params, props)
    },
    on_ws_pull_err=(peer, sid, code, reason, details) => {
      if ws is Some(rt) {
        rt.deliver_pull_err_any(peer, sid, code, reason, details)
      }
    },
    on_sub_ok_ms=duration => samples.push(duration),
    on_upstream_ok_ms=duration => upstream.push(duration),
  )
}

///|
fn RepairTestPeer::request_live(
  self : RepairTestPeer,
  relay : @relay.RelayEngine,
  peers : Array[RepairTestPeer],
  ms : UInt64,
  samples : Array[UInt64],
) -> Unit raise {
  let raw = @wire.encode_control_msg(
    Subscribe(request_id=0UL, track=repair_test_track, params=[]),
  )
  self.pc.moqt.on_bidi_stream_data(0UL, raw[:], false)
  self.pull_dispatch(relay, peers, ms, samples)
}

///|
test "upstream handoff retains both waiters and records each successful setup once" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for
    mode in [
      "normal", "silent", "disconnected", "cancelled", "timeout", "expired ok", "abandoned",
    ] {
    let relay = @relay.RelayEngine::new()
    let old = RepairTestPeer::new(relay, cert)
    let fresh = RepairTestPeer::new(relay, cert)
    let a = RepairTestPeer::new(relay, cert)
    let b = RepairTestPeer::new(relay, cert)
    let peers = [old, fresh, a, b]
    let samples = []
    let ns = repair_test_track.track_ns
    assert_true(relay.publish_namespace(old.pc.peer_id, ns, _ => ()))
    a.request_live(relay, peers, 40UL, samples)
    b.request_live(relay, peers, 99UL, samples)
    assert_eq(old.pc.upstream_pulls.length(), 1)
    let pending = old.pc.upstream_pulls[0]
    assert_eq(pending.waiters.length(), 2)
    assert_true(samples.is_empty())
    let find = fn(p) { repair_test_find(peers, p) }
    assert_eq(pending.deadline_ms, 2540UL)
    if mode == "expired ok" || mode == "abandoned" {
      if mode == "abandoned" {
        assert_true(relay.unsubscribe(a.pc.peer_id, 0UL))
        assert_true(relay.unsubscribe(b.pc.peer_id, 0UL))
      }
      let reply = @wire.encode_control_msg(
        SubscribeOk(track_alias=5UL, params=[], track_properties=[]),
      )
      let upstream = []
      old.pc.moqt.on_bidi_stream_data(pending.srv_bsid, reply[:], false)
      old.pull_dispatch(
        relay,
        peers,
        if mode == "abandoned" {
          300UL
        } else {
          2540UL
        },
        samples,
        upstream~,
      )
      assert_false(relay.is_publisher_bound(repair_test_track))
      assert_true(samples.is_empty() && upstream.is_empty())
      assert_true(old.pc.upstream_pulls.is_empty())
      assert_true(relay.subscription_track(a.pc.peer_id, 0UL) is None)
      assert_true(relay.subscription_track(b.pc.peer_id, 0UL) is None)
      continue
    }
    if mode == "timeout" {
      old.pc.tick_upstream_pulls(old.sess, relay, 2539000L, find)
      assert_eq(old.pc.upstream_pulls.length(), 1)
      old.pc.tick_upstream_pulls(old.sess, relay, 2540000L, find)
      assert_true(old.pc.upstream_pulls.is_empty())
      assert_true(samples.is_empty())
      assert_true(relay.subscription_track(a.pc.peer_id, 0UL) is None)
      assert_true(relay.subscription_track(b.pc.peer_id, 0UL) is None)
      continue
    }
    let ok = @wire.encode_control_msg(
      SubscribeOk(track_alias=5UL, params=[], track_properties=[]),
    )
    let selected = if mode == "normal" {
      old
    } else {
      assert_true(relay.publish_namespace(fresh.pc.peer_id, ns, _ => ()))
      if mode == "cancelled" {
        assert_true(relay.unsubscribe(a.pc.peer_id, 0UL))
      }
      if mode == "disconnected" {
        old.pc.fail_all_upstream_pulls(relay, 700000L, find)
        ignore(relay.remove_peer(old.pc.peer_id))
      } else {
        old.pc.tick_upstream_pulls(old.sess, relay, 700000L, find)
      }
      assert_true(old.pc.upstream_pulls.is_empty())
      assert_eq(fresh.pc.upstream_pulls.length(), 1)
      assert_eq(fresh.pc.upstream_pulls[0].deadline_ms, pending.deadline_ms)
      if mode != "disconnected" {
        old.pc.moqt.on_bidi_stream_data(pending.srv_bsid, ok[:], false)
        old.pull_dispatch(relay, peers, 750UL, samples)
        assert_false(relay.is_publisher_bound(repair_test_track))
        assert_true(samples.is_empty())
      }
      fresh
    }
    let sid = selected.pc.upstream_pulls[0].srv_bsid
    selected.pc.moqt.on_bidi_stream_data(sid, ok[:], false)
    let upstream = []
    selected.pull_dispatch(relay, peers, 800UL, samples, upstream~)
    assert_true(relay.is_publisher_bound(repair_test_track))
    assert_true(selected.pc.upstream_pulls.is_empty())
    assert_eq(
      samples,
      if mode == "cancelled" {
        [701UL]
      } else {
        [760UL, 701UL]
      },
    )
    selected.pull_dispatch(relay, peers, 900UL, samples, upstream~)
    assert_eq(upstream, [760UL])
    assert_eq(samples.length(), if mode == "cancelled" { 1 } else { 2 })
  }
}

///|
test "a shared pull asks every distinct matching owner and binds the first valid response only once" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for
    (count, scenario) in [
      (1, "last"),
      (2, "last"),
      (5, "last"),
      (6, "last"),
      (6, "first"),
      (6, "all missing"),
      (6, "cancel"),
      (6, "silent"),
      (2, "busy"),
      (2, "unavailable"),
    ] {
    let last = count - 1
    let accept_last = scenario == "last" ||
      scenario == "busy" ||
      scenario == "unavailable"
    let relay = @relay.RelayEngine::new()
    let owners = []
    for _ in 0..<count {
      let owner = RepairTestPeer::new(relay, cert)
      owners.push(owner)
      assert_true(
        relay.publish_namespace(owner.pc.peer_id, repair_test_track.track_ns, _ => {
          ()
        }),
      )
    }
    assert_true(
      relay.publish_namespace(owners[last].pc.peer_id, { parts: [b"room"], }, _ => {
        ()
      }),
    )
    let a = RepairTestPeer::new(relay, cert)
    let b = RepairTestPeer::new(relay, cert)
    let peers = owners + [a, b]
    let samples = []
    a.request_live(relay, peers, 5UL, samples)
    b.request_live(relay, peers, 6UL, samples)
    for owner in owners {
      assert_eq(owner.pc.upstream_pulls.length(), 1)
    }
    let find = fn(p) { repair_test_find(peers, p) }
    if scenario == "cancel" {
      for viewer in [a, b] {
        viewer.pc.moqt.on_stream_reset(0UL)
        viewer.pull_dispatch(relay, peers, 10UL, samples)
      }
    } else if scenario == "silent" {
      owners[0].pc.tick_upstream_pulls(owners[0].sess, relay, 2505000L, find)
    } else {
      for i, owner in owners {
        let good = (i == last && accept_last) || scenario == "first"
        let raw = @wire.encode_control_msg(
          if good {
            SubscribeOk(track_alias=3UL, params=[], track_properties=[])
          } else {
            RequestError(
              error_code=match scenario {
                "busy" => @wire.req_err_excessive_load
                "unavailable" => @wire.req_err_unavailable
                _ => @wire.req_err_does_not_exist
              },
              retry_interval_ms=0UL,
              reason=b"not here",
              details=[],
            )
          },
        )
        owner.pc.moqt.on_bidi_stream_data(1UL, raw[:], !good)
        owner.pull_dispatch(relay, peers, 30UL, samples)
        if !good && i < last {
          assert_true(relay.subscription_track(a.pc.peer_id, 0UL) is Some(_))
        }
      }
    }
    let ok = scenario == "first" || accept_last
    assert_eq(relay.is_publisher_bound(repair_test_track), ok)
    assert_eq(samples, if ok { [25UL, 24UL] } else { [] })
    assert_eq(relay.subscription_track(a.pc.peer_id, 0UL) is Some(_), ok)
    for i, owner in owners {
      assert_true(owner.pc.upstream_pulls.is_empty())
      let won = (i == last && accept_last) || (i == 0 && scenario == "first")
      assert_eq(owner.pc.req_streams.length(), if won { 1 } else { 0 })
    }
  }
}

///|
test "immediate upstream failure falls back but authorization refusal is final" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for scenario in ["credit", "gone", "denied", "untrusted owner"] {
    let relay = @relay.RelayEngine::new()
    let owner = RepairTestPeer::new(
      relay,
      cert,
      credit=if scenario == "credit" { 0UL } else { 16UL },
    )
    let other = RepairTestPeer::new(
      relay,
      cert,
      auth=if scenario == "untrusted owner" {
        session_test_worker(b'\x00').auth
      } else {
        AuthVerifier::new()
      },
    )
    let viewer = RepairTestPeer::new(relay, cert)
    let peers = [owner, other, viewer]
    let samples = []
    let ns = repair_test_track.track_ns
    assert_true(relay.publish_namespace(owner.pc.peer_id, ns, _ => ()))
    assert_true(relay.publish_namespace(other.pc.peer_id, ns, _ => ()))
    viewer.request_live(relay, peers, 20UL, samples)
    if scenario != "credit" {
      let sid = owner.pc.upstream_pulls[0].srv_bsid
      let code = if scenario == "denied" {
        @wire.req_err_unauthorized
      } else {
        @wire.req_err_does_not_exist
      }
      let error = @wire.encode_control_msg(
        RequestError(error_code=code, retry_interval_ms=0UL, reason=b"", details=[]),
      )
      owner.pc.moqt.on_bidi_stream_data(sid, error[:], true)
      owner.pull_dispatch(relay, peers, 30UL, samples)
    }
    assert_true(owner.pc.upstream_pulls.is_empty())
    if scenario == "denied" {
      assert_true(other.pc.upstream_pulls.is_empty())
    } else {
      assert_eq(other.pc.upstream_pulls.length(), 1)
      let id = other.pc.upstream_pulls[0].srv_bsid
      let ok = @wire.encode_control_msg(
        SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
      )
      other.pc.moqt.on_bidi_stream_data(id, ok[:], false)
      other.pull_dispatch(relay, peers, 70UL, samples)
    }
    if scenario == "denied" || scenario == "untrusted owner" {
      assert_true(samples.is_empty())
      assert_false(relay.is_publisher_bound(repair_test_track))
      assert_true(relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
    } else {
      assert_eq(samples, [50UL])
      assert_true(relay.is_publisher_bound(repair_test_track))
    }
  }
}
