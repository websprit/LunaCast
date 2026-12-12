///|
/// A snapshot is additive, so never refresh a route for a missing, draining,
/// expired or superseded origin. Senders advertise node records before routes.
fn healthy_route_snapshot(
  nodes : Array[NodeRecord],
  routes : Array[RouteOrigin],
  exclude_node : UInt16,
  now_ms : UInt64,
) -> Array[RouteOrigin] {
  let epochs : Map[UInt16, UInt64] = Map([])
  for node in nodes {
    if node.node_id != exclude_node {
      epochs[node.node_id] = node.node_epoch
    }
  }
  let out : Array[RouteOrigin] = []
  for rt in routes {
    if (rt.lease_until_ms == 0UL || rt.lease_until_ms > now_ms) &&
      epochs.get(rt.origin_node) == Some(rt.origin_epoch) {
      out.push(rt)
    }
  }
  out
}

///|
/// Custom directories can enumerate via their existing prefix queries. Keep
/// only exact matches here because an ancestor can match many child queries.
impl ClusterDirectory with fn healthy_routes(self, exclude_node~, now_ms~) {
  let routes : Array[RouteOrigin] = []
  for ns in self.lookup_sub_namespaces({ parts: [], }, exclude_node~, now_ms~) {
    for rt in self.lookup_route_origins(ns, exclude_node~, now_ms~) {
      if rt.namespace_prefix == ns {
        routes.push(rt)
      }
    }
  }
  healthy_route_snapshot(
    self.healthy_nodes(now_ms~),
    routes,
    exclude_node,
    now_ms,
  )
}

///|
/// Built-in directories scan their bounded local mirror once, with no I/O.
fn ClusterStateStore::healthy_routes(
  self : ClusterStateStore,
  exclude_node : UInt16,
  now_ms : UInt64,
) -> Array[RouteOrigin] {
  healthy_route_snapshot(
    self.healthy_nodes(now_ms),
    self.routes,
    exclude_node,
    now_ms,
  )
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn healthy_routes(
  self,
  exclude_node~,
  now_ms~,
) {
  self.store.healthy_routes(exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn healthy_routes(
  self,
  exclude_node~,
  now_ms~,
) {
  self.store.healthy_routes(exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn healthy_routes(
  self,
  exclude_node~,
  now_ms~,
) {
  self.store.healthy_routes(exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for RedisDirectory with fn healthy_routes(
  self,
  exclude_node~,
  now_ms~,
) {
  self.store.healthy_routes(exclude_node, now_ms)
}
