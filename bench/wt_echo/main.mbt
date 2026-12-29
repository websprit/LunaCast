///|
/// LunaCast Phase 2 End-to-End WebTransport over HTTP/3 Echo & Verification Server.
/// Runs:
/// 1. Native QUIC/HTTP3 WebTransport server (`127.0.0.1:<udp_port>`, default 14433)
///    with ephemeral ECDSA P-256 <=14d self-signed cert, strict Origin checking, and
///    bounded per-connection flow-control defaults (`QuicServerConfig::default`).
/// 2. Local HTTP/1.1 test harness (`127.0.0.1:<http_port>`, default 18080) serving a
///    self-running Chrome `new WebTransport(...)` E2E verification page.

///|
let max_echo_stream_bytes : Int32 = 16_384

///|
priv struct OwnedBuf {
  session_id : UInt64
  buf : Buffer
}

///|
priv struct ConnCtx {
  wt : @webtransport_h3.H3WebTransportServer
  bidi_alloc : @driver.ServerBidiAlloc
  uni_alloc : @driver.ServerStreamAlloc
  mut init_sent : Bool
  mut last_evict_ms : Int64
  uni_accum : Map[UInt64, OwnedBuf]
  server_bidi_accum : Map[UInt64, OwnedBuf]
}

///|
fn ConnCtx::new(allowed_origins : Array[String]) -> ConnCtx {
  {
    wt: @webtransport_h3.H3WebTransportServer::new(
      max_sessions=1UL,
      allowed_origins~,
    ),
    bidi_alloc: @driver.ServerBidiAlloc::new(initial_max_streams=32UL),
    uni_alloc: @driver.ServerStreamAlloc::new(
      is_uni=true,
      initial_max_streams=1024UL,
    ),
    init_sent: false,
    last_evict_ms: 0L,
    uni_accum: Map([]),
    server_bidi_accum: Map([]),
  }
}

///|
fn clear_session_accum(
  map : Map[UInt64, OwnedBuf],
  session_id : UInt64,
) -> Unit {
  let dead : Array[UInt64] = []
  for sid, entry in map {
    if entry.session_id == session_id {
      dead.push(sid)
    }
  }
  for sid in dead {
    map.remove(sid)
  }
}

///|
fn flush_wt_actions(
  sess : @conn.Session[@socket.Addr],
  wt : @webtransport_h3.H3WebTransportServer,
  now_us : Int64,
) -> Bool {
  let mut alive = true
  for act in wt.take_actions() {
    match act {
      @webtransport_h3.WtAction::WriteStream(sid, data, fin) =>
        sess.write(sid, data, fin~)
      @webtransport_h3.WtAction::StopSending(sid, code) => sess.stop(sid, code)
      @webtransport_h3.WtAction::ResetStream(sid, code) => sess.reset(sid, code)
      @webtransport_h3.WtAction::ReleaseStream(sid) => sess.release(sid)
      @webtransport_h3.WtAction::CloseConnection(code, reason) => {
        println("[WT] Closing QUIC conn code=\{code} reason=\{reason}")
        sess.close(code, b"", now_us)
        alive = false
      }
    }
  }
  alive
}

///|
fn ensure_server_init(
  sess : @conn.Session[@socket.Addr],
  ctx : ConnCtx,
  now_us : Int64,
) -> Bool {
  if ctx.init_sent {
    return true
  }
  let alpn_str = sess.alpn().unwrap_or("")
  if alpn_str != "h3" {
    println("[WT] Rejecting connection with non-h3 ALPN: \{alpn_str}")
    sess.close(0x0178UL, b"", now_us)
    return false
  }
  ctx.init_sent = true
  for payload in ctx.wt.server_init_streams() {
    let sid = sess.open_uni()
    sess.write(sid, payload, fin=false)
  }
  println(
    "[WT] Sent HTTP/3 server init streams (SETTINGS + QPACK enc/dec) suite=\{sess.suite_code()} alpn=\{alpn_str}",
  )
  true
}

///|
fn handle_wt_event(
  sess : @conn.Session[@socket.Addr],
  ctx : ConnCtx,
  wt_ev : @webtransport_h3.WtEvent,
  now_us : Int64,
) -> Bool {
  match wt_ev {
    @webtransport_h3.WtEvent::PeerSettings(ps) =>
      println(
        "[WT] Peer SETTINGS: connect=\{ps.enable_connect_protocol} dgram=\{ps.h3_datagram} wt_en=\{ps.wt_enabled} max_sess=\{ps.wt_max_sessions} draft02=\{ps.wt_draft02}",
      )
    @webtransport_h3.WtEvent::SessionRequest(req) => {
      println(
        "[WT] SessionRequest sid=\{req.session_id} proto=\{req.protocol} path=\{req.path} origin=\{req.origin}",
      )
      if ctx.wt.accept_session(req.session_id) {
        if !flush_wt_actions(sess, ctx.wt, now_us) {
          return false
        }
        if (Some(@webtransport_h3.encode_bidi_stream_header(req.session_id)) catch {
            _ => None
          })
          is Some(prefix) &&
          ctx.bidi_alloc.try_open_bidi() is Some(srv_bidi) {
          ignore(ctx.wt.register_server_bidi_stream(req.session_id, srv_bidi))
          ctx.server_bidi_accum[srv_bidi] = {
            session_id: req.session_id,
            buf: Buffer(capacity=64),
          }
          let msg = Buffer(capacity=prefix.length() + 17)
          msg.write_bytesview(prefix[:])
          msg.write_bytesview(b"SERVER_INIT_HELLO"[:])
          sess.write(srv_bidi, msg.to_bytes(), fin=true)
          println(
            "[WT] Opened server-initiated bidi stream sid=\{srv_bidi} for session=\{req.session_id}",
          )
        }
      }
    }
    @webtransport_h3.WtEvent::UniStreamOpened(session_id, sid) =>
      ctx.uni_accum[sid] = { session_id, buf: Buffer(capacity=256), }
    @webtransport_h3.WtEvent::ClientBidiData(_session_id, sid, data, fin) =>
      sess.write(sid, data.to_owned(), fin~)
    @webtransport_h3.WtEvent::ServerBidiData(session_id, sid, data, fin) => {
      let entry = match ctx.server_bidi_accum.get(sid) {
        Some(e) => e
        None => {
          let e : OwnedBuf = { session_id, buf: Buffer(capacity=64), }
          ctx.server_bidi_accum[sid] = e
          e
        }
      }
      if entry.buf.length() + data.length() > max_echo_stream_bytes {
        ctx.server_bidi_accum.remove(sid)
        sess.stop(sid, @webtransport_h3.h3_excessive_load)
      } else {
        entry.buf.write_bytesview(data)
        if fin {
          let reply = entry.buf.to_bytes()
          ctx.server_bidi_accum.remove(sid)
          let ok = reply == b"CHROME_REPLY_OK"
          println(
            "[WT] Server-bidi sid=\{sid} got client reply len=\{reply.length()} ok=\{ok}",
          )
        }
      }
    }
    @webtransport_h3.WtEvent::ClientUniData(session_id, sid, data, fin) => {
      let entry = match ctx.uni_accum.get(sid) {
        Some(e) => e
        None => {
          let e : OwnedBuf = { session_id, buf: Buffer(capacity=256), }
          ctx.uni_accum[sid] = e
          e
        }
      }
      if entry.buf.length() + data.length() > max_echo_stream_bytes {
        ctx.uni_accum.remove(sid)
        sess.stop(sid, @webtransport_h3.h3_excessive_load)
      } else {
        entry.buf.write_bytesview(data)
        if fin {
          let payload = entry.buf.to_bytes()
          ctx.uni_accum.remove(sid)
          if (Some(@webtransport_h3.encode_uni_stream_header(session_id)) catch {
              _ => None
            })
            is Some(hdr) &&
            ctx.uni_alloc.try_open() is Some(_) {
            let out_sid = sess.open_uni()
            let out = Buffer(capacity=hdr.length() + 9 + payload.length())
            out.write_bytesview(hdr[:])
            out.write_bytesview(b"UNI_ECHO:"[:])
            out.write_bytesview(payload[:])
            sess.write(out_sid, out.to_bytes(), fin=true)
          }
        }
      }
    }
    @webtransport_h3.WtEvent::StreamReset(_session_id, sid, _code) => {
      ctx.uni_accum.remove(sid)
      ctx.server_bidi_accum.remove(sid)
    }
    @webtransport_h3.WtEvent::Datagram(session_id, payload) =>
      if (Some(@webtransport_h3.encode_datagram(session_id, payload)) catch {
          _ => None
        })
        is Some(wt_dg) {
        ignore(sess.send_datagram(wt_dg))
      }
    @webtransport_h3.WtEvent::SessionDraining(session_id) =>
      println("[WT] Session draining sid=\{session_id}")
    @webtransport_h3.WtEvent::SessionClosed(session_id, code, reason) => {
      clear_session_accum(ctx.uni_accum, session_id)
      clear_session_accum(ctx.server_bidi_accum, session_id)
      println(
        "[WT] Session closed sid=\{session_id} code=\{code} reason=\{reason}",
      )
    }
    @webtransport_h3.WtEvent::ProtocolError(code, detail) =>
      println("[WT] Protocol error code=\{code} detail=\{detail}")
    _ => ()
  }
  true
}

///|
fn handle_quic_session(
  sess : @conn.Session[@socket.Addr],
  conns : Map[Bytes, ConnCtx],
  allowed_origins : Array[String],
  now_us : Int64,
) -> Unit {
  let now_ms = now_us / 1000L
  let ctx = match conns.get(sess.cid) {
    Some(c) => c
    None => {
      let c = ConnCtx::new(allowed_origins)
      conns[sess.cid] = c
      c
    }
  }
  let mut closed = false
  for ev in sess.take_events() {
    match ev {
      @conn.Event::Connected =>
        if !ensure_server_init(sess, ctx, now_us) {
          conns.remove(sess.cid)
          return
        }
      @conn.Event::Readable(sid) => {
        if !ensure_server_init(sess, ctx, now_us) {
          conns.remove(sess.cid)
          return
        }
        let data = sess.read(sid)
        let fin = sess.finished(sid)
        ctx.wt.on_stream_data(sid, data, fin, now_ms~)
      }
      @conn.Event::Reset(sid, code) => {
        ctx.uni_accum.remove(sid)
        ctx.server_bidi_accum.remove(sid)
        ctx.wt.on_stream_reset(sid, code)
      }
      @conn.Event::Datagram =>
        for dg in sess.take_datagrams() {
          ctx.wt.on_datagram(dg)
        }
      @conn.Event::Closed(code) => {
        println("[QUIC] Connection closed code=\{code}")
        closed = true
      }
      _ => ()
    }
  }
  if closed {
    conns.remove(sess.cid)
    return
  }
  for wt_ev in ctx.wt.take_events() {
    if !handle_wt_event(sess, ctx, wt_ev, now_us) {
      conns.remove(sess.cid)
      return
    }
  }
  if !flush_wt_actions(sess, ctx.wt, now_us) {
    conns.remove(sess.cid)
  }
}

///|
fn format_hash_js_array(hash : Bytes) -> String {
  let sb = StringBuilder(capacity=hash.length() * 4)
  for i = 0; i < hash.length(); i = i + 1 {
    if i > 0 {
      sb.write_string(",")
    }
    sb.write_string(hash[i].to_int().to_string())
  }
  sb.to_string()
}

///|
fn build_test_html(udp_port : String, hash_js : String) -> String {
  let html =
    $|<!DOCTYPE html>
    $|<html>
    $|<head><meta charset="utf-8"><title>LunaCast WebTransport E2E</title></head>
    $|<body>
    $|<h1>LunaCast Phase 2 — WebTransport over HTTP/3 E2E</h1>
    $|<pre id="result">RUNNING...</pre>
    $|<script>
    $|(async () => {
    $|  const out = document.getElementById('result');
    $|  const res = {
    $|    ok: false,
    $|    steps: {},
    $|    error: null,
    $|    url: 'https://127.0.0.1:\{udp_port}/wt/echo',
    $|  };
    $|  const enc = new TextEncoder();
    $|  const dec = new TextDecoder();
    $|  async function readAll(readable) {
    $|    const reader = readable.getReader();
    $|    const chunks = [];
    $|    let total = 0;
    $|    while (true) {
    $|      const { value, done } = await reader.read();
    $|      if (done) break;
    $|      chunks.push(value);
    $|      total += value.byteLength;
    $|    }
    $|    const merged = new Uint8Array(total);
    $|    let off = 0;
    $|    for (const c of chunks) { merged.set(c, off); off += c.byteLength; }
    $|    return dec.decode(merged);
    $|  }
    $|  try {
    $|    const hash = new Uint8Array([\{hash_js}]);
    $|    const wt = new WebTransport(res.url, {
    $|      serverCertificateHashes: [{ algorithm: 'sha-256', value: hash }],
    $|    });
    $|    await wt.ready;
    $|    res.steps.handshake = 'OK';
    $|
    $|    const payload4k = 'B'.repeat(4096);
    $|    const bidi = await wt.createBidirectionalStream();
    $|    const bw = bidi.writable.getWriter();
    $|    await bw.write(enc.encode(payload4k));
    $|    await bw.close();
    $|    const bidiReply = await readAll(bidi.readable);
    $|    if (bidiReply !== payload4k) throw new Error('bidi 4k mismatch len=' + bidiReply.length);
    $|    res.steps.client_bidi_4k_echo = 'OK (4096B)';
    $|
    $|    const uniInReader = wt.incomingUnidirectionalStreams.getReader();
    $|    const uni4k = 'U'.repeat(4096);
    $|    const uniOut = await wt.createUnidirectionalStream();
    $|    const uw = uniOut.getWriter();
    $|    await uw.write(enc.encode(uni4k));
    $|    await uw.close();
    $|    const { value: uniInStream, done: uniDone } = await uniInReader.read();
    $|    if (uniDone || !uniInStream) throw new Error('missing server uni stream');
    $|    const uniReply = await readAll(uniInStream);
    $|    if (uniReply !== 'UNI_ECHO:' + uni4k) throw new Error('uni 4k mismatch len=' + uniReply.length);
    $|    res.steps.uni_4k_roundtrip = 'OK (4105B)';
    $|
    $|    let burstEchoed = 0;
    $|    for (let i = 0; i < 64; i++) {
    $|      const s = await wt.createUnidirectionalStream();
    $|      const w = s.getWriter();
    $|      const tag = 'seq-' + i;
    $|      await w.write(enc.encode(tag));
    $|      await w.close();
    $|      const { value: backStream, done: backDone } = await uniInReader.read();
    $|      if (backDone || !backStream) throw new Error('missing burst reply at ' + i);
    $|      const backText = await readAll(backStream);
    $|      if (backText !== 'UNI_ECHO:' + tag) throw new Error('burst mismatch at ' + i + ': ' + backText);
    $|      burstEchoed++;
    $|    }
    $|    res.steps.uni_burst_64_streams = 'OK (' + burstEchoed + ' streams > 32 quota)';
    $|    uniInReader.releaseLock();
    $|
    $|    const dw = wt.datagrams.writable.getWriter();
    $|    const dr = wt.datagrams.readable.getReader();
    $|    await dw.write(enc.encode('hello-chrome-dgram'));
    $|    const { value: dgVal, done: dgDone } = await dr.read();
    $|    if (dgDone || !dgVal) throw new Error('missing datagram echo');
    $|    const dgText = dec.decode(dgVal);
    $|    if (dgText !== 'hello-chrome-dgram') throw new Error('datagram mismatch: ' + dgText);
    $|    res.steps.datagram_echo = dgText;
    $|    dw.releaseLock();
    $|    dr.releaseLock();
    $|
    $|    const srvBidiReader = wt.incomingBidirectionalStreams.getReader();
    $|    const { value: srvBidi, done: sbDone } = await srvBidiReader.read();
    $|    if (sbDone || !srvBidi) throw new Error('missing server-initiated bidi stream');
    $|    const sbRecv = await readAll(srvBidi.readable);
    $|    if (sbRecv !== 'SERVER_INIT_HELLO') throw new Error('server bidi mismatch: ' + sbRecv);
    $|    const sbWriter = srvBidi.writable.getWriter();
    $|    await sbWriter.write(enc.encode('CHROME_REPLY_OK'));
    $|    await sbWriter.close();
    $|    res.steps.server_bidi_roundtrip = sbRecv + ' -> CHROME_REPLY_OK';
    $|    srvBidiReader.releaseLock();
    $|
    $|    wt.close({ closeCode: 7, reason: 'e2e-pass' });
    $|    await wt.closed;
    $|    res.steps.graceful_close = 'OK';
    $|    res.ok = true;
    $|  } catch (e) {
    $|    res.error = String(e && e.stack ? e.stack : e);
    $|  }
    $|  window.__WT_RESULT__ = res;
    $|  out.textContent = JSON.stringify(res, null, 2);
    $|})();
    $|</script>
    $|</body>
    $|</html>
  html
}

///|
async fn serve_http_harness(
  tcp_srv : @socket.TcpServer,
  udp_port : String,
  hash_js : String,
) -> Unit {
  let body = @utf8.encode(build_test_html(udp_port, hash_js))
  let header_str = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \{body.length()}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
  let resp = {
    let b = Buffer(capacity=header_str.length() + body.length())
    b.write_bytesview(@utf8.encode(header_str)[:])
    b.write_bytesview(body[:])
    b.to_bytes()
  }
  println("[HTTP] Test harness ready at http://\{tcp_srv.addr}/")
  tcp_srv.run_forever(
    (conn, _peer) => {
      defer conn.close()
      let req_buf = FixedArray::make(1024, b'\x00')
      ignore(conn.read(req_buf) catch { _ => 0 })
      conn.write(resp) catch {
        _ => ()
      }
    },
    allow_failure=true,
  )
}

///|
fn prune_echo_sessions(
  ep : @conn.Endpoint[@socket.Addr],
  conns : Map[Bytes, ConnCtx],
  now_us : Int64,
) -> Unit {
  let now_ms = now_us / 1000L
  let dead_cids : Array[Bytes] = []
  for cid, ctx in conns {
    guard ep.conns.get(cid) is Some(sess) else {
      dead_cids.push(cid)
      continue
    }
    if now_ms - ctx.last_evict_ms >= 250L {
      ctx.last_evict_ms = now_ms
      if ctx.wt.expire_early_streams(now_ms) > 0 &&
        !flush_wt_actions(sess, ctx.wt, now_us) {
        dead_cids.push(cid)
      }
    }
  }
  for cid in dead_cids {
    conns.remove(cid)
  }
}

///|
async fn main {
  run_echo(@env.args())
}

///|
async fn run_echo(
  args : Array[String],
  on_ready~ : (@socket.Addr, @socket.Addr, Bytes, Bytes) -> Unit = (_, _, _, _) => {
    ()
  },
) -> Unit {
  let udp_port = if args.length() >= 2 { args[1] } else { "14433" }
  let http_port = if args.length() >= 3 { args[2] } else { "18080" }
  let tcp_srv = @socket.TcpServer(
    @socket.Addr::parse("127.0.0.1:\{http_port}"),
    reuse_addr=true,
  )
  defer tcp_srv.close()
  // With ephemeral ports, the page URL and Origin allowlist must both
  // use the actual bound addresses.
  let allowed_origins = [
    "http://\{tcp_srv.addr}",
    "http://localhost:\{tcp_srv.addr.port()}",
  ]

  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=10)
  let hash_js = format_hash_js_array(cert.sha256_bytes())
  println("=== LunaCast Phase 2: WebTransport over HTTP/3 Echo Server ===")
  println("  Cert: ECDSA P-256 (10d) SHA-256 hex=\{cert.sha256_hex()}")

  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::default(bind_addr="127.0.0.1:\{udp_port}"),
    alpn: ["h3"],
  }
  let conns : Map[Bytes, ConnCtx] = Map([])

  @async.with_task_group() <| group => {
    @driver.run_quic_udp_server(
      cfg,
      cert,
      on_ready=addr => {
        group.spawn_bg(no_wait=true) <| () => {
          serve_http_harness(tcp_srv, addr.port().to_string(), hash_js)
        }
        on_ready(tcp_srv.addr, addr, cert.sha256_bytes(), cert.cert_der())
        println("[QUIC] Listening WebTransport h3 on https://\{addr}/wt/echo")
      },
      on_drain=(ep, now_us) => prune_echo_sessions(ep, conns, now_us),
      on_session=(sess, now_us) => {
        handle_quic_session(sess, conns, allowed_origins, now_us)
      },
    )
  }
}
