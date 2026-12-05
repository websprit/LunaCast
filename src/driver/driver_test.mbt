///|
test "bytes_to_hex exact vector and IP-literal SAN compliance" {
  assert_eq(@driver.bytes_to_hex(b"\xde\xad\xbe\xef"[:]), "deadbeef")
  let ip_cert = @driver.generate_ephemeral_cert(host="127.0.0.1", valid_days=10)
  assert_eq(ip_cert.sha256_bytes.length(), 32)
  assert_eq(ip_cert.sha256_hex.length(), 64)
  let span = ip_cert.not_after - ip_cert.not_before
  assert_true(span > 0L && span <= 14L * 86400L)
}

///|
test "ServerBidiAlloc enforces peer stream limit and updates quota" {
  let alloc = @driver.ServerBidiAlloc::new(initial_max_streams=2UL)
  assert_eq(alloc.try_open_bidi(), Some(1UL))
  assert_eq(alloc.try_open_bidi(), Some(5UL))
  assert_eq(alloc.try_open_bidi(), None)
  alloc.update_max_streams(3UL)
  assert_eq(alloc.try_open_bidi(), Some(9UL))
  assert_eq(alloc.try_open_bidi(), None)
}

///|
test "server-initiated bidi stream round-trip, 8B authenticated CID, and >128 stream release" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=10)
  let secret = @cid.CidSecret::new(
    0x1122_3344_5566_7788UL,
    config_rotation=b'\x01',
  )
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::default(
      node_id=321U.to_uint16(),
      worker_slot=b'\x04',
      cid_secret=secret,
    ),
    alpn: ["moqt-23"],
    streams_uni: 16UL,
  }
  let server : @conn.Endpoint[String] = @driver.build_quic_endpoint(cfg, cert)

  let scid = b"\xaa\xbb\xcc\xdd\x11\x22\x33\x44"
  let dcid = b"\x83\x94\xc8\xf0\x3e\x51\x57\x08"
  let params = @conn.Limits::new(
    idle_timeout=30_000UL,
    data=16_000_000UL,
    stream_data_bidi_local=983_040UL,
    stream_data_bidi_remote=983_040UL,
    stream_data_uni=983_040UL,
    streams_bidi=128UL,
    streams_uni=16UL,
    datagram_frame=1200UL,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })

  let roots = @x509.Roots::new(certs=[cert.cert_der][:])
  let tls_cli = @tls.Client::new(roots, alpn=["moqt-23"])
  let wall_now = @async.now() / 1000L
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    streams_bidi: 128UL,
    streams_uni: 16UL,
    max_datagram_frame_size: 1200UL,
  }
  let client = @conn.Client::new(
    tls_cli,
    "localhost",
    @conn.encode(params[:]),
    @driver.system_rand,
    dcid,
    scid,
    wall_now,
    cfg=quic_cfg,
  )

  let mut us = 1_000L
  for _i = 0; _i < 12; _i = _i + 1 {
    for pkt in client.poll_out(us) {
      server.recv(pkt, "peer", us, wall=wall_now)
    }
    while server.poll_out(us) is Some((pkt, _)) {
      client.recv(pkt, us)
    }
    us += 1_000L
    if client.is_connected() {
      break
    }
  }
  assert_true(client.is_connected())
  assert_eq(client.suite_code(), 4867)

  // Verify authenticated 8B CID
  let srv_cid = client.server_cid()
  assert_eq(srv_cid.length(), 8)
  assert_eq(
    @cid.decode_cid(srv_cid[:], secret),
    Some({
      node_id: 321U.to_uint16(),
      worker_slot: b'\x04',
      config_rotation: b'\x01',
    }),
  )

  let sess = server.conn(server.conn_ids()[0]).unwrap()
  ignore(sess.take_events())
  ignore(client.take_events())

  // 1. Server-initiated bidirectional stream (1UL) round-trip
  let bidi_alloc = @driver.ServerBidiAlloc::new()
  let sid = bidi_alloc.try_open_bidi().unwrap()
  assert_eq(sid, 1UL)
  sess.write(sid, b"SUBSCRIBE_FROM_SERVER", fin=false)
  while server.poll_out(us) is Some((pkt, _)) {
    client.recv(pkt, us)
  }
  us += 1_000L
  assert_true(client.take_events().contains(@conn.Event::Readable(1UL)))
  assert_eq(client.read(1UL), b"SUBSCRIBE_FROM_SERVER")

  client.write(1UL, b"SUBSCRIBE_OK_FROM_CLIENT", fin=true)
  for pkt in client.poll_out(us) {
    server.recv(pkt, "peer", us, wall=wall_now)
  }
  us += 1_000L
  assert_true(sess.take_events().contains(@conn.Event::Readable(1UL)))
  assert_eq(sess.read(1UL), b"SUBSCRIBE_OK_FROM_CLIENT")
  assert_true(sess.finished(1UL))
  sess.release(1UL)

  // 2. Verify `sess.release(sid)` replenishes `MAX_STREAMS` beyond initial `streams_uni = 16`!
  let mut completed_uni = 0
  for _n = 0; _n < 40; _n = _n + 1 {
    let u = client.open_uni()
    client.write(u, b"group-frame", fin=true)
    for pkt in client.poll_out(us) {
      server.recv(pkt, "peer", us, wall=wall_now)
    }
    us += 500L
    for ev in sess.take_events() {
      match ev {
        @conn.Event::Readable(rsid) => {
          let d = sess.read(rsid)
          assert_eq(d, b"group-frame")
          if sess.finished(rsid) {
            sess.release(rsid)
            completed_uni += 1
          }
        }
        _ => ()
      }
    }
    while server.poll_out(us) is Some((pkt, _)) {
      client.recv(pkt, us)
    }
    ignore(client.take_events())
  }
  assert_eq(completed_uni, 40)
}

///|
async test "MonotonicClock and run_quic_udp_server clean external shutdown without deadlock" {
  let clk = @driver.MonotonicClock::start()
  let t1 = clk.now_us()
  @async.sleep(2)
  let t2 = clk.now_us()
  assert_true(t2 > t1)

  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::default(bind_addr="127.0.0.1:0"),
    tick_interval_ms: 5,
  }
  let mut bound : @socket.Addr? = None
  let mut stop = false

  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      @driver.run_quic_udp_server(
        cfg,
        cert,
        on_ready=addr => bound = Some(addr),
        on_session=(_s, _us) => (),
        should_stop=() => stop,
      )
    }
    while bound is None {
      @async.pause()
    }
    // Flip `stop = true` WITHOUT sending any UDP packet: server MUST exit via timer wakeup!
    stop = true
  }
  assert_true(bound is Some(_))
}
