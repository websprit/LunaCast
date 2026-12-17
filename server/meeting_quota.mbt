///|
/// Relay and benchmark roles retain their transport defaults. Meeting workers
/// use finite budgets even when an operator omits the optional CLI limits.
fn LunaCastConfig::meeting_mode(self : LunaCastConfig) -> Bool {
  self.server_mode == Sfu && self.auto_room_catalog
}

///|
fn LunaCastConfig::public_connection_limit(self : LunaCastConfig) -> Int32 {
  if self.max_client_connections > 0 {
    self.max_client_connections
  } else if self.meeting_mode() {
    256
  } else {
    16384
  }
}

///|
fn LunaCastConfig::public_ingress_bps(self : LunaCastConfig) -> Int32 {
  if self.max_ingress_bps > 0 {
    self.max_ingress_bps
  } else if self.meeting_mode() {
    12_000_000
  } else {
    0
  }
}

///|
fn LunaCastConfig::publication_limit(self : LunaCastConfig) -> Int32 {
  if self.max_publish_ops_per_track == 0 && self.meeting_mode() {
    120
  } else {
    self.max_publish_ops_per_track
  }
}

///|
fn WorkerRuntime::at_client_limit(self : WorkerRuntime) -> Bool {
  self.conns.length() + self.active_ws_conns >=
  self.cfg.public_connection_limit()
}

///|
/// Debit each incoming application byte before parsing any stream or datagram.
/// A one-second burst (at least 64 KiB for setup) is separate from the JWT
/// outbound media budget. Close over-budget peers rather than dropping chunks.
priv struct IngressBudget {
  bps : Int64
  capacity : Int64
  mut credit : Int64
  mut last_ms : UInt64
}

///|
fn IngressBudget::new(rate : Int32) -> IngressBudget {
  let bps = rate.to_int64()
  let capacity = (bps * 1000L).max(65536L * 8000L)
  { bps, capacity, credit: capacity, last_ms: 0UL, }
}

///|
fn IngressBudget::allow(
  self : IngressBudget,
  size : Int32,
  now_ms : UInt64,
) -> Bool {
  if self.bps <= 0L || size == 0 {
    return true
  }
  if now_ms > self.last_ms {
    let dt = (now_ms - self.last_ms).min(1_000_000_000UL).reinterpret_as_int64()
    self.credit = (self.credit + dt * self.bps).min(self.capacity)
    self.last_ms = now_ms
  }
  let cost = size.to_int64() * 8000L
  if cost > self.credit {
    return false
  }
  self.credit -= cost
  true
}

///|
fn IngressBudget::allow_event(
  self : IngressBudget,
  ev : @driver.PeerEvent,
  now_ms : UInt64,
) -> Bool {
  match ev {
    Readable(_, bytes, _) | Datagram(bytes) =>
      self.allow(bytes.length(), now_ms)
    _ => true
  }
}

///|
/// Count authorized connections, including catalog-only subscriptions. Holding
/// slots until disconnect also bounds rapid subscribe/unsubscribe churn.
priv struct RoomAdmission {
  rooms : Map[String, Int32]
  peers : Map[@relay.PeerId, Array[String]]
  room_limit : Int32
  peer_limit : Int32
}

///|
fn RoomAdmission::new(cfg? : LunaCastConfig) -> RoomAdmission {
  let (room_limit, peer_limit) = match cfg {
    Some(c) if c.meeting_mode() =>
      (c.max_rooms_per_node, c.max_participants_per_room)
    _ => (0, 0)
  }
  { rooms: Map([]), peers: Map([]), room_limit, peer_limit, }
}

///|
fn RoomAdmission::reserve(
  self : RoomAdmission,
  peer : @relay.PeerId,
  ns : @wire.TrackNamespace,
) -> Bool {
  if self.room_limit == 0 {
    return true
  }
  guard extract_room_id_from_ns(ns) is Some(room) else { return true }
  let joined = self.peers.get(peer).unwrap_or([])
  if joined.contains(room) {
    return true
  }
  let count = self.rooms.get(room).unwrap_or(0)
  if count >= self.peer_limit ||
    joined.length() >= 32 ||
    (count == 0 && self.rooms.length() >= self.room_limit) {
    return false
  }
  joined.push(room)
  self.peers[peer] = joined
  self.rooms[room] = count + 1
  true
}

///|
fn RoomAdmission::admit(
  self : RoomAdmission,
  peer : @relay.PeerId,
  ns : @wire.TrackNamespace,
  session : @session.MoqtSession,
  stream_id : UInt64,
) -> Bool {
  if self.reserve(peer, ns) {
    return true
  }
  ignore(
    session.respond_error(
      stream_id,
      @wire.req_err_excessive_load,
      reason=b"room connection limit reached",
    ),
  )
  false
}

///|
fn RoomAdmission::release(self : RoomAdmission, peer : @relay.PeerId) -> Unit {
  if self.peers.get(peer) is Some(joined) {
    self.peers.remove(peer)
    for room in joined {
      let count = self.rooms.get(room).unwrap_or(0)
      if count <= 1 {
        self.rooms.remove(room)
      } else {
        self.rooms[room] = count - 1
      }
    }
  }
}
