///|
/// Native TLS WebSocket (`WSS`) + Public Read-Only `/certificate.sha256` Server (`server/ws_tls.mbt`):
/// - Terminates TLS 1.3 / TLS 1.2 directly via pure-MoonBit `@driver.TlsServerStream` using
///   `--tls-cert-file` / `--tls-key-file` (identical across Linux, macOS, and Windows)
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
  verify_origin_policy(cfg.allowed_origins, cfg.require_origin, origin_opt)
}

///|
fn ws_cors_allow_origin(cfg : LunaCastConfig, origin_opt : String?) -> String {
  if cfg.allowed_origins.is_empty() {
    return "*"
  }
  match origin_opt {
    Some(orig) =>
      if verify_origin_policy(cfg.allowed_origins, true, Some(orig)) {
        orig
      } else {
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
let max_ws_http_head_bytes : Int32 = 8192

///|
let max_ws_control_payload_bytes : Int64 = 125L

///|
let max_ws_fragments_per_msg : Int32 = 64

///|
priv enum HttpHeadReadResult {
  HeadOk(String, Bytes)
  HeadTooLarge
  HeadClosed
}

///|
fn find_crlf_crlf(data : BytesView) -> Int32 {
  let n = data.length()
  for i = 0; i + 3 < n; i = i + 1 {
    if data.unsafe_get(i) == b'\r' &&
      data.unsafe_get(i + 1) == b'\n' &&
      data.unsafe_get(i + 2) == b'\r' &&
      data.unsafe_get(i + 3) == b'\n' {
      return i
    }
  }
  -1
}

///|
/// Bounded incremental HTTP/1.1 header reader preventing remote OOM & Slowloris DoS.
async fn[S : @io.Reader] tls_read_http1_head_bounded(
  tls_conn : S,
  max_bytes~ : Int32 = max_ws_http_head_bytes,
  timeout_ms~ : Int64 = 5_000L,
) -> HttpHeadReadResult {
  let buf = Buffer(capacity=512)
  let scratch = FixedArray::make(1024, b'\x00')
  let deadline = @async.now() + timeout_ms
  while true {
    let rem_ms = (deadline - @async.now()).to_int()
    if rem_ms <= 0 {
      return HeadClosed
    }
    let read_opt = @async.with_timeout_opt(rem_ms, () => {
      @io.Reader::read(tls_conn, scratch, offset=0, max_len=1024)
    }) catch {
      _ => None
    }
    guard read_opt is Some(n) else { return HeadClosed }
    if n <= 0 {
      return HeadClosed
    }
    for i = 0; i < n; i = i + 1 {
      buf.write_byte(scratch[i])
    }
    let cur = buf.to_bytes()
    let end_idx = find_crlf_crlf(cur[:])
    if end_idx >= 0 {
      if end_idx > max_bytes {
        return HeadTooLarge
      }
      let head_str = @cluster.decode_utf8_strict(cur[0:end_idx]) catch {
        _ => return HeadClosed
      }
      let leftover = if end_idx + 4 < cur.length() {
        cur[end_idx + 4:].to_owned()
      } else {
        b""
      }
      return HeadOk(head_str, leftover)
    }
    if cur.length() > max_bytes {
      return HeadTooLarge
    }
  }
  HeadClosed
}

///|
priv struct TlsBufferedRx[S] {
  conn : S
  mut leftover : Bytes
  mut off : Int32
}

///|
async fn[S : @io.Reader] TlsBufferedRx::read_exact(
  self : TlsBufferedRx[S],
  n : Int32,
) -> Bytes? {
  if n <= 0 {
    return Some(b"")
  }
  let avail = self.leftover.length() - self.off
  if avail <= 0 {
    return Some(@io.Reader::read_exactly(self.conn, n)) catch { _ => None }
  }
  if avail >= n {
    let out = self.leftover[self.off:self.off + n].to_owned()
    self.off += n
    if self.off >= self.leftover.length() {
      self.leftover = b""
      self.off = 0
    }
    return Some(out)
  }
  let need = n - avail
  let tail_opt = Some(@io.Reader::read_exactly(self.conn, need)) catch {
    _ => None
  }
  guard tail_opt is Some(tail) else { return None }
  let buf = Buffer(capacity=n)
  buf.write_bytesview(self.leftover[self.off:])
  buf.write_bytesview(tail[:])
  self.leftover = b""
  self.off = 0
  Some(buf.to_bytes())
}

///|
fn header_contains_ci_token(val : String, target_lower : String) -> Bool {
  for seg in val.split(",") {
    if trim_ascii_whitespace(seg.to_owned()).to_owned().to_lower() ==
      target_lower {
      return true
    }
  }
  false
}

///|
fn is_valid_rfc6455_ws_key(key : String) -> Bool {
  if key.length() != 24 {
    return false
  }
  match (Some(@cluster.base64_decode(key[:])) catch { _ => None }) {
    Some(raw) => raw.length() == 16
    None => false
  }
}

///|
fn parse_http1_head(raw : String) -> (String, String, Map[String, String])? {
  for i = 0; i < raw.length(); i = i + 1 {
    let c = raw.code_unit_at(i).to_int()
    if c == 0 {
      return None
    }
    // Reject bare CR not followed by LF (HTTP request smuggling guard).
    if c == 13 &&
      (i + 1 >= raw.length() || raw.code_unit_at(i + 1).to_int() != 10) {
      return None
    }
  }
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
  if parts.length() != 3 || (parts[2] != "HTTP/1.1" && parts[2] != "HTTP/1.0") {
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
    if colon <= 0 {
      return None
    }
    let name = trim_ascii_whitespace(ln[0:colon].to_owned())
      .to_owned()
      .to_lower()
    let value = trim_ascii_whitespace(ln[colon + 1:].to_owned()).to_owned()
    // Reject duplicate security-critical singleton headers.
    if (
        name == "host" ||
        name == "origin" ||
        name == "upgrade" ||
        name == "sec-websocket-key" ||
        name == "sec-websocket-version" ||
        name == "content-length"
      ) &&
      hdrs.contains(name) {
      return None
    }
    if name == "connection" && hdrs.get(name) is Some(prev) {
      hdrs[name] = "\{prev}, \{value}"
    } else {
      hdrs[name] = value
    }
  }
  Some((meth, path, hdrs))
}

///|
async fn[S : @io.Writer] tls_write_serialized(
  tls_conn : S,
  tx_lock : @async.Semaphore,
  data : BytesView,
) -> Bool {
  tx_lock.acquire()
  defer tx_lock.release()
  let ok = @async.with_timeout_opt(3000, () => @io.Writer::write(tls_conn, data)) catch {
    _ => None
  }
  ok is Some(_)
}

///|
async fn[S : @io.Reader + @io.Writer] tls_read_ws_message(
  rx : TlsBufferedRx[S],
  tls_conn : S,
  tx_lock : @async.Semaphore,
  on_pong : (Bytes) -> Unit,
) -> WsRxEvent {
  let msg_buf = Buffer(capacity=256)
  let mut msg_kind : Byte = b'\x00'
  let mut in_frag = false
  let mut frag_count = 0
  while true {
    guard rx.read_exact(2) is Some(h2) else { return WsRxEvent::Closed }
    let b0 = h2.unsafe_get(0).to_int()
    let b1 = h2.unsafe_get(1).to_int()
    let fin = (b0 & 0x80) != 0
    let rsv = b0 & 0x70
    let opcode = (b0 & 0x0F).to_byte()
    let masked = (b1 & 0x80) != 0
    // RFC 6455 §5.1 & §5.2: client frames MUST be masked and RSV1-3 MUST be 0 (no extensions).
    if !masked || rsv != 0 {
      let close_f = encode_rfc6455_server_frame(b'\x08', b"\x03\xEA"[:])
      ignore(tls_write_serialized(tls_conn, tx_lock, close_f[:]))
      return WsRxEvent::Closed
    }
    let is_control = (opcode.to_int() & 0x08) != 0
    let mut plen = (b1 & 0x7F).to_int64()
    if plen == 126L {
      guard rx.read_exact(2) is Some(ext) else { return WsRxEvent::Closed }
      plen = ((ext.unsafe_get(0).to_int() << 8) | ext.unsafe_get(1).to_int()).to_int64()
    } else if plen == 127L {
      guard rx.read_exact(8) is Some(ext) else { return WsRxEvent::Closed }
      // RFC 6455 §5.2: MSB of 64-bit payload length MUST be 0.
      if (ext.unsafe_get(0).to_int() & 0x80) != 0 {
        return WsRxEvent::Closed
      }
      let mut v = 0L
      for k = 0; k < 8; k = k + 1 {
        v = (v << 8) | ext.unsafe_get(k).to_int().to_int64()
      }
      plen = v
    }
    // RFC 6455 §5.5: control frames MUST NOT be fragmented and MUST have payload <= 125 bytes.
    if is_control && (!fin || plen > max_ws_control_payload_bytes) {
      let close_f = encode_rfc6455_server_frame(b'\x08', b"\x03\xEA"[:])
      ignore(tls_write_serialized(tls_conn, tx_lock, close_f[:]))
      return WsRxEvent::Closed
    }
    if plen < 0L || plen > max_ws_qmux_frame_bytes.to_int64() {
      return WsRxEvent::TooBig
    }
    guard rx.read_exact(4) is Some(mk) else { return WsRxEvent::Closed }
    let plen_i = plen.to_int()
    let payload_raw = if plen_i > 0 {
      guard rx.read_exact(plen_i) is Some(p) else { return WsRxEvent::Closed }
      p
    } else {
      b""
    }
    let payload : Bytes = if plen_i > 0 {
      let out = FixedArray::make(plen_i, b'\x00')
      for k = 0; k < plen_i; k = k + 1 {
        out[k] = (payload_raw.unsafe_get(k).to_int() ^
        mk.unsafe_get(k & 3).to_int()).to_byte()
      }
      Bytes::from_array(out[:])
    } else {
      b""
    }
    // Control frames (RFC 6455 §5.5): Close(0x8), Ping(0x9), Pong(0xA).
    if is_control {
      if opcode == b'\x08' {
        let close_f = encode_rfc6455_server_frame(b'\x08', b"\x03\xE8"[:])
        ignore(tls_write_serialized(tls_conn, tx_lock, close_f[:]))
        return WsRxEvent::Closed
      } else if opcode == b'\x09' {
        let pong = encode_rfc6455_server_frame(b'\x0A', payload[:])
        ignore(tls_write_serialized(tls_conn, tx_lock, pong[:]))
        continue
      } else if opcode == b'\x0A' {
        on_pong(payload)
        continue
      } else {
        // Unknown control opcode (0xB..0xF) -> protocol error.
        let close_f = encode_rfc6455_server_frame(b'\x08', b"\x03\xEA"[:])
        ignore(tls_write_serialized(tls_conn, tx_lock, close_f[:]))
        return WsRxEvent::Closed
      }
    }
    if !in_frag {
      if opcode != b'\x02' {
        return WsRxEvent::UnsupportedKind
      }
      msg_kind = opcode
      in_frag = true
      frag_count = 1
    } else if opcode != b'\x00' {
      return WsRxEvent::Closed
    } else {
      frag_count += 1
      if frag_count > max_ws_fragments_per_msg {
        return WsRxEvent::TooBig
      }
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
let wss_accept : (async (@socket.Tcp, String, String) -> @driver.TlsServerStream?)? = Some(
  accept_wss_tls,
)

///|
async fn accept_wss_tls(
  tcp : @socket.Tcp,
  cert_file : String,
  key_file : String,
) -> @driver.TlsServerStream? {
  @async.with_timeout_opt(5000, () => {
    @driver.TlsServerStream::accept(tcp, cert_file~, key_file~)
  }) catch {
    _ => None
  }
}

///|
async fn handle_tls_ws_conn(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  tcp : @socket.Tcp,
  cert_file : String,
  key_file : String,
) -> Unit {
  defer tcp.close()
  guard wss_accept is Some(accept) else { return }
  guard accept(tcp, cert_file, key_file) is Some(tls_conn) else { return }
  defer tls_conn.close()

  let (head_str, leftover_rx) = match tls_read_http1_head_bounded(tls_conn) {
    HeadOk(h, rem) => (h, rem)
    HeadTooLarge => {
      ignore(
        @io.Writer::write(
          tls_conn,
          b"HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n"[:],
        ) catch {
          _ => ()
        },
      )
      return
    }
    HeadClosed => return
  }
  guard parse_http1_head(head_str) is Some((meth, raw_path, hdrs)) else {
    ignore(
      @io.Writer::write(
        tls_conn,
        b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  let clean_path = strip_query_string(raw_path)
  if has_unsafe_http_path(clean_path) {
    ignore(
      @io.Writer::write(
        tls_conn,
        b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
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
        @io.Writer::write(tls_conn, @cluster.string_to_utf8_bytes(resp)[:]) catch {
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
        @io.Writer::write(tls_conn, @cluster.string_to_utf8_bytes(resp)[:]) catch {
          _ => ()
        },
      )
      if meth == "GET" {
        ignore(@io.Writer::write(tls_conn, body_b[:]) catch { _ => () })
      }
      return
    }
    ignore(
      @io.Writer::write(
        tls_conn,
        b"HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }

  // Keep the browser listener independent of all management routes.
  if raw_path != "/ws" || meth != "GET" {
    ignore(
      @io.Writer::write(
        tls_conn,
        b"HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  if !is_ws_origin_allowed_raw(rt.cfg, origin_opt) {
    ignore(
      @io.Writer::write(
        tls_conn,
        b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  if rt.draining ||
    rt.active_ws_conns >= max_ws_concurrent_conns ||
    rt.at_client_limit() {
    ignore(
      @io.Writer::write(
        tls_conn,
        b"HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  let upg_ok = match hdrs.get("upgrade") {
    Some(u) => header_contains_ci_token(u, "websocket")
    None => false
  }
  let conn_ok = match hdrs.get("connection") {
    Some(c) => header_contains_ci_token(c, "upgrade")
    None => false
  }
  let ver_ok = match hdrs.get("sec-websocket-version") {
    Some(v) => v == "13"
    None => false
  }
  let key_opt = hdrs.get("sec-websocket-key")
  guard upg_ok &&
    conn_ok &&
    ver_ok &&
    key_opt is Some(sec_key) &&
    is_valid_rfc6455_ws_key(sec_key) else {
    ignore(
      @io.Writer::write(
        tls_conn,
        b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n"[:],
      ) catch {
        _ => ()
      },
    )
    return
  }
  let accept_key = compute_ws_accept_key(sec_key)

  // Reserve slot BEFORE async handshake write to prevent concurrent TOCTOU cap overflow.
  rt.active_ws_conns += 1
  defer {
    rt.active_ws_conns -= 1
  }

  let hs_resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \{accept_key}\r\n\r\n"
  let hs_ok = @async.with_timeout_opt(3000, () => {
    @io.Writer::write(tls_conn, @cluster.string_to_utf8_bytes(hs_resp)[:])
  }) catch {
    _ => None
  }
  guard hs_ok is Some(_) else { return }

  let rx : TlsBufferedRx[@driver.TlsServerStream] = {
    conn: tls_conn,
    leftover: leftover_rx,
    off: 0,
  }
  let tx_lock = @async.Semaphore(1)
  let pong_q : @async.Queue[Unit] = @async.Queue(kind=Blocking(1))
  let mut pending_ping : Bytes? = None
  let on_pong = fn(payload) {
    if pending_ping is Some(expected) && payload == expected {
      pending_ping = None
      ignore(pong_q.try_put(()) catch { _ => false })
    }
  }
  let adapter : WsTransportAdapter = {
    recv_ev: () => tls_read_ws_message(rx, tls_conn, tx_lock, on_pong),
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
      ignore(pong_q.try_get() catch { _ => None })
      let nonce = @driver.crypto_rand(12) catch { _ => return false }
      pending_ping = Some(nonce)
      let frame = encode_rfc6455_server_frame(b'\x09', nonce[:])
      if !tls_write_serialized(tls_conn, tx_lock, frame[:]) {
        return false
      }
      let got_pong = queue_get_timeout(pong_q, 5000)
      got_pong is Some(_)
    },
    close: () => tls_conn.close(),
  }
  handle_ws_qmux_session_core(rt, ctx, adapter)
}
