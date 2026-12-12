///|
/// Worker zero owns each (namespace, node) key on behalf of all workers.
/// A failed deletion retains the key until the directory acknowledges it.
priv struct RouteLease {
  ns : @wire.TrackNamespace
  mut wanted : Bool
  mut attempted : Bool
  mut expires_ms : UInt64
  mut due_ms : UInt64
  mut retry_ms : UInt64
}

///|
priv struct RouteLeases {
  entries : Map[Bytes, RouteLease]
  mut dirty : Bool
  mut next_ms : UInt64
  mut failures : UInt64
}

///|
fn RouteLeases::new() -> RouteLeases {
  { entries: Map([]), dirty: true, next_ms: 0UL, failures: 0UL, }
}

///|
fn lease_key(ns : @wire.TrackNamespace) -> Bytes {
  @relay.encode_track_key({ track_ns: ns, name: b"", })
}

///|
fn RouteLeases::owns(self : RouteLeases, ns : @wire.TrackNamespace) -> Bool {
  self.entries.contains(lease_key(ns))
}

///|
fn RouteLeases::reconcile(
  self : RouteLeases,
  published : Array[@wire.TrackNamespace],
  siblings : Array[@wire.TrackNamespace],
  now_ms~ : UInt64 = 0UL,
) -> Unit {
  self.dirty = false
  self.next_ms = 0UL
  let wanted : Map[Bytes, @wire.TrackNamespace] = Map([])
  let add = fn(ns : @wire.TrackNamespace) {
    if !ns.parts.is_empty() && !@wire.is_reserved_dot_namespace(ns) {
      wanted[lease_key(ns)] = ns
    }
  }
  for ns in published {
    add(ns)
  }
  for ns in siblings {
    add(ns)
  }
  let unused : Array[Bytes] = []
  for key, entry in self.entries {
    let active = wanted.contains(key)
    if entry.wanted != active {
      entry.wanted = active
      entry.due_ms = now_ms
      entry.retry_ms = 0UL
      if !entry.attempted {
        unused.push(key)
      }
    }
  }
  for key in unused {
    self.entries.remove(key)
  }
  for key, ns in wanted {
    if !self.entries.contains(key) {
      if self.entries.length() >= @cluster.default_max_routes {
        self.dirty = true
        break
      }
      self.entries[key] = {
        ns,
        wanted: true,
        attempted: false,
        expires_ms: 0UL,
        due_ms: now_ms,
        retry_ms: 0UL,
      }
    }
  }
}

///|
fn RouteLeases::complete(
  self : RouteLeases,
  key : Bytes,
  entry : RouteLease,
  now_ms : UInt64,
  ok : Bool,
) -> Unit {
  if !ok {
    self.failures += 1UL
    entry.retry_ms = if entry.retry_ms == 0UL {
      200UL
    } else {
      (entry.retry_ms * 2UL).min(2000UL)
    }
    entry.due_ms = now_ms + entry.retry_ms
  } else if entry.wanted {
    entry.expires_ms = now_ms + @cluster.default_lease_ttl_ms
    entry.due_ms = now_ms + @cluster.default_lease_ttl_ms / 3UL
    entry.retry_ms = 0UL
  } else {
    self.entries.remove(key)
  }
}

///|
fn RouteLeases::lease_stats(
  self : RouteLeases,
  now_ms : UInt64,
) -> (Int32, Int32, Int32, UInt64) {
  let mut pending = 0
  let mut live = 0
  let mut expired = 0
  for _, e in self.entries {
    if !e.wanted || e.expires_ms == 0UL {
      pending += 1
    } else if e.expires_ms <= now_ms {
      expired += 1
    } else {
      live += 1
    }
  }
  (pending, live, expired, self.failures)
}

///|
/// Snapshot work before yielding. Preserve overdue deadlines across bursts.
fn RouteLeases::due(
  self : RouteLeases,
  now_ms : UInt64,
) -> Array[(Bytes, RouteLease)] {
  let work : Array[(Bytes, RouteLease)] = []
  self.next_ms = now_ms + @cluster.default_lease_ttl_ms
  for key, e in self.entries {
    if e.due_ms <= now_ms {
      work.push((key, e))
    } else {
      self.next_ms = self.next_ms.min(e.due_ms)
    }
  }
  work.sort_by(fn(a, b) { a.1.due_ms.compare(b.1.due_ms) })
  work
}

///|
/// Bound each pass so directory heartbeats can run during a publication burst.
async fn WorkerRuntime::sync_route_leases(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_ms : UInt64,
) -> Unit {
  let leases = self.route_leases
  if leases.dirty {
    leases.reconcile(
      self.local_published_ns.values().to_array(),
      self.sibling_ns_owners.values().map(e => e.0).to_array(),
      now_ms~,
    )
  }
  if now_ms < leases.next_ms {
    return
  }
  let work = leases.due(now_ms)
  for i, job in work {
    let (key, e) = job
    let sent = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
    if i >= 128 || (i > 0 && sent >= now_ms + 50UL) {
      leases.next_ms = 0UL
      break
    }
    e.attempted = true
    let ok = if e.wanted {
      ctx.dir.publish_route(
        {
          namespace_prefix: e.ns,
          origin_node: self.cfg.node_id,
          hop_count: b'\x00',
          revision: 0UL,
          lease_until_ms: 0UL,
          hop_path: [self.cfg.node_id],
          route_cost: self.cfg.cascade_link_cost,
          origin_epoch: self.node_epoch,
        },
        ttl_ms=@cluster.default_lease_ttl_ms,
        now_ms=sent,
      ) catch {
        _ => false
      }
    } else {
      try {
        ctx.dir.withdraw_route(e.ns, self.cfg.node_id)
        true
      } catch {
        _ => false
      }
    }
    leases.complete(key, e, sent, ok)
    if e.wanted || !ok {
      leases.next_ms = leases.next_ms.min(e.due_ms)
    }
  }
}
