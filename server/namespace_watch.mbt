///|
/// The directory snapshot can include a publication whose change event is
/// still queued. Merge both inputs per request, never across subscribers.
/// The trie reports individual local sources. The external view already
/// coalesces L2 and L3 owners and only reports the final withdrawal.
priv struct NamespaceSources {
  suffix : @wire.TrackNamespace
  mut local_count : Int32
  mut external : Bool
}

///|
priv struct NamespaceWatch {
  prefix : @wire.TrackNamespace
  known : Map[Bytes, NamespaceSources]
  mut key_bytes : Int32
  mut cancelled : Bool
}

///|
fn NamespaceWatch::new(prefix : @wire.TrackNamespace) -> NamespaceWatch {
  { prefix, known: Map([]), key_bytes: 0, cancelled: false, }
}

///|
fn NamespaceWatch::update(
  self : NamespaceWatch,
  moqt : @session.MoqtSession,
  sid : UInt64,
  suffix : @wire.TrackNamespace,
  announce : Bool,
  external~ : Bool,
) -> Bool {
  if self.cancelled {
    return false
  }
  let key = lease_key(suffix)
  let prior = self.known.get(key)
  let state = match prior {
    Some(entry) => entry
    None => {
      guard announce else { return false }
      // Fail the request instead of evicting visible suffixes and losing
      // the corresponding DONEs. RequestClosed releases the trie entry.
      if self.known.length() >= 4096 ||
        key.length() > 512 * 1024 - self.key_bytes {
        self.cancelled = true
        self.known.clear()
        self.key_bytes = 0
        return moqt.cancel_request(sid)
      }
      let entry : NamespaceSources = {
        suffix,
        local_count: 0,
        external: false,
      }
      self.known[key] = entry
      self.key_bytes += key.length()
      entry
    }
  }
  if external {
    state.external = announce
  } else if announce {
    state.local_count += 1
  } else if state.local_count > 0 {
    state.local_count -= 1
  }
  if state.external || state.local_count > 0 {
    return prior is None &&
      moqt.send_namespace_msg(sid, Namespace(suffix~, params=[]))
  }
  self.known.remove(key)
  self.key_bytes -= key.length()
  moqt.send_namespace_msg(sid, NamespaceDone(suffix~))
}

///|
fn NamespaceWatch::begin(
  self : NamespaceWatch,
  moqt : @session.MoqtSession,
  sid : UInt64,
  initial : Array[@relay.NamespaceNotify],
  external : Array[@wire.TrackNamespace],
) -> Unit {
  guard moqt.respond_ok(sid) else { return }
  for note in initial {
    if note is Announced(suffix~, ..) {
      ignore(self.update(moqt, sid, suffix, true, external=false))
    }
  }
  for suffix in external {
    ignore(self.update(moqt, sid, suffix, true, external=true))
  }
}

///|
fn send_local_namespace_event(
  moqt : @session.MoqtSession,
  streams : Array[(UInt64, SubStreamKind)],
  note : @relay.NamespaceNotify,
) -> Bool {
  let (request, suffix, announce) = match note {
    Announced(request_id~, suffix~, ..) => (request_id, suffix, true)
    Done(request_id~, suffix~, ..) => (request_id, suffix, false)
  }
  for (sid, kind) in streams {
    if kind is SubNamespace(rid, watch) && rid == request {
      return watch.update(moqt, sid, suffix, announce, external=false)
    }
  }
  false
}

///|
fn send_external_namespace_event(
  moqt : @session.MoqtSession,
  streams : Array[(UInt64, SubStreamKind)],
  ns : @wire.TrackNamespace,
  announce : Bool,
) -> Bool {
  let mut sent = false
  for (sid, kind) in streams {
    if kind is SubNamespace(_, watch) &&
      extract_ns_suffix(watch.prefix, ns) is Some(suffix) &&
      watch.update(moqt, sid, suffix, announce, external=true) {
      sent = true
    }
  }
  sent
}

///|
/// A change feed can lose a delta (including when two nodes share a
/// directory in-process). Repair only active watches after a successful
/// directory sync. Withdraw first so a replacement can reuse the budget.
fn NamespaceWatch::reconcile(
  self : NamespaceWatch,
  moqt : @session.MoqtSession,
  sid : UInt64,
  current : Array[@wire.TrackNamespace],
) -> Bool {
  let present : Set[Array[Bytes]] = Set([])
  let mut sent = false
  for suffix in current {
    present.insert(suffix.parts)
  }
  let removed = []
  for _, state in self.known {
    if state.external && !present.contains(state.suffix.parts) {
      removed.push(state.suffix)
    }
  }
  for suffix in removed {
    if self.update(moqt, sid, suffix, false, external=true) {
      sent = true
    }
  }
  for suffix in current {
    if self.update(moqt, sid, suffix, true, external=true) {
      sent = true
    }
  }
  sent
}

///|
/// Bound directory queries per tick and rotate over connections. Idle
/// workers without namespace subscriptions perform no snapshot queries.
fn WorkerRuntime::reconcile_namespace_watches(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_us : Int64,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut visited = 0
  let mut left = 8
  let scan = fn(
    moqt : @session.MoqtSession,
    streams : Array[(UInt64, SubStreamKind)],
  ) {
    let mut sent = false
    for (sid, kind) in streams {
      if left == 0 {
        break
      }
      guard kind is SubNamespace(_, watch) && !watch.cancelled else { continue }
      visited += 1
      if visited <= self.namespace_cursor {
        continue
      }
      left -= 1
      let snapshot = self.query_external_ns_suffixes(ctx, watch.prefix, now_ms)
      if watch.reconcile(moqt, sid, snapshot) {
        sent = true
      }
    }
    sent
  }
  let pump = fn(
    peers : Map[Bytes, ActivePeerConn],
    sessions : Map[Bytes, @driver.QuicPeer],
  ) {
    for cid, pc in peers {
      if left == 0 {
        break
      }
      if !pc.closed &&
        scan(pc.moqt, pc.req_streams) &&
        sessions.get(cid) is Some(sess) {
        pc.flush_moqt(sess, now_us)
      }
    }
  }
  pump(self.conns, self.sess_refs)
  pump(self.mesh_conns, self.mesh_sess_refs)
  for _, wp in self.ws_peers {
    if left == 0 {
      break
    }
    if scan(wp.moqt, wp.req_streams) {
      (wp.wake_rx_fn)()
    }
  }
  self.namespace_cursor = if left == 0 { visited } else { 0 }
}
