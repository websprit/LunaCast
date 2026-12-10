///|
/// Cluster Cascade Path-Loop Prevention & Deterministic Multi-Origin Route Selection
/// (`cluster/route_select.mbt`):
/// - Enforces explicit `hop_path` topological loop detection + `max_hops` bounds
/// - Ranks candidate origins deterministically:
///   0. Non-penalized origins strictly before short-term penalized origins (graceful fallback if all fail)
///   1. `Healthy` origins strictly before `Draining` origins (never routes to `Dead` / expired)
///   2. Lowest cumulative `route_cost` first (intra-region preferred over cross-region)
///   3. Shortest `hop_path` / `hop_count` first
///   4. Highest SplitMix64 HRW rendezvous score (`track_hash ^ origin_node`) for deterministic load spread

///|
fn route_splitmix64(x : UInt64) -> UInt64 {
  let mut z = x + 0x9E37_79B9_7F4A_7C15UL
  z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL
  z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL
  z ^ (z >> 31)
}

///|
/// Deterministic 64-bit FNV-1a hash over a `FullTrackName` for HRW route tie-breaking.
pub fn hash_track_name(track : @wire.FullTrackName) -> UInt64 {
  let mut h = 0xCBF2_9CE4_8422_2325UL
  for part in track.track_ns.parts {
    for i = 0; i < part.length(); i = i + 1 {
      h = (h ^ part.unsafe_get(i).to_uint64()) * 0x100_0000_01B3UL
    }
    h = (h ^ 0xFFUL) * 0x100_0000_01B3UL
  }
  for i = 0; i < track.name.length(); i = i + 1 {
    h = (h ^ track.name.unsafe_get(i).to_uint64()) * 0x100_0000_01B3UL
  }
  h
}

///|
/// Strict v2 cascade route acceptance enforcing `origin_node != local_node`, explicit
/// `hop_path` loop detection, and `max_hops` limits.
pub fn can_accept_cascade_route_v2(
  local_node : UInt16,
  rt : RouteOrigin,
  max_hops~ : Byte = default_max_hops,
) -> Bool {
  if rt.origin_node == 0 || rt.origin_node == local_node {
    return false
  }
  let max_h = max_hops.to_int()
  if rt.hop_count.to_int() >= max_h || rt.hop_path.length() > max_h {
    return false
  }
  for i = 0; i < rt.hop_path.length(); i = i + 1 {
    if rt.hop_path[i] == local_node {
      return false
    }
  }
  true
}

///|
/// Append `hop_node` onto a route's `hop_path` without introducing duplicate node IDs.
pub fn append_hop_path(
  existing : Array[UInt16],
  origin_node : UInt16,
  hop_node : UInt16,
) -> Array[UInt16] {
  let out : Array[UInt16] = Array(capacity=existing.length() + 2)
  if existing.is_empty() && origin_node > 0 {
    out.push(origin_node)
  } else {
    for i = 0; i < existing.length(); i = i + 1 {
      out.push(existing[i])
    }
  }
  if hop_node > 0 && !out.contains(hop_node) && out.length() < max_hop_path_len {
    out.push(hop_node)
  }
  out
}

///|
priv struct RankedRouteCandidate {
  penalized : Bool
  draining : Bool
  route_cost : UInt32
  path_len : Int32
  hrw : UInt64
  origin : RouteOrigin
}

///|
fn is_better_candidate(
  cur : RankedRouteCandidate,
  prev : RankedRouteCandidate,
) -> Bool {
  if cur.penalized != prev.penalized {
    return !cur.penalized
  }
  if cur.draining != prev.draining {
    return !cur.draining
  }
  if cur.route_cost != prev.route_cost {
    return cur.route_cost < prev.route_cost
  }
  if cur.path_len != prev.path_len {
    return cur.path_len < prev.path_len
  }
  cur.hrw > prev.hrw
}

///|
/// Filter and deterministically rank candidate cascade routes for `track_hash`.
/// Penalized origins (`excluded_nodes[node] > now_ms`) are sorted strictly after non-penalized
/// candidates so healthy alternatives are always tried first while preserving fallback when
/// every known origin has transiently failed.
pub fn rank_route_candidates(
  routes : Array[RouteOrigin],
  local_node : UInt16,
  get_node : (UInt16) -> NodeRecord?,
  excluded_nodes : Map[UInt16, UInt64],
  track_hash : UInt64,
  now_ms : UInt64,
  max_hops~ : Byte = default_max_hops,
) -> Array[RouteOrigin] {
  let scored : Array[RankedRouteCandidate] = []
  for rt in routes {
    if rt.lease_until_ms > 0UL && rt.lease_until_ms <= now_ms {
      continue
    }
    if !can_accept_cascade_route_v2(local_node, rt, max_hops~) {
      continue
    }
    guard get_node(rt.origin_node) is Some(nd) else { continue }
    if nd.status == Dead ||
      nd.mesh_addr.is_empty() ||
      (nd.lease_until_ms > 0UL && nd.lease_until_ms <= now_ms) {
      continue
    }
    let penalized = match excluded_nodes.get(rt.origin_node) {
      Some(until_ms) => now_ms < until_ms
      None => false
    }
    let path_len = if rt.hop_path.is_empty() {
      rt.hop_count.to_int() + 1
    } else {
      rt.hop_path.length()
    }
    let hrw = route_splitmix64(track_hash ^ rt.origin_node.to_uint64())
    scored.push({
      penalized,
      draining: nd.status == Draining,
      route_cost: rt.route_cost,
      path_len,
      hrw,
      origin: rt,
    })
  }
  for i = 1; i < scored.length(); i = i + 1 {
    let cur = scored[i]
    let mut j = i - 1
    while j >= 0 && is_better_candidate(cur, scored[j]) {
      scored[j + 1] = scored[j]
      j -= 1
    }
    scored[j + 1] = cur
  }
  let out : Array[RouteOrigin] = Array(capacity=scored.length())
  for item in scored {
    out.push(item.origin)
  }
  out
}
