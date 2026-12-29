///|
/// One authenticated L2 stream per sibling. Authoritative snapshots repair
/// missed ownership deltas and report L3 demand to the directory writer.
/// track_slot holds the chunk index, high bit set on the final chunk.
/// Each record is u16 origin (0 = local publication), u16 length, namespace.
let loop_op_owner_snapshot : Byte = b'\x17'

///|
// Up to 4096 namespace bytes, 32 u16 field lengths and four framing bytes.
// A single oversized entry would invalidate the entire snapshot at the peer.
let max_owner_namespace_bytes : Int32 = 4164

///|
priv struct SiblingPulls {
  mut seen_ms : UInt64
  pulls : Array[(@wire.TrackNamespace, UInt16)]
  mut next_chunk : UInt32
  pending : Array[(@wire.TrackNamespace, UInt16)]
}

///|
fn SiblingPulls::new(now_ms : UInt64) -> SiblingPulls {
  { seen_ms: now_ms, pulls: [], next_chunk: 0U, pending: [], }
}

///|
fn owner_chunks(
  published : Array[@wire.TrackNamespace],
  pulls : Array[(@wire.TrackNamespace, UInt16)],
) -> Array[Bytes] {
  let chunks : Array[Bytes] = []
  let mut buf = Buffer()
  let append = fn(ns : @wire.TrackNamespace, origin : UInt16) {
    guard encode_ns_body(ns) is Some(raw) else { return }
    let len = raw.length()
    if ns.parts.is_empty() || len > max_owner_namespace_bytes {
      return
    }
    if buf.length() + 4 + len > 65535 {
      chunks.push(buf.to_bytes())
      buf = Buffer()
    }
    buf.write_byte((origin.to_int() >> 8).to_byte())
    buf.write_byte(origin.to_int().to_byte())
    buf.write_byte((len >> 8).to_byte())
    buf.write_byte(len.to_byte())
    buf.write_bytesview(raw[:])
  }
  for ns in published {
    append(ns, 0)
  }
  for i, pull in pulls {
    let (ns, origin) = pull
    if i >= @cluster.default_max_routes {
      break
    }
    append(ns, origin)
  }
  chunks.push(buf.to_bytes())
  chunks
}

///|
fn WorkerRuntime::local_pull_namespaces(
  self : WorkerRuntime,
) -> Array[(@wire.TrackNamespace, UInt16)] {
  let pulls : Array[(@wire.TrackNamespace, UInt16)] = []
  let seen : Map[(Bytes, UInt16), Bool] = Map([])
  for _, p in self.active_l3_pulls {
    let ns = p.track.track_ns
    let key = (lease_key(ns), p.origin_node)
    if !seen.contains(key) {
      seen[key] = true
      pulls.push((ns, p.origin_node))
    }
  }
  pulls
}

///|
async fn WorkerRuntime::send_owner_snapshot(self : WorkerRuntime) -> Unit {
  if self.sibling_loops.is_empty() {
    return
  }
  let published = self.local_published_ns.values().to_array()
  let plain = owner_chunks(published, [])
  let for_zero = if self.cfg.cascade_reannounce &&
    self.cfg.worker_slot != b'\x00' {
    owner_chunks(published, self.local_pull_namespaces())
  } else {
    plain
  }
  for (slot, addr) in self.sibling_loops {
    if slot == self.cfg.worker_slot ||
      slot.to_int() >= self.cfg.workers ||
      addr.is_empty() {
      continue
    }
    let chunks = if slot == b'\x00' { for_zero } else { plain }
    for i, chunk in chunks {
      let index = if i + 1 == chunks.length() {
        i.reinterpret_as_uint() | 0x80000000U
      } else {
        i.reinterpret_as_uint()
      }
      guard encode_l2_ctrl_frame(loop_op_owner_snapshot, index, chunk[:])
        is Some(frame) &&
        self.write_l2_ctrl_frames(addr, frame) else {
        break
      }
    }
  }
}

///|
/// A missing or invalid chunk must never silently withdraw live routes.
fn SiblingPulls::receive(
  self : SiblingPulls,
  index : UInt32,
  raw : BytesView,
) -> Array[(@wire.TrackNamespace, UInt16)]? {
  let seq = index & 0x7fffffffU
  if seq == 0U {
    self.pending.clear()
    self.next_chunk = 0U
  }
  if seq != self.next_chunk {
    return None
  }
  self.next_chunk = 0U
  let mut off = 0
  while off < raw.length() {
    if off + 4 > raw.length() ||
      self.pending.length() >= @cluster.default_max_routes * 2 {
      return None
    }
    let origin = (raw[off].to_int() << 8) | raw[off + 1].to_int()
    let len = (raw[off + 2].to_int() << 8) | raw[off + 3].to_int()
    off += 4
    if len > max_owner_namespace_bytes || off + len > raw.length() {
      return None
    }
    guard decode_ns_body(raw[off:off + len]) is Some(ns) else { return None }
    if ns.parts.is_empty() {
      return None
    }
    self.pending.push((ns, origin.to_uint16()))
    off += len
  }
  if (index & 0x80000000U) == 0U {
    self.next_chunk = seq + 1U
    return None
  }
  let completed = self.pending.copy()
  self.pending.clear()
  Some(completed)
}

///|
fn WorkerRuntime::receive_owner_snapshot(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  slot : Byte,
  index : UInt32,
  raw : BytesView,
  now_ms : UInt64,
) -> Unit {
  let state = match self.sibling_pulls.get(slot) {
    Some(s) => s
    None => {
      let s = SiblingPulls::new(now_ms)
      self.sibling_pulls[slot] = s
      s
    }
  }
  guard state.receive(index, raw) is Some(entries) else { return }
  self.apply_owner_snapshot(ctx, slot, state, entries, now_ms)
}

///|
fn WorkerRuntime::expire_sibling_owners(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_ms : UInt64,
) -> Unit {
  let stale : Array[Byte] = []
  for slot, state in self.sibling_pulls {
    if now_ms >= state.seen_ms + @cluster.default_lease_ttl_ms {
      stale.push(slot)
    }
  }
  for slot in stale {
    self.apply_owner_snapshot(ctx, slot, self.sibling_pulls[slot], [], now_ms)
    self.sibling_pulls.remove(slot)
  }
}

///|
fn WorkerRuntime::apply_owner_snapshot(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  slot : Byte,
  state : SiblingPulls,
  entries : Array[(@wire.TrackNamespace, UInt16)],
  now_ms : UInt64,
) -> Unit {
  state.seen_ms = now_ms
  state.pulls.clear()
  let wanted : Map[Bytes, @wire.TrackNamespace] = Map([])
  for (ns, origin) in entries {
    if is_system_reserved_namespace(ns) && slot != b'\x00' {
      continue
    }
    if origin == 0 {
      wanted[lease_key(ns)] = ns
    } else if self.cfg.worker_slot == b'\x00' && self.cfg.cascade_reannounce {
      state.pulls.push((ns, origin))
    }
  }
  let removed : Array[@wire.TrackNamespace] = []
  for key, (ns, slots) in self.sibling_ns_owners {
    if slots.contains(slot) {
      if wanted.contains(key) {
        wanted.remove(key)
      } else {
        removed.push(ns)
      }
    }
  }
  let now_us = ctx.clock.now_us()
  for ns in removed {
    self.remove_sibling_ns(ns, slot)
    if !self.has_any_sibling_ns(ns) {
      self.fanout_external_ns_event(ctx, ns, false, now_us)
    }
  }
  for _, ns in wanted {
    let had = self.has_any_sibling_ns(ns)
    self.record_sibling_ns(ns, slot)
    if !had && self.has_any_sibling_ns(ns) {
      self.fanout_external_ns_event(ctx, ns, true, now_us)
    }
  }
  if !wanted.is_empty() {
    // Only new ownership remains in wanted. A renewal must neither launch
    // duplicate probes nor reset unrelated subscribers' retry deadlines.
    self.refresh_subscription_sources(ns => {
      let parts = ns.parts.copy()
      while !parts.is_empty() {
        if wanted.contains(lease_key({ parts, })) {
          return true
        }
        ignore(parts.pop())
      }
      false
    })
    self.wake_all_rendezvous(ctx, now_us)
  }
}

///|
fn WorkerRuntime::collect_cascade_pulls(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_ms : UInt64,
) -> Array[(@wire.TrackNamespace, @cluster.RouteOrigin)] {
  let pulls = self.local_pull_namespaces()
  for _, state in self.sibling_pulls {
    if state.seen_ms + @cluster.default_lease_ttl_ms > now_ms {
      pulls.append(state.pulls)
    }
  }
  let out : Array[(@wire.TrackNamespace, @cluster.RouteOrigin)] = []
  for (ns, origin) in pulls {
    let origins = ctx.dir.lookup_route_origins(
      ns,
      exclude_node=self.cfg.node_id,
      now_ms~,
    )
    for rt in origins {
      if rt.origin_node == origin {
        out.push((ns, rt))
        break
      }
    }
  }
  out
}
