///|
test "bytes_to_hex, CSPRNG random_cid_secret, and IP-literal SAN compliance" {
  assert_eq(@driver.bytes_to_hex(b"\xde\xad\xbe\xef"[:]), "deadbeef")
  let s1 = @driver.random_cid_secret()
  let s2 = @driver.random_cid_secret()
  assert_true(s1.key != s2.key)
  assert_true(s1.key != 0x4C75_6E61_4361_7374UL)
  let cfg = @driver.QuicServerConfig::default()
  // Safe default flow-control caps prevent multi-MB per-connection DoS amplification
  assert_eq(cfg.initial_max_data_bytes, 262_144UL)
  assert_eq(cfg.initial_max_stream_data_bytes, 65_536UL)
  assert_eq(cfg.streams_bidi, 32UL)
  assert_eq(cfg.streams_uni, 32UL)

  let ip_cert = @driver.generate_ephemeral_cert(host="127.0.0.1", valid_days=10)
  assert_eq(ip_cert.sha256_bytes().length(), 32)
  assert_eq(ip_cert.sha256_hex().length(), 64)
  let span = ip_cert.not_after() - ip_cert.not_before()
  assert_true(span > 0L && span <= 14L * 86400L)
}

///|
test "ServerBidiAlloc and ServerStreamAlloc enforce peer stream limits" {
  let alloc = @driver.ServerBidiAlloc::new(initial_max_streams=2UL)
  assert_eq(alloc.try_open_bidi(), Some(1UL))
  assert_eq(alloc.try_open_bidi(), Some(5UL))
  assert_eq(alloc.try_open_bidi(), None)
  alloc.update_max_streams(3UL)
  assert_eq(alloc.try_open_bidi(), Some(9UL))
  assert_eq(alloc.try_open_bidi(), None)

  let uni = @driver.ServerStreamAlloc::new(is_uni=true, initial_max_streams=2UL)
  assert_eq(uni.try_open(), Some(3UL))
  assert_eq(uni.try_open(), Some(7UL))
  assert_eq(uni.try_open(), None)
}

///|
fn new_driver_pair(
  idle_us~ : Int64 = 30_000_000L,
  congestion? : @driver.QuicCongestion,
) -> (@conn.Client, @conn.Endpoint[String], @cid.CidSecret, Int64, Int64) raise {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=10)
  let secret = @driver.random_cid_secret(config_rotation=b'\x01')
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::default(
      node_id=321U.to_uint16(),
      worker_slot=b'\x04',
      cid_secret=secret,
    ),
    alpn: ["moqt-23"],
    streams_uni: 16UL,
  }
  let server : @conn.Endpoint[String] = @driver.build_quic_endpoint(
    cfg,
    cert,
    congestion?,
  )

  let scid = b"\xaa\xbb\xcc\xdd\x11\x22\x33\x44"
  let dcid = b"\x83\x94\xc8\xf0\x3e\x51\x57\x08"
  let params = @conn.Limits::new(
    idle_timeout=(idle_us / 1000L).reinterpret_as_uint64(),
    data=262_144UL,
    stream_data_bidi_local=65_536UL,
    stream_data_bidi_remote=65_536UL,
    stream_data_uni=65_536UL,
    streams_bidi=32UL,
    streams_uni=16UL,
    datagram_frame=1200UL,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })

  let roots = @x509.Roots::new(certs=[cert.cert_der()][:])
  let tls_cli = @tls.Client::new(roots, alpn=["moqt-23"])
  let wall_now = @async.now() / 1000L
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    idle_timeout: idle_us,
    streams_bidi: 32UL,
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
  (client, server, secret, us, wall_now)
}

///|
test "QUIC congestion applies to accepted server sessions only" {
  let (_, default_server, _, _, _) = new_driver_pair()
  let default_sess = default_server.conn(default_server.conn_ids()[0]).unwrap()
  assert_eq(default_sess.sender.congestion, NewReno)
  let (client, server, _, _, _) = new_driver_pair(
    congestion=@driver.QuicCongestion::parse("bbr"),
  )
  let sess = server.conn(server.conn_ids()[0]).unwrap()
  assert_eq(sess.sender.congestion, Bbr)
  assert_eq(client.sender.congestion, NewReno)
}

///|
test "client activity follows authenticated 1-RTT packets across native and mesh idle windows" {
  for idle_us in [30_000_000L, 60_000_000L] {
    let (client, server, _, start, wall) = new_driver_pair(idle_us~)
    let activity = @driver.ClientActivity::new(client)
    let sess = server.conn(server.conn_ids()[0]).unwrap()
    let mut now = start
    let mut last = b""
    for _ in 0..<6 {
      for packet in client.poll_out(now) {
        server.recv(packet, "peer", now, wall~)
      }
      sess.write(1UL, b"data", fin=false)
      while server.poll_out(now) is Some((packet, _)) {
        activity.recv(packet, now)
        last = packet
      }
      assert_eq(client.read(1UL), b"data")
      assert_true(client.confirmed)
      now += idle_us / 2L
      activity.tick(now)
      assert_eq(client.phase(), Active)
    }
    // Drop the first copy after the original handshake deadline. The PTO
    // must still retransmit while fresh application traffic keeps us alive.
    let sid = client.open_uni()
    client.write(sid, b"retry", fin=true)
    assert_false(client.poll_out(now).is_empty())
    let retry = client.sender.recovery.pto_deadline().unwrap()
    assert_true(retry > now && retry < now + idle_us / 2L)
    activity.tick(retry)
    for packet in client.poll_out(retry) {
      server.recv(packet, "peer", retry, wall~)
    }
    assert_eq(sess.read(sid), b"retry")
    // Neither a duplicate nor an unauthenticated packet extends the timeout.
    activity.recv(last, retry)
    activity.recv(b"\x40\x00", retry)
    now += idle_us / 2L
    activity.tick(now - 1L)
    assert_eq(client.phase(), Active)
    activity.tick(now)
    assert_eq(client.phase(), Closing)
    activity.tick(client.close_at)
    assert_eq(client.phase(), Draining)
  }
}

///|
test "server-initiated bidi stream round-trip, 8B routing CID, and >16 stream release" {
  let (client, server, secret, start, wall_now) = new_driver_pair()
  let mut us = start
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
  let stats = @driver.DriverStats::new()

  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      @driver.run_quic_udp_server(
        cfg,
        cert,
        on_ready=addr => bound = Some(addr),
        on_session=(_s, _us) => (),
        should_stop=() => stop,
        stats~,
      )
    }
    while bound is None {
      @async.pause()
    }
    stop = true
  }
  assert_true(bound is Some(_))
  assert_eq(stats.recv_errors, 0UL)
}

///|
async test "regression: full-payload HMAC envelope rejects tail tamper, IPv6/IPv4 SANs parse, and should_stop fires on_shutdown" {
  // 1. Tampering byte 48 (beyond first 16 bytes) of UDP proxy payload MUST be rejected!
  let peer = @socket.Addr::parse("127.0.0.1:9443")
  let auth_key = Bytes::make(32, b'\x5C')
  let payload = Bytes::make(64, b'\xAA')
  let env = @driver.encode_udp_proxy_envelope(
    peer,
    payload[:],
    auth_key=auth_key[:],
  )
  assert_true(
    @driver.decode_udp_proxy_envelope(env[:], auth_key=auth_key[:]) is Some(_),
  )

  let tampered = FixedArray::make(env.length(), b'\x00')
  for i = 0; i < env.length(); i = i + 1 {
    tampered[i] = env[i]
  }
  tampered[env.length() - 5] = b'\xFF'
  let tampered_bytes = tampered.unsafe_reinterpret_as_bytes()
  assert_true(
    @driver.decode_udp_proxy_envelope(tampered_bytes[:], auth_key=auth_key[:])
    is None,
  )

  // 2. Arbitrary IPv6 (`::1`) and private IPv4 (`10.20.30.40`) hosts produce valid X.509 certificates!
  let v6_cert = @driver.generate_ephemeral_cert(host="::1", valid_days=5)
  ignore(@x509.parse(v6_cert.cert_der()[:]))
  let lan_cert = @driver.generate_ephemeral_cert(
    host="10.20.30.40",
    valid_days=5,
  )
  ignore(@x509.parse(lan_cert.cert_der()[:]))

  // 3. `should_stop() -> true` MUST execute `on_shutdown` before closing `udp_srv`!
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::default(bind_addr="127.0.0.1:0"),
    tick_interval_ms: 5,
  }
  let mut ready = false
  let mut stop = false
  let mut shutdown_calls = 0
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      @driver.run_quic_udp_server(
        cfg,
        v6_cert,
        on_ready=_ => ready = true,
        on_session=(_, _) => (),
        on_shutdown=(_, _) => shutdown_calls += 1,
        should_stop=() => stop,
      )
    })
    while !ready {
      @async.sleep(2)
    }
    stop = true
  })
  assert_eq(shutdown_calls, 1)
}

///|
test "Round 4 regression: 5-day bucketed deterministic P-256 cert + RotatingTlsServer hot-swap" {
  let seed = Bytes::make(32, b'\x42')
  let c1 = @driver.generate_deterministic_p256_cert(seed[:], host="localhost")
  let c2 = @driver.generate_deterministic_p256_cert(seed[:], host="localhost")
  assert_eq(c1.cert_der(), c2.cert_der())
  assert_eq(c1.sha256_hex(), c2.sha256_hex())
  let span = c1.not_after() - c1.not_before()
  assert_true(span > 5L * 86400L && span <= 14L * 86400L)

  let c_rot = @driver.generate_deterministic_p256_cert(
    seed[:],
    host="localhost",
    serial_epoch=999_999UL,
  )
  assert_true(c_rot.cert_der() != c1.cert_der())
  let rot = @driver.RotatingTlsServer::new(c1)
  rot.replace_leaf_cert(c_rot)

  let m1 = @driver.generate_mesh_mtls_cert(
    seed[:],
    host="localhost",
    valid_days=3650,
  )
  let m2 = @driver.generate_mesh_mtls_cert(
    seed[:],
    host="localhost",
    valid_days=3650,
  )
  assert_eq(m1.cert_der(), m2.cert_der())
  assert_true(m1.not_after() - m1.not_before() >= 3650L * 86400L)
}

///|
async test "Security regression: UDP proxy envelope fail-closed without >=16B key, dir_tag isolation, and 90-day mesh cert validity" {
  let peer = @socket.Addr::parse("127.0.0.1:9443")
  let auth_key = Bytes::make(32, b'\x9D')
  let payload = b"quic-datagram-body"

  // 1. Empty or short (<16B) key MUST fail-closed on decode!
  let unauthed = @driver.encode_udp_proxy_envelope(peer, payload[:])
  assert_true(@driver.decode_udp_proxy_envelope(unauthed[:]) is None)
  let short_key = Bytes::make(8, b'\x11')
  assert_true(
    @driver.decode_udp_proxy_envelope(unauthed[:], auth_key=short_key[:])
    is None,
  )

  // 2. Cross-direction replay (`r2w` packet decoded as `w2r`) MUST fail!
  let env_r2w = @driver.encode_udp_proxy_envelope(
    peer,
    payload[:],
    auth_key=auth_key[:],
    dir_tag=b"r2w"[:],
  )
  assert_true(
    @driver.decode_udp_proxy_envelope(
      env_r2w[:],
      auth_key=auth_key[:],
      dir_tag=b"r2w"[:],
    )
    is Some(_),
  )
  assert_true(
    @driver.decode_udp_proxy_envelope(
      env_r2w[:],
      auth_key=auth_key[:],
      dir_tag=b"w2r"[:],
    )
    is None,
  )

  // 3. 90-day deterministic mesh mTLS certificate MUST be valid right now (aligned 30-day bucket).
  let seed = Bytes::make(32, b'\x73')
  let m90 = @driver.generate_mesh_mtls_cert(
    seed[:],
    host="localhost",
    valid_days=90,
  )
  let now_s = @async.now() / 1000L
  assert_true(m90.not_before() <= now_s)
  assert_true(m90.not_after() > now_s + 50L * 86400L)
}

///|
test "eBPF sk_reuseport loop-free DAG bytecode VM selftest & zero-alloc IPv6 addr_hash64" {
  let insns = @driver.ebpf_bytecode_selftest()
  assert_true(insns > 100 && insns < 512)

  let v4_a = @socket.Addr::parse("192.0.2.10:5000")
  let v4_b = @socket.Addr::parse("192.0.2.10:5000")
  let v4_c = @socket.Addr::parse("192.0.2.10:5001")
  assert_true(@driver.addr_eq(v4_a, v4_b))
  assert_false(@driver.addr_eq(v4_a, v4_c))
  assert_eq(@driver.addr_hash64(v4_a), @driver.addr_hash64(v4_b))
  assert_true(@driver.addr_hash64(v4_a) != @driver.addr_hash64(v4_c))

  let v6_a = @socket.Addr::parse("[2001:db8::42]:8443")
  let v6_b = @socket.Addr::parse("[2001:db8::42]:8443")
  let v6_c = @socket.Addr::parse("[2001:db8::43]:8443")
  assert_true(@driver.addr_eq(v6_a, v6_b))
  assert_false(@driver.addr_eq(v6_a, v6_c))
  assert_eq(@driver.addr_hash64(v6_a), @driver.addr_hash64(v6_b))
  assert_true(@driver.addr_hash64(v6_a) != @driver.addr_hash64(v6_c))
}

///|
async test "Cluster Mesh Root CA signs distinct per-node leaf keys and rejects rogue cluster leaves" {
  let ca_seed = Bytes::make(32, b'\x5A')
  let node1_seed = Bytes::make(32, b'\x11')
  let node2_seed = Bytes::make(32, b'\x22')
  let rogue_ca_seed = Bytes::make(32, b'\x99')

  let (c1, ca1_der) = @driver.generate_ca_signed_mesh_cert(
    ca_seed[:],
    node1_seed[:],
    host="localhost",
  )
  let (c2, ca2_der) = @driver.generate_ca_signed_mesh_cert(
    ca_seed[:],
    node2_seed[:],
    host="localhost",
  )
  let (rogue, _) = @driver.generate_ca_signed_mesh_cert(
    rogue_ca_seed[:],
    node2_seed[:],
    host="localhost",
  )
  assert_eq(ca1_der, ca2_der)
  assert_true(c1.cert_der() != c2.cert_der())

  let roots = @x509.Roots::new(certs=[ca1_der][:])
  let now_s = @async.now() / 1000L
  let srv_pol = @x509.Policy::new(usage=Server)
  let cli_pol = @x509.Policy::new(usage=Client)
  assert_eq(
    @x509.verify(
      [c1.cert_der()][:],
      roots,
      now=now_s,
      host="localhost",
      policy=srv_pol,
    ).length(),
    2,
  )
  assert_eq(
    @x509.verify([c2.cert_der()][:], roots, now=now_s, policy=cli_pol).length(),
    2,
  )
  let rogue_ok = try {
    ignore(
      @x509.verify(
        [rogue.cert_der()][:],
        roots,
        now=now_s,
        host="localhost",
        policy=srv_pol,
      ),
    )
    true
  } catch {
    _ => false
  }
  assert_false(rogue_ok)

  let rebuilt = @driver.assemble_mesh_node_cert(c1.cert_der(), node1_seed[:])
  assert_eq(rebuilt.sha256_hex(), c1.sha256_hex())
}
