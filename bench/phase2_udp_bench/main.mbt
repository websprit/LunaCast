///|
/// Phase 2 High-Throughput UDP QUIC Driver Benchmark (real OS UDP 127.0.0.1).
/// Uses `QuicServerConfig::high_throughput()` explicitly so production `QuicServerConfig::default()`
/// retains its tight 256 KiB / 64 KiB anti-DoS flow-control bounds.
///
/// Modes:
///   (default)       In-process single-core benchmark (4 MiB Full-Echo + 16 MiB Server->Client Uni)
///   server <port>   Dedicated 1-core QUIC UDP server pushing 32 MiB uni media stream on connect
///   client <port>   Dedicated 1-core QUIC UDP client receiving the 32 MiB stream

///|
fn bench_shared_p256_cert() -> @driver.ServerCert raise {
  @driver.generate_deterministic_p256_cert(
    Bytes::make(32, b'\x42')[:],
    host="localhost",
    valid_days=10,
  )
}

///|
fn client_quic_cfg_from(srv_cfg : @driver.QuicServerConfig) -> @conn.Config {
  {
    ..@conn.Config::default(),
    max_datagram: srv_cfg.max_datagram_bytes,
    max_frame: srv_cfg.max_frame_bytes,
    max_ack_delay: srv_cfg.max_ack_delay_us,
    initial_max_data: srv_cfg.initial_max_data_bytes,
    initial_max_stream_data: srv_cfg.initial_max_stream_data_bytes,
    streams_bidi: srv_cfg.streams_bidi,
    streams_uni: srv_cfg.streams_uni,
    max_datagram_frame_size: srv_cfg.max_datagram_frame_size,
  }
}

///|
fn make_client(cert_der : Bytes, quic_cfg : @conn.Config) -> @conn.Client raise {
  let scid = @driver.crypto_rand(8)
  let dcid = @driver.crypto_rand(8)
  let params = @conn.Limits::new(
    idle_timeout=30_000UL,
    data=quic_cfg.initial_max_data,
    stream_data_bidi_local=quic_cfg.initial_max_stream_data,
    stream_data_bidi_remote=quic_cfg.initial_max_stream_data,
    stream_data_uni=quic_cfg.initial_max_stream_data,
    streams_bidi=quic_cfg.streams_bidi,
    streams_uni=quic_cfg.streams_uni,
    datagram_frame=quic_cfg.max_datagram_frame_size,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })
  let roots = @x509.Roots::new(certs=[cert_der][:])
  let tls_cli = @tls.Client::new(roots, alpn=["moqt-23"], suites=[
    @record.Suite::ChaCha20Poly1305,
  ])
  @conn.Client::new(
    tls_cli,
    "localhost",
    @conn.encode(params[:]),
    @driver.system_rand,
    dcid,
    scid,
    @async.now() / 1000L,
    cfg=quic_cfg,
  )
}

///|
fn start_client_tx_driver(
  group : @async.TaskGroup[Unit],
  client : @conn.Client,
  udp_cli : @socket.UdpClient,
  clock : @driver.MonotonicClock,
  is_done : () -> Bool,
) -> async () -> Unit {
  let mut draining = false
  let mut drain_again = false
  let flush = async fn() -> Unit {
    if draining {
      drain_again = true
      return
    }
    draining = true
    defer {
      draining = false
    }
    while true {
      drain_again = false
      for pkt in client.poll_out(clock.now_us()) {
        udp_cli.send(pkt) catch {
          _ => ()
        }
      }
      if !drain_again {
        break
      }
    }
  }

  group.spawn_bg(no_wait=true) <| () => {
    while !is_done() {
      let now = clock.now_us()
      match client.sender.paced_at(now) {
        Some(at) =>
          if at - now <= 1_000L {
            @async.pause()
          } else {
            @async.sleep(1)
          }
        None => @async.sleep(2)
      }
      client.tick(clock.now_us())
      flush()
    }
  }
  flush
}

///|
fn feed_session_uni_stream(
  sess : @conn.Session[@socket.Addr],
  media_sid : UInt64?,
  pushed : Ref[Int32],
  total_bytes : Int32,
  chunk : Bytes,
  high_water : UInt64,
) -> Unit {
  guard media_sid is Some(sid) && pushed.val < total_bytes else { return }
  while pushed.val < total_bytes && sess.buffered(sid) < high_water {
    let rem = total_bytes - pushed.val
    let piece = if rem >= chunk.length() {
      chunk
    } else {
      chunk[:rem].to_owned()
    }
    let fin = pushed.val + piece.length() >= total_bytes
    sess.write(sid, piece, fin~)
    pushed.val += piece.length()
  }
}

///|
/// All three workloads use exactly one reliable stream. Wait for FIN even
/// at the expected byte count and fail promptly if the sender ends early.
priv struct BenchDownload {
  total : Int32
  mut received : Int32
  mut finished : Bool
}

///|
fn BenchDownload::new(total : Int32) -> BenchDownload {
  { total, received: 0, finished: false, }
}

///|
fn BenchDownload::on_event(
  self : BenchDownload,
  client : @conn.Client,
  ev : @conn.Event,
) -> Unit raise {
  match ev {
    Readable(sid) => {
      let n = client.read(sid).length()
      guard n <= self.total - self.received else {
        fail("benchmark stream exceeded the expected length")
      }
      self.received += n
      self.finished = client.finished(sid)
      if self.finished && self.received != self.total {
        fail(
          "benchmark stream ended after \{self.received} of \{self.total} bytes",
        )
      }
    }
    Closed(code) | Reset(_, code) | Stopped(_, code) =>
      if !self.finished {
        fail("benchmark stream interrupted with code \{code}")
      }
    _ => ()
  }
}

///|
async fn bench_inproc_echo(
  cert : @driver.ServerCert,
  total_bytes : Int32,
) -> Unit {
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::high_throughput(bind_addr="127.0.0.1:0"),
    alpn: ["moqt-23"],
  }
  let mut srv_addr : @socket.Addr? = None
  let mut done = false
  let mut srv_rx = 0
  let download = BenchDownload::new(total_bytes)
  let clock = @driver.MonotonicClock::start()
  let mut t0_us = 0L

  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      @driver.run_quic_udp_server(
        cfg,
        cert,
        on_ready=addr => srv_addr = Some(addr),
        on_session=(sess, _us) => {
          for ev in sess.take_events() {
            match ev {
              @conn.Event::Readable(sid) => {
                let data = sess.read(sid)
                let fin = sess.finished(sid)
                srv_rx += data.length()
                sess.write(sid, data, fin~)
                if fin {
                  sess.release(sid)
                }
              }
              _ => ()
            }
          }
        },
        should_stop=() => done,
      )
    }

    while srv_addr is None {
      @async.pause()
    }
    guard srv_addr is Some(bound_addr) else { return }
    let udp_cli = @socket.UdpClient(bound_addr)
    defer udp_cli.close()
    let client = make_client(cert.cert_der(), client_quic_cfg_from(cfg))
    let flush_cli = start_client_tx_driver(group, client, udp_cli, clock, () =>
      done)

    let payload = Bytes::make(16_384, b'\x3c')
    let mut sent_total = 0
    let mut started = false

    flush_cli()
    let rbuf = FixedArray::make(65536, b'\x00')
    while !download.finished {
      let n = udp_cli.recv(rbuf)
      if n > 0 {
        client.recv(Bytes::from_array(rbuf[:n]), clock.now_us())
      }
      if client.is_connected() {
        if !started {
          started = true
          t0_us = clock.now_us()
        }
        while sent_total < total_bytes && client.buffered(0UL) < 524_288UL {
          let rem = total_bytes - sent_total
          let chunk = if rem >= payload.length() {
            payload
          } else {
            payload[:rem].to_owned()
          }
          let fin = sent_total + chunk.length() >= total_bytes
          client.write(0UL, chunk, fin~)
          sent_total += chunk.length()
        }
      }
      for ev in client.take_events() {
        download.on_event(client, ev)
      }
      flush_cli()
    }
    done = true
  }
  let elapsed_us = clock.now_us() - t0_us
  let secs = elapsed_us.to_double() / 1_000_000.0
  guard srv_rx == total_bytes else { fail("in-process echo length mismatch") }
  let one_way_mbps = total_bytes.to_double() * 8.0 / (secs * 1_000_000.0)
  println(
    "  [In-Proc Echo 127.0.0.1] \{total_bytes}B x2 (srv_rx=\{srv_rx}B, cli_rx=\{download.received}B) in \{elapsed_us / 1000L}ms | \{one_way_mbps} Mbps 1-way (\{one_way_mbps * 2.0} Mbps total encrypted UDP)",
  )
}

///|
async fn bench_inproc_uni_downlink(
  cert : @driver.ServerCert,
  total_bytes : Int32,
) -> Unit {
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::high_throughput(bind_addr="127.0.0.1:0"),
    alpn: ["moqt-23"],
  }
  let mut srv_addr : @socket.Addr? = None
  let mut done = false
  let download = BenchDownload::new(total_bytes)
  let chunk = Bytes::make(16_384, b'\xab')
  let clock = @driver.MonotonicClock::start()
  let mut t0_us = 0L

  @async.with_task_group() <| group => {
    let mut media_sid : UInt64? = None
    let pushed : Ref[Int32] = Ref(0)
    group.spawn_bg(no_wait=true) <| () => {
      @driver.run_quic_udp_server(
        cfg,
        cert,
        on_ready=addr => srv_addr = Some(addr),
        on_session=(sess, _us) => {
          for ev in sess.take_events() {
            match ev {
              @conn.Event::Connected =>
                if media_sid is None {
                  media_sid = Some(sess.open_uni())
                  t0_us = clock.now_us()
                }
              _ => ()
            }
          }
          feed_session_uni_stream(
            sess, media_sid, pushed, total_bytes, chunk, 524_288UL,
          )
        },
        on_drain=(ep, _us) => {
          for _, sess in ep.conns {
            feed_session_uni_stream(
              sess, media_sid, pushed, total_bytes, chunk, 524_288UL,
            )
          }
        },
        should_stop=() => done,
      )
    }

    while srv_addr is None {
      @async.pause()
    }
    guard srv_addr is Some(bound_addr) else { return }
    let udp_cli = @socket.UdpClient(bound_addr)
    defer udp_cli.close()
    let client = make_client(cert.cert_der(), client_quic_cfg_from(cfg))
    let flush_cli = start_client_tx_driver(group, client, udp_cli, clock, () =>
      done)

    flush_cli()
    let rbuf = FixedArray::make(65536, b'\x00')
    let mut rx_since_ack = 0
    while !download.finished {
      let n = udp_cli.recv(rbuf)
      if n > 0 {
        client.recv(Bytes::from_array(rbuf[:n]), clock.now_us())
        rx_since_ack += 1
      }
      for ev in client.take_events() {
        download.on_event(client, ev)
      }
      if !client.is_connected() || rx_since_ack >= 4 || download.finished {
        rx_since_ack = 0
        flush_cli()
      }
    }
    done = true
  }
  let elapsed_us = clock.now_us() - t0_us
  let secs = elapsed_us.to_double() / 1_000_000.0
  let mbps = total_bytes.to_double() * 8.0 / (secs * 1_000_000.0)
  println(
    "  [In-Proc Uni Downlink 127.0.0.1] \{download.received}B in \{elapsed_us / 1000L}ms | \{mbps} Mbps (single-core running BOTH server+client)",
  )
}

///|
async fn run_dedicated_server(
  port : String,
  total_bytes : Int32,
  on_ready~ : (@socket.Addr) -> Unit,
) -> Unit {
  let cert = bench_shared_p256_cert()
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::high_throughput(bind_addr="127.0.0.1:\{port}"),
    alpn: ["moqt-23"],
  }
  let chunk = Bytes::make(16_384, b'\xab')
  let mut media_sid : UInt64? = None
  let pushed : Ref[Int32] = Ref(0)
  let mut done = false
  @driver.run_quic_udp_server(
    cfg,
    cert,
    on_ready~,
    on_session=(sess, _us) => {
      for ev in sess.take_events() {
        match ev {
          @conn.Event::Connected =>
            if media_sid is None {
              media_sid = Some(sess.open_uni())
            }
          @conn.Event::Closed(_) => {
            let cwnd = sess.sender.window()
            let pace = sess.sender.pacing_rate() * 8.0
            println("  [Server stats] cwnd=\{cwnd}B pace=\{pace}Mbps")
            done = true
          }
          _ => ()
        }
      }
      feed_session_uni_stream(
        sess, media_sid, pushed, total_bytes, chunk, 786_432UL,
      )
    },
    on_drain=(ep, _us) => {
      for _, sess in ep.conns {
        feed_session_uni_stream(
          sess, media_sid, pushed, total_bytes, chunk, 786_432UL,
        )
      }
    },
    should_stop=() => done,
  )
}

///|
async fn run_dedicated_client(port : String, total_bytes : Int32) -> Unit {
  let cert = bench_shared_p256_cert()
  let srv_cfg = @driver.QuicServerConfig::high_throughput()
  let udp_cli = @socket.UdpClient(@socket.Addr::parse("127.0.0.1:\{port}"))
  defer udp_cli.close()
  let client = make_client(cert.cert_der(), client_quic_cfg_from(srv_cfg))
  let clock = @driver.MonotonicClock::start()
  let mut done = false
  let download = BenchDownload::new(total_bytes)
  let mut t0_us : Int64? = None

  @async.with_task_group() <| group => {
    let flush = start_client_tx_driver(group, client, udp_cli, clock, () => done)

    flush()
    let rbuf = FixedArray::make(65536, b'\x00')
    let mut rx_since_ack = 0
    while !download.finished {
      let n = udp_cli.recv(rbuf)
      if n > 0 {
        client.recv(Bytes::from_array(rbuf[:n]), clock.now_us())
        rx_since_ack += 1
      }
      // The MoonQUIC client exposes handshake completion via is_connected.
      // Connected events belong to server sessions.
      let connected = client.is_connected()
      let first = connected && t0_us is None
      if first {
        t0_us = Some(clock.now_us())
      }
      for ev in client.take_events() {
        download.on_event(client, ev)
      }
      if first || !connected || rx_since_ack >= 4 || download.finished {
        rx_since_ack = 0
        flush()
      }
    }
    client.close(0UL, b"done", clock.now_us(), application=true)
    flush()
    done = true
  }
  guard t0_us is Some(start) else { fail("dedicated client never connected") }
  let elapsed_us = (clock.now_us() - start).max(1L)
  let secs = elapsed_us.to_double() / 1_000_000.0
  let mbps = total_bytes.to_double() * 8.0 / (secs * 1_000_000.0)
  println("BENCH_MBPS=\{mbps}")
  println(
    "  [2-Proc 1-Core Server -> Client 127.0.0.1] \{download.received}B in \{elapsed_us / 1000L}ms | \{mbps} Mbps",
  )
}

///|
async fn main {
  run_udp_bench(@env.args())
}

///|
async fn run_udp_bench(
  args : Array[String],
  dedicated_bytes~ : Int32 = 33_554_432,
  echo_bytes~ : Int32 = 4_194_304,
  downlink_bytes~ : Int32 = 16_777_216,
  on_ready~ : (@socket.Addr) -> Unit = addr => println("SERVER_READY \{addr}"),
) -> Unit {
  if args.length() >= 3 && args[1] == "server" {
    run_dedicated_server(args[2], dedicated_bytes, on_ready~)
    return
  }
  if args.length() >= 3 && args[1] == "client" {
    run_dedicated_client(args[2], dedicated_bytes)
    return
  }
  println("=== LunaCast Phase 2: High-Throughput UDP QUIC Driver Benchmark ===")
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=10)
  println("  Cert: ECDSA P-256 (<=14d) SHA-256=\{cert.sha256_hex()}")
  bench_inproc_echo(cert, echo_bytes)
  bench_inproc_uni_downlink(cert, downlink_bytes)
  println("=== Benchmark Completed ===")
}
