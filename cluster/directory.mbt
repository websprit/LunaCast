///|
/// Seam 5: `ClusterDirectory` trait, bounded `ClusterStateStore` delta engine, and zero-hop
/// `StandaloneDirectory` implementation.

///|
pub(open) trait ClusterDirectory {
  async fn register_or_renew_node(
    Self,
    NodeRecord,
    ttl_ms~ : UInt64,
    now_ms~ : UInt64,
  ) -> Unit
  async fn mark_node_draining(Self, UInt16, now_ms~ : UInt64) -> NodeRecord?
  async fn remove_node(Self, UInt16) -> Unit
  async fn publish_route(Self, RouteOrigin, ttl_ms~ : UInt64, now_ms~ : UInt64) -> Bool
  async fn withdraw_route(Self, @wire.TrackNamespace, UInt16) -> Unit
  async fn publish_revocation(
    Self,
    SubjectRevocation,
    ttl_ms~ : UInt64,
    now_ms~ : UInt64,
  ) -> Bool
  async fn publish_track_mute(
    Self,
    TrackMuteRecord,
    ttl_ms~ : UInt64,
    now_ms~ : UInt64,
  ) -> Bool
  async fn sync(Self, now_ms~ : UInt64) -> Array[ClusterDelta]
  fn policy_snapshot_complete(Self) -> Bool = _
  fn healthy_nodes(Self, now_ms~ : UInt64) -> Array[NodeRecord]
  fn healthy_routes(Self, exclude_node~ : UInt16, now_ms~ : UInt64) -> Array[
    RouteOrigin,
  ] = _
  fn get_node(Self, UInt16, now_ms~ : UInt64) -> NodeRecord?
  fn lookup_revocation(Self, String, now_ms~ : UInt64) -> Int64
  fn is_track_muted_in_dir(Self, @wire.FullTrackName, now_ms~ : UInt64) -> Bool
  fn lookup_route_origins(
    Self,
    @wire.TrackNamespace,
    exclude_node~ : UInt16,
    now_ms~ : UInt64,
  ) -> Array[RouteOrigin]
  fn lookup_sub_namespaces(
    Self,
    @wire.TrackNamespace,
    exclude_node~ : UInt16,
    now_ms~ : UInt64,
  ) -> Array[@wire.TrackNamespace]
  fn pick_goaway_uri(
    Self,
    draining_node~ : UInt16,
    session_seed~ : UInt64,
    now_ms~ : UInt64,
  ) -> String?
  fn full_resync_count(Self) -> UInt64
}

///|
/// Remote adapters explicitly attest that their last security scan completed.
impl ClusterDirectory with fn policy_snapshot_complete(_self) {
  false
}

///|
/// Bounded local state mirror shared by all four `ClusterDirectory` adapters.
/// Enforces `max_nodes` and `max_routes`, tracks monotonic revisions & per-node startup epochs
/// (fencing zombie processes), and computes exact `ClusterDelta` diffs across snapshots or gossip.
pub struct ClusterStateStore {
  priv local_node : UInt16
  priv max_nodes : Int32
  priv max_routes : Int32
  priv max_policies : Int32
  priv max_hops : Byte
  priv max_pending_deltas : Int32
  priv nodes : Array[NodeRecord]
  priv routes : Array[RouteOrigin]
  priv revocations : Array[SubjectRevocation]
  priv mutes : Array[TrackMuteRecord]
  priv known_node_epochs : Map[UInt16, UInt64]
  priv pending_deltas : Array[ClusterDelta]
  priv mut deltas_dropped : UInt64
  priv mut replay_policies : Bool
  priv mut next_local_rev : UInt64
}

///|
pub fn ClusterStateStore::new(
  local_node~ : UInt16,
  max_nodes~ : Int32 = default_max_nodes,
  max_routes~ : Int32 = default_max_routes,
  max_policies~ : Int32 = default_max_policies,
  max_hops~ : Byte = default_max_hops,
  max_pending_deltas~ : Int32 = 4_096,
) -> ClusterStateStore {
  {
    local_node,
    max_nodes: if max_nodes < 1 {
      1
    } else {
      max_nodes
    },
    max_routes: if max_routes < 1 {
      1
    } else {
      max_routes
    },
    max_policies: if max_policies < 1 {
      1
    } else {
      max_policies
    },
    max_hops,
    max_pending_deltas: if max_pending_deltas < 16 {
      16
    } else {
      max_pending_deltas
    },
    nodes: [],
    routes: [],
    revocations: [],
    mutes: [],
    known_node_epochs: Map([]),
    pending_deltas: [],
    deltas_dropped: 0UL,
    replay_policies: false,
    next_local_rev: 1UL,
  }
}

///|
/// Return the highest observed startup `node_epoch` for `node_id` (`0UL` if unknown or v1).
pub fn ClusterStateStore::known_node_epoch(
  self : ClusterStateStore,
  node_id : UInt16,
) -> UInt64 {
  self.known_node_epochs.get(node_id).unwrap_or(0UL)
}

///|
fn ClusterStateStore::record_node_epoch(
  self : ClusterStateStore,
  node_id : UInt16,
  epoch : UInt64,
) -> Unit {
  if epoch == 0UL || node_id == 0 {
    return
  }
  if !self.known_node_epochs.contains(node_id) &&
    self.known_node_epochs.length() >= self.max_nodes * 2 {
    self.known_node_epochs.clear()
  }
  self.known_node_epochs[node_id] = epoch
}

///|
fn ClusterStateStore::purge_stale_epoch_routes(
  self : ClusterStateStore,
  origin_node : UInt16,
  min_epoch : UInt64,
) -> Unit {
  let mut r = 0
  while r < self.routes.length() {
    let cur = self.routes[r]
    if cur.origin_node == origin_node && cur.origin_epoch < min_epoch {
      ignore(self.routes.remove(r))
      self.push_delta(
        RouteWithdrawn(
          namespace_prefix=cur.namespace_prefix,
          origin_node=cur.origin_node,
        ),
      )
    } else {
      r += 1
    }
  }
}

///|
fn ClusterStateStore::push_delta(
  self : ClusterStateStore,
  d : ClusterDelta,
) -> Unit {
  if self.pending_deltas.length() >= self.max_pending_deltas {
    self.deltas_dropped += 1UL
    if d is (SubjectRevoked(_) | TrackMuteChanged(_)) {
      self.replay_policies = true
    }
    return
  }
  self.pending_deltas.push(d)
}

///|
/// Monotonic revision allocator seeded by wall-clock millisecond epoch when `now_ms > 0` so
/// restarting a node produces strictly greater revisions than prior incarnations!
pub fn ClusterStateStore::alloc_revision(
  self : ClusterStateStore,
  now_ms~ : UInt64 = 0UL,
) -> UInt64 {
  if now_ms > 0UL {
    let epoch_floor = now_ms << 16
    if self.next_local_rev < epoch_floor {
      self.next_local_rev = epoch_floor
    }
  }
  let r = self.next_local_rev
  self.next_local_rev += 1UL
  r
}

///|
pub fn ClusterStateStore::upsert_node(
  self : ClusterStateStore,
  rec : NodeRecord,
) -> Bool raise ClusterError {
  if rec.node_id == 0 {
    raise InvalidConfig("node_id 0 is reserved")
  }
  if !is_valid_cluster_public_uri(rec.public_uri) {
    raise InvalidConfig("NodeRecord public_uri must use moqt:// or https://")
  }
  let known_ep = self.known_node_epoch(rec.node_id)
  if rec.node_epoch > 0UL && known_ep > 0UL && rec.node_epoch < known_ep {
    // Fence zombie write-backs from an older process incarnation.
    return false
  }
  if known_ep > 0UL && rec.node_epoch == 0UL {
    // Reject legacy v1 record attempting to downgrade a known epoch-fenced node.
    return false
  }
  if rec.node_epoch > known_ep {
    self.record_node_epoch(rec.node_id, rec.node_epoch)
    self.purge_stale_epoch_routes(rec.node_id, rec.node_epoch)
  }
  for i = 0; i < self.nodes.length(); i = i + 1 {
    let cur = self.nodes[i]
    if cur.node_id == rec.node_id {
      if rec.node_epoch == cur.node_epoch && rec.revision < cur.revision {
        return false
      }
      let changed = cur.status != rec.status ||
        cur.public_uri != rec.public_uri ||
        cur.mesh_addr != rec.mesh_addr ||
        cur.worker_count != rec.worker_count ||
        cur.node_epoch != rec.node_epoch
      self.nodes[i] = rec
      if changed {
        self.push_delta(NodeChanged(rec))
      }
      return changed
    }
  }
  if self.nodes.length() >= self.max_nodes {
    raise CapacityExceeded("ClusterStateStore max_nodes limit reached")
  }
  self.nodes.push(rec)
  self.push_delta(NodeChanged(rec))
  true
}

///|
pub fn ClusterStateStore::delete_node(
  self : ClusterStateStore,
  node_id : UInt16,
  min_revision~ : UInt64 = 0UL,
) -> Bool {
  for i = 0; i < self.nodes.length(); i = i + 1 {
    if self.nodes[i].node_id == node_id {
      if min_revision > 0UL && min_revision < self.nodes[i].revision {
        return false
      }
      ignore(self.nodes.remove(i))
      self.push_delta(NodeExpired(node_id))
      // Also purge routes originated by the dead node.
      let mut r = 0
      while r < self.routes.length() {
        if self.routes[r].origin_node == node_id {
          let removed = self.routes.remove(r)
          self.push_delta(
            RouteWithdrawn(
              namespace_prefix=removed.namespace_prefix,
              origin_node=node_id,
            ),
          )
        } else {
          r += 1
        }
      }
      return true
    }
  }
  false
}

///|
pub fn ClusterStateStore::upsert_route(
  self : ClusterStateStore,
  rt : RouteOrigin,
) -> Bool raise ClusterError {
  if rt.origin_node == 0 {
    raise InvalidConfig("origin_node 0 is reserved")
  }
  if rt.namespace_prefix.parts.is_empty() ||
    @wire.is_reserved_dot_namespace(rt.namespace_prefix) {
    return false
  }
  if rt.origin_node != self.local_node &&
    !can_accept_cascade_route_v2(self.local_node, rt, max_hops=self.max_hops) {
    return false
  }
  let known_ep = self.known_node_epoch(rt.origin_node)
  if known_ep > 0UL && rt.origin_epoch < known_ep {
    // Fence zombie route from an older process incarnation.
    return false
  }
  if rt.origin_epoch > known_ep {
    self.record_node_epoch(rt.origin_node, rt.origin_epoch)
    self.purge_stale_epoch_routes(rt.origin_node, rt.origin_epoch)
  }
  for i = 0; i < self.routes.length(); i = i + 1 {
    let cur = self.routes[i]
    if cur.origin_node == rt.origin_node &&
      cur.namespace_prefix == rt.namespace_prefix {
      if rt.origin_epoch == cur.origin_epoch && rt.revision < cur.revision {
        return false
      }
      let changed = cur.hop_count != rt.hop_count ||
        cur.route_cost != rt.route_cost ||
        cur.origin_epoch != rt.origin_epoch ||
        cur.hop_path != rt.hop_path
      self.routes[i] = rt
      if changed {
        self.push_delta(RoutePublished(rt))
      }
      return true
    }
  }
  if self.routes.length() >= self.max_routes {
    raise CapacityExceeded("ClusterStateStore max_routes limit reached")
  }
  self.routes.push(rt)
  self.push_delta(RoutePublished(rt))
  true
}

///|
pub fn ClusterStateStore::delete_route(
  self : ClusterStateStore,
  ns : @wire.TrackNamespace,
  origin_node : UInt16,
  min_revision~ : UInt64 = 0UL,
) -> Bool {
  for i = 0; i < self.routes.length(); i = i + 1 {
    let r = self.routes[i]
    if r.origin_node == origin_node && r.namespace_prefix == ns {
      if min_revision > 0UL && min_revision < r.revision {
        return false
      }
      ignore(self.routes.remove(i))
      self.push_delta(RouteWithdrawn(namespace_prefix=ns, origin_node~))
      return true
    }
  }
  false
}

///|
pub fn ClusterStateStore::expire_stale(
  self : ClusterStateStore,
  now_ms : UInt64,
) -> Unit {
  let mut i = 0
  while i < self.routes.length() {
    let rt = self.routes[i]
    if rt.lease_until_ms > 0UL && rt.lease_until_ms <= now_ms {
      ignore(self.routes.remove(i))
      self.push_delta(
        RouteWithdrawn(
          namespace_prefix=rt.namespace_prefix,
          origin_node=rt.origin_node,
        ),
      )
    } else {
      i += 1
    }
  }
  let expired_nodes : Array[UInt16] = []
  for j = 0; j < self.nodes.length(); j = j + 1 {
    let nd = self.nodes[j]
    if nd.lease_until_ms > 0UL && nd.lease_until_ms <= now_ms {
      expired_nodes.push(nd.node_id)
    }
  }
  for j = 0; j < expired_nodes.length(); j = j + 1 {
    ignore(self.delete_node(expired_nodes[j]))
  }
  self.expire_stale_policies(now_ms)
}

///|
/// Additive merge for incomplete/truncated scans (never deletes unseen live nodes or routes!).
pub fn ClusterStateStore::merge_partial_snapshot(
  self : ClusterStateStore,
  remote_nodes : Array[NodeRecord],
  remote_routes : Array[RouteOrigin],
  now_ms : UInt64,
) -> Unit raise ClusterError {
  for i = 0; i < remote_nodes.length(); i = i + 1 {
    let nd = remote_nodes[i]
    if nd.lease_until_ms == 0UL || nd.lease_until_ms > now_ms {
      ignore(self.upsert_node(nd))
    }
  }
  for i = 0; i < remote_routes.length(); i = i + 1 {
    let rt = remote_routes[i]
    if rt.lease_until_ms == 0UL || rt.lease_until_ms > now_ms {
      ignore(self.upsert_route(rt))
    }
  }
}

///|
/// Reconcile full authoritative KV snapshot in $O(N)$ using hash sets, pruning missing entries
/// BEFORE upserting replacements so churn near `max_nodes`/`max_routes` never triggers false
/// `CapacityExceeded`.
pub fn ClusterStateStore::reconcile_snapshot(
  self : ClusterStateStore,
  remote_nodes : Array[NodeRecord],
  remote_routes : Array[RouteOrigin],
  now_ms : UInt64,
) -> Unit raise ClusterError {
  let seen_nodes : Map[UInt16, Bool] = Map([], capacity=remote_nodes.length())
  for i = 0; i < remote_nodes.length(); i = i + 1 {
    let nd = remote_nodes[i]
    if nd.lease_until_ms == 0UL || nd.lease_until_ms > now_ms {
      seen_nodes[nd.node_id] = true
    }
  }
  let missing_nodes : Array[UInt16] = []
  for i = 0; i < self.nodes.length(); i = i + 1 {
    let nid = self.nodes[i].node_id
    if !seen_nodes.contains(nid) {
      missing_nodes.push(nid)
    }
  }
  for i = 0; i < missing_nodes.length(); i = i + 1 {
    ignore(self.delete_node(missing_nodes[i]))
  }
  for i = 0; i < remote_nodes.length(); i = i + 1 {
    let nd = remote_nodes[i]
    if nd.lease_until_ms == 0UL || nd.lease_until_ms > now_ms {
      ignore(self.upsert_node(nd))
    }
  }

  let seen_routes : Map[String, Bool] = Map([], capacity=remote_routes.length())
  for i = 0; i < remote_routes.length(); i = i + 1 {
    let rt = remote_routes[i]
    if rt.lease_until_ms == 0UL || rt.lease_until_ms > now_ms {
      seen_routes[route_kv_suffix(rt.namespace_prefix, rt.origin_node)] = true
    }
  }
  let missing_routes : Array[(@wire.TrackNamespace, UInt16)] = []
  for i = 0; i < self.routes.length(); i = i + 1 {
    let cur = self.routes[i]
    let k = route_kv_suffix(cur.namespace_prefix, cur.origin_node)
    if !seen_routes.contains(k) {
      missing_routes.push((cur.namespace_prefix, cur.origin_node))
    }
  }
  for i = 0; i < missing_routes.length(); i = i + 1 {
    let (ns, orig) = missing_routes[i]
    ignore(self.delete_route(ns, orig))
  }
  for i = 0; i < remote_routes.length(); i = i + 1 {
    let rt = remote_routes[i]
    if rt.lease_until_ms == 0UL || rt.lease_until_ms > now_ms {
      ignore(self.upsert_route(rt))
    }
  }
}

///|
pub fn ClusterStateStore::take_deltas(
  self : ClusterStateStore,
) -> Array[ClusterDelta] {
  if self.pending_deltas.is_empty() {
    return []
  }
  let out : Array[ClusterDelta] = Array(capacity=self.pending_deltas.length())
  for i = 0; i < self.pending_deltas.length(); i = i + 1 {
    out.push(self.pending_deltas[i])
  }
  self.pending_deltas.clear()
  // Routes can fill the shared queue before the policy merge starts. Recover
  // from the bounded policy mirror, independently of the route delta budget.
  if self.replay_policies {
    self.replay_policies = false
    for rv in self.revocations {
      out.push(SubjectRevoked(rv))
    }
    for mt in self.mutes {
      out.push(TrackMuteChanged(mt))
    }
  }
  out
}

///|
pub fn ClusterStateStore::deltas_dropped(self : ClusterStateStore) -> UInt64 {
  self.deltas_dropped
}

///|
pub fn ClusterStateStore::healthy_nodes(
  self : ClusterStateStore,
  now_ms : UInt64,
) -> Array[NodeRecord] {
  let out : Array[NodeRecord] = []
  for i = 0; i < self.nodes.length(); i = i + 1 {
    let nd = self.nodes[i]
    if nd.status == Healthy &&
      (nd.lease_until_ms == 0UL || nd.lease_until_ms > now_ms) {
      out.push(nd)
    }
  }
  out
}

///|
pub fn ClusterStateStore::get_node(
  self : ClusterStateStore,
  node_id : UInt16,
  now_ms : UInt64,
) -> NodeRecord? {
  for i = 0; i < self.nodes.length(); i = i + 1 {
    let nd = self.nodes[i]
    if nd.node_id == node_id &&
      (nd.lease_until_ms == 0UL || nd.lease_until_ms > now_ms) {
      return Some(nd)
    }
  }
  None
}

///|
pub fn ClusterStateStore::lookup_route_origins(
  self : ClusterStateStore,
  target_ns : @wire.TrackNamespace,
  exclude_node : UInt16,
  now_ms : UInt64,
) -> Array[RouteOrigin] {
  let out : Array[RouteOrigin] = []
  for i = 0; i < self.routes.length(); i = i + 1 {
    let rt = self.routes[i]
    if rt.origin_node == exclude_node {
      continue
    }
    if rt.lease_until_ms > 0UL && rt.lease_until_ms <= now_ms {
      continue
    }
    // Exclude routes from Dead or lease-expired origin nodes (Draining nodes stay reachable
    // until publishers finish migrating).
    let mut node_unusable = false
    for j = 0; j < self.nodes.length(); j = j + 1 {
      let nd = self.nodes[j]
      if nd.node_id == rt.origin_node {
        if nd.status == Dead ||
          (nd.lease_until_ms > 0UL && nd.lease_until_ms <= now_ms) {
          node_unusable = true
        }
        break
      }
    }
    if node_unusable {
      continue
    }
    if namespace_is_prefix(rt.namespace_prefix, target_ns) {
      out.push(rt)
    }
  }
  out
}

///|
/// Return distinct live remote `namespace_prefix` entries matching `SUBSCRIBE_NAMESPACE(sub_prefix)`
/// (`namespace_is_prefix(sub_prefix, rt.namespace_prefix)`), excluding `exclude_node` and expired origins.
pub fn ClusterStateStore::lookup_sub_namespaces(
  self : ClusterStateStore,
  sub_prefix : @wire.TrackNamespace,
  exclude_node : UInt16,
  now_ms : UInt64,
) -> Array[@wire.TrackNamespace] {
  let out : Array[@wire.TrackNamespace] = []
  for i = 0; i < self.routes.length(); i = i + 1 {
    let rt = self.routes[i]
    if rt.origin_node == exclude_node {
      continue
    }
    if rt.lease_until_ms > 0UL && rt.lease_until_ms <= now_ms {
      continue
    }
    let mut node_unusable = false
    for j = 0; j < self.nodes.length(); j = j + 1 {
      let nd = self.nodes[j]
      if nd.node_id == rt.origin_node {
        if nd.status == Dead ||
          (nd.lease_until_ms > 0UL && nd.lease_until_ms <= now_ms) {
          node_unusable = true
        }
        break
      }
    }
    if node_unusable {
      continue
    }
    if namespace_is_prefix(sub_prefix, rt.namespace_prefix) {
      let mut dup = false
      for k = 0; k < out.length(); k = k + 1 {
        if out[k] == rt.namespace_prefix {
          dup = true
          break
        }
      }
      if !dup {
        out.push(rt.namespace_prefix)
      }
    }
  }
  out
}

// ===========================================================================
// Adapter 1: StandaloneDirectory (Zero-Network Single-Node Adapter)
// ===========================================================================

///|
pub struct StandaloneDirectory {
  priv store : ClusterStateStore
}

///|
pub fn StandaloneDirectory::new(
  local_node~ : UInt16 = 1,
) -> StandaloneDirectory {
  { store: ClusterStateStore::new(local_node~), }
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn register_or_renew_node(
  self,
  rec,
  ttl_ms~,
  now_ms~,
) {
  let rev = if rec.revision == 0UL {
    self.store.alloc_revision()
  } else {
    rec.revision
  }
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  ignore(self.store.upsert_node({ ..rec, revision: rev, lease_until_ms: exp, }))
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn mark_node_draining(
  self,
  node_id,
  now_ms~,
) {
  guard self.store.get_node(node_id, now_ms) is Some(cur) else { return None }
  let updated : NodeRecord = {
    ..cur,
    status: Draining,
    revision: self.store.alloc_revision(),
  }
  ignore(self.store.upsert_node(updated))
  Some(updated)
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn remove_node(
  self,
  node_id,
) {
  ignore(self.store.delete_node(node_id))
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn publish_route(
  self,
  rt,
  ttl_ms~,
  now_ms~,
) {
  let rev = if rt.revision == 0UL {
    self.store.alloc_revision()
  } else {
    rt.revision
  }
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_route({ ..rt, revision: rev, lease_until_ms: exp, })
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn withdraw_route(
  self,
  ns,
  origin_node,
) {
  ignore(self.store.delete_route(ns, origin_node))
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn publish_revocation(
  self,
  rec,
  ttl_ms~,
  now_ms~,
) {
  let rev = if rec.revision == 0UL {
    self.store.alloc_revision(now_ms~)
  } else {
    rec.revision
  }
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_revocation({ ..rec, revision: rev, lease_until_ms: exp, })
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn publish_track_mute(
  self,
  rec,
  ttl_ms~,
  now_ms~,
) {
  let rev = if rec.revision == 0UL {
    self.store.alloc_revision(now_ms~)
  } else {
    rec.revision
  }
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_track_mute({ ..rec, revision: rev, lease_until_ms: exp, })
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn lookup_revocation(
  self,
  subject,
  now_ms~,
) {
  self.store.lookup_revocation(subject, now_ms)
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn is_track_muted_in_dir(
  self,
  track,
  now_ms~,
) {
  self.store.is_track_muted(track, now_ms)
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn sync(self, now_ms~) {
  self.store.expire_stale(now_ms)
  self.store.take_deltas()
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn healthy_nodes(
  self,
  now_ms~,
) {
  self.store.healthy_nodes(now_ms)
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn get_node(
  self,
  node_id,
  now_ms~,
) {
  self.store.get_node(node_id, now_ms)
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn lookup_route_origins(
  self,
  ns,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_route_origins(ns, exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn lookup_sub_namespaces(
  self,
  sub_prefix,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_sub_namespaces(sub_prefix, exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn pick_goaway_uri(
  self,
  draining_node~,
  session_seed~,
  now_ms~,
) {
  select_migration_target(
    self.store.nodes[:],
    draining_node,
    session_seed,
    now_ms,
  )
}

///|
pub impl ClusterDirectory for StandaloneDirectory with fn full_resync_count(
  _self,
) {
  0UL
}
