///|
fn new_mirror_ctx() -> WorkerRunCtx {
  {
    dir: @cluster.StandaloneDirectory::new(local_node=1),
    clock: @driver.MonotonicClock::start(),
    pending_ns_announces: @async.Queue(kind=Blocking(4)),
    pending_ns_withdraws: @async.Queue(kind=Blocking(4)),
    bound_quic_addr: None,
    bound_mesh_addr: None,
    kick_quic_tx: () => (),
  }
}

///|
async test "directory mirror replays to a fresh worker and silently extends its L2 leases" {
  let cfg = LunaCastConfig::default().with_overrides(
    workers=2,
    node_id=1,
    cluster_secret=Bytes::make(32, b'\x55'),
    allow_unauthenticated=true,
  )
  let sender = WorkerRuntime::new(cfg)
  defer sender.close_l2_ctrl_conns()
  let receiver = WorkerRuntime::new(cfg.with_overrides(worker_slot=b'\x01'))
  let source = new_mirror_ctx()
  let mirror = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr.to_string()
  sender.register_sibling_loop(b'\x01', addr)
  let renew = async fn(rev : UInt64) -> Unit {
    source.dir.register_or_renew_node(
      {
        node_id: 2,
        public_uri: "moqt://localhost:4433",
        mesh_addr: "127.0.0.1:4455",
        worker_count: b'\x01',
        status: Healthy,
        revision: rev,
        lease_until_ms: 0UL,
        node_epoch: 1UL,
      },
      ttl_ms=10_000UL,
      now_ms=0UL,
    )
    // This snapshot spans multiple 64 KiB writes on one authenticated stream.
    for i in 0..<40 {
      assert_true(
        source.dir.publish_route(
          {
            namespace_prefix: {
              parts: [b"room", Bytes::make(2048, i.to_byte())],
            },
            origin_node: 2,
            hop_path: [2],
            hop_count: b'\x00',
            revision: rev,
            lease_until_ms: 0UL,
            route_cost: 1U,
            origin_epoch: 1UL,
          },
          ttl_ms=10_000UL,
          now_ms=0UL,
        ),
      )
    }
  }
  let wait_for_revision = async fn(rev : UInt64) -> Unit {
    for _ in 0..<500 {
      let routes = mirror.dir.healthy_routes(exclude_node=1, now_ms=0UL)
      if routes.length() == 40 && routes[39].revision == rev {
        return
      }
      @async.sleep(2)
    }
    fail("timed out waiting for L2 directory snapshot")
  }
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      receiver.run_l2_loop_server(mirror, listener, _ => ())
    })
    renew(1UL)
    ignore(source.dir.sync(now_ms=0UL))
    sender.refresh_route_mirror(source, 0UL, target=addr)
    wait_for_revision(1UL)
    assert_eq(mirror.dir.sync(now_ms=0UL).length(), 41)
    let deadline = mirror.dir.get_node(2, now_ms=0UL).unwrap().lease_until_ms
    @async.sleep(5)
    renew(2UL)
    assert_true(source.dir.sync(now_ms=0UL).is_empty())
    sender.refresh_route_mirror(source, 0UL)
    wait_for_revision(2UL)
    // Query at the old node deadline to test expiry without sleeping 20s.
    assert_true(mirror.dir.sync(now_ms=deadline).is_empty())
    assert_eq(
      mirror.dir.healthy_routes(exclude_node=1, now_ms=deadline).length(),
      40,
    )
    let renewed = mirror.dir.get_node(2, now_ms=deadline).unwrap().lease_until_ms
    assert_true(renewed > deadline)
    assert_eq(mirror.dir.sync(now_ms=renewed).length(), 41)
  })
}
