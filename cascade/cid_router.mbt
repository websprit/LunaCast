///|
/// Pure-MoonBit Multi-Worker UDP Dispatcher (`--dispatch=pure`, zero C dependencies, unprivileged,
/// identical across Linux / macOS / Windows):
/// - Decodes LunaCast's 8-byte two-level routing CID (`cid`) on every short-header and
///   routed long-header packet so client IP / source-port NAT migrations **always** hit the exact
///   owning `worker_slot` with **0 connection drops** and **0 sibling crash blast radius**.
/// - Steers unrouted `Initial` / `0-RTT` packets via a bounded 512-slot source-affinity ring
///   across healthy workers, halting new `Initial` intake immediately when `draining == true`
///   while continuing to forward existing `Routed` sessions cleanly during `GOAWAY` drain.
/// - Preserves the unified external server UDP source port on return traffic via the 10-byte
///   `encode_udp_proxy_envelope` channel.

///|
let affinity_ring_cap : Int32 = 512

///|
priv struct InitialAffinitySlot {
  addr : @socket.Addr?
  worker_slot : Byte
}

///|
#derive(Eq, Debug)
pub(all) struct CidRouterStats {
  mut routed_packets : UInt64
  mut initial_packets : UInt64
  mut return_packets : UInt64
  mut dropped_invalid : UInt64
  mut dropped_draining_initial : UInt64
  mut dropped_dead_worker : UInt64
  mut dropped_untrusted_return : UInt64
}

///|
pub fn CidRouterStats::new() -> CidRouterStats {
  {
    routed_packets: 0UL,
    initial_packets: 0UL,
    return_packets: 0UL,
    dropped_invalid: 0UL,
    dropped_draining_initial: 0UL,
    dropped_dead_worker: 0UL,
    dropped_untrusted_return: 0UL,
  }
}

///|
pub struct PureCidRouter {
  priv local_node : UInt16
  priv mut secret : @cid.CidSecret
  priv mut prev_secret : @cid.CidSecret?
  priv proxy_auth_key : Bytes
  priv worker_addrs : Array[@socket.Addr]
  priv worker_alive : FixedArray[Bool]
  priv worker_load : FixedArray[Int32]
  priv affinity : FixedArray[InitialAffinitySlot]
  priv mut rr_cursor : Int32
  priv mut draining : Bool
  priv stats : CidRouterStats
}

///|
pub fn PureCidRouter::new(
  local_node~ : UInt16,
  secret~ : @cid.CidSecret,
  worker_addrs~ : Array[@socket.Addr],
  prev_secret? : @cid.CidSecret,
  proxy_auth_key~ : Bytes = b"",
) -> PureCidRouter {
  let n = worker_addrs.length()
  let cnt = if n > 0 { n } else { 1 }
  let alive = FixedArray::make(cnt, true)
  let load = FixedArray::make(cnt, 0)
  let aff = FixedArray::makei(affinity_ring_cap, _ => {
    addr: None,
    worker_slot: b'\x00',
  })
  {
    local_node,
    secret,
    prev_secret,
    proxy_auth_key,
    worker_addrs,
    worker_alive: alive,
    worker_load: load,
    affinity: aff,
    rr_cursor: 0,
    draining: false,
    stats: CidRouterStats::new(),
  }
}

///|
pub fn PureCidRouter::set_draining(self : PureCidRouter, v : Bool) -> Unit {
  self.draining = v
}

///|
pub fn PureCidRouter::is_draining(self : PureCidRouter) -> Bool {
  self.draining
}

///|
pub fn PureCidRouter::set_worker_alive(
  self : PureCidRouter,
  slot : Byte,
  alive : Bool,
) -> Unit {
  let idx = slot.to_int()
  if idx >= 0 && idx < self.worker_addrs.length() {
    self.worker_alive[idx] = alive
  }
}

///|
/// Update a worker's active load metric (e.g., active peers + streams) so new `Initial`
/// handshakes bias toward the least-loaded healthy worker while preserving round-robin fairness.
pub fn PureCidRouter::set_worker_load(
  self : PureCidRouter,
  slot : Byte,
  load : Int32,
) -> Unit {
  let idx = slot.to_int()
  if idx >= 0 && idx < self.worker_addrs.length() {
    self.worker_load[idx] = if load < 0 { 0 } else { load }
  }
}

///|
pub fn PureCidRouter::update_worker_addr(
  self : PureCidRouter,
  slot : Byte,
  addr : @socket.Addr,
) -> Unit {
  let idx = slot.to_int()
  if idx >= 0 && idx < self.worker_addrs.length() {
    self.worker_addrs[idx] = addr
    self.worker_alive[idx] = true
  }
}

///|
pub fn PureCidRouter::rotate_secret(
  self : PureCidRouter,
  next_secret : @cid.CidSecret,
) -> Unit {
  self.prev_secret = Some(self.secret)
  self.secret = next_secret
}

///|
pub fn PureCidRouter::stats(self : PureCidRouter) -> CidRouterStats {
  self.stats
}

///|
fn PureCidRouter::pick_healthy_worker(self : PureCidRouter) -> Int32 {
  let n = self.worker_addrs.length()
  if n == 0 {
    return -1
  }
  let mut best_idx = -1
  let mut best_load = 0x7FFF_FFFF
  for step = 0; step < n; step = step + 1 {
    let idx = (self.rr_cursor + step) % n
    if self.worker_alive[idx] {
      let ld = self.worker_load[idx]
      if best_idx < 0 || ld < best_load {
        best_idx = idx
        best_load = ld
      }
    }
  }
  if best_idx >= 0 {
    self.rr_cursor = (best_idx + 1) % n
  }
  best_idx
}

///|
fn splitmix64(x : UInt64) -> UInt64 {
  let mut z = x + 0x9E37_79B9_7F4A_7C15UL
  z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL
  z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL
  z ^ (z >> 31)
}

///|
fn hash_client_addr_slot(from : @socket.Addr) -> Int32 {
  let key = if from.is_ipv6() {
    let s = from.to_string()
    let mut h = 0xCBF2_9CE4_8422_2325UL
    for i = 0; i < s.length(); i = i + 1 {
      h = (h ^ s.code_unit_at(i).to_uint64()) * 0x100_0000_01B3UL
    }
    splitmix64(h)
  } else {
    splitmix64(
      (from.ip().to_uint64() << 16) | (from.port().to_uint64() & 0xFFFFUL),
    )
  }
  (key & 511UL).to_int()
}

///|
/// O(1) SplitMix64 4-way probed client-address affinity cache (eliminates 512-slot linear scan).
fn PureCidRouter::lookup_or_assign_initial(
  self : PureCidRouter,
  from : @socket.Addr,
) -> Int32 {
  let base = hash_client_addr_slot(from)
  let mut empty_or_stale = -1
  for probe = 0; probe < 4; probe = probe + 1 {
    let pos = (base + probe) & 511
    let e = self.affinity[pos]
    match e.addr {
      Some(saved) =>
        if @driver.addr_eq(saved, from) {
          let idx = e.worker_slot.to_int()
          if idx >= 0 &&
            idx < self.worker_addrs.length() &&
            self.worker_alive[idx] {
            return idx
          }
          empty_or_stale = pos
          break
        }
      None => if empty_or_stale < 0 { empty_or_stale = pos }
    }
  }
  let chosen = self.pick_healthy_worker()
  if chosen < 0 {
    return -1
  }
  let target_pos = if empty_or_stale >= 0 { empty_or_stale } else { base }
  self.affinity[target_pos] = {
    addr: Some(from),
    worker_slot: chosen.to_byte(),
  }
  chosen
}

///|
/// Verify whether `from` matches one of this router's live registered worker addresses.
pub fn PureCidRouter::is_trusted_worker_addr(
  self : PureCidRouter,
  from : @socket.Addr,
) -> Bool {
  for i = 0; i < self.worker_addrs.length(); i = i + 1 {
    if self.worker_alive[i] && @driver.addr_eq(self.worker_addrs[i], from) {
      return true
    }
  }
  false
}

///|
fn is_loopback_bind(addr : String) -> Bool {
  addr.has_prefix("127.") || addr.has_prefix("[::1]:") || addr == "::1"
}

///|
/// Pure decision kernel: classify one incoming client UDP datagram into a target worker UDP
/// `Addr`, independent of socket I/O so unit tests can exhaustively verify NAT migration,
/// drain gating, and worker crash isolation.
pub fn PureCidRouter::classify_client_packet(
  self : PureCidRouter,
  pkt : BytesView,
  client_addr : @socket.Addr,
) -> @socket.Addr? {
  let n = self.worker_addrs.length()
  if n == 0 {
    return None
  }
  // Never attempt CID decoding on client Initial/0-RTT packets (`allow_routed_initial=false`):
  // eliminates the 1/256 random ODCID collision drop and prevents forging CIDs to bypass `draining`.
  let route = @cid.route_udp_packet(
    pkt,
    self.secret,
    prev_secret?=self.prev_secret,
    allow_routed_initial=false,
  )
  match route {
    @cid.Routed(target) => {
      if target.node_id != self.local_node {
        self.stats.dropped_invalid += 1UL
        return None
      }
      let idx = target.worker_slot.to_int()
      if idx < 0 || idx >= n {
        self.stats.dropped_invalid += 1UL
        return None
      }
      if !self.worker_alive[idx] {
        self.stats.dropped_dead_worker += 1UL
        return None
      }
      self.stats.routed_packets += 1UL
      Some(self.worker_addrs[idx])
    }
    @cid.Initial => {
      if self.draining {
        self.stats.dropped_draining_initial += 1UL
        return None
      }
      let idx = self.lookup_or_assign_initial(client_addr)
      if idx < 0 {
        self.stats.dropped_dead_worker += 1UL
        return None
      }
      self.stats.initial_packets += 1UL
      Some(self.worker_addrs[idx])
    }
    @cid.Invalid => {
      self.stats.dropped_invalid += 1UL
      None
    }
  }
}

///|
/// Run the full-duplex pure-MoonBit UDP CID router loop until `should_stop()` returns `true`.
/// - `public_bind_addr`: Unified external UDP port facing browsers and MOQT native clients.
/// - `return_bind_addr`: Local `127.0.0.1:0` return socket receiving worker reply envelopes.
pub async fn PureCidRouter::run(
  self : PureCidRouter,
  public_bind_addr~ : String,
  return_bind_addr~ : String = "127.0.0.1:0",
  on_ready~ : (@socket.Addr, @socket.Addr) -> Unit = (_, _) => (),
  should_stop~ : () -> Bool = () => false,
) -> Unit {
  if !is_loopback_bind(return_bind_addr) {
    raise InvalidHeader(
      "PureCidRouter return_bind_addr must be loopback, got \{return_bind_addr}",
    )
  }
  let pub_sock = @socket.UdpServer(@socket.Addr::parse(public_bind_addr[:]))
  let ret_sock = @socket.UdpServer(@socket.Addr::parse(return_bind_addr[:]))
  let mut closed = false
  let close_all = fn() {
    if !closed {
      closed = true
      pub_sock.close()
      ret_sock.close()
    }
  }
  defer close_all()
  on_ready(pub_sock.addr, ret_sock.addr)

  @async.with_task_group(group => {
    // Watchdog to unblock sockets cleanly when `should_stop()` flips true.
    group.spawn_bg(no_wait=true, () => {
      while !should_stop() {
        @async.sleep(15)
      }
      close_all()
    })

    // Return-path coroutine: Worker -> ret_sock -> verify source + MAC -> pub_sock.sendto(client)
    group.spawn_bg(no_wait=true, () => {
      let rbuf = FixedArray::make(65536, b'\x00')
      while !should_stop() {
        let res = Some(ret_sock.recvfrom(rbuf)) catch {
          e => if @async.is_being_cancelled() { raise e } else { None }
        }
        guard res is Some((n, worker_from)) else {
          if should_stop() || closed {
            break
          }
          continue
        }
        if n <= 10 {
          continue
        }
        if !self.is_trusted_worker_addr(worker_from) {
          self.stats.dropped_untrusted_return += 1UL
          continue
        }
        let view = rbuf.unsafe_reinterpret_as_bytes()[0:n]
        match
          @driver.decode_udp_proxy_envelope(
            view,
            auth_key=self.proxy_auth_key[:],
          ) {
          Some((cli_addr, raw_pkt)) => {
            pub_sock.sendto(raw_pkt, cli_addr) catch {
              e => if @async.is_being_cancelled() { raise e } else { () }
            }
            self.stats.return_packets += 1UL
          }
          None => self.stats.dropped_untrusted_return += 1UL
        }
      }
    })

    // Ingress-path coroutine: Client -> pub_sock -> CID classify -> wrap authenticated envelope -> worker
    let ibuf = FixedArray::make(65536, b'\x00')
    while !should_stop() {
      let res = Some(pub_sock.recvfrom(ibuf)) catch {
        e => if @async.is_being_cancelled() { raise e } else { None }
      }
      guard res is Some((n, cli_addr)) else {
        if should_stop() || closed {
          break
        }
        continue
      }
      if n <= 0 {
        continue
      }
      let view = ibuf.unsafe_reinterpret_as_bytes()[0:n]
      if self.classify_client_packet(view, cli_addr) is Some(worker_addr) {
        let env = @driver.encode_udp_proxy_envelope(
          cli_addr,
          view,
          auth_key=self.proxy_auth_key[:],
        )
        ret_sock.sendto(env, worker_addr) catch {
          e => if @async.is_being_cancelled() { raise e } else { () }
        }
      }
    }
  })
}
