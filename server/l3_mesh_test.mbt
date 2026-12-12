///|
/// Each origin grants its first downstream subscription track alias zero.
/// The same edge worker must keep both bindings alive, even during teardown.
async test "L3 origins sharing track alias zero stay isolated on one edge worker" {
  let base = @server.LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    mesh_listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    cert_seed=Bytes::make(32, b'\x37'),
    cluster_secret=Bytes::make(32, b'\x42'),
    allow_unauthenticated=true,
    server_mode=Relay,
    drain_grace_ms=50,
  )
  let shared_dir = @cluster.StandaloneDirectory::new(local_node=0)
  let edge = @server.WorkerRuntime::new(base.with_overrides(node_id=1))
  let internal_peers = fn() {
    edge.relay().stats().active_peers - edge.relay().external_peer_count()
  }
  let baseline = internal_peers()
  let tracks : Array[@wire.FullTrackName] = [
    { track_ns: { parts: [b"live", b"east"], }, name: b"data", },
    { track_ns: { parts: [b"live", b"west"], }, name: b"data", },
  ]
  let payloads = [b"east", b"west"]
  @async.with_task_group(group => {
    let start = async fn(
      node : @server.WorkerRuntime,
    ) -> @server.WorkerReadyInfo {
      let mut ready = None
      group.spawn_bg(() => {
        node.run(on_ready=info => ready = Some(info), shared_dir~)
      })
      for _ in 0..<200 {
        if ready is Some(info) {
          return info
        }
        @async.sleep(10)
      }
      fail("mesh worker did not start")
    }
    let edge_info = start(edge)
    defer edge.stop()
    let origins : Array[@server.WorkerRuntime] = []
    let pubs : Array[@testkit.MoqtNetClient] = []
    let subs : Array[@testkit.MoqtNetClient] = []
    defer {
      for peer in pubs {
        peer.close()
      }
      for peer in subs {
        peer.close()
      }
      for node in origins {
        node.stop()
      }
    }
    for i, track in tracks {
      let origin = @server.WorkerRuntime::new(
        base.with_overrides(node_id=(i + 2).to_uint16()),
      )
      origins.push(origin)
      let info = start(origin)
      let publisher = @testkit.MoqtNetClient::connect(
        info.quic_addr.to_string(),
        info.cert_der,
      )
      pubs.push(publisher)
      assert_true(publisher.wait_established())
      assert_true(publisher.publish_track(track, 0UL))
      for _ in 0..<120 {
        if publisher.pub_ok_count() > 0 {
          break
        }
        publisher.pump_once(wait_ms=5)
      }
      assert_eq(publisher.pub_ok_count(), 1)
      let sub = @testkit.MoqtNetClient::connect(
        edge_info.quic_addr.to_string(),
        edge_info.cert_der,
      )
      subs.push(sub)
      assert_true(sub.wait_established())
      assert_true(sub.subscribe_track(track))
      for _ in 0..<150 {
        if sub.sub_ok_count() > 0 {
          break
        }
        publisher.pump_once(wait_ms=2)
        sub.pump_once(wait_ms=8)
      }
      assert_eq(sub.sub_ok_count(), 1)
    }
    for t in tracks {
      assert_true(edge.relay().is_publisher_bound(t))
    }
    for i, p in pubs {
      p.send_subgroup_object(0UL, 1UL, 0UL, b""[:], payloads[i][:])
    }
    let got = [false, false]
    for _ in 0..<150 {
      for p in pubs {
        p.pump_once(wait_ms=2)
      }
      for i, sub in subs {
        sub.pump_once(wait_ms=5)
        for obj in sub.take_received_objects() {
          assert_eq(obj.2, payloads[i])
          got[i] = true
        }
      }
      if got[0] && got[1] {
        break
      }
    }
    assert_true(got[0] && got[1])
    assert_eq(edge.active_cascade_pull_count(), 2)
    assert_eq(internal_peers(), baseline + 2)
  })
  assert_eq(internal_peers(), baseline)
  assert_eq(edge.active_cascade_pull_count(), 0)
  for track in tracks {
    assert_false(edge.relay().is_publisher_bound(track))
  }
}
