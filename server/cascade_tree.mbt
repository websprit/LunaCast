///|
/// Edge -> Mid -> Origin 3-Tier Cross-Region Dynamic Tree Routing (`server/cascade_tree.mbt`, Stage 8.1):
/// - Aggregates deep pulled namespaces (e.g., `room/<room_id>/<uid>` -> `room/<room_id>`) so a
///   busy Mid-Tier node re-announces bounded prefix routes instead of exploding per-track routes.
/// - Constructs loop-free v2 `RouteOrigin` records carrying cumulative `route_cost`, incremented
///   `hop_count`, explicit `hop_path` (`append_hop_path`), and `origin_epoch = self.node_epoch`.
/// - Rate-limits new prefixes and changed paths, independently of renewals and withdrawals.

///|
let cascade_tree_max_prefixes : Int32 = 256

///|
let cascade_tree_bucket_cap : Int32 = 16

///|
/// 16 initial tokens + 40 admissions per second fit 256 prefixes in 6s at a
/// 200ms tick, leaving headroom within the 10s directory lease.
let cascade_tree_refill_ms : UInt64 = 25UL

///|
let cascade_tree_retry_ms : UInt64 = 600UL

///|
/// Stop starting new requests in a class when the directory is slow. A
/// separate budget for each class guarantees progress for the others.
let cascade_tree_batch_us : Int64 = 50_000L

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
  mut confirmed : @cluster.RouteOrigin?
  mut last_published_ms : UInt64
  mut gone_since_ms : UInt64?
  mut failed_at_ms : UInt64?
}

///|
fn ReannouncedPrefixEntry::last_attempt(
  self : ReannouncedPrefixEntry,
) -> UInt64 {
  self.failed_at_ms.unwrap_or(self.last_published_ms)
}

///|
/// Per-node bounded Mid-Tier re-announcement controller with token-bucket rate limiting and
/// withdrawal holddown hysteresis.
pub struct CascadeTreeState {
  priv entries : Map[Bytes, ReannouncedPrefixEntry]
  // Map preserves insertion order. Failed writes rejoin at the tail after backoff.
  priv admissions : Map[Bytes, Unit]
  priv mut tokens : Int32
  priv mut last_refill_ms : UInt64?
  priv mut total_announced : UInt64
  priv mut total_withdrawn : UInt64
  priv mut write_failures : UInt64
}

///|
pub fn CascadeTreeState::new() -> CascadeTreeState {
  {
    entries: Map([]),
    admissions: Map([]),
    tokens: cascade_tree_bucket_cap,
    last_refill_ms: None,
    total_announced: 0UL,
    total_withdrawn: 0UL,
    write_failures: 0UL,
  }
}

///|
pub fn CascadeTreeState::active_count(self : CascadeTreeState) -> Int32 {
  let mut count = 0
  for _, entry in self.entries {
    if entry.confirmed is Some(_) {
      count += 1
    }
  }
  count
}

///|
fn CascadeTreeState::lease_stats(
  self : CascadeTreeState,
  now_ms : UInt64,
) -> (Int32, Int32, Int32, UInt64) {
  let mut pending = 0
  let mut live = 0
  let mut expired = 0
  for _, ent in self.entries {
    if ent.confirmed is None {
      pending += 1
    } else if now_ms >= ent.last_published_ms &&
      now_ms - ent.last_published_ms >= @cluster.default_lease_ttl_ms {
      expired += 1
    } else {
      live += 1
    }
  }
  (pending, live, expired, self.write_failures)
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
  if self.last_refill_ms is None {
    self.last_refill_ms = Some(now_ms)
  } else if self.last_refill_ms is Some(last) && now_ms > last {
    let elapsed = now_ms - last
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
      self.last_refill_ms = Some(now_ms - elapsed % cascade_tree_refill_ms)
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
  // Both re-announced routes have the same local origin_node.
  for i in 0..<a.hop_path.length() {
    if i >= b.hop_path.length() {
      return false
    }
    if a.hop_path[i] != b.hop_path[i] {
      return a.hop_path[i] < b.hop_path[i]
    }
  }
  a.hop_path.length() < b.hop_path.length()
}

///|
/// Apply the outcome of one directory operation. A failed request may have
/// committed remotely, so keep its entry until a later write is confirmed.
fn CascadeTreeState::complete_write(
  self : CascadeTreeState,
  key : Bytes,
  published : @cluster.RouteOrigin?,
  now_ms : UInt64,
  success : Bool,
) -> Unit {
  guard self.entries.get(key) is Some(ent) else { return }
  self.admissions.remove(key)
  if !success {
    self.write_failures += 1UL
    ent.failed_at_ms = Some(now_ms)
    return
  }
  match published {
    Some(rt) => {
      ent.confirmed = Some(rt)
      ent.last_published_ms = now_ms
      ent.failed_at_ms = None
      self.total_announced += 1UL
    }
    None => {
      self.entries.remove(key)
      self.total_withdrawn += 1UL
    }
  }
}

///|
/// Return all possibly published prefixes for callers with synchronous,
/// infallible storage. The async worker uses prepare_tick and complete_write.
pub fn CascadeTreeState::drain_withdraw_all(
  self : CascadeTreeState,
) -> Array[@wire.TrackNamespace] {
  let out : Array[@wire.TrackNamespace] = []
  for _, ent in self.entries {
    if ent.confirmed is Some(_) || ent.failed_at_ms is Some(_) {
      out.push(ent.prefix)
      self.total_withdrawn += 1UL
    }
  }
  self.entries.clear()
  self.admissions.clear()
  out
}

///|
priv struct CascadeTreeBatch {
  publish : Array[(Bytes, @cluster.RouteOrigin)]
  mut renewal_count : Int32
  withdraw : Array[(Bytes, @wire.TrackNamespace)]
}

///|
/// Prepare a bounded batch. Withdrawals have priority, then all due renewals,
/// then FIFO admissions and path changes. Each caller must finish its batch
/// before preparing the next one.
fn CascadeTreeState::prepare_tick(
  self : CascadeTreeState,
  local_node : UInt16,
  local_epoch : UInt64,
  local_link_cost : UInt32,
  holddown_ms : UInt64,
  lease_renew_ms : UInt64,
  active_pulls : Array[(@wire.TrackNamespace, @cluster.RouteOrigin)],
  is_locally_owned : (@wire.TrackNamespace) -> Bool,
  now_ms : UInt64,
  draining~ : Bool = false,
) -> CascadeTreeBatch {
  let best : Map[Bytes, @cluster.RouteOrigin] = Map([])
  let batch : CascadeTreeBatch = {
    publish: [],
    renewal_count: 0,
    withdraw: [],
  }
  for (ns, upstream) in active_pulls {
    if draining {
      break
    }
    let prefix = aggregate_reannounce_prefix(ns)
    if is_locally_owned(prefix) {
      continue
    }
    guard build_reannounced_route(
        local_node, local_epoch, local_link_cost, prefix, upstream,
      )
      is Some(rt) else {
      continue
    }
    guard encode_ns_body(prefix) is Some(key) else { continue }
    if best.get(key) is Some(prev) && !is_better_reannounce_route(rt, prev) {
      continue
    }
    best[key] = rt
  }

  let forget : Array[Bytes] = []
  for key, ent in self.entries {
    if best.contains(key) {
      continue
    }
    self.admissions.remove(key)
    // An ordinary publisher uses the same directory key. Never delete its route.
    if is_locally_owned(ent.prefix) ||
      (ent.confirmed is None && ent.failed_at_ms is None) {
      forget.push(key)
      continue
    }
    let since = ent.gone_since_ms.unwrap_or(now_ms)
    ent.gone_since_ms = Some(since)
    if draining || (now_ms >= since && now_ms - since >= holddown_ms) {
      batch.withdraw.push((key, ent.prefix))
    }
  }
  for key in forget {
    self.entries.remove(key)
  }

  for key, rt in best {
    let ent = match self.entries.get(key) {
      Some(ent) => ent
      None => {
        if self.entries.length() >= cascade_tree_max_prefixes {
          continue
        }
        let ent : ReannouncedPrefixEntry = {
          prefix: rt.namespace_prefix,
          confirmed: None,
          last_published_ms: 0UL,
          gone_since_ms: None,
          failed_at_ms: None,
        }
        self.entries[key] = ent
        ent
      }
    }
    ent.gone_since_ms = None
    if ent.failed_at_ms is Some(failed) &&
      now_ms >= failed &&
      now_ms - failed < cascade_tree_retry_ms {
      continue
    }
    if ent.confirmed is Some(_) &&
      now_ms >= ent.last_published_ms &&
      now_ms - ent.last_published_ms >= lease_renew_ms {
      self.admissions.remove(key)
      batch.publish.push((key, rt))
    } else if ent.confirmed != Some(rt) || ent.failed_at_ms is Some(_) {
      self.admissions[key] = ()
    } else {
      self.admissions.remove(key)
    }
  }

  // If a slow directory consumes the budget, the longest waiting entries
  // lead the next batch. A failed operation moves to the back of its class.
  batch.withdraw.sort_by(fn(a, b) {
    self.entries[a.0].last_attempt().compare(self.entries[b.0].last_attempt())
  })
  batch.publish.sort_by(fn(a, b) {
    self.entries[a.0].last_attempt().compare(self.entries[b.0].last_attempt())
  })
  batch.renewal_count = batch.publish.length()

  // A persistent insertion-ordered queue prevents frequently changing early
  // prefixes from consuming every token ahead of those still awaiting admission.
  for key, _ in self.admissions {
    if !self.refill_and_take_token(now_ms) {
      break
    }
    batch.publish.push((key, best[key]))
  }
  batch
}

///|
/// Synchronous Sans-I/O planner for an infallible directory. The runtime uses
/// the same scheduler but confirms each operation only after directory I/O.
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
  let batch = self.prepare_tick(
    local_node, local_epoch, local_link_cost, holddown_ms, lease_renew_ms, active_pulls,
    is_locally_owned, now_ms,
  )
  for (key, _) in batch.withdraw {
    self.complete_write(key, None, now_ms, true)
  }
  for (key, rt) in batch.publish {
    self.complete_write(key, Some(rt), now_ms, true)
  }
  (batch.publish.map(p => p.1), batch.withdraw.map(w => w.1))
}

///|
/// Worker 0 serializes the node's ordinary and re-announced route writes.
async fn WorkerRuntime::tick_cascade_tree_reannounce(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_ms : UInt64,
) -> Unit {
  if !self.cfg.cascade_reannounce {
    return
  }
  let active_pulls = if self.draining {
    []
  } else {
    self.collect_cascade_pulls(ctx, now_ms)
  }
  let batch = self.cascade_tree.prepare_tick(
    self.cfg.node_id,
    self.node_epoch,
    self.cfg.cascade_link_cost,
    self.cfg.cascade_reannounce_holddown_ms.to_uint64(),
    @cluster.default_lease_ttl_ms / 3UL,
    active_pulls,
    prefix => self.route_leases.owns(prefix),
    now_ms,
    draining=self.draining,
  )
  let start_us = ctx.clock.now_us()
  for i, (key, prefix) in batch.withdraw {
    let sent_us = ctx.clock.now_us()
    if !self.draining && i > 0 && sent_us - start_us >= cascade_tree_batch_us {
      break
    }
    let ok = try {
      ctx.dir.withdraw_route(prefix, self.cfg.node_id)
      true
    } catch {
      _ => false
    }
    self.cascade_tree.complete_write(
      key,
      None,
      (sent_us / 1000L).reinterpret_as_uint64(),
      ok,
    )
  }
  for
    jobs in [
      batch.publish[:batch.renewal_count],
      batch.publish[batch.renewal_count:],
    ] {
    let start_us = ctx.clock.now_us()
    for i, (key, rt) in jobs {
      let sent_us = ctx.clock.now_us()
      if self.draining || (i > 0 && sent_us - start_us >= cascade_tree_batch_us) {
        break
      }
      let sent_ms = (sent_us / 1000L).reinterpret_as_uint64()
      let ok = ctx.dir.publish_route(
        rt,
        ttl_ms=@cluster.default_lease_ttl_ms,
        now_ms=sent_ms,
      ) catch {
        _ => false
      }
      self.cascade_tree.complete_write(key, Some(rt), sent_ms, ok)
    }
  }
}
