///|
/// Edge -> Mid -> Origin 3-Tier Cross-Region Dynamic Tree Routing (`server/cascade_tree.mbt`, Stage 8.1):
/// - Aggregates deep pulled namespaces (e.g., `room/<room_id>/<uid>` -> `room/<room_id>`) so a
///   busy Mid-Tier node re-announces bounded prefix routes instead of exploding per-track routes.
/// - Constructs loop-free v2 `RouteOrigin` records carrying cumulative `route_cost`, incremented
///   `hop_count`, explicit `hop_path` (`append_hop_path`), and `origin_epoch = self.node_epoch`.
/// - Protects `ClusterDirectory` against route-flap storms via a refillable token bucket plus
///   configurable withdrawal holddown hysteresis (`--cascade-reannounce-holddown-ms`, default 2000ms).

///|
let cascade_tree_max_prefixes : Int32 = 256

///|
let cascade_tree_bucket_cap : Int32 = 16

///|
let cascade_tree_refill_ms : UInt64 = 250UL

///|
fn saturating_add_u32(a : UInt32, b : UInt32) -> UInt32 {
  let sum = a.to_uint64() + b.to_uint64()
  if sum > 0xFFFF_FFFFUL {
    0xFFFF_FFFFU
  } else {
    sum.to_uint()
  }
}

///|
/// Aggregate a pulled track's namespace into a compact prefix for Mid-Tier tree re-announcement:
/// - `room/<room_id>/<uid>/...` -> `room/<room_id>`
/// - any namespace with > 2 segments -> first 2 segments (`seg0/seg1`)
/// - 1- or 2-segment namespaces -> preserved verbatim.
pub fn aggregate_reannounce_prefix(
  ns : @wire.TrackNamespace,
) -> @wire.TrackNamespace {
  if ns.parts.length() > 2 {
    { parts: [ns.parts[0], ns.parts[1]], }
  } else {
    ns
  }
}

///|
/// Construct a loop-free Mid-Tier re-announced `RouteOrigin` from an active upstream `RouteOrigin`.
/// Returns `None` if `local_node` is already in `upstream.hop_path` or `hop_count + 1 >= max_hops`.
pub fn build_reannounced_route(
  local_node : UInt16,
  local_epoch : UInt64,
  local_link_cost : UInt32,
  prefix : @wire.TrackNamespace,
  upstream : @cluster.RouteOrigin,
  max_hops~ : Byte = @cluster.default_max_hops,
) -> @cluster.RouteOrigin? {
  if !@cluster.can_accept_cascade_route_v2(local_node, upstream, max_hops~) {
    return None
  }
  let next_hop = upstream.hop_count.to_int() + 1
  if next_hop >= max_hops.to_int() {
    return None
  }
  let next_path = @cluster.append_hop_path(
    upstream.hop_path,
    upstream.origin_node,
    local_node,
  )
  if next_path.length() > max_hops.to_int() {
    return None
  }
  Some({
    namespace_prefix: prefix,
    origin_node: local_node,
    hop_count: next_hop.to_byte(),
    revision: 0UL,
    lease_until_ms: 0UL,
    hop_path: next_path,
    route_cost: saturating_add_u32(upstream.route_cost, local_link_cost),
    origin_epoch: local_epoch,
  })
}

///|
priv struct ReannouncedPrefixEntry {
  prefix : @wire.TrackNamespace
  mut route : @cluster.RouteOrigin
  mut announced : Bool
  mut last_published_ms : UInt64
  mut gone_since_ms : UInt64?
}

///|
/// Per-worker bounded Mid-Tier re-announcement controller with token-bucket rate limiting and
/// withdrawal holddown hysteresis.
pub struct CascadeTreeState {
  priv entries : Map[Bytes, ReannouncedPrefixEntry]
  priv mut tokens : Int32
  priv mut last_refill_ms : UInt64
  priv mut total_announced : UInt64
  priv mut total_withdrawn : UInt64
}

///|
pub fn CascadeTreeState::new() -> CascadeTreeState {
  {
    entries: Map([]),
    tokens: cascade_tree_bucket_cap,
    last_refill_ms: 0UL,
    total_announced: 0UL,
    total_withdrawn: 0UL,
  }
}

///|
pub fn CascadeTreeState::active_count(self : CascadeTreeState) -> Int32 {
  let mut n = 0
  for _, e in self.entries {
    if e.announced {
      n += 1
    }
  }
  n
}

///|
pub fn CascadeTreeState::total_announced(self : CascadeTreeState) -> UInt64 {
  self.total_announced
}

///|
pub fn CascadeTreeState::total_withdrawn(self : CascadeTreeState) -> UInt64 {
  self.total_withdrawn
}

///|
fn CascadeTreeState::refill_and_take_token(
  self : CascadeTreeState,
  now_ms : UInt64,
) -> Bool {
  if self.last_refill_ms == 0UL {
    self.last_refill_ms = now_ms
  } else if now_ms > self.last_refill_ms {
    let elapsed = now_ms - self.last_refill_ms
    let raw_steps = elapsed / cascade_tree_refill_ms
    if raw_steps > 0UL {
      let cap_u = cascade_tree_bucket_cap.to_uint64()
      let add = if raw_steps >= cap_u {
        cascade_tree_bucket_cap
      } else {
        raw_steps.to_int()
      }
      self.tokens = if self.tokens + add > cascade_tree_bucket_cap {
        cascade_tree_bucket_cap
      } else {
        self.tokens + add
      }
      self.last_refill_ms = now_ms - elapsed % cascade_tree_refill_ms
    }
  }
  if self.tokens > 0 {
    self.tokens -= 1
    true
  } else {
    false
  }
}

///|
fn is_better_reannounce_route(
  a : @cluster.RouteOrigin,
  b : @cluster.RouteOrigin,
) -> Bool {
  if a.route_cost != b.route_cost {
    return a.route_cost < b.route_cost
  }
  if a.hop_count != b.hop_count {
    return a.hop_count < b.hop_count
  }
  a.origin_node < b.origin_node
}

///|
/// Immediately drain and return all announced prefixes for withdrawal when entering `draining` mode.
pub fn CascadeTreeState::drain_withdraw_all(
  self : CascadeTreeState,
) -> Array[@wire.TrackNamespace] {
  let out : Array[@wire.TrackNamespace] = []
  for _, ent in self.entries {
    if ent.announced {
      out.push(ent.prefix)
      self.total_withdrawn += 1UL
    }
  }
  self.entries.clear()
  out
}

///|
/// Compute one tick of Mid-Tier re-announcement actions `(to_publish, to_withdraw)` from the
/// current active remote pulls `(prefix, upstream_route)` snapshot.
pub fn CascadeTreeState::plan_tick(
  self : CascadeTreeState,
  local_node : UInt16,
  local_epoch : UInt64,
  local_link_cost : UInt32,
  holddown_ms : UInt64,
  lease_renew_ms : UInt64,
  active_pulls : Array[(@wire.TrackNamespace, @cluster.RouteOrigin)],
  is_locally_owned : (@wire.TrackNamespace) -> Bool,
  now_ms : UInt64,
) -> (Array[@cluster.RouteOrigin], Array[@wire.TrackNamespace]) {
  let best_by_key : Map[Bytes, (@wire.TrackNamespace, @cluster.RouteOrigin)] = Map([],
  )
  let to_publish : Array[@cluster.RouteOrigin] = []
  let to_withdraw : Array[@wire.TrackNamespace] = []

  // First aggregate & pick the single deterministic best upstream per prefix (prevents route flap!).
  for item in active_pulls {
    let prefix = aggregate_reannounce_prefix(item.0)
    if is_locally_owned(prefix) {
      continue
    }
    guard build_reannounced_route(
        local_node,
        local_epoch,
        local_link_cost,
        prefix,
        item.1,
      )
      is Some(cand_rt) else {
      continue
    }
    let pkey = encode_ns_body(prefix).unwrap_or(b"")
    match best_by_key.get(pkey) {
      None => best_by_key[pkey] = (prefix, cand_rt)
      Some((_, prev_rt)) =>
        if is_better_reannounce_route(cand_rt, prev_rt) {
          best_by_key[pkey] = (prefix, cand_rt)
        }
    }
  }

  for pkey, pair in best_by_key {
    let (prefix, cand_rt) = pair
    match self.entries.get(pkey) {
      Some(ent) => {
        ent.gone_since_ms = None
        let changed = ent.route.hop_count != cand_rt.hop_count ||
          ent.route.route_cost != cand_rt.route_cost ||
          ent.route.hop_path != cand_rt.hop_path
        ent.route = cand_rt
        let need_renew = !ent.announced ||
          changed ||
          (
            now_ms > ent.last_published_ms &&
            now_ms - ent.last_published_ms >= lease_renew_ms
          )
        if need_renew && self.refill_and_take_token(now_ms) {
          ent.announced = true
          ent.last_published_ms = now_ms
          self.total_announced += 1UL
          to_publish.push(cand_rt)
        }
      }
      None =>
        if self.entries.length() < cascade_tree_max_prefixes {
          let ent : ReannouncedPrefixEntry = {
            prefix,
            route: cand_rt,
            announced: false,
            last_published_ms: 0UL,
            gone_since_ms: None,
          }
          if self.refill_and_take_token(now_ms) {
            ent.announced = true
            ent.last_published_ms = now_ms
            self.total_announced += 1UL
            to_publish.push(cand_rt)
          }
          self.entries[pkey] = ent
        }
    }
  }

  let expired_keys : Array[Bytes] = []
  for pkey, ent in self.entries {
    if best_by_key.contains(pkey) {
      continue
    }
    if is_locally_owned(ent.prefix) {
      expired_keys.push(pkey)
      continue
    }
    match ent.gone_since_ms {
      None => ent.gone_since_ms = Some(now_ms)
      Some(since) =>
        if now_ms >= since && now_ms - since >= holddown_ms {
          if ent.announced {
            if self.refill_and_take_token(now_ms) {
              to_withdraw.push(ent.prefix)
              self.total_withdrawn += 1UL
              expired_keys.push(pkey)
            }
          } else {
            expired_keys.push(pkey)
          }
        }
    }
  }
  for k in expired_keys {
    self.entries.remove(k)
  }
  (to_publish, to_withdraw)
}

///|
/// Drive Mid-Tier Edge->Mid->Origin tree re-announcement against `ctx.dir` from active L3 pulls.
async fn WorkerRuntime::tick_cascade_tree_reannounce(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_ms : UInt64,
) -> Unit {
  if !self.cfg.cascade_reannounce {
    return
  }
  if self.draining {
    // Immediately withdraw all re-announced prefixes on drain so Edge nodes fail over cleanly!
    for pfx in self.cascade_tree.drain_withdraw_all() {
      ctx.dir.withdraw_route(pfx, self.cfg.node_id) catch {
        _ => ()
      }
    }
    return
  }
  let active_pulls : Array[(@wire.TrackNamespace, @cluster.RouteOrigin)] = []
  for _, pull in self.active_l3_pulls {
    let origins = ctx.dir.lookup_route_origins(
      pull.track.track_ns,
      exclude_node=self.cfg.node_id,
      now_ms~,
    )
    for rt in origins {
      if rt.origin_node == pull.origin_node {
        active_pulls.push((pull.track.track_ns, rt))
        break
      }
    }
  }
  let is_local = fn(prefix : @wire.TrackNamespace) -> Bool {
    self.has_remaining_local_ns(prefix) || self.has_any_sibling_ns(prefix)
  }
  let (pubs, withs) = self.cascade_tree.plan_tick(
    self.cfg.node_id,
    self.node_epoch,
    self.cfg.cascade_link_cost,
    self.cfg.cascade_reannounce_holddown_ms.to_uint64(),
    @cluster.default_lease_ttl_ms / 3UL,
    active_pulls,
    is_local,
    now_ms,
  )
  for rt in pubs {
    ignore(
      ctx.dir.publish_route(rt, ttl_ms=@cluster.default_lease_ttl_ms, now_ms~) catch {
        _ => false
      },
    )
  }
  for pfx in withs {
    ctx.dir.withdraw_route(pfx, self.cfg.node_id) catch {
      _ => ()
    }
  }
}
