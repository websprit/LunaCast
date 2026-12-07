///|
/// Native TLS WebSocket (`WSS`) + Public Read-Only `/certificate.sha256` Server (`server/ws_tls.mbt`):
/// - Terminates TLS directly via `@tls.Tls::server` using `--tls-cert-file` / `--tls-key-file`
/// - Serves read-only `GET /certificate.sha256` (with CORS) so browsers can fetch the QUIC
///   WebTransport certificate hash over HTTPS without exposing loopback-only Admin HTTP routes
/// - Upgrades `GET /ws` and `GET /` to RFC 6455 binary WebSocket (`QMUX-v1`) using single-frame
///   unfragmented writes (avoiding 4 KiB 9x continuation fragmentation overhead)

///|
let ws_guid : String = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

///|
let b64_alphabet : Bytes = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

///|
fn encode_base64_std(data : BytesView) -> String {
  let n = data.length()
  let sb = StringBuilder(capacity=(n + 2) / 3 * 4)
  let mut i = 0
  while i < n {
    let b0 = data.unsafe_get(i).to_int()
    let b1 = if i + 1 < n { data.unsafe_get(i + 1).to_int() } else { 0 }
    let b2 = if i + 2 < n { data.unsafe_get(i + 2).to_int() } else { 0 }
    let triple = (b0 << 16) | (b1 << 8) | b2
    sb.write_char(b64_alphabet.unsafe_get((triple >> 18) & 0x3F).to_char())
    sb.write_char(b64_alphabet.unsafe_get((triple >> 12) & 0x3F).to_char())
    if i + 1 < n {
      sb.write_char(b64_alphabet.unsafe_get((triple >> 6) & 0x3F).to_char())
    } else {
      sb.write_char('=')
    }
    if i + 2 < n {
      sb.write_char(b64_alphabet.unsafe_get(triple & 0x3F).to_char())
    } else {
      sb.write_char('=')
    }
    i += 3
  }
  sb.to_string()
}

///|
fn sha1_rfc3174(msg : BytesView) -> Bytes {
  let mlen = msg.length()
  let bit_len = mlen.to_uint64() * 8UL
  let pad_len = (mlen + 9 + 63) & -64
  let buf = FixedArray::make(pad_len, b'\x00')
  for i = 0; i < mlen; i = i + 1 {
    buf[i] = msg.unsafe_get(i)
  }
  buf[mlen] = b'\x80'
  for i = 0; i < 8; i = i + 1 {
    buf[pad_len - 8 + i] = ((bit_len >> ((7 - i) * 8)) & 0xFFUL).to_byte()
  }
  let mut h0 : UInt32 = 0x67452301U
  let mut h1 : UInt32 = 0xEFCDAB89U
  let mut h2 : UInt32 = 0x98BADCFEU
  let mut h3 : UInt32 = 0x10325476U
  let mut h4 : UInt32 = 0xC3D2E1F0U
  let w = FixedArray::make(80, 0U)
  let rotl = fn(x : UInt32, n : Int32) -> UInt32 { (x << n) | (x >> (32 - n)) }
  let mut off = 0
  while off < pad_len {
    for i = 0; i < 16; i = i + 1 {
      let p = off + i * 4
      w[i] = (buf[p].to_uint() << 24) |
        (buf[p + 1].to_uint() << 16) |
        (buf[p + 2].to_uint() << 8) |
        buf[p + 3].to_uint()
    }
    for i = 16; i < 80; i = i + 1 {
      w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
    }
    let mut a = h0
    let mut b = h1
    let mut c = h2
    let mut d = h3
    let mut e = h4
    for i = 0; i < 80; i = i + 1 {
      let (f, k) = if i < 20 {
        ((b & c) | (b.lnot() & d), 0x5A827999U)
      } else if i < 40 {
        (b ^ c ^ d, 0x6ED9EBA1U)
      } else if i < 60 {
        ((b & c) | (b & d) | (c & d), 0x8F1BBCDCU)
      } else {
        (b ^ c ^ d, 0xCA62C1D6U)
      }
      let temp = rotl(a, 5) + f + e + k + w[i]
      e = d
      d = c
      c = rotl(b, 30)
      b = a
      a = temp
    }
    h0 = h0 + a
    h1 = h1 + b
    h2 = h2 + c
    h3 = h3 + d
    h4 = h4 + e
    off += 64
  }
  let out = FixedArray::make(20, b'\x00')
  let hs = [h0, h1, h2, h3, h4]
  for i = 0; i < 5; i = i + 1 {
    out[i * 4] = ((hs[i] >> 24) & 0xFFU).to_byte()
    out[i * 4 + 1] = ((hs[i] >> 16) & 0xFFU).to_byte()
    out[i * 4 + 2] = ((hs[i] >> 8) & 0xFFU).to_byte()
    out[i * 4 + 3] = (hs[i] & 0xFFU).to_byte()
  }
  Bytes::from_array(out[:])
}

///|
fn compute_ws_accept_key(sec_key : String) -> String {
  let combined = @cluster.string_to_utf8_bytes(sec_key + ws_guid)
  let digest = sha1_rfc3174(combined[:])
  encode_base64_std(digest[:])
}

///|
fn is_ws_origin_allowed_raw(cfg : LunaCastConfig, origin_opt : String?) -> Bool {
  if cfg.allowed_origins.is_empty() {
    return true
  }
  match origin_opt {
    Some(orig) => {
      for allow in cfg.allowed_origins {
        if allow == "*" || allow == orig {
          return true
        }
      }
      false
    }
    None => !cfg.require_origin
  }
}

///|
fn ws_cors_allow_origin(cfg : LunaCastConfig, origin_opt : String?) -> String {
  if cfg.allowed_origins.is_empty() {
    return "*"
  }
  match origin_opt {
    Some(orig) => {
      for allow in cfg.allowed_origins {
        if allow == "*" || allow == orig {
          return orig
        }
      }
      ""
    }
    None => ""
  }
}

///|
fn encode_rfc6455_server_frame(opcode : Byte, payload : BytesView) -> Bytes {
  let plen = payload.length()
  let hdr_len = if plen < 126 { 2 } else if plen <= 65535 { 4 } else { 10 }
  let buf = Buffer(capacity=hdr_len + plen)
  buf.write_byte((0x80 | opcode.to_int()).to_byte())
  if plen < 126 {
    buf.write_byte(plen.to_byte())
  } else if plen <= 65535 {
    buf.write_byte(b'\x7E')
    buf.write_byte(((plen >> 8) & 0xFF).to_byte())
    buf.write_byte((plen & 0xFF).to_byte())
  } else {
    buf.write_byte(b'\x7F')
    let p64 = plen.to_uint64()
    for shift = 56; shift >= 0; shift = shift - 8 {
      buf.write_byte(((p64 >> shift) & 0xFFUL).to_byte())
    }
  }
  if plen > 0 {
    buf.write_bytesview(payload)
  }
  buf.to_bytes()
}

///|
fn ws_close_code_u16(code : @websocket.CloseCode) -> Int32 {
  match code {
    Normal => 1000
    GoingAway => 1001
    ProtocolError => 1002
    UnsupportedData => 1003
    Abnormal => 1006
    InvalidFramePayload => 1007
    PolicyViolation => 1008
    MessageTooBig => 1009
    MissingExtension => 1010
    InternalError => 1011
    Other(v) => v.to_int()
  }
}

///|
fn parse_http1_head(raw : String) -> (String, String, Map[String, String])? {
  let lines : Array[String] = []
  let mut start = 0
  let n = raw.length()
  let mut i = 0
  while i < n {
    if raw.code_unit_at(i) == 10 {
      let end = if i > start && raw.code_unit_at(i - 1) == 13 {
        i - 1
      } else {
        i
      }
      lines.push(raw[start:end].to_owned())
      start = i + 1
    }
    i += 1
  }
  if start < n {
    lines.push(raw[start:n].to_owned())
  }
  if lines.is_empty() {
    return None
  }
  let req_line = lines[0]
  let parts : Array[String] = []
  for seg in req_line.split(" ") {
    if !seg.is_empty() {
      parts.push(seg.to_owned())
    }
  }
  if parts.length() < 2 {
    return None
  }
  let meth = parts[0].to_upper()
  let path = parts[1]
  let hdrs : Map[String, String] = Map([])
  for j = 1; j < lines.length(); j = j + 1 {
    let ln = lines[j]
    let mut colon = -1
    for k = 0; k < ln.length(); k = k + 1 {
      if ln.code_unit_at(k) == 58 {
        colon = k
        break
      }
    }
    if colon > 0 {
      let name = trim_ascii_whitespace(ln[0:colon].to_owned())
        .to_owned()
        .to_lower()
      let value = trim_ascii_whitespace(ln[colon + 1:].to_owned()).to_owned()
      hdrs[name] = value
    }
  }
  Some((meth, path, hdrs))
}

///|
async fn tls_write_serialized(
  tls_conn : @tls.Tls,
  tx_lock : @async.Semaphore,
  data : BytesView,
) -> Bool {
  tx_lock.acquire()
  defer tx_lock.release()
  let ok = @async.with_timeout_opt(3000, () => tls_conn.write(data)) catch {
    _ => None
  }
  ok is Some(_)
}

///|
async fn tls_read_ws_message(
  tls_conn : @tls.Tls,
  tx_lock : @async.Semaphore,
) -> WsRxEvent {
  let msg_buf = Buffer(capacity=256)
  let mut msg_kind : Byte = b'\x00'
  let mut in_frag = false
  while true {
    let h2_opt = Some(tls_conn.read_exactly(2)) catch { _ => None }
    guard h2_opt is Some(h2) else { return WsRxEvent::Closed }
    let b0 = h2.unsafe_get(0).to_int()
    let b1 = h2.unsafe_get(1).to_int()
    let fin = (b0 & 0x80) != 0
    let opcode = (b0 & 0x0F).to_byte()
    let masked = (b1 & 0x80) != 0
    let mut plen = (b1 & 0x7F).to_int64()
    if plen == 126L {
      let ext_opt = Some(tls_conn.read_exactly(2)) catch { _ => None }
      guard ext_opt is Some(ext) else { return WsRxEvent::Closed }
      plen = ((ext.unsafe_get(0).to_int() << 8) | ext.unsafe_get(1).to_int()).to_int64()
    } else if plen == 127L {
      let ext_opt = Some(tls_conn.read_exactly(8)) catch { _ => None }
      guard ext_opt is Some(ext) else { return WsRxEvent::Closed }
      let mut v = 0L
      for k = 0; k < 8; k = k + 1 {
        v = (v << 8) | ext.unsafe_get(k).to_int().to_int64()
      }
      plen = v
    }
    if plen < 0L || plen > max_ws_qmux_frame_bytes.to_int64() {
      return WsRxEvent::TooBig
    }
    let mask_key = if masked {
      let mk_opt = Some(tls_conn.read_exactly(4)) catch { _ => None }
      guard mk_opt is Some(mk) else { return WsRxEvent::Closed }
      Some(mk)
    } else {
      None
    }
    let plen_i = plen.to_int()
    let payload_raw = if plen_i > 0 {
      let p_opt = Some(tls_conn.read_exactly(plen_i)) catch { _ => None }
      guard p_opt is Some(p) else { return WsRxEvent::Closed }
      p
    } else {
      b""
    }
    let payload : Bytes = match mask_key {
      Some(mk) if plen_i > 0 => {
        let out = FixedArray::make(plen_i, b'\x00')
        for k = 0; k < plen_i; k = k + 1 {
          out[k] = (payload_raw.unsafe_get(k).to_int() ^
          mk.unsafe_get(k & 3).to_int()).to_byte()
        }
        Bytes::from_array(out[:])
      }
      _ => payload_raw
    }
    // Control frames (RFC 6455 §5.5): Close(0x8), Ping(0x9), Pong(0xA).
    if opcode == b'\x08' {
      return WsRxEvent::Closed
    } else if opcode == b'\x09' {
      let pong = encode_rfc6455_server_frame(b'\x0A', payload[:])
      ignore(tls_write_serialized(tls_conn, tx_lock, pong[:]))
      continue
    } else if opcode == b'\x0A' {
      continue
    }
    if !in_frag {
      if opcode != b'\x02' {
        return WsRxEvent::UnsupportedKind
      }
      msg_kind = opcode
      in_frag = true
    } else if opcode != b'\x00' {
      return WsRxEvent::Closed
    }
    if msg_buf.length() + payload.length() > max_ws_qmux_frame_bytes {
      return WsRxEvent::TooBig
    }
    if payload.length() > 0 {
      msg_buf.write_bytesview(payload[:])
    }
    if fin && msg_kind == b'\x02' {
      return WsRxEvent::Frame(msg_buf.to_bytes())
    }
  }
  WsRxEvent::Closed
}

///|
#warnings("-alert_internal")
async fn handle_tls_ws_conn(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  tcp : @socket.Tcp,
  cert_file : String,
  key_file : String,
) -> Unit {
  defer tcp.close()
  let tls_opt = Some(
    @tls.Tls::server(
      tcp,
      private_key_file=key_file,
      private_key_type=PEM,
      certificate_file=cert_file,
      certificate_type=PEM,
    ),
  ) catch {
    _ => None
  }
  guard tls_opt is Some(tls_conn) else { return }
  defer tls_conn.close()

  let head_opt = Some(tls_conn.read_until("\r\n\r\n")) catch { _ => None }
  guard head_opt is Some(Some(head_str)) else { return }
  if head_str.length() > 8192 {
    ignore(
      tls_conn.write(
        b"HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  guard parse_http1_head(head_str) is Some((meth, raw_path, hdrs)) else {
    ignore(
      tls_conn.write(
        b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  let clean_path = strip_query_string(raw_path)
  let origin_opt = hdrs.get("origin")
  let cors_origin = ws_cors_allow_origin(rt.cfg, origin_opt)

  // Public read-only WebTransport certificate fingerprint endpoint (safe to expose externally).
  if clean_path == "/certificate.sha256" {
    let cors_hdr = if !cors_origin.is_empty() {
      "Access-Control-Allow-Origin: \{cors_origin}\r\nAccess-Control-Allow-Methods: GET, HEAD, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type\r\nVary: Origin\r\n"
    } else {
      ""
    }
    if meth == "OPTIONS" {
      let resp = "HTTP/1.1 204 No Content\r\n\{cors_hdr}Connection: close\r\n\r\n"
      ignore(
        tls_conn.write(@cluster.string_to_utf8_bytes(resp)[:]) catch {
          _ => ()
        },
      )
      return
    }
    if meth == "GET" || meth == "HEAD" {
      let body = rt.cert.sha256_hex()
      let body_b = @cluster.string_to_utf8_bytes(body)
      let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\{cors_hdr}Content-Length: \{body_b.length()}\r\nConnection: close\r\n\r\n"
      ignore(
        tls_conn.write(@cluster.string_to_utf8_bytes(resp)[:]) catch {
          _ => ()
        },
      )
      if meth == "GET" {
        ignore(tls_conn.write(body_b[:]) catch { _ => () })
      }
      return
    }
    ignore(
      tls_conn.write(
        b"HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }

  // Only `/ws` and `/` are upgraded to WebSocket `QMUX-v1`; all admin routes return 404.
  if (clean_path != "/ws" && clean_path != "/") || meth != "GET" {
    ignore(
      tls_conn.write(b"HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"[:]) catch {
        _ => ()
      },
    )
    return
  }
  if !is_ws_origin_allowed_raw(rt.cfg, origin_opt) {
    ignore(
      tls_conn.write(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n"[:]) catch {
        _ => ()
      },
    )
    return
  }
  if rt.active_ws_conns >= max_ws_concurrent_conns {
    ignore(
      tls_conn.write(
        b"HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  let upg_ok = match hdrs.get("upgrade") {
    Some(u) => u.to_lower() == "websocket"
    None => false
  }
  let key_opt = hdrs.get("sec-websocket-key")
  guard upg_ok && key_opt is Some(sec_key) else {
    ignore(
      tls_conn.write(
        b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  let accept_key = compute_ws_accept_key(sec_key)

  let hs_resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \{accept_key}\r\n\r\n"
  let hs_ok = Some(tls_conn.write(@cluster.string_to_utf8_bytes(hs_resp)[:])) catch {
    _ => None
  }
  guard hs_ok is Some(_) else { return }

  rt.active_ws_conns += 1
  defer {
    rt.active_ws_conns -= 1
  }

  let tx_lock = @async.Semaphore(1)
  let adapter : WsTransportAdapter = {
    recv_ev: () => tls_read_ws_message(tls_conn, tx_lock),
    send_binary: data => {
      let frame = encode_rfc6455_server_frame(b'\x02', data)
      tls_write_serialized(tls_conn, tx_lock, frame[:])
    },
    send_close: (code, reason) => {
      let c16 = ws_close_code_u16(code)
      let rb = @cluster.string_to_utf8_bytes(reason)
      let cbuf = Buffer(capacity=2 + rb.length())
      cbuf.write_byte(((c16 >> 8) & 0xFF).to_byte())
      cbuf.write_byte((c16 & 0xFF).to_byte())
      cbuf.write_bytesview(rb[:])
      let frame = encode_rfc6455_server_frame(b'\x08', cbuf.to_bytes()[:])
      ignore(tls_write_serialized(tls_conn, tx_lock, frame[:]))
    },
    ping: () => {
      let frame = encode_rfc6455_server_frame(b'\x09', b""[:])
      tls_write_serialized(tls_conn, tx_lock, frame[:])
    },
    close: () => tls_conn.close(),
  }
  handle_ws_qmux_session_core(rt, ctx, adapter)
}
