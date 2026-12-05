///|
/// Native UDP QUIC server driver (L0) with:
/// - 8-byte two-level routing CID generation (`src/cid`) seeded from OS CSPRNG
/// - Microsecond monotonic clock (`@bench.monotonic_clock_start/end`) for smooth RFC 9002 pacing
/// - Bounded per-connection QUIC flow-control defaults (256 KiB conn / 64 KiB stream / 32 streams)
/// - Decoupled RX / TX coroutines with observable error counters (`DriverStats`)
/// - Timer-throttled `on_drain` maintenance (never O(N)-scanning all connections per RX packet)
/// - Clean `should_stop` shutdown that flushes final `CONNECTION_CLOSE` packets without hanging

///|
/// Zero-allocation microsecond monotonic clock backed by OS `CLOCK_MONOTONIC`.
pub struct MonotonicClock {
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
  }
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
pub struct ServerStreamAlloc {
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
pub struct ServerBidiAlloc {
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
/// Build a `@conn.Endpoint[A]` wired with LunaCast's 8-byte routing CID generator
/// and ChaCha20-first TLS 1.3 server config. Verifies OS CSPRNG health before creating the endpoint.
pub fn[A] build_quic_endpoint(
  cfg : QuicServerConfig,
  cert : ServerCert,
  rand~ : (Int32) -> Bytes = system_rand,
) -> @conn.Endpoint[A] raise {
  ignore(crypto_rand(1))
  let safe_stream_data = if cfg.initial_max_stream_data_bytes > 1_048_576UL {
    1_048_576UL
  } else {
    cfg.initial_max_stream_data_bytes
  }
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    max_datagram: cfg.max_datagram_bytes,
    max_frame: cfg.max_frame_bytes,
    max_ack_delay: cfg.max_ack_delay_us,
    initial_max_data: cfg.initial_max_data_bytes,
    initial_max_stream_data: safe_stream_data,
    streams_bidi: cfg.streams_bidi,
    streams_uni: cfg.streams_uni,
    max_datagram_frame_size: cfg.max_datagram_frame_size,
  }
  let tls_srv = build_tls_server(cert, alpn=cfg.alpn)
  let cid_gen = @cid.CidGenerator::new(
    node_id=cfg.node_id,
    worker_slot=cfg.worker_slot,
    secret=cfg.cid_secret,
  )
  @conn.Endpoint::server(quic_cfg, tls_srv, rand~, cid=() => {
    cid_gen.generate(rand)
  })
}

///|
/// Find the earliest RFC 9002 pacing release timestamp across active sessions.
pub fn[A] earliest_paced_us(
  endpoint : @conn.Endpoint[A],
  now_us : Int64,
) -> Int64? {
  let mut best : Int64? = None
  for _, sess in endpoint.conns {
    if sess.sender.paced_at(now_us) is Some(at) {
      match best {
        None => best = Some(at)
        Some(prev) => if at < prev { best = Some(at) }
      }
    }
  }
  best
}

///|
/// Drain pending outgoing QUIC packets from `endpoint` to `udp_srv` with error counting.
pub async fn drain_endpoint_out(
  endpoint : @conn.Endpoint[@socket.Addr],
  udp_srv : @socket.UdpServer,
  clock : MonotonicClock,
  max_burst~ : Int32 = 64,
  stats? : DriverStats,
) -> Int32 {
  let mut sent = 0
  while sent < max_burst {
    let next = endpoint.poll_out(clock.now_us()) catch {
      _ => {
        if stats is Some(st) {
          st.poll_out_errors += 1UL
        }
        None
      }
    }
    match next {
      Some((pkt, to)) => {
        udp_srv.sendto(pkt, to) catch {
          _ => if stats is Some(st) { st.sendto_errors += 1UL }
        }
        if stats is Some(st) {
          st.packets_out += 1UL
        }
        sent += 1
      }
      None => break
    }
  }
  sent
}

///|
/// Run a single-threaded QUIC UDP server event loop until `should_stop()` is true.
/// - `on_session` runs synchronously for each session woken by incoming UDP packets or timers.
/// - `on_drain` runs on the timer cadence (never O(N) per incoming UDP packet).
pub async fn run_quic_udp_server(
  cfg : QuicServerConfig,
  cert : ServerCert,
  on_ready~ : (@socket.Addr) -> Unit,
  on_session~ : (@conn.Session[@socket.Addr], Int64) -> Unit,
  on_drain~ : (@conn.Endpoint[@socket.Addr], Int64) -> Unit = (_, _) => (),
  should_stop~ : () -> Bool = () => false,
  stats? : DriverStats,
) -> Unit {
  let endpoint : @conn.Endpoint[@socket.Addr] = build_quic_endpoint(cfg, cert)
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
  on_ready(udp_srv.addr)

  let clock = MonotonicClock::start()
  let mut cached_wall_sec = @async.now() / 1000L

  let tx_wake = @async.Queue(kind=Unbounded)
  let mut tx_active = false
  let kick_tx = fn() -> Unit {
    if !tx_active {
      tx_active = true
      ignore(tx_wake.try_put(()) catch { _ => false })
    }
  }

  @async.with_task_group() <| group => {
    // Dedicated TX + RFC 9002 pacing coroutine (sole writer to `udp_srv.sendto`)
    group.spawn_bg(no_wait=true) <| () => {
      while !should_stop() {
        let _ = tx_wake.get() catch { _ => break }
        if should_stop() {
          ignore(
            drain_endpoint_out(endpoint, udp_srv, clock, max_burst=256, stats?),
          )
          close_srv()
          break
        }
        while !should_stop() {
          let sent = drain_endpoint_out(
            endpoint,
            udp_srv,
            clock,
            max_burst=64,
            stats?,
          )
          if sent >= 64 {
            continue
          }
          let now = clock.now_us()
          match earliest_paced_us(endpoint, now) {
            Some(next_us) =>
              if next_us - now <= 1_000L {
                @async.pause()
              } else {
                @async.sleep(1)
              }
            None => break
          }
        }
        tx_active = false
        let now_after = clock.now_us()
        let late = endpoint.poll_out(now_after) catch {
          _ => {
            if stats is Some(st) {
              st.poll_out_errors += 1UL
            }
            None
          }
        }
        match late {
          Some((pkt, to)) => {
            udp_srv.sendto(pkt, to) catch {
              _ => if stats is Some(st) { st.sendto_errors += 1UL }
            }
            if stats is Some(st) {
              st.packets_out += 1UL
            }
            kick_tx()
          }
          None =>
            if earliest_paced_us(endpoint, now_after) is Some(_) {
              kick_tx()
            }
        }
        if should_stop() {
          ignore(
            drain_endpoint_out(endpoint, udp_srv, clock, max_burst=256, stats?),
          )
          close_srv()
          break
        }
      }
    }

    // Background timer loop for QUIC PTO, periodic `on_drain`, and graceful `should_stop` wakeup
    let tick_ms = if cfg.tick_interval_ms < 1 {
      1
    } else {
      cfg.tick_interval_ms
    }
    group.spawn_bg(no_wait=true) <| () => {
      while !should_stop() {
        @async.sleep(tick_ms)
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
      @async.pause()
      close_srv()
    }

    // Hot path UDP receive loop (64 KiB reusable buffer; never runs O(N) on_drain per packet)
    let rbuf = FixedArray::make(65536, b'\x00')
    while !should_stop() {
      let (n, from) = udp_srv.recvfrom(rbuf) catch {
        _ => if should_stop() || srv_closed { break } else { continue }
      }
      if n <= 0 {
        continue
      }
      let pkt = Bytes::from_array(rbuf[:n])
      let us = clock.now_us()
      if stats is Some(st) {
        st.packets_in += 1UL
      }
      endpoint.recv(pkt, from, us, wall=cached_wall_sec) catch {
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
        @async.pause()
        close_srv()
        break
      }
    }
  }
}
