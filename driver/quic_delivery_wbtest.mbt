///|
fn delivery_client(cert : ServerCert) -> @conn.Client raise {
  let scid = crypto_rand(8)
  let params = @conn.Limits::new(
    idle_timeout=30_000UL,
    data=262_144UL,
    stream_data_bidi_local=65_536UL,
    stream_data_bidi_remote=65_536UL,
    stream_data_uni=65_536UL,
    streams_bidi=32UL,
    streams_uni=32UL,
    datagram_frame=1200UL,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })
  let tls = build_tls_client([cert.cert_der()][:], alpn=["moqt-23"])
  @conn.Client::new(
    tls,
    "localhost",
    @conn.encode(params[:]),
    system_rand,
    crypto_rand(8),
    scid,
    @async.now() / 1000L,
    cfg={ ..@conn.Config::default(), max_datagram_frame_size: 1200UL, },
  )
}

///|
test "negotiated QUIC stream cap, server datagrams and idle peer keepalive" {
  let cert = generate_ephemeral_cert()
  let cfg : QuicServerConfig = {
    ..QuicServerConfig::default(),
    initial_max_stream_data_bytes: 4_194_304UL,
  }
  let server : @conn.Endpoint[@socket.Addr] = build_quic_endpoint(cfg, cert)
  assert_eq(server.cfg.initial_max_stream_data, 1_048_576UL)
  let cli = delivery_client(cert)
  let activity = ClientActivity::new(cli)
  assert_false(maybe_queue_client_keepalive(cli, 10_000_000L))
  let peer = @socket.Addr::parse("127.0.0.1:4455")
  let wall = @async.now() / 1000L
  let mut us = 1_000L
  let exchange = fn() -> Unit raise {
    for pkt in cli.poll_out(us) {
      server.recv(pkt, peer, us, wall~)
    }
    while server.poll_out(us) is Some((pkt, _)) {
      activity.recv(pkt, us)
    }
    us += 10_000L
    activity.tick(us)
    server.tick(us)
  }
  for _ in 0..<10 {
    exchange()
  }
  assert_true(cli.is_connected())
  let sess = server.conn(server.conn_ids()[0]).unwrap()
  let connection = QuicPeer::from_moon(sess)
  assert_true(connection.send_datagram(b"tick"))
  for _ in 0..<6 {
    exchange()
  }
  assert_eq(cli.take_datagrams(), [b"tick"])
  us = activity.last_app_rx_us + 10_000_000L
  assert_false(activity.maybe_queue_keepalive(us - 1L))
  assert_true(activity.maybe_queue_keepalive(us))
  let before = sess.last_rx
  exchange()
  assert_true(sess.last_rx > before)
  assert_true(connection.send_datagram(b"pong"))
  for _ in 0..<4 {
    exchange()
  }
  assert_eq(cli.take_datagrams(), [b"pong"])
  assert_false(activity.maybe_queue_keepalive(us))
}

///|
async test "drain_endpoint_out sends full and partial UDP batches without losing the tail" {
  let addr = @socket.Addr::parse("127.0.0.1:0")
  let src = @socket.UdpServer(addr)
  defer src.close()
  let dest = @socket.UdpServer(addr)
  defer dest.close()
  let cert = generate_ephemeral_cert()
  let cfg = QuicServerConfig::default()
  let server : @conn.Endpoint[@socket.Addr] = build_quic_endpoint(cfg, cert)
  let clock = MonotonicClock::start()
  let wall = @async.now() / 1000L
  // Different destination CIDs represent 17 independent handshakes.
  for _ in 0..<17 {
    let client = delivery_client(cert)
    let now = clock.now_us()
    for pkt in client.poll_out(now) {
      server.recv(pkt, dest.addr, now, wall~)
    }
  }
  assert_eq(server.conns.length(), 17)
  let fd = udp_server_raw_fd(src)
  let io = UdpBatch::new(fd, src.addr)
  let stats = DriverStats::new()
  let full = drain_endpoint_out(
    server,
    src,
    clock,
    batch=io,
    max_burst=16,
    stats~,
  )
  assert_eq(full, 16)
  // Platforms without sendmmsg switch to async sendto. A partial batch of
  // one packet must work on either platform, also on the very first call.
  let tail = drain_endpoint_out(
    server,
    src,
    clock,
    batch=UdpBatch::new(fd, src.addr),
    max_burst=1,
    stats~,
  )
  assert_eq(tail, 1)
  let buf = FixedArray::make(2048, b'\x00')
  @async.with_timeout(3000, () => {
    for _ in 0..<(full + tail) {
      let (n, from) = dest.recvfrom(buf)
      assert_true(addr_eq(from, src.addr))
      assert_true(n > 0)
    }
  })
  assert_eq(stats.packets_out, 17UL)
  assert_eq(stats.sendto_errors, 0UL)
  send_udp_packet(
    src,
    Bytes::make(70_000, 0),
    dest.addr,
    None,
    b""[:],
    Some(stats),
  )
  assert_eq(stats.sendto_errors, 1UL)
  // A payload that fits unwrapped can exceed UDP's size limit once the
  // authenticated worker-to-router envelope is added.
  send_udp_packet(
    src,
    Bytes::make(65500, 0),
    dest.addr,
    Some(dest.addr),
    Bytes::make(32, b'\x62')[:],
    Some(stats),
  )
  assert_eq(stats.sendto_errors, 2UL)
}

///|
test "QUIC admission follows both handshake IDs across expiry and immediate slot reuse" {
  let cert = generate_ephemeral_cert()
  let cfg : QuicServerConfig = {
    ..QuicServerConfig::default(),
    max_connections: 1,
  }
  let endpoint : @conn.Endpoint[@socket.Addr] = build_quic_endpoint(cfg, cert)
  let full_dcids : Set[BytesView] = Set([])
  let admits = fn(pkt : Bytes) {
    admit_quic_packet(cfg, endpoint, full_dcids, pkt[:])
  }
  let peer = @socket.Addr::parse("127.0.0.1:4455")
  let first = delivery_client(cert).poll_out(1000L)[0]
  let next = delivery_client(cert).poll_out(1000L)[0]
  assert_true(admits(first))
  endpoint.recv(first, peer, 1000L)
  assert_eq(endpoint.count(), 1)
  let issued = endpoint.conn_ids()[0]
  let server_initial = b"\xc0\x00\x00\x00\x01\x08" + issued + b"\x00"
  let handshake = b"\xe0\x00\x00\x00\x01\x08" + issued + b"\x00"
  assert_false(admits(next))
  assert_true(admits(first))
  assert_true(admits(server_initial))
  assert_true(admits(handshake))
  assert_false(admits(b"\xc0\x00\x00\x00\x01\x08\x00"))
  assert_true(
    admit_quic_packet(
      { ..cfg, max_connections: 0, },
      endpoint,
      full_dcids,
      next[:],
    ),
  )
  let expired = 1000L + endpoint.cfg.idle_timeout
  endpoint.tick(expired)
  assert_eq(endpoint.count(), 0)
  assert_true(admits(next))
  endpoint.recv(next, peer, expired)
  assert_eq(endpoint.count(), 1)
  assert_false(admits(first))
  assert_false(admits(server_initial))
  assert_true(admits(next))
}

///|
async test "proxy worker ignores unrelated datagrams and enforces admission at the connection limit" {
  let bind = @socket.Addr::parse("127.0.0.1:0")
  let router = @socket.UdpServer(bind)
  defer router.close()
  let client = @socket.UdpServer(bind)
  defer client.close()
  let cert = generate_ephemeral_cert()
  let auth = Bytes::make(32, 23)
  let cfg : QuicServerConfig = {
    ..QuicServerConfig::default(bind_addr="127.0.0.1:0"),
    proxy_return_addr: Some(router.addr),
    proxy_auth_key: auth,
    tick_interval_ms: 0,
    max_connections: 1,
  }
  let stats = DriverStats::new()
  let mut ready = None
  let mut stop = false
  let mut count = 0
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let server = group.spawn(() => {
        run_quic_udp_server(
          cfg,
          cert,
          stats~,
          on_ready=addr => ready = Some(addr),
          on_session=(_, _) => (),
          on_drain=(ep, _) => count = ep.conns.length(),
          on_shutdown=(ep, _) => count = ep.conns.length(),
          should_stop=() => stop,
        )
      })
      while ready is None {
        @async.sleep(1)
      }
      let addr = ready.unwrap()
      let envelope = fn(pkt : Bytes) {
        encode_udp_proxy_envelope(
          client.addr,
          pkt[:],
          auth_key=auth[:],
          dir_tag=b"r2w"[:],
        )
      }
      let hello = delivery_client(cert).poll_out(1_000L)[0]
      client.sendto(envelope(hello), addr)
      router.sendto(b"", addr)
      router.sendto(b"incomplete", addr)
      router.sendto(envelope(hello), addr)
      while count < 1 {
        @async.sleep(1)
      }
      assert_eq(stats.packets_in, 1UL)
      let other = delivery_client(cert).poll_out(1_000L)[0]
      // Same proxy and peer, different DCID. Only the original retransmit
      // and the short packet after it may reach the full endpoint.
      router.sendto(envelope(other), addr)
      router.sendto(envelope(hello), addr)
      router.sendto(envelope(b"\x40\x00\x00\x00\x00\x00\x00\x00\x00"), addr)
      while stats.packets_in < 3UL {
        @async.sleep(1)
      }
      stop = true
      server.wait()
    })
  })
  assert_eq(stats.packets_in, 3UL)
  assert_eq(count, 1)
  assert_true(stats.packets_out > 0UL)
}

///|
async test "worker registration rejects a name too long for a local socket" {
  let udp = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer udp.close()
  assert_true(
    ebpf_send_worker_fd(
      String::make(256, 'x'),
      0,
      udp_server_raw_fd(udp),
      Bytes::make(32, 7),
    )
    is Err(_),
  )
}

///|
test "retiring an empty stream does not repeat already consumed credit" {
  let streams = @stream.Streams::new(65_536UL, 16_384UL, server=false)
  streams.accept(3UL, 0UL, b"x", fin=false)
  assert_eq(streams.read(3UL), b"x")
  assert_eq(uncredited_span(streams, 3UL, 1UL), 0UL)
}

///|
test "credential and proxy validation rejects malformed input sizes" {
  assert_false(ct_eq16(b"short"[:], b"short"[:]))
  for raw in [b"", Bytes::make(32, 0), Bytes::make(32, 255)] {
    assert_false(is_valid_p256_scalar(raw[:]))
  }
}
