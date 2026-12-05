///|
/// High-throughput native UDP QUIC server driver (L0) with:
/// - Authenticated two-level 8B QUIC-LB CID generation (`src/cid`)
/// - Microsecond monotonic clock (`@bench.monotonic_clock_start/end`) for smooth RFC 9002 pacing
/// - 64 KiB reusable UDP receive buffer + bulk `Bytes::from_array` ingestion
/// - Decoupled RX / TX coroutines with non-blocking 1ms-bounded pacing wakeup and error isolation
/// - Clean `should_stop` shutdown that flushes final `CONNECTION_CLOSE` packets without hanging
/// - Quota-bounded server-initiated bidirectional stream allocator (`1, 5, 9, ...`)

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
  /// Strictly clamped <= 1_048_576UL (1 MiB) to match `moonquic`'s `Assembler` reassembly limit.
  initial_max_stream_data_bytes : UInt64
  streams_bidi : UInt64
  streams_uni : UInt64
  max_datagram_frame_size : UInt64
  tick_interval_ms : Int32
}

///|
pub fn QuicServerConfig::default(
  bind_addr~ : String = "127.0.0.1:4433",
  node_id~ : UInt16 = 1U.to_uint16(),
  worker_slot~ : Byte = b'\x00',
  cid_secret~ : @cid.CidSecret = @cid.CidSecret::new(0x4C75_6E61_4361_7374UL),
) -> QuicServerConfig {
  {
    bind_addr,
    node_id,
    worker_slot,
    cid_secret,
    alpn: ["h3", "moqt-23"],
    reuse_port_lb: false,
    max_datagram_bytes: 1280L,
    max_frame_bytes: 1180UL,
    max_ack_delay_us: 10_000L,
    initial_max_data_bytes: 16_000_000UL,
    initial_max_stream_data_bytes: 983_040UL,
    streams_bidi: 128UL,
    streams_uni: 128UL,
    max_datagram_frame_size: 1200UL,
    tick_interval_ms: 10,
  }
}

///|
/// Quota-aware allocator for server-initiated bidirectional stream IDs (RFC 9000 §2.1: 1, 5, 9, ...).
/// Tracks peer stream limit to avoid triggering `STREAM_LIMIT_ERROR` (RFC 9000 §4.6).
pub struct ServerBidiAlloc {
  mut next_seq : UInt64
  mut max_streams : UInt64
}

///|
pub fn ServerBidiAlloc::new(
  initial_max_streams~ : UInt64 = 100UL,
) -> ServerBidiAlloc {
  { next_seq: 0UL, max_streams: initial_max_streams, }
}

///|
pub fn ServerBidiAlloc::update_max_streams(
  self : ServerBidiAlloc,
  new_max : UInt64,
) -> Unit {
  if new_max > self.max_streams {
    self.max_streams = new_max
  }
}

///|
/// Allocate the next server-initiated bidirectional stream ID if permitted by `max_streams`.
pub fn ServerBidiAlloc::try_open_bidi(self : ServerBidiAlloc) -> UInt64? {
  if self.next_seq >= self.max_streams {
    return None
  }
  let id = self.next_seq * 4UL + 1UL
  self.next_seq = self.next_seq + 1UL
  Some(id)
}

///|
/// Build a `@conn.Endpoint[A]` wired with LunaCast's authenticated 8-byte two-level CID generator
/// and ChaCha20-first TLS 1.3 server config.
pub fn[A] build_quic_endpoint(
  cfg : QuicServerConfig,
  cert : ServerCert,
  rand~ : (Int32) -> Bytes = system_rand,
) -> @conn.Endpoint[A] raise {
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
/// Find the earliest RFC 9002 pacing release timestamp across all active sessions.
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
/// Drain pending outgoing QUIC packets from `endpoint` to `udp_srv` with per-packet error isolation.
/// Caller must ensure single-writer access to `udp_srv`.
pub async fn drain_endpoint_out(
  endpoint : @conn.Endpoint[@socket.Addr],
  udp_srv : @socket.UdpServer,
  clock : MonotonicClock,
  max_burst~ : Int32 = 64,
) -> Int32 {
  let mut sent = 0
  while sent < max_burst {
    let next = endpoint.poll_out(clock.now_us()) catch { _ => None }
    match next {
      Some((pkt, to)) => {
        // Isolate transient ICMP ECONNREFUSED / EHOSTUNREACH so one dead peer never crashes TX.
        udp_srv.sendto(pkt, to) catch {
          _ => ()
        }
        sent += 1
      }
      None => break
    }
  }
  sent
}

///|
/// Run a single-threaded high-throughput QUIC UDP server event loop until `should_stop()` is true.
/// `on_session` is invoked synchronously whenever a session becomes busy.
pub async fn run_quic_udp_server(
  cfg : QuicServerConfig,
  cert : ServerCert,
  on_ready~ : (@socket.Addr) -> Unit,
  on_session~ : (@conn.Session[@socket.Addr], Int64) -> Unit,
  on_drain~ : (@conn.Endpoint[@socket.Addr], Int64) -> Unit = (_, _) => (),
  should_stop~ : () -> Bool = () => false,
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

  // Single-writer TX coroutine decoupled from RX coroutine so ACKs and flow-control
  // updates (`MAX_STREAM_DATA`, `MAX_STREAMS`) are ingested with minimal latency.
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
          // Flush final CONNECTION_CLOSE packets before socket closes.
          ignore(drain_endpoint_out(endpoint, udp_srv, clock, max_burst=256))
          close_srv()
          break
        }
        while !should_stop() {
          let us = clock.now_us()
          on_drain(endpoint, us)
          let sent = drain_endpoint_out(endpoint, udp_srv, clock, max_burst=64)
          if sent >= 64 {
            continue
          }
          // `poll_out` returned None: all non-paced connections have nothing to send.
          // Cap pacing sleep to 1ms so newly arriving traffic on other connections is never stalled.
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
        let late = endpoint.poll_out(now_after) catch { _ => None }
        match late {
          Some((pkt, to)) => {
            udp_srv.sendto(pkt, to) catch {
              _ => ()
            }
            kick_tx()
          }
          None =>
            if earliest_paced_us(endpoint, now_after) is Some(_) {
              kick_tx()
            }
        }
        if should_stop() {
          ignore(drain_endpoint_out(endpoint, udp_srv, clock, max_burst=256))
          close_srv()
          break
        }
      }
    }

    // Background timer loop for QUIC PTO, idle timeout, and graceful `should_stop` wakeup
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
      // Unblock TX and RX coroutines promptly when `should_stop()` flips from a timer or external signal
      kick_tx()
      @async.pause()
      close_srv()
    }

    // Hot path UDP receive loop (64 KiB reusable buffer prevents coalesced/jumbo truncation)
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
      endpoint.recv(pkt, from, us, wall=cached_wall_sec) catch {
        _ => continue
      }
      for sess in endpoint.take_busy() {
        on_session(sess, us)
      }
      on_drain(endpoint, us)
      kick_tx()
      if should_stop() {
        @async.pause()
        close_srv()
        break
      }
    }
  }
}
