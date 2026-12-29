///|
priv struct Plugin {
  mut raw : UInt64
  peers : Map[Bytes, QuicPeer]
  bbr : Bool
  max_connections : Int32
}

///|
fn Plugin::dispose(self : Plugin) -> Unit {
  let raw = self.raw
  self.raw = 0UL
  self.peers.clear()
  plugin_dispose(raw)
}

///|
fn Plugin::reload(self : Plugin, cert : ServerCert) -> Bool {
  guard self.raw != 0UL else { return false }
  let key = cert.priv_key.pkcs8_pem() catch { _ => return false }
  plugin_reload(
    self.raw,
    @utf8.encode(@x509.pem_wrap(cert.cert_der[:])),
    @utf8.encode(key),
  ) !=
  0
}

///|
fn Plugin::poll(
  self : Plugin,
  now_us : Int64,
  on_session : (QuicPeer, Int64) -> Unit,
) -> Bool raise {
  let raw = self.raw
  guard plugin_poll(raw, now_us) == 0 else {
    raise Failure::Failure("QUIC plugin poll failed")
  }
  let ready : Array[QuicPeer] = []
  while true {
    let kind = plugin_kind(raw)
    if kind == 0 {
      break
    }
    let conn = plugin_conn(raw)
    let sid = plugin_stream(raw)
    let code = plugin_code(raw)
    let data = plugin_pop(raw)
    if !self.enqueue_event(ready, kind, conn, sid, code, data) {
      ignore(plugin_send(raw, 5, conn, 0UL, 2UL, b"connection rejected"))
    }
  }
  notify_ready_peers(ready, now_us, on_session)
}

///|
/// Group the plugin's ordered events by peer. Only a refused connection
/// requires a write back to the native listener. Late events are discarded.
fn Plugin::enqueue_event(
  self : Plugin,
  ready : Array[QuicPeer],
  kind : Int32,
  conn : UInt64,
  sid : UInt64,
  code : UInt64,
  data : Bytes,
) -> Bool raise {
  let cid = conn.to_be_bytes()
  if kind == 1 {
    if (self.max_connections > 0 && self.peers.length() >= self.max_connections) ||
      (data != b"h3" && data != b"moqt-23") {
      return false
    }
    let p : PluginPeer = {
      plugin: self,
      conn,
      alpn: @utf8.decode(data[:]),
      bbr: self.bbr,
      active: true,
      next_uni: 3UL,
      events: [Connected],
    }
    let peer : QuicPeer = { cid, backend: Foreign(p), }
    self.peers[cid] = peer
    ready.push(peer)
    return true
  }
  guard self.peers.get(cid) is Some(peer) && peer.backend is Foreign(p) else {
    return true
  }
  if p.events.is_empty() {
    ready.push(peer)
  }
  match kind {
    2 => p.events.push(Readable(sid, data, code != 0UL))
    3 => p.events.push(Reset(sid, code))
    4 => p.events.push(Stopped(sid, code))
    5 => p.events.push(Datagram(data))
    _ => {
      p.active = false
      p.events.push(Closed(code))
      self.peers.remove(cid)
    }
  }
  true
}

///|
fn notify_ready_peers(
  ready : Array[QuicPeer],
  now_us : Int64,
  on_session : (QuicPeer, Int64) -> Unit,
) -> Bool {
  for peer in ready {
    on_session(peer, now_us)
    // Rejected peers need not drain their CONNECTED event.
    if peer.backend is Foreign(p) {
      p.events.clear()
    }
  }
  !ready.is_empty()
}

///|
/// Common listener over the built-in endpoint and independently packaged
/// native engines. Only MoonQUIC owns the routed CID / mTLS mesh sockets.
pub async fn run_server_transport(
  cfg : QuicServerConfig,
  cert : ServerCert,
  engine~ : QuicEngine = MoonQuic,
  clock~ : MonotonicClock = MonotonicClock::start(),
  congestion? : QuicCongestion,
  on_ready~ : (@socket.Addr) -> Unit,
  on_socket_bound~ : (Int32, @socket.Addr) -> Unit raise = (_, _) => (),
  on_kick_ready~ : (() -> Unit) -> Unit = _ => (),
  on_session~ : (QuicPeer, Int64) -> Unit,
  on_drain~ : ((Bytes) -> QuicPeer?, (ServerCert) -> Bool, Int64) -> Unit,
  on_shutdown~ : (Int64) -> Unit = _ => (),
  should_stop~ : () -> Bool = () => false,
) -> Unit {
  if engine == MoonQuic {
    return run_quic_udp_server(
      cfg,
      cert,
      congestion=congestion.unwrap_or(NewReno),
      clock~,
      on_ready~,
      on_socket_bound~,
      on_kick_ready~,
      should_stop~,
      on_session=(s, t) => on_session(QuicPeer::from_moon(s), t),
      on_drain=(ep, t) => {
        on_drain(
          cid => ep.conns.get(cid).map(QuicPeer::from_moon),
          _ => true,
          t,
        )
      },
      on_shutdown=(_, t) => on_shutdown(t),
    )
  }
  guard native_io_supported else {
    raise Failure::Failure(
      "the pure MoonBit build supports only --quic-engine=moonquic",
    )
  }
  guard !cfg.reuse_port_lb &&
    cfg.proxy_return_addr is None &&
    cfg.custom_tls_server is None &&
    (cfg.alpn == ["moqt-23", "h3"] || cfg.alpn == ["h3", "moqt-23"]) else {
    raise Failure::Failure(
      "QUIC plugins require a direct public MOQT/WebTransport listener",
    )
  }
  let addr = @socket.Addr::parse(cfg.bind_addr)
  let literal = addr.to_string()
  guard literal.rev_find(":") is Some(colon) else {
    raise Failure::Failure("invalid QUIC address")
  }
  let ip = if addr.is_ipv6() { literal[1:colon - 1] } else { literal[:colon] }
  let id = match engine {
    MsQuic => 0
    Quiche => 1
    PicoQuic => 2
    MoonQuic => -1
  }
  let cc = match congestion {
    Some(Bbr) => 1
    Some(NewReno) => 2
    None => 0
  }
  let raw = plugin_open(
    id,
    @utf8.encode(ip),
    addr.port(),
    cc,
    @utf8.encode(@x509.pem_wrap(cert.cert_der[:])),
    @utf8.encode(cert.priv_key.pkcs8_pem()),
  )
  guard raw != 0UL else {
    raise Failure::Failure("QUIC plugin allocation failed")
  }
  let plugin : Plugin = {
    raw,
    peers: {},
    bbr: cc == 1,
    max_connections: cfg.max_connections,
  }
  defer plugin.dispose()
  let port = plugin_port(raw)
  guard port > 0 else {
    let msg = @utf8.decode_lossy(plugin_error(raw)[:])
    raise Failure::Failure(
      "cannot start \{engine.name()} QUIC listener: \{msg}",
    )
  }
  let bound = @socket.Addr::parse("\{literal[:colon]}:\{port}")
  let lookup = fn(cid) { plugin.peers.get(cid) }
  let reload = fn(cert) { plugin.reload(cert) }
  on_ready(bound)
  defer @async.protect_from_cancel(() => {
    let now = clock.now_us()
    on_shutdown(now)
    let until_us = now + cfg.drain_grace_ms.to_int64() * 1000L
    while !plugin.peers.is_empty() {
      let t = clock.now_us()
      ignore(plugin.poll(t, on_session) catch { _ => break })
      if t >= until_us {
        break
      }
      on_drain(lookup, reload, t)
      @async.sleep(1)
    }
  })
  let mut next_drain = 0L
  let mut active_polls = 0
  while !should_stop() {
    let now = clock.now_us()
    let busy = plugin.poll(now, on_session)
    if now >= next_drain {
      on_drain(lookup, reload, now)
      next_drain = now + cfg.tick_interval_ms.to_int64() * 1000L
    }
    // Bound the number of consecutive hot polls to keep the async scheduler
    // responsive. Every idle iteration services native timers within 1 ms.
    if busy && active_polls < 8 {
      active_polls += 1
      @async.pause()
    } else {
      active_polls = 0
      @async.sleep(1)
    }
  }
}
