///|
/// Pure-MoonBit Multi-Worker UDP Dispatcher (`--dispatch=pure`, zero C dependencies, unprivileged,
/// identical across Linux / macOS / Windows):
/// - Decodes LunaCast's 8-byte two-level routing CID (`cid`) on every short-header and
///   routed long-header packet so client IP / source-port NAT migrations **always** hit the exact
///   owning `worker_slot` with **0 connection drops** and **0 sibling crash blast radius**.
/// - Steers unrouted `Initial` / `0-RTT` packets via a bounded 4096-slot 8-way TTL source-affinity
///   table across healthy workers (never overwriting active in-flight handshakes, falling back to
///   stateless consistent source hashing under flood saturation), halting new `Initial` intake
///   immediately when `draining == true` while continuing to forward existing `Routed` sessions
///   cleanly during `GOAWAY` drain.
/// - Preserves the unified external server UDP source port on return traffic via the 10-byte
///   `encode_udp_proxy_envelope` channel.

///|
let affinity_ring_cap : Int32 = 4096

///|
let affinity_ring_mask : Int32 = 4095

///|
let affinity_probe_ways : Int32 = 8

///|
let initial_affinity_ttl_ms : UInt64 = 15_000UL

///|
priv struct InitialAffinitySlot {
  addr : @socket.Addr?
  worker_slot : Byte
  expires_ms : UInt64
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
struct PureCidRouter {
  local_node : UInt16
  mut secret : @cid.CidSecret
  mut prev_secret : @cid.CidSecret?
  proxy_auth_key : Bytes
  worker_addrs : Array[@socket.Addr]
  worker_alive : FixedArray[Bool]
  worker_load : FixedArray[Int32]
  affinity : FixedArray[InitialAffinitySlot]
  clock : @driver.MonotonicClock
  mut rr_cursor : Int32
  mut draining : Bool
  stats : CidRouterStats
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
    expires_ms: 0UL,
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
    clock: @driver.MonotonicClock::start(),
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
fn PureCidRouter::pick_consistent_healthy_worker(
  self : PureCidRouter,
  addr_hash : UInt64,
) -> Int32 {
  let n = self.worker_addrs.length()
  let mut alive_cnt = 0
  for i = 0; i < n; i = i + 1 {
    if self.worker_alive[i] {
      alive_cnt += 1
    }
  }
  if alive_cnt == 0 {
    return -1
  }
  let target_ord = (addr_hash % alive_cnt.to_uint64()).to_int()
  let mut seen = 0
  for i = 0; i < n; i = i + 1 {
    if self.worker_alive[i] {
      if seen == target_ord {
        return i
      }
      seen += 1
    }
  }
  -1
}

///|
/// O(1) zero-allocation 8-way probed TTL client-address affinity table:
/// - Evicts expired (`now_ms >= expires_ms`) or dead-worker entries automatically.
/// - Never overwrites live in-flight handshake entries when all 8 ways are active; falls back to
///   stateless consistent hashing across healthy workers so both existing and overflow handshakes
///   preserve deterministic worker stickiness.
fn PureCidRouter::lookup_or_assign_initial(
  self : PureCidRouter,
  from : @socket.Addr,
  now_ms : UInt64,
) -> Int32 {
  let addr_hash = @driver.addr_hash64(from)
  let base = (addr_hash & affinity_ring_mask.to_uint64()).to_int()
  let next_exp = now_ms + initial_affinity_ttl_ms
  let mut reclaim_pos = -1
  for probe = 0; probe < affinity_probe_ways; probe = probe + 1 {
    let pos = (base + probe) & affinity_ring_mask
    let e = self.affinity[pos]
    match e.addr {
      Some(saved) => {
        let idx = e.worker_slot.to_int()
        let worker_ok = idx >= 0 &&
          idx < self.worker_addrs.length() &&
          self.worker_alive[idx]
        if @driver.addr_eq(saved, from) {
          if worker_ok {
            self.affinity[pos] = {
              addr: Some(saved),
              worker_slot: e.worker_slot,
              expires_ms: next_exp,
            }
            return idx
          }
          reclaim_pos = pos
          break
        }
        if (!worker_ok || now_ms >= e.expires_ms) && reclaim_pos < 0 {
          reclaim_pos = pos
        }
      }
      None => if reclaim_pos < 0 { reclaim_pos = pos }
    }
  }
  if reclaim_pos < 0 {
    return self.pick_consistent_healthy_worker(addr_hash)
  }
  let chosen = self.pick_healthy_worker()
  if chosen < 0 {
    return -1
  }
  self.affinity[reclaim_pos] = {
    addr: Some(from),
    worker_slot: chosen.to_byte(),
    expires_ms: next_exp,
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
  now_ms? : UInt64,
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
      let ts_ms = match now_ms {
        Some(t) => t
        None => (self.clock.now_us() / 1000L).reinterpret_as_uint64()
      }
      let idx = self.lookup_or_assign_initial(client_addr, ts_ms)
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
      // Cancel both blocked receivers before their owning scope closes the sockets.
      group.return_immediately(())
    })

    // Return-path coroutine: Worker -> ret_sock -> verify source + MAC -> pub_sock.sendto(client)
    group.spawn_bg(no_wait=true, () => {
      let rbuf = FixedArray::make(65536, b'\x00')
      while !should_stop() {
        let res = Some(ret_sock.recvfrom(rbuf)) catch { _ => None }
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
            dir_tag=b"w2r"[:],
          ) {
          Some((cli_addr, raw_pkt)) => {
            pub_sock.sendto(raw_pkt, cli_addr) catch {
              _ => ()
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
      let res = Some(pub_sock.recvfrom(ibuf)) catch { _ => None }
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
          dir_tag=b"r2w"[:],
        )
        ret_sock.sendto(env, worker_addr) catch {
          _ => ()
        }
      }
    }
  })
}
