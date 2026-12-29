///|
/// Use the same QUIC and HTTP/3 stacks as the browser harness with explicit
/// packet turns. No browser executable, public network or fixed port needed.
priv struct EchoPair {
  ep : @conn.Endpoint[@socket.Addr]
  client : @conn.Client
  peer : @socket.Addr
  conns : Map[Bytes, ConnCtx]
  mut now_us : Int64
  wall : Int64
}

///|
fn echo_client(
  cert_der : Bytes,
  alpn : String,
  wall : Int64,
) -> @conn.Client raise {
  let scid = @driver.crypto_rand(8)
  let params = @conn.Limits::new(
    idle_timeout=30000UL,
    data=262144UL,
    stream_data_bidi_local=65536UL,
    stream_data_bidi_remote=65536UL,
    stream_data_uni=65536UL,
    streams_bidi=32UL,
    streams_uni=16UL,
    datagram_frame=1200UL,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })
  let tls = @driver.build_tls_client([cert_der][:], alpn=[alpn])
  @conn.Client::new(
    tls,
    "localhost",
    @conn.encode(params[:]),
    @driver.system_rand,
    @driver.crypto_rand(8),
    scid,
    wall,
    cfg={
      ..@conn.Config::default(),
      streams_bidi: 32UL,
      streams_uni: 16UL,
      max_datagram_frame_size: 1200UL,
    },
  )
}

///|
fn EchoPair::new(alpn~ : String = "h3") -> EchoPair raise {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=10)
  let cfg = { ..@driver.QuicServerConfig::default(), alpn: [alpn], }
  let ep : @conn.Endpoint[@socket.Addr] = @driver.build_quic_endpoint(cfg, cert)
  let wall = @async.now() / 1000L
  let client = echo_client(cert.cert_der(), alpn, wall)
  let pair : EchoPair = {
    ep,
    client,
    peer: @socket.Addr::parse("127.0.0.1:4242"),
    conns: Map([]),
    now_us: 1000L,
    wall,
  }
  pair.exchange()
  pair
}

///|
fn EchoPair::exchange(self : EchoPair) -> Unit raise {
  for _ in 0..<24 {
    let now = self.now_us
    for pkt in self.client.poll_out(now) {
      self.ep.recv(pkt, self.peer, now, wall=self.wall)
    }
    for session in self.ep.take_busy() {
      handle_quic_session(session, self.conns, ["https://viewer.test"], now)
    }
    while self.ep.poll_out(now) is Some((pkt, _)) {
      self.client.recv(pkt, now)
    }
    self.now_us += 1000L
    self.client.tick(self.now_us)
    self.ep.tick(self.now_us)
  }
}

///|
fn EchoPair::connect(self : EchoPair) -> ConnCtx raise {
  assert_true(self.client.is_connected())
  assert_eq(self.conns.length(), 1)
  let ctx = self.conns.values().to_array()[0]
  assert_true(ctx.init_sent)
  self.client.write(
    2UL,
    @http3.control([
      (0x08UL, 1UL),
      (0x33UL, 1UL),
      (@webtransport_h3.setting_wt_enabled, 1UL),
    ]),
  )
  self.client.write(
    0UL,
    @http3.connect("https", "localhost:4433", "/wt/echo", "webtransport-h3", [
      @header.Header::of("origin", "https://viewer.test"),
    ]),
  )
  self.exchange()
  assert_eq(ctx.wt.active_session_count(), 1)
  let bidi = @webtransport_h3.encode_bidi_stream_header(0UL)
  assert_eq(self.client.read(1UL), bidi + b"SERVER_INIT_HELLO")
  ctx
}

///|
test "WT echo negotiates CONNECT and exchanges datagrams and both directions of streams" {
  let pair = EchoPair::new()
  let ctx = pair.connect()
  let client = pair.client
  let uni = @webtransport_h3.encode_uni_stream_header(0UL)
  let bidi = @webtransport_h3.encode_bidi_stream_header(0UL)
  let dg = @webtransport_h3.encode_datagram(0UL, b"ping"[:])
  assert_true(client.send_datagram(dg))
  client.write(1UL, b"CHROME_")
  client.write(4UL, bidi + b"echo!", fin=true)
  client.write(6UL, uni + b"part")
  pair.exchange()
  assert_eq(client.take_datagrams(), [dg])
  assert_eq(client.read(4UL), b"echo!")
  assert_eq(ctx.uni_accum.length(), 1)
  assert_eq(ctx.server_bidi_accum.length(), 1)
  client.write(6UL, b"ial", fin=true)
  client.write(1UL, b"REPLY_OK", fin=true)
  pair.exchange()
  assert_eq(client.read(15UL), uni + b"UNI_ECHO:partial")
  assert_true(ctx.uni_accum.is_empty())
  assert_true(ctx.server_bidi_accum.is_empty())
  client.write(10UL, uni + b"unfinished")
  pair.exchange()
  assert_eq(ctx.uni_accum.length(), 1)
  client.sender.abandon(10UL, @webtransport_h3.wt_app_code_to_h3(1U))
  pair.exchange()
  assert_true(ctx.uni_accum.is_empty())
  assert_eq(ctx.wt.active_session_count(), 1)
  client.write(14UL, uni + b"also unfinished")
  pair.exchange()
  assert_eq(ctx.uni_accum.length(), 1)
  client.write(0UL, @webtransport_h3.encode_drain_capsule_frame())
  pair.exchange()
  client.write(
    0UL,
    @webtransport_h3.encode_close_capsule_frame(0U, "done"),
    fin=true,
  )
  pair.exchange()
  assert_true(ctx.uni_accum.is_empty())
  assert_eq(ctx.wt.active_session_count(), 0)
  pair.conns[b"stale"] = ConnCtx::new([])
  prune_echo_sessions(pair.ep, pair.conns, 500000L)
  assert_false(pair.conns.contains(b"stale"))
  assert_eq(ctx.last_evict_ms, 500L)
  client.close(0UL, b"done", pair.now_us, application=true)
  pair.exchange()
  prune_echo_sessions(pair.ep, pair.conns, pair.now_us)
  assert_true(pair.conns.is_empty())
}

///|
test "WT echo bounds unfinished streams and cleans reset state independently" {
  let pair = EchoPair::new()
  let ctx = pair.connect()
  let sess = pair.ep.conns.values().to_array()[0]
  let data = Bytes::make(max_echo_stream_bytes, b'x')
  let deliver = fn(e) { handle_wt_event(sess, ctx, e, pair.now_us) }
  assert_true(deliver(ClientUniData(0UL, 6UL, data[:], false)))
  assert_true(deliver(ServerBidiData(0UL, 1UL, data[:], false)))
  assert_eq(ctx.uni_accum[6UL].buf.length(), max_echo_stream_bytes)
  assert_eq(ctx.server_bidi_accum[1UL].buf.length(), max_echo_stream_bytes)
  assert_true(deliver(ClientUniData(0UL, 6UL, b"!"[:], false)))
  assert_true(deliver(ServerBidiData(0UL, 1UL, b"!"[:], false)))
  assert_true(ctx.uni_accum.is_empty())
  assert_true(ctx.server_bidi_accum.is_empty())
  assert_true(deliver(ServerBidiData(0UL, 5UL, b"part"[:], false)))
  assert_true(deliver(UniStreamOpened(0UL, 10UL)))
  assert_true(deliver(StreamReset(0UL, 5UL, 1UL)))
  assert_true(ctx.server_bidi_accum.is_empty())
  assert_eq(ctx.uni_accum.length(), 1)
  assert_true(deliver(StreamReset(0UL, 10UL, 1UL)))
  assert_true(ctx.uni_accum.is_empty())
}

///|
test "WT echo rejects a non-HTTP/3 ALPN and duplicate control stream" {
  let other = EchoPair::new(alpn="moqt-23")
  assert_true(other.conns.is_empty())
  let pair = EchoPair::new()
  let ctx = pair.connect()
  pair.client.write(6UL, b"\x00")
  pair.exchange()
  assert_true(ctx.wt.is_closed())
  assert_true(pair.conns.is_empty())
}

///|
async test "the pinned HTTP harness and the UDP WebTransport listener agree on the live Origin and port" {
  let hash = format_hash_js_array(b"\x00\x80\xff")
  assert_eq(hash, "0,128,255")
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let mut bound : (@socket.Addr, @socket.Addr, Bytes, Bytes)? = None
      group.spawn_bg(no_wait=true, () => {
        run_echo(["wt_echo", "0", "0"], on_ready=(http, udp, digest, der) => {
          bound = Some((http, udp, digest, der))
        })
      })
      while bound is None {
        @async.pause()
      }
      let (http, udp, digest, der) = bound.unwrap()
      assert_true(http.port() > 0 && udp.port() > 0)
      assert_eq(digest.length(), 32)
      let pin = format_hash_js_array(digest)
      let body = build_test_html(udp.port().to_string(), pin)
      assert_true(body.contains("https://\{udp}/wt/echo"))
      assert_true(body.contains("new Uint8Array([\{pin}])"))
      let socket = @socket.Tcp::connect(http)
      defer socket.close()
      socket.write(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
      let response = socket.read_all().text()
      assert_true(response.has_prefix("HTTP/1.1 200 OK\r\n"))
      assert_true(response.contains("Cache-Control: no-store\r\n"))
      assert_true(
        response.contains("Content-Length: \{@utf8.encode(body).length()}\r\n"),
      )
      assert_true(response.has_suffix("\r\n\r\n" + body))
      let client = echo_client(der, "h3", @async.now() / 1000L)
      let net = @socket.UdpClient(udp)
      defer net.close()
      let clock = @driver.MonotonicClock::start()
      let buf = FixedArray::make(65536, b'\x00')
      let mut requested = false
      let mut sent = false
      let reply = Buffer()
      let echoed = Buffer()
      let prefix = @webtransport_h3.encode_bidi_stream_header(0UL)
      let mut complete = false
      while !complete {
        let now = clock.now_us()
        for packet in client.poll_out(now) {
          net.send(packet)
        }
        match @async.with_timeout_opt(20, () => net.recv(buf)) {
          Some(n) => client.recv(Bytes::from_array(buf[:n]), clock.now_us())
          None => client.tick(clock.now_us())
        }
        if !requested && client.is_connected() {
          requested = true
          client.write(
            2UL,
            @http3.control([
              (0x08UL, 1UL),
              (0x33UL, 1UL),
              (@webtransport_h3.setting_wt_enabled, 1UL),
            ]),
          )
          client.write(
            0UL,
            @http3.connect(
              "https",
              udp.to_string(),
              "/wt/echo",
              "webtransport-h3",
              [@header.Header::of("origin", "http://\{http}")],
            ),
          )
        }
        for event in client.take_events() {
          match event {
            @conn.Event::Readable(1UL) => {
              reply.write_bytesview(client.read(1UL)[:])
              if client.finished(1UL) && !sent {
                assert_eq(reply.to_bytes(), prefix + b"SERVER_INIT_HELLO")
                client.write(4UL, prefix + b"live echo", fin=true)
                sent = true
              }
            }
            @conn.Event::Readable(4UL) => {
              echoed.write_bytesview(client.read(4UL)[:])
              complete = client.finished(4UL)
            }
            @conn.Event::Closed(code) => fail("echo closed with \{code}")
            _ => ()
          }
        }
      }
      assert_true(sent)
      assert_eq(echoed.to_bytes(), b"live echo")
    })
  })
}
