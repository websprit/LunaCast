///|
async test "healthy routes exclude local, orphaned, draining and expired origins and stale epochs" {
  let dir : &@cluster.ClusterDirectory = @cluster.StandaloneDirectory::new(
    local_node=1,
  )
  let node : @cluster.NodeRecord = {
    node_id: 2,
    public_uri: "moqt://localhost:4433",
    mesh_addr: "127.0.0.1:4444",
    worker_count: b'\x02',
    status: Healthy,
    revision: 1UL,
    lease_until_ms: 0UL,
    node_epoch: 10UL,
  }
  let route : @cluster.RouteOrigin = {
    namespace_prefix: { parts: [b"room"], },
    origin_node: 2,
    revision: 1UL,
    lease_until_ms: 0UL,
    origin_epoch: 10UL,
    hop_count: b'\x00',
    hop_path: [2],
    route_cost: 0U,
  }
  for i in 1..<=7 {
    let id = i.to_uint16()
    if id != 3 {
      let status : @cluster.NodeStatus = match id {
        4 => Draining
        5 => Dead
        _ => Healthy
      }
      dir.register_or_renew_node(
        { ..node, node_id: id, status, },
        ttl_ms=if id == 6 { 20UL } else { 50UL },
        now_ms=0UL,
      )
    }
    assert_true(
      dir.publish_route(
        {
          ..route,
          origin_node: id,
          hop_path: [id],
          origin_epoch: if id == 7 {
            11UL
          } else {
            10UL
          },
        },
        ttl_ms=30UL,
        now_ms=0UL,
      ),
    )
  }
  assert_eq(dir.healthy_routes(exclude_node=1, now_ms=20UL), [
    { ..route, lease_until_ms: 30UL, },
  ])
  assert_true(dir.healthy_routes(exclude_node=1, now_ms=30UL).is_empty())
}
