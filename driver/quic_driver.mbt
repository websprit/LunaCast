///|
/// Native UDP QUIC server driver (L0) with:
/// - 8-byte two-level routing CID generation (`cid`) seeded from OS CSPRNG
/// - Microsecond monotonic clock (`@bench.monotonic_clock_start/end`) for smooth RFC 9002 pacing
/// - Bounded per-connection QUIC flow-control defaults (256 KiB conn / 64 KiB stream / 32 streams)
/// - Decoupled RX / TX coroutines with observable error counters (`DriverStats`)
/// - Timer-throttled `on_drain` maintenance (never O(N)-scanning all connections per RX packet)
/// - Clean `should_stop` shutdown that flushes final `CONNECTION_CLOSE` packets without hanging

///|
/// Zero-allocation microsecond monotonic clock backed by OS `CLOCK_MONOTONIC`.
struct MonotonicClock {
  origin : @bench.Timestamp
}

///|
pub fn MonotonicClock::start() -> MonotonicClock {
  { origin: @bench.monotonic_clock_start(), }
}

///|
/// Elapsed microseconds since `start()`, guaranteed >= 1us for QUIC recovery timestamps.
pub fn MonotonicClock::now_us(self : MonotonicClock) -> Int64 {
  let us = @bench.monotonic_clock_end(self.origin).to_int64()
  if us < 1L {
    1L
  } else {
    us
  }
}

///|
/// Observable counters for UDP/QUIC driver errors and packet volume (no silent error swallowing).
#derive(Eq, Debug)
pub(all) struct DriverStats {
  mut packets_in : UInt64
  mut packets_out : UInt64
  mut recv_errors : UInt64
  mut sendto_errors : UInt64
  mut poll_out_errors : UInt64
}

///|
pub fn DriverStats::new() -> DriverStats {
  {
    packets_in: 0UL,
    packets_out: 0UL,
    recv_errors: 0UL,
    sendto_errors: 0UL,
    poll_out_errors: 0UL,
  }
}

///|
/// Congestion control for a QUIC sender. Each endpoint chooses independently.
#derive(Eq, Debug)
pub(all) enum QuicCongestion {
  NewReno
  Bbr
}

///|
pub fn QuicCongestion::parse(value : String) -> QuicCongestion raise {
  match value.to_lower() {
    "newreno" => NewReno
    "bbr" => Bbr
    _ => raise Failure::Failure("--quic-cc must be 'newreno' or 'bbr'")
  }
}

///|
pub fn QuicCongestion::name(self : QuicCongestion) -> String {
  match self {
    NewReno => "newreno"
    Bbr => "bbr"
  }
}

///|
pub fn QuicCongestion::to_moonquic(self : QuicCongestion) -> @conn.Congestion {
  match self {
    NewReno => NewReno
    Bbr => Bbr
  }
}

///|
pub(all) struct QuicServerConfig {
  bind_addr : String
  node_id : UInt16
  worker_slot : Byte
  cid_secret : @cid.CidSecret
  alpn : Array[String]
  reuse_port_lb : Bool
  /// Maximum outgoing UDP payload bytes (default 1280B: IPv6 minimum-MTU safe without DPLPMTUD).
  max_datagram_bytes : Int64
  /// Maximum STREAM frame payload bytes per packet (default 1180B, fits comfortably in 1280B).
  max_frame_bytes : UInt64
  /// Advertised `max_ack_delay` in microseconds.
  max_ack_delay_us : Int64
  initial_max_data_bytes : UInt64
  /// Clamped <= 1_048_576UL (1 MiB) to match `moonquic`'s `Assembler` reassembly limit.
  initial_max_stream_data_bytes : UInt64
  streams_bidi : UInt64
  streams_uni : UInt64
  max_datagram_frame_size : UInt64
  tick_interval_ms : Int32
  /// Maximum concurrent QUIC sessions accepted by this endpoint (`<= 0` disables limit).
  max_connections : Int32
  /// Optional return address of `PureCidRouter` when running behind `--dispatch=pure` multi-worker proxy.
  proxy_return_addr : @socket.Addr?
  /// Optional domain-separated authentication key for `PureCidRouter` UDP proxy envelopes.
  /// When non-empty, both sides attach and verify a 16-byte full-payload HMAC-SHA256 tag.
  proxy_auth_key : Bytes
  /// Optional pre-configured `@tls.Server` (e.g. mTLS `Ask::Required` for inter-node mesh).
  custom_tls_server : @tls.Server?
  /// Graceful `GOAWAY` drain window (ms) held on shutdown while connections remain open.
  drain_grace_ms : Int32
}

///|
/// Safe production defaults with tight per-connection QUIC flow-control caps (256 KiB connection
/// window, 64 KiB stream window, 32 bidi / 32 uni streams) and a fresh OS-CSPRNG CID secret.
pub fn QuicServerConfig::default(
  bind_addr~ : String = "127.0.0.1:4433",
  node_id~ : UInt16 = 1U.to_uint16(),
  worker_slot~ : Byte = b'\x00',
  cid_secret? : @cid.CidSecret,
) -> QuicServerConfig raise {
  let secret = match cid_secret {
    Some(s) => s
    None => random_cid_secret()
  }
  {
    bind_addr,
    node_id,
    worker_slot,
    cid_secret: secret,
    alpn: ["h3", "moqt-23"],
    reuse_port_lb: false,
    max_datagram_bytes: 1280L,
    max_frame_bytes: 1180UL,
    max_ack_delay_us: 10_000L,
    initial_max_data_bytes: 262_144UL,
    initial_max_stream_data_bytes: 65_536UL,
    streams_bidi: 32UL,
    streams_uni: 32UL,
    max_datagram_frame_size: 1200UL,
    tick_interval_ms: 10,
    max_connections: 16_384,
    proxy_return_addr: None,
    proxy_auth_key: b"",
    custom_tls_server: None,
    drain_grace_ms: 0,
  }
}

///|
/// OS-independent `@socket.Addr` equality (avoids macOS/BSD `sockaddr_in.sin_len` byte mismatch
/// between kernel `recvfrom`/`getsockname` addresses and user-constructed `Addr::parse` values).
pub fn addr_eq(a : @socket.Addr, b : @socket.Addr) -> Bool {
  ffi_addr_eq(a, b)
}

///|
/// High-throughput benchmark profile (16 MiB conn / 960 KiB stream windows).
/// Intended ONLY for trusted single-stream throughput benchmarks, not public internet servers.
pub fn QuicServerConfig::high_throughput(
  bind_addr~ : String = "127.0.0.1:4433",
  node_id~ : UInt16 = 1U.to_uint16(),
  worker_slot~ : Byte = b'\x00',
  cid_secret? : @cid.CidSecret,
) -> QuicServerConfig raise {
  let base = QuicServerConfig::default(
    bind_addr~,
    node_id~,
    worker_slot~,
    cid_secret?,
  )
  {
    ..base,
    initial_max_data_bytes: 16_000_000UL,
    initial_max_stream_data_bytes: 983_040UL,
    streams_bidi: 128UL,
    streams_uni: 128UL,
  }
}

///|
/// Quota-aware allocator for server-initiated streams (`1, 5, 9...` for bidi; `3, 7, 11...` for uni).
struct ServerStreamAlloc {
  is_uni : Bool
  mut next_seq : UInt64
  mut max_streams : UInt64
}

///|
pub fn ServerStreamAlloc::new(
  is_uni~ : Bool = false,
  initial_max_streams~ : UInt64 = 100UL,
) -> ServerStreamAlloc {
  { is_uni, next_seq: 0UL, max_streams: initial_max_streams, }
}

///|
pub fn ServerStreamAlloc::update_max_streams(
  self : ServerStreamAlloc,
  new_max : UInt64,
) -> Unit {
  if new_max > self.max_streams {
    self.max_streams = new_max
  }
}

///|
pub fn ServerStreamAlloc::try_open(self : ServerStreamAlloc) -> UInt64? {
  if self.next_seq >= self.max_streams {
    return None
  }
  let base = if self.is_uni { 3UL } else { 1UL }
  let id = self.next_seq * 4UL + base
  self.next_seq = self.next_seq + 1UL
  Some(id)
}

///|
/// Backwards-compatible alias for server-initiated bidirectional stream allocation.
struct ServerBidiAlloc {
  inner : ServerStreamAlloc
}

///|
pub fn ServerBidiAlloc::new(
  initial_max_streams~ : UInt64 = 100UL,
) -> ServerBidiAlloc {
  { inner: ServerStreamAlloc::new(is_uni=false, initial_max_streams~), }
}

///|
pub fn ServerBidiAlloc::update_max_streams(
  self : ServerBidiAlloc,
  new_max : UInt64,
) -> Unit {
  self.inner.update_max_streams(new_max)
}

///|
pub fn ServerBidiAlloc::try_open_bidi(self : ServerBidiAlloc) -> UInt64? {
  self.inner.try_open()
}

///|
fn socket_addr_token_bytes(addr : @socket.Addr) -> Bytes {
  if !addr.is_ipv6() {
    let ip = addr.ip()
    let port = addr.port()
    let out = FixedArray::make(6, b'\x00')
    out[0] = ((ip >> 24) & 0xFFU).to_byte()
    out[1] = ((ip >> 16) & 0xFFU).to_byte()
    out[2] = ((ip >> 8) & 0xFFU).to_byte()
    out[3] = (ip & 0xFFU).to_byte()
    out[4] = ((port >> 8) & 0xFF).to_byte()
    out[5] = (port & 0xFF).to_byte()
    out.unsafe_reinterpret_as_bytes()
  } else {
    let s = addr.to_string()
    let b = Buffer(capacity=s.length())
    b.write_string_utf8(s[:])
    b.to_bytes()
  }
}

///|
/// Build a `@conn.Endpoint[A]` wired with LunaCast's 8-byte routing CID generator
/// and ChaCha20-first TLS 1.3 server config. Verifies OS CSPRNG health before creating the endpoint.
pub fn[A] build_quic_endpoint(
  cfg : QuicServerConfig,
  cert : ServerCert,
  congestion~ : QuicCongestion = NewReno,
  rand~ : (Int32) -> Bytes = system_rand,
  address? : (A) -> Bytes,
) -> @conn.Endpoint[A] raise {
  ignore(crypto_rand(1))
  let safe_stream_data = if cfg.initial_max_stream_data_bytes > 1_048_576UL {
    1_048_576UL
  } else {
    cfg.initial_max_stream_data_bytes
  }
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    idle_timeout: 60_000_000L,
    max_datagram: cfg.max_datagram_bytes,
    max_frame: cfg.max_frame_bytes,
    max_ack_delay: cfg.max_ack_delay_us,
    initial_max_data: cfg.initial_max_data_bytes,
    initial_max_stream_data: safe_stream_data,
    streams_bidi: cfg.streams_bidi,
    streams_uni: cfg.streams_uni,
    max_datagram_frame_size: cfg.max_datagram_frame_size,
  }
  let tls_srv = match cfg.custom_tls_server {
    Some(srv) => srv
    None => build_tls_server(cert, alpn=cfg.alpn)
  }
  let cid_gen = @cid.CidGenerator::new(
    node_id=cfg.node_id,
    worker_slot=cfg.worker_slot,
    secret=cfg.cid_secret,
  )
  // Resolve the process-wide EVP provider before accepting the first handshake.
  // Per-direction contexts still belong to the negotiated 1-RTT keys.
  let app_cipher = if packet_cipher_available() {
    Some(prepare_packet_cipher)
  } else {
    None
  }
  @conn.Endpoint::server(
    quic_cfg,
    tls_srv,
    congestion=congestion.to_moonquic(),
    rand~,
    app_cipher?,
    cid=() => cid_gen.generate(rand),
    address?,
  )
}

///|
/// Enqueue an RFC 9000 `PING` control frame on an established server `Session` when idle for at
/// least `interval_us` (default 10s), eliciting an immediate peer `ACK` so muted / waiting
/// participants never suffer silent QUIC idle timeouts.
pub fn[A] maybe_queue_session_keepalive(
  sess : @conn.Session[A],
  now_us : Int64,
  interval_us~ : Int64 = 10_000_000L,
) -> Bool {
  if sess.phase == Active &&
    sess.app_tx is Some(_) &&
    now_us - sess.last_rx >= interval_us &&
    sess.sender.recovery.in_flight() == 0L {
    sess.sender.queue_control(@frame.Frame::Ping)
    true
  } else {
    false
  }
}

///|
/// Enqueue a PING based on the raw client's handshake timestamp and in-flight
/// bytes. Use `ClientActivity::maybe_queue_keepalive` for established 1-RTT links.
pub fn maybe_queue_client_keepalive(
  cli : @conn.Client,
  now_us : Int64,
  interval_us~ : Int64 = 10_000_000L,
) -> Bool {
  if cli.is_connected() &&
    now_us - cli.last_rx >= interval_us &&
    cli.sender.recovery.in_flight() == 0L {
    cli.sender.queue_control(@frame.Frame::Ping)
    true
  } else {
    false
  }
}

///|
/// Find the earliest RFC 9002 pacing release timestamp across active sessions.
pub fn[A] earliest_paced_us(
  endpoint : @conn.Endpoint[A],
  now_us : Int64,
) -> Int64? {
  let mut best : Int64? = None
  for _, sess in endpoint.conns {
    if sess.sender.send_wakeup_at(now_us) is Some(at) {
      match best {
        None => best = Some(at)
        Some(prev) => if at < prev { best = Some(at) }
      }
    }
  }
  best
}

///|
async fn send_udp_packet(
  udp_srv : @socket.UdpServer,
  pkt : Bytes,
  to : @socket.Addr,
  proxy_return_addr : @socket.Addr?,
  proxy_auth_key : BytesView,
  stats : DriverStats?,
) -> Unit {
  match proxy_return_addr {
    Some(ret) => {
      let env = encode_udp_proxy_envelope(
        to,
        pkt[:],
        auth_key=proxy_auth_key,
        dir_tag=b"w2r"[:],
      )
      udp_srv.sendto(env, ret) catch {
        _ => if stats is Some(st) { st.sendto_errors += 1UL }
      }
    }
    None =>
      udp_srv.sendto(pkt, to) catch {
        _ => if stats is Some(st) { st.sendto_errors += 1UL }
      }
  }
}

///|
/// Drain immediately available packets. Only direct sockets use sendmmsg.
async fn drain_endpoint_out(
  endpoint : @conn.Endpoint[@socket.Addr],
  udp_srv : @socket.UdpServer,
  clock : MonotonicClock,
  batch? : UdpBatch,
  max_burst~ : Int32 = 64,
  proxy_return_addr? : @socket.Addr,
  proxy_auth_key~ : BytesView = b""[:],
  stats? : DriverStats,
) -> Int32 {
  let mut sent = 0
  let mut pending = 0
  while sent < max_burst && !@async.is_being_cancelled() {
    let pair = endpoint.congestion is Bbr &&
      batch is Some(io) &&
      io.enabled &&
      proxy_return_addr is None
    let next = endpoint.poll_out(clock.now_us(), pair~) catch {
      _ => {
        if stats is Some(st) {
          st.poll_out_errors += 1UL
        }
        None
      }
    }
    match next {
      Some((pkt, to)) => {
        if batch is Some(io) && io.enabled && proxy_return_addr is None {
          io.packets[pending] = pkt
          io.peers[pending] = to
          pending += 1
          if pending == io.packets.length() {
            io.flush(udp_srv, pending, stats)
            pending = 0
          }
        } else {
          send_udp_packet(
            udp_srv, pkt, to, proxy_return_addr, proxy_auth_key, stats,
          )
          if stats is Some(st) {
            st.packets_out += 1UL
          }
        }
        sent += 1
      }
      None => break
    }
  }
  if pending > 0 && batch is Some(io) {
    io.flush(udp_srv, pending, stats)
  }
  sent
}

///|
/// A split ClientHello or a retransmission can arrive after its first Initial
/// took the last slot. MoonQUIC accepts both the original DCID and the server
/// CID, but only exposes the latter as a key in Endpoint.conns.
fn admit_quic_packet(
  cfg : QuicServerConfig,
  endpoint : @conn.Endpoint[@socket.Addr],
  full_dcids : Set[BytesView],
  pkt : BytesView,
) -> Bool {
  guard cfg.max_connections > 0 &&
    pkt.length() > 0 &&
    (pkt[0].to_int() & 0x80) != 0 else {
    return true
  }
  // Only a long header can open a session. Invalidate the snapshot before
  // the first such packet after a slot becomes free, even if it fills it.
  if endpoint.count() < cfg.max_connections {
    if !full_dcids.is_empty() {
      full_dcids.clear()
    }
    return true
  }
  match @cid.route_udp_packet(pkt, cfg.cid_secret) {
    Routed(_) => true
    Invalid => false
    Initial => {
      // Index live IDs once per full interval, never once per rejected packet.
      if full_dcids.is_empty() {
        for cid, session in endpoint.conns {
          full_dcids.insert(cid[:])
          full_dcids.insert(session.core.dcid[:])
        }
      }
      // route_udp_packet checked the long-header DCID length and bounds.
      full_dcids.contains(pkt[6:6 + pkt[5].to_int()])
    }
  }
}

///|
/// Run a single-threaded QUIC UDP server event loop until `should_stop()` is true or cancelled.
/// - `on_session` runs synchronously for each session woken by incoming UDP packets or timers.
/// - `on_drain` runs on the timer cadence (never O(N) per incoming UDP packet).
/// - `on_shutdown` runs inside `protect_from_cancel` upon cancellation/stop to emit `GOAWAY` and
///   flush outgoing packets before closing the UDP socket.
pub async fn run_quic_udp_server(
  cfg : QuicServerConfig,
  cert : ServerCert,
  clock~ : MonotonicClock = MonotonicClock::start(),
  congestion~ : QuicCongestion = NewReno,
  on_ready~ : (@socket.Addr) -> Unit,
  on_socket_bound~ : (Int32, @socket.Addr) -> Unit raise = (_, _) => (),
  on_kick_ready~ : (() -> Unit) -> Unit = _ => (),
  on_session~ : (@conn.Session[@socket.Addr], Int64) -> Unit,
  on_drain~ : (@conn.Endpoint[@socket.Addr], Int64) -> Unit = (_, _) => (),
  on_shutdown~ : (@conn.Endpoint[@socket.Addr], Int64) -> Unit = (_, _) => (),
  should_stop~ : () -> Bool = () => false,
  stats? : DriverStats,
) -> Unit {
  let endpoint : @conn.Endpoint[@socket.Addr] = build_quic_endpoint(
    cfg,
    cert,
    congestion~,
    address=socket_addr_token_bytes,
  )
  let udp_srv = @socket.UdpServer(
    @socket.Addr::parse(cfg.bind_addr),
    reuse_port_lb=cfg.reuse_port_lb,
  )
  let mut srv_closed = false
  let close_srv = fn() -> Unit {
    if !srv_closed {
      srv_closed = true
      udp_srv.close()
    }
  }
  defer close_srv()
  let fd = udp_server_raw_fd(udp_srv)
  let batch = if ffi_udp_prepare(fd) && cfg.proxy_return_addr is None {
    Some(UdpBatch::new(fd, udp_srv.addr))
  } else {
    None
  }
  on_socket_bound(fd, udp_srv.addr)
  on_ready(udp_srv.addr)

  let mut cached_wall_sec = @async.now() / 1000L
  let auth_key = cfg.proxy_auth_key[:]
  let tx_lock = @async.Semaphore(1)
  let mut shutdown_done = false
  let graceful_shutdown = async fn() -> Unit {
    if shutdown_done {
      return
    }
    shutdown_done = true
    if !srv_closed {
      tx_lock.acquire()
      defer tx_lock.release()
      if !srv_closed {
        let us = clock.now_us()
        on_shutdown(endpoint, us)
        ignore(
          drain_endpoint_out(
            endpoint,
            udp_srv,
            clock,
            max_burst=512,
            proxy_return_addr?=cfg.proxy_return_addr,
            proxy_auth_key=auth_key,
            stats?,
          ),
        )
        // Hold UDP socket open across `drain_grace_ms` while clients receive GOAWAY and migrate.
        if cfg.drain_grace_ms > 0 && !endpoint.conns.is_empty() {
          let deadline_us = clock.now_us() +
            cfg.drain_grace_ms.to_int64() * 1000L
          while !srv_closed &&
                !endpoint.conns.is_empty() &&
                clock.now_us() < deadline_us {
            @async.sleep(20)
            let t_us = clock.now_us()
            on_drain(endpoint, t_us)
            ignore(
              drain_endpoint_out(
                endpoint,
                udp_srv,
                clock,
                max_burst=256,
                proxy_return_addr?=cfg.proxy_return_addr,
                proxy_auth_key=auth_key,
                stats?,
              ),
            )
          }
        }
      }
    }
  }

  let tx_wake = @async.Queue(kind=Unbounded)
  let mut tx_active = false
  let kick_tx = fn() -> Unit {
    if !tx_active {
      tx_active = true
      ignore(tx_wake.try_put(()) catch { _ => false })
    }
  }
  on_kick_ready(kick_tx)

  let run_loop = async fn() -> Unit {
    @async.with_task_group() <| group => {
      // Dedicated TX + RFC 9002 pacing coroutine
      group.spawn_bg(no_wait=true) <| () => {
        while !should_stop() {
          let _ = tx_wake.get() catch { _ => break }
          if should_stop() {
            break
          }
          let mut spin_budget = 0
          while !should_stop() {
            let sent = {
              tx_lock.acquire()
              defer tx_lock.release()
              if srv_closed {
                0
              } else {
                drain_endpoint_out(
                  endpoint,
                  udp_srv,
                  clock,
                  batch?,
                  max_burst=64,
                  proxy_return_addr?=cfg.proxy_return_addr,
                  proxy_auth_key=auth_key,
                  stats?,
                )
              }
            }
            if sent >= 64 {
              spin_budget = 0
              continue
            }
            let now = clock.now_us()
            match earliest_paced_us(endpoint, now) {
              Some(next_us) =>
                if next_us - now <= 1_000L && spin_budget < 2 {
                  spin_budget += 1
                  @async.pause()
                } else {
                  spin_budget = 0
                  @async.sleep(1)
                }
              None => break
            }
          }
          tx_active = false
          if should_stop() || srv_closed {
            break
          }
          let now_after = clock.now_us()
          let late = {
            tx_lock.acquire()
            defer tx_lock.release()
            if srv_closed {
              None
            } else {
              endpoint.poll_out(now_after) catch {
                _ => {
                  if stats is Some(st) {
                    st.poll_out_errors += 1UL
                  }
                  None
                }
              }
            }
          }
          match late {
            Some((pkt, to)) => {
              {
                tx_lock.acquire()
                defer tx_lock.release()
                if !srv_closed {
                  send_udp_packet(
                    udp_srv,
                    pkt,
                    to,
                    cfg.proxy_return_addr,
                    auth_key,
                    stats,
                  )
                  if stats is Some(st) {
                    st.packets_out += 1UL
                  }
                }
              }
              kick_tx()
            }
            None =>
              if earliest_paced_us(endpoint, now_after) is Some(_) {
                kick_tx()
              }
          }
        }
      }

      // Background timer loop for QUIC PTO, periodic `on_drain`, and graceful `should_stop` flush+wakeup
      let tick_ms = if cfg.tick_interval_ms < 1 {
        1
      } else {
        cfg.tick_interval_ms
      }
      group.spawn_bg(no_wait=true) <| () => {
        while !should_stop() {
          @async.sleep(tick_ms)
          if should_stop() {
            break
          }
          cached_wall_sec = @async.now() / 1000L
          let us = clock.now_us()
          endpoint.tick(us)
          for sess in endpoint.take_busy() {
            on_session(sess, us)
          }
          on_drain(endpoint, us)
          kick_tx()
        }
        kick_tx()
        @async.protect_from_cancel(() => graceful_shutdown())
        group.return_immediately(())
      }

      // Hot path UDP receive loop (64 KiB reusable buffer; never runs O(N) on_drain per packet)
      let rbuf = FixedArray::make(65536, b'\x00')
      let full_dcids : Set[BytesView] = Set([])
      while !should_stop() && !@async.is_being_cancelled() {
        let (n, from) = recv_udp_packet(udp_srv, rbuf, batch) catch {
          _ =>
            if should_stop() || srv_closed || @async.is_being_cancelled() {
              break
            } else {
              continue
            }
        }
        if n <= 0 {
          continue
        }
        let (pkt, peer_addr) = match cfg.proxy_return_addr {
          Some(expected_proxy) => {
            if !addr_eq(from, expected_proxy) {
              continue
            }
            let view = rbuf.unsafe_reinterpret_as_bytes()[0:n]
            match
              decode_udp_proxy_envelope(view, auth_key~, dir_tag=b"r2w"[:]) {
              Some((orig_peer, inner_pkt)) => (inner_pkt, orig_peer)
              None => continue
            }
          }
          None => (Bytes::from_array(rbuf[:n]), from)
        }
        if !admit_quic_packet(cfg, endpoint, full_dcids, pkt[:]) {
          continue
        }
        let us = clock.now_us()
        if stats is Some(st) {
          st.packets_in += 1UL
        }
        endpoint.recv(pkt, peer_addr, us, wall=cached_wall_sec) catch {
          _ => {
            if stats is Some(st) {
              st.recv_errors += 1UL
            }
            continue
          }
        }
        for sess in endpoint.take_busy() {
          on_session(sess, us)
        }
        kick_tx()
        if should_stop() {
          break
        }
      }
    }
  }

  defer @async.protect_from_cancel(() => graceful_shutdown())
  run_loop()
  @async.protect_from_cancel(() => graceful_shutdown())
}
