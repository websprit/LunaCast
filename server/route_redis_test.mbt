///|
/// Opt-in integration check. Run with redis-server on PATH and
/// LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
/// Each worker uses its own RedisDirectory, so a late joiner cannot use
/// an origin route that it saw before the lease expired or Redis restarted.
async test "Redis routes survive a full lease and recover after directory restart" {
  if @env.get_env_var("LUNACAST_TEST_REDIS") != Some("1") {
    return
  }
  let probe = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let addr = probe.addr
  let port = addr.port()
  probe.close()
  let endpoint = "redis://127.0.0.1:\{port}"
  let cluster_secret = Bytes::make(32, b'\x99')
  let cert_seed = Bytes::make(32, b'\xC7')
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"redis-lease", b"alice"], },
    name: b"video",
  }
  @async.with_task_group(group => {
    let start_redis = async fn() -> @process.Process {
      let redis = @process.spawn(
        group,
        "redis-server",
        [
          "--bind",
          "127.0.0.1",
          "--port",
          port.to_string(),
          "--save",
          "",
          "--appendonly",
          "no",
          "--dbfilename",
          "lunacast-\{port}.rdb",
          "--loglevel",
          "warning",
        ],
        no_wait=true,
      )
      for _ in 0..<100 {
        @async.sleep(25)
        guard redis.try_wait() is None else {
          fail("redis-server exited at startup")
        }
        if (Some(@socket.Tcp::connect(addr)) catch { _ => None }) is Some(conn) {
          conn.close()
          return redis
        }
      }
      fail("redis-server did not start")
    }
    let start_node = async fn(node_id : UInt16) -> @server.WorkerReadyInfo {
      let cfg = @server.LunaCastConfig::default().with_overrides(
        node_id~,
        listen_udp="127.0.0.1:0",
        mesh_listen_udp="127.0.0.1:0",
        loop_listen_tcp="127.0.0.1:0",
        cluster_kind=RedisDir,
        cluster_endpoints=[endpoint],
        cluster_secret~,
        cert_seed~,
        allow_unauthenticated=true,
        server_mode=Relay,
      )
      let node = @server.WorkerRuntime::new(cfg)
      let mut ready : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => {
        node.run(on_ready=info => ready = Some(info))
      })
      for _ in 0..<200 {
        if ready is Some(info) {
          return info
        }
        @async.sleep(10)
      }
      fail("worker \{node_id} did not become ready")
    }
    let redis = start_redis()
    let origin = start_node(1)
    let publisher = @testkit.MoqtNetClient::connect(
      origin.quic_addr.to_string(),
      origin.cert_der,
    )
    defer publisher.close()
    assert_true(publisher.wait_established(max_steps=120))
    assert_true(publisher.publish_track(track, 1UL))
    for _ in 0..<80 {
      if publisher.pub_ok_count() == 1 {
        break
      }
      publisher.pump_once(wait_ms=10)
    }
    assert_eq(publisher.pub_ok_count(), 1)
    // Mix one continuously streaming publisher with quiet publishers. Every
    // namespace must remain discoverable even when no new object arrives.
    let others : Array[@testkit.MoqtNetClient] = []
    defer (for peer in others {
      peer.close()
    })
    for i in 0..<16 {
      let peer = @testkit.MoqtNetClient::connect(
        origin.quic_addr.to_string(),
        origin.cert_der,
      )
      others.push(peer)
      assert_true(peer.wait_established(max_steps=120))
      for j in 0..<16 {
        let room = @cluster.string_to_utf8_bytes("lease-\{i}-\{j}")
        assert_true(
          peer.publish_track(
            { track_ns: { parts: [b"room", room, b"bob"], }, name: b"video", },
            j.to_uint64(),
          ),
        )
      }
      for _ in 0..<120 {
        if peer.pub_ok_count() == 16 {
          break
        }
        peer.pump_once(wait_ms=10)
      }
      assert_eq(peer.pub_ok_count(), 16)
    }
    let check_routes = async fn() {
      let observer = @cluster.RedisDirectory::new(
        local_node=9,
        endpoint~,
        auth_secret=@cluster.derive_subkey(
          cluster_secret[:],
          b"lunacast-dir-kv-v1"[:],
        ),
      )
      defer observer.close()
      ignore(@cluster.ClusterDirectory::sync(observer, now_ms=1UL))
      assert_eq(
        @cluster.ClusterDirectory::healthy_routes(
          observer,
          exclude_node=9,
          now_ms=1UL,
        ).length(),
        257,
      )
    }
    let mut gid = 0UL
    let edges : Array[@testkit.MoqtNetClient] = []
    defer (for client in edges {
      client.close()
    })
    let stream_for = async fn(duration_ms : Int64) -> Unit {
      let deadline = @async.now() + duration_ms
      while @async.now() < deadline {
        gid += 1UL
        publisher.send_subgroup_object(1UL, gid, 0UL, b""[:], b"live")
        publisher.pump_once(wait_ms=10)
        for peer in others {
          peer.pump_once(wait_ms=1)
        }
        for client in edges {
          client.pump_once(wait_ms=1)
          ignore(client.take_received_objects())
        }
        @async.sleep(200)
      }
    }
    // Each stage adds fresh workers and keeps every previous subscription.
    // Require a distinct post-join marker on all edges, including after restart.
    let expect_fanout = async fn(nodes : Int32, marker : Bytes) -> Unit {
      let added : Array[@server.WorkerReadyInfo] = []
      for id in (edges.length() + 2)..<=nodes {
        added.push(start_node(id.to_uint16()))
      }
      stream_for(600L)
      for edge in added {
        let client = @testkit.MoqtNetClient::connect(
          edge.quic_addr.to_string(),
          edge.cert_der,
        )
        edges.push(client)
        assert_true(client.wait_established(max_steps=120))
        assert_true(client.subscribe_track(track))
      }
      assert_eq(edges.length(), nodes - 1)
      let received = Array::make(edges.length(), false)
      let deadline = @async.now() + 3_000L
      while @async.now() < deadline {
        gid += 1UL
        publisher.send_subgroup_object(1UL, gid, 0UL, b""[:], marker)
        publisher.pump_once(wait_ms=5)
        for i, client in edges {
          client.pump_once(wait_ms=10)
          for obj in client.take_received_objects() {
            if obj.2 == marker {
              received[i] = true
            }
          }
        }
        if !received.contains(false) {
          return
        }
        @async.sleep(25)
      }
      for i, ok in received {
        if !ok {
          fail("node \{i + 2} missed live data in the \{nodes}-node stage")
        }
      }
    }
    // Optional long-run profiles keep publishing on the original connection.
    let duration = match @env.get_env_var("LUNACAST_REDIS_SOAK") {
      None => 12_200L
      Some("30m") => 1_800_000L
      Some("1h") => 3_600_000L
      Some("6h") => 21_600_000L
      Some("24h") => 86_400_000L
      Some(_) => fail("LUNACAST_REDIS_SOAK must be 30m, 1h, 6h or 24h")
    }
    stream_for(duration)
    check_routes()
    expect_fanout(2, b"after-lease")
    redis.cancel()
    ignore(redis.wait())
    stream_for(500L)
    let restarted = start_redis()
    stream_for(4_000L)
    check_routes()
    expect_fanout(3, b"after-restart")
    expect_fanout(5, b"five-nodes")
    check_routes()
    assert_true(restarted.try_wait() is None)
  })
}
