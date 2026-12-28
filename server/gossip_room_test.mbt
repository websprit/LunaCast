///|
/// Two simultaneous publishers must see each other in the actual MSF snapshot
/// before either client knows which remote media tracks to request.
async test "gossip SFUs discover both publishers, pull over L3 and retire only the departing participant" {
  let first = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  let second = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  let a = first.addr.to_string()
  let b = second.addr.to_string()
  first.close()
  second.close()
  let base = @server.LunaCastConfig::default().with_overrides(
    cluster_kind=GossipDir,
    listen_udp="127.0.0.1:0",
    mesh_listen_udp="127.0.0.1:0",
    cluster_secret=Bytes::make(32, b'\x89'),
    cert_seed=Bytes::make(32, b'\x73'),
    auto_room_catalog=true,
    gossip_room_catalog=true,
    allow_unauthenticated=true,
    drain_grace_ms=100,
  )
  let left = @server.WorkerRuntime::new(
    base.with_overrides(node_id=1, gossip_listen_udp=a, cluster_endpoints=[b]),
  )
  let right = @server.WorkerRuntime::new(
    base.with_overrides(node_id=2, gossip_listen_udp=b, cluster_endpoints=[a]),
  )
  let catalog = @msf.room_catalog_track(b"team")
  let sees = fn(rt : @server.WorkerRuntime, uid : String) -> Bool {
    guard rt.relay().latest_cached_object(catalog) is Some((_, _, payload)) else {
      return false
    }
    let json = @cluster.decode_utf8_strict(payload[:]) catch {
      _ => return false
    }
    json.contains("room/team/\{uid}\"")
  }
  @async.with_task_group(group => {
    defer left.stop()
    defer right.stop()
    let mut l : @server.WorkerReadyInfo? = None
    let mut r : @server.WorkerReadyInfo? = None
    group.spawn_bg(no_wait=true, () => left.run(on_ready=i => l = Some(i)))
    group.spawn_bg(no_wait=true, () => right.run(on_ready=i => r = Some(i)))
    let ready = @async.now() + 5000L
    while (l is None || r is None) && @async.now() < ready {
      @async.sleep(5)
    }
    let alice = @testkit.MoqtNetClient::connect(
      l.unwrap().quic_addr.to_string(),
      l.unwrap().cert_der,
    )
    defer alice.close()
    let bob = @testkit.MoqtNetClient::connect(
      r.unwrap().quic_addr.to_string(),
      r.unwrap().cert_der,
    )
    defer bob.close()
    assert_true(alice.wait_established())
    assert_true(bob.wait_established())
    let mic = fn(uid : Bytes) -> @wire.FullTrackName {
      { track_ns: { parts: [b"room", b"team", uid], }, name: b"audio-sframe", }
    }
    let sid = alice.publish_track_with_props(mic(b"alice"), 1UL, []).unwrap()
    assert_true(bob.publish_track(mic(b"bob"), 1UL))
    let discovery = @async.now() + 5000L
    while (
            alice.pub_ok_count() == 0 ||
            bob.pub_ok_count() == 0 ||
            !sees(left, "bob") ||
            !sees(right, "alice")
          ) &&
          @async.now() < discovery {
      alice.pump_once(wait_ms=5)
      bob.pump_once(wait_ms=5)
    }
    assert_eq(alice.pub_ok_count(), 1)
    assert_eq(bob.pub_ok_count(), 1)
    assert_true(sees(left, "alice") && sees(right, "bob"))
    assert_true(sees(left, "bob") && sees(right, "alice"))
    // Discovery alone must not create a media publisher or pull.
    assert_false(left.relay().is_publisher_bound(mic(b"bob")))
    assert_false(right.relay().is_publisher_bound(mic(b"alice")))
    assert_eq(left.active_cascade_pull_count(), 0)
    assert_eq(right.active_cascade_pull_count(), 0)
    assert_true(
      alice.subscribe_track(mic(b"bob"), rendezvous_timeout_ms=3000UL),
    )
    assert_true(
      bob.subscribe_track(mic(b"alice"), rendezvous_timeout_ms=3000UL),
    )
    let establish = @async.now() + 5000L
    while (alice.sub_ok_count() == 0 || bob.sub_ok_count() == 0) &&
          @async.now() < establish {
      alice.pump_once(wait_ms=5)
      bob.pump_once(wait_ms=5)
    }
    assert_eq(alice.sub_ok_count(), 1)
    assert_eq(bob.sub_ok_count(), 1)
    assert_eq(left.active_cascade_pull_count(), 1)
    assert_eq(right.active_cascade_pull_count(), 1)
    assert_eq(left.relay().active_unpaused_subscribers(mic(b"alice")), 1)
    assert_eq(right.relay().active_unpaused_subscribers(mic(b"bob")), 1)
    alice.send_subgroup_object(1UL, 1UL, 0UL, b""[:], b"from-alice"[:])
    bob.send_subgroup_object(1UL, 1UL, 0UL, b""[:], b"from-bob"[:])
    let mut got_a = false
    let mut got_b = false
    let delivery = @async.now() + 3000L
    while (!got_a || !got_b) && @async.now() < delivery {
      alice.pump_once(wait_ms=5)
      bob.pump_once(wait_ms=5)
      for item in alice.take_received_objects() {
        if item.2 == b"from-bob" {
          got_b = true
        }
      }
      for item in bob.take_received_objects() {
        if item.2 == b"from-alice" {
          got_a = true
        }
      }
    }
    assert_true(got_a, msg="Bob did not receive Alice's object over L3")
    assert_true(got_b, msg="Alice did not receive Bob's object over L3")
    assert_true(alice.send_publish_done(sid))
    let retire = @async.now() + 5000L
    while (sees(right, "alice") || sees(left, "alice")) && @async.now() < retire {
      alice.pump_once(wait_ms=5)
      bob.pump_once(wait_ms=5)
    }
    assert_false(sees(right, "alice") || sees(left, "alice"))
    assert_true(sees(left, "bob") && sees(right, "bob"))
  })
}
