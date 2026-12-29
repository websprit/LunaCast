///|
/// Phase 1 Transport & Throughput Spike for LunaCast.
/// Measures:
/// 1. Pure MoonBit 1-RTT packet seal+open microbenchmark (AES-128-GCM vs ChaCha20-Poly1305)
/// 2. Full Sans-I/O QUIC handshake (with self-signed Ed25519 X.509), uni/bidi stream,
///    RESET_STREAM, RFC 9221 datagram, and in-memory bulk media throughput
/// 3. Real OS UDP loopback (`127.0.0.1`) async Event Loop driving moonquic Server & Client

///|
fn make_prng(seed_init : UInt64) -> (Int32) -> Bytes {
  let state : Ref[UInt64] = { val: seed_init, }
  fn(n : Int32) -> Bytes {
    Bytes::makei(n, _ => {
      // xorshift64*
      let mut x = state.val
      x = x ^ (x >> 12)
      x = x ^ (x << 25)
      x = x ^ (x >> 27)
      state.val = x
      ((x * 0x2545F4914F6CDD1DUL) >> 56).to_byte()
    })
  }
}

///|
fn make_self_signed_cert() -> (Bytes, @x509.PrivateKey) raise {
  let ed_key = @ed25519.PrivateKey::of_secret(Bytes::make(32, b'\x42'))
  let priv_key = @x509.PrivateKey::Ed25519(ed_key)
  let exts : @x509.Exts = {
    ..@x509.Exts::empty(),
    san: [@x509.GeneralName::Dns("localhost")],
    eku: Some([@x509.eku_server_auth]),
  }
  let cert_der = @x509.self_signed(
    key=priv_key,
    cn="localhost",
    serial=b"\x01\x02\x03\x04",
    not_before=1700000000L,
    not_after=1900000000L,
    exts~,
  )
  (cert_der, priv_key)
}

///|
fn build_short_header(dcid : Bytes, pn : Int64) -> Bytes {
  // Short header: first byte 0x43 (fixed bit + 4-byte PN), 8-byte DCID, 4-byte BE PN
  let b0 : Byte = b'\x43'
  let p0 = ((pn >> 24) & 0xffL).to_byte()
  let p1 = ((pn >> 16) & 0xffL).to_byte()
  let p2 = ((pn >> 8) & 0xffL).to_byte()
  let p3 = (pn & 0xffL).to_byte()
  Bytes::from_array([
    b0,
    dcid[0],
    dcid[1],
    dcid[2],
    dcid[3],
    dcid[4],
    dcid[5],
    dcid[6],
    dcid[7],
    p0,
    p1,
    p2,
    p3,
  ])
}

///|
fn elapsed_seconds(elapsed_ms : Int64) -> Double {
  // The millisecond clock can report zero for a short probe.
  elapsed_ms.max(1L).to_double() / 1000.0
}

///|
fn bench_aead(name : String, suite : @crypto.Suite, packets : Int32) -> Unit {
  let secret = Bytes::make(32, b'\x7a')
  let keys = @crypto.Keys::of(secret[:], suite~)
  let dcid = b"\x01\x02\x03\x04\x05\x06\x07\x08"
  let payload = Bytes::make(1200, b'\x55')
  let pn_at = 9

  // Warmup
  for i = 0; i < 200; i = i + 1 {
    let pn = i.to_int64()
    let header = build_short_header(dcid, pn)
    let wire = keys.seal(header[:], payload[:], number=pn)
    match keys.open(wire[:], largest=pn - 1L, at=pn_at) {
      Some(_) => ()
      None => abort("AEAD warmup open failed")
    }
  }

  let t0 = @async.now()
  let mut sealed_total : Int64 = 0L
  let mut opened_total : Int64 = 0L
  let mut pn : Int64 = 1000L
  for i = 0; i < packets; i = i + 1 {
    let header = build_short_header(dcid, pn)
    let wire = keys.seal(header[:], payload[:], number=pn)
    sealed_total += wire.length().to_int64()
    match keys.open(wire[:], largest=pn - 1L, at=pn_at) {
      Some((pt, _)) => opened_total += pt.length().to_int64()
      None => abort("AEAD open failed")
    }
    pn += 1L
  }
  let elapsed_ms = @async.now() - t0
  let secs = elapsed_seconds(elapsed_ms)
  // Both seal+protect and unprotect+open processed 1200 bytes each -> one-way duplex payload
  guard opened_total == packets.to_int64() * payload.length().to_int64() else {
    abort("unexpected number of unprotected payload bytes")
  }
  let one_way_mb = packets.to_double() * 1200.0 / (1024.0 * 1024.0)
  let one_way_mbps = packets.to_double() * 1200.0 * 8.0 / (secs * 1_000_000.0)
  let pps = packets.to_double() / secs
  println(
    "  [\{name}] \{packets} pkts x 1200B (seal+hp+open) in \{elapsed_ms} ms | \{one_way_mbps} Mbps (duplex 1-way) | \{pps} pkts/s | bytes=\{one_way_mb} MiB (check=\{sealed_total}/\{opened_total})",
  )
}

///|
fn bench_quic_in_memory(
  label : String,
  suites : Array[@record.Suite],
  cert_der : Bytes,
  priv_key : @x509.PrivateKey,
  total_chunks : Int32,
  chunk_size : Int32,
  host~ : String = "localhost",
  drop_first_packet~ : Bool = false,
) -> Unit raise {
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    initial_max_data: 64_000_000UL,
    initial_max_stream_data: 32_000_000UL,
    streams_bidi: 128UL,
    streams_uni: 128UL,
    max_datagram_frame_size: 1200UL,
  }
  let tls_srv = @tls.Server::new(
    [cert_der],
    priv_key,
    alpn=["moqt-23", "h3"],
    suites~,
  )
  let server : @conn.Endpoint[String] = @conn.Endpoint::server(
    quic_cfg,
    tls_srv,
    rand=make_prng(0x1111_2222_3333_4444UL),
  )

  let scid = b"\xaa\xbb\xcc\xdd\x11\x22\x33\x44"
  let dcid = b"\x83\x94\xc8\xf0\x3e\x51\x57\x08"
  let params = @conn.Limits::new(
    idle_timeout=30_000UL,
    data=64_000_000UL,
    stream_data_bidi_local=32_000_000UL,
    stream_data_bidi_remote=32_000_000UL,
    stream_data_uni=32_000_000UL,
    streams_bidi=128UL,
    streams_uni=128UL,
    datagram_frame=1200UL,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })
  let roots = @x509.Roots::new(certs=[cert_der][:])
  let tls_cli = @tls.Client::new(roots, alpn=["moqt-23", "h3"], suites~)

  let wall_now = 1796000000L
  let mut sim_us : Int64 = 1_000L
  let t_hs0 = @async.now()
  let client = @conn.Client::new(
    tls_cli,
    host,
    @conn.encode(params[:]),
    make_prng(0x5555_6666_7777_8888UL),
    dcid,
    scid,
    wall_now,
    cfg=quic_cfg,
  )

  // Drive handshake to completion
  let peer_addr = "127.0.0.1:50000"
  for round = 0; round < 12; round = round + 1 {
    let mut moved = false
    for pkt in client.poll_out(sim_us) {
      server.recv(pkt, peer_addr, sim_us, wall=wall_now) catch {
        e => println("  [diag] round=\{round} server.recv err: \{e}")
      }
      moved = true
    }
    while server.poll_out(sim_us) is Some((pkt, _)) {
      client.recv(pkt, sim_us) catch {
        e => println("  [diag] round=\{round} client.recv err: \{e}")
      }
      moved = true
    }
    sim_us += 1_000L
    if !moved && client.is_connected() {
      break
    }
  }
  let hs_ms = @async.now() - t_hs0
  if !client.is_connected() {
    let why = match client.tls.refused() {
      Some(r) => r.to_string()
      None => "none"
    }
    println(
      "  [diag] client.is_connected=false, server.count=\{server.count()}, refused=\{why}",
    )
    fail("QUIC handshake failed")
  }
  let cids = server.conn_ids()
  guard cids.length() == 1 else { abort("Expected 1 server session") }
  let sess = server.conn(cids[0]).unwrap()
  ignore(sess.take_events())
  ignore(client.take_events())

  // Functional check 1: RFC 9221 Datagram client -> server -> client
  let dg_sent = client.send_datagram(b"moq-datagram-ping")
  guard dg_sent else { abort("client.send_datagram failed") }
  for pkt in client.poll_out(sim_us) {
    server.recv(pkt, peer_addr, sim_us, wall=wall_now)
  }
  let srv_dgs = sess.take_datagrams()
  guard srv_dgs.length() == 1 && srv_dgs[0] == b"moq-datagram-ping" else {
    abort("server did not receive datagram")
  }
  let dg_reply = sess.send_datagram(b"moq-datagram-pong")
  guard dg_reply else { abort("sess.send_datagram failed") }
  while server.poll_out(sim_us) is Some((pkt, _)) {
    client.recv(pkt, sim_us)
  }
  let cli_dgs = client.take_datagrams()
  guard cli_dgs.length() == 1 && cli_dgs[0] == b"moq-datagram-pong" else {
    abort("client did not receive datagram reply")
  }

  // Functional check 2: Server unidirectional stream + RESET_STREAM (MoQ stale group drop!)
  let drop_stream = sess.open_uni()
  sess.write(drop_stream, b"stale-video-group-partial")
  sess.reset(drop_stream, 0x101UL)
  while server.poll_out(sim_us) is Some((pkt, _)) {
    client.recv(pkt, sim_us)
  }
  let mut saw_reset = false
  for ev in client.take_events() {
    match ev {
      @conn.Event::Reset(sid, code) =>
        if sid == drop_stream && code == 0x101UL {
          saw_reset = true
        }
      _ => ()
    }
  }
  guard saw_reset else { abort("client did not observe RESET_STREAM") }

  // Bulk media throughput: Server -> Client unidirectional stream (simulating MoQ Subgroup stream)
  let media_stream = sess.open_uni()
  let chunk = Bytes::make(chunk_size, b'\xab')
  let expected_bytes = total_chunks.to_int64() * chunk_size.to_int64()
  let mut received_bytes : Int64 = 0L
  let mut sent_chunks : Int32 = 0
  let mut wire_packets : Int64 = 0L
  let mut wire_bytes : Int64 = 0L

  let t0 = @async.now()
  let mut idle_ticks = 0
  while received_bytes < expected_bytes {
    // Keep server send buffer topped up without over-buffering
    while sent_chunks < total_chunks && sess.buffered(media_stream) < 262_144UL {
      let is_last = sent_chunks + 1 == total_chunks
      sess.write(media_stream, chunk, fin=is_last)
      sent_chunks += 1
    }
    let mut progress = false
    while server.poll_out(sim_us) is Some((pkt, _)) {
      wire_packets += 1L
      wire_bytes += pkt.length().to_int64()
      // Discard a committed packet to exercise the recovery timer even
      // when the entire payload fits in the first flight.
      if drop_first_packet && wire_packets == 1L {
        continue
      }
      client.recv(pkt, sim_us)
      progress = true
    }
    for ev in client.take_events() {
      match ev {
        @conn.Event::Readable(sid) =>
          if sid == media_stream {
            let data = client.read(sid)
            received_bytes += data.length().to_int64()
          }
        _ => ()
      }
    }
    for ack_pkt in client.poll_out(sim_us) {
      server.recv(ack_pkt, peer_addr, sim_us, wall=wall_now)
      progress = true
    }
    sim_us += 200L
    if !progress {
      idle_ticks += 1
      if idle_ticks > 15_000 {
        fail("in-memory QUIC transfer stalled")
      }
      server.tick(sim_us)
      client.tick(sim_us)
      sim_us += 2_000L
    } else {
      idle_ticks = 0
    }
  }
  guard received_bytes == expected_bytes else {
    fail("in-memory QUIC transfer length mismatch")
  }
  let elapsed_ms = @async.now() - t0
  let secs = elapsed_seconds(elapsed_ms)
  let goodput_mbps = expected_bytes.to_double() * 8.0 / (secs * 1_000_000.0)
  let pps = wire_packets.to_double() / secs
  let alpn_str = client.alpn().unwrap_or("none")
  println(
    "  [\{label}] hs=\{hs_ms}ms alpn=\{alpn_str} suite=\{client.suite_code()} | \{expected_bytes}B in \{elapsed_ms}ms => \{goodput_mbps} Mbps goodput | \{wire_packets} QUIC pkts (\{pps} pps, wire=\{wire_bytes}B) | dgram=OK reset=OK",
  )
}

///|
async fn verify_real_udp_loopback(
  cert_der : Bytes,
  priv_key : @x509.PrivateKey,
  chunks~ : Int32 = 256,
  drop_echo_fin~ : Bool = false,
) -> Unit {
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    initial_max_data: 16_000_000UL,
    initial_max_stream_data: 8_000_000UL,
    streams_bidi: 64UL,
    streams_uni: 64UL,
    max_datagram_frame_size: 1200UL,
  }
  let suites = [@record.Suite::ChaCha20Poly1305]
  let tls_srv = @tls.Server::new(
    [cert_der],
    priv_key,
    alpn=["moqt-23"],
    suites~,
  )
  let server : @conn.Endpoint[@socket.Addr] = @conn.Endpoint::server(
    quic_cfg,
    tls_srv,
    rand=make_prng(0xaaaa_bbbb_cccc_ddddUL),
  )

  let udp_srv = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer udp_srv.close()
  let srv_addr = udp_srv.addr

  let scid = b"\x10\x20\x30\x40\x50\x60\x70\x80"
  let dcid = b"\x80\x70\x60\x50\x40\x30\x20\x10"
  let params = @conn.Limits::new(
    idle_timeout=30_000UL,
    data=16_000_000UL,
    stream_data_bidi_local=8_000_000UL,
    stream_data_bidi_remote=8_000_000UL,
    stream_data_uni=8_000_000UL,
    streams_bidi=64UL,
    streams_uni=64UL,
    datagram_frame=1200UL,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })
  let roots = @x509.Roots::new(certs=[cert_der][:])
  let tls_cli = @tls.Client::new(roots, alpn=["moqt-23"], suites~)

  let udp_cli = @socket.UdpClient(srv_addr)
  defer udp_cli.close()

  let wall_now = 1796000000L
  let base_ms = @async.now()
  let now_us = () => (@async.now() - base_ms + 1L) * 1000L
  let client = @conn.Client::new(
    tls_cli,
    "localhost",
    @conn.encode(params[:]),
    make_prng(0x9999_8888_7777_6666UL),
    dcid,
    scid,
    wall_now,
    cfg=quic_cfg,
  )

  let mut done = false
  let mut server_got_bytes = 0
  let mut dropped_fin = false
  let mut client_got_bytes = 0
  let mut client_got_dgram = false
  let t0 = @async.now()

  let target_bytes = chunks * 4096
  @async.with_task_group() <| group => {
    // Server UDP loop
    group.spawn_bg(no_wait=true) <| () => {
      let buf = FixedArray::make(2048, b'\x00')
      let mut echo_finished = false
      let mut drop_next = false
      while !done {
        // A lost or paced final packet may leave no inbound traffic to
        // wake this endpoint. Drive the retransmit timer and drain output
        // on idle UDP reads, just as the client does.
        let incoming = @async.with_timeout_opt(20, () => udp_srv.recvfrom(buf))
        let us = now_us()
        match incoming {
          Some((n, from)) =>
            server.recv(Bytes::makei(n, i => buf[i]), from, us, wall=wall_now)
          None => server.tick(us)
        }
        for conn in server.take_busy() {
          for ev in conn.take_events() {
            match ev {
              @conn.Event::Readable(sid) => {
                // A repeat of the final STREAM frame can signal readable
                // again. Only finish our half of this single stream once.
                guard !echo_finished else { continue }
                let data = conn.read(sid)
                server_got_bytes += data.length()
                echo_finished = conn.finished(sid)
                if drop_echo_fin && echo_finished {
                  conn.set_stream_observer(
                    Some((_, _, _, fin, repeat) => {
                      if fin && !repeat {
                        drop_next = true
                      }
                    }),
                  )
                }
                conn.write(sid, data, fin=echo_finished)
              }
              @conn.Event::Datagram =>
                for dg in conn.take_datagrams() {
                  ignore(conn.send_datagram(dg))
                }
              _ => ()
            }
          }
        }
        while server.poll_out(us) is Some((out, to)) {
          // Apply simulated loss after QUIC commits the packet to flight.
          if drop_next {
            drop_next = false
            dropped_fin = true
            continue
          }
          udp_srv.sendto(out, to)
        }
      }
    }

    // Client UDP loop: send initial flight, then echo the requested payload.
    let payload = Bytes::make(4096, b'\x3c')
    let mut sent_total = 0
    let mut dgram_sent = false
    for pkt in client.poll_out(now_us()) {
      udp_cli.send(pkt)
    }

    let rbuf = FixedArray::make(2048, b'\x00')
    while !client.finished(0UL) ||
          client_got_bytes < target_bytes ||
          !client_got_dgram {
      match @async.with_timeout_opt(20, () => udp_cli.recv(rbuf)) {
        Some(n) => {
          let pkt = Bytes::makei(n, i => rbuf[i])
          client.recv(pkt, now_us())
        }
        None => client.tick(now_us())
      }
      if client.is_connected() {
        if !dgram_sent {
          dgram_sent = client.send_datagram(b"udp-real-dgram")
        }
        while sent_total < target_bytes && client.buffered(0UL) < 131_072UL {
          let fin = sent_total + payload.length() >= target_bytes
          client.write(0UL, payload, fin~)
          sent_total += payload.length()
        }
      }
      for ev in client.take_events() {
        match ev {
          @conn.Event::Readable(sid) => {
            let d = client.read(sid)
            client_got_bytes += d.length()
          }
          @conn.Event::Datagram =>
            for dg in client.take_datagrams() {
              if dg == b"udp-real-dgram" {
                client_got_dgram = true
              }
            }
          _ => ()
        }
      }
      for pkt in client.poll_out(now_us()) {
        udp_cli.send(pkt)
      }
    }
    done = true
  }
  let elapsed_ms = @async.now() - t0
  let secs = elapsed_seconds(elapsed_ms)
  guard server_got_bytes == target_bytes && client_got_bytes == target_bytes else {
    fail("UDP echo length mismatch")
  }
  guard !drop_echo_fin || dropped_fin else {
    fail("did not exercise loss on the final echo flight")
  }
  let one_way_mbps = target_bytes.to_double() * 8.0 / (secs * 1_000_000.0)
  println(
    "  [UDP loopback 127.0.0.1] srv_rx=\{server_got_bytes}B cli_rx=\{client_got_bytes}B dgram=\{client_got_dgram} in \{elapsed_ms}ms | \{one_way_mbps} Mbps full-echo (2x encrypted over real OS UDP)",
  )
}

///|
async fn main {
  run_probe()
}

///|
async fn run_probe(
  packets~ : Int32 = 20_000,
  memory_chunks~ : Int32 = 1024,
  udp_chunks~ : Int32 = 256,
) -> Unit {
  println(
    "=== LunaCast Phase 1: Pure MoonBit QUIC Transport & Throughput Probe ===",
  )
  println("QUIC v1=0x\{@packet.version1}, v2=0x\{@packet.version2}")

  println(
    "\n[1] 1-RTT AEAD Packet Protection Microbenchmark (1200B payload, seal+open):",
  )
  bench_aead("AES-128-GCM (ct64)", @crypto.suite, packets)
  bench_aead("ChaCha20-Poly1305", @crypto.chacha20, packets)

  let (cert_der, priv_key) = make_self_signed_cert()
  println(
    "\n[2] Full Sans-I/O QUIC Stack (TLS 1.3 + Stream + RESET + Datagram + \{memory_chunks} x 4096B Uni Media):",
  )
  bench_quic_in_memory(
    "QUIC + AES-128-GCM",
    [@record.Suite::Aes128Gcm],
    cert_der,
    priv_key,
    memory_chunks,
    4096,
  )
  bench_quic_in_memory(
    "QUIC + ChaCha20-Poly1305",
    [@record.Suite::ChaCha20Poly1305],
    cert_der,
    priv_key,
    memory_chunks,
    4096,
  )

  println(
    "\n[3] Real OS UDP Loopback (moonbitlang/async UdpServer <-> UdpClient):",
  )
  verify_real_udp_loopback(cert_der, priv_key, chunks=udp_chunks)
  println("\n=== Probe Completed ===")
}
