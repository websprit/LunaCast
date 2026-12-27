///|
/// Pure-MoonBit TLS 1.3 / TLS 1.2 TCP Server Stream (`driver/tls_server.mbt`):
/// - Powered by `moonbitstack/moontls/tls` + `moonbitstack/mooncred/x509` + OS CSPRNG
/// - Zero OpenSSL / Schannel server dependency: enables full native WSS (`--ws-listen`)
///   and RTMPS (`lunacast-rtmp-ingest`) identically across Linux, macOS, and Windows!
/// - Implements `@io.Reader` and `@io.Writer` with serialized record framing and RFC 8446 §6.1
///   `close_notify` teardown.

///|
/// Encrypted server-side TLS stream over `@socket.Tcp` supporting TLS 1.3 and TLS 1.2.
#warnings("-alert_internal")
struct TlsServerStream {
  tcp : @socket.Tcp
  conn : @tls.Conn
  read_buf : @io.ReaderBuffer
  scratch : FixedArray[Byte]
  mut plain : Bytes
  mut plain_off : Int32
  write_lock : @async.Semaphore
  mut closed : Bool
}

///|
async fn TlsServerStream::flush_out(self : TlsServerStream) -> Unit {
  self.write_lock.acquire()
  defer self.write_lock.release()
  let out = self.conn.take()
  if !out.is_empty() {
    self.tcp.write(out[:])
  }
}

///|
/// Accept a server-side TLS 1.3 / TLS 1.2 connection over an established TCP socket
/// using PEM-encoded certificate chain and private key files.
#warnings("-alert_internal")
pub async fn TlsServerStream::accept(
  tcp : @socket.Tcp,
  cert_file~ : String,
  key_file~ : String,
) -> TlsServerStream {
  let cert_pem = @fs.read_file(cert_file).text()
  let key_pem = @fs.read_file(key_file).text()
  let chain = @x509.pems(cert_pem, label="CERTIFICATE")
  guard !chain.is_empty() else {
    raise Failure::Failure("no PEM CERTIFICATE blocks found in \{cert_file}")
  }
  let priv_key = @x509.PrivateKey::pem(key_pem)
  let server_cfg = @tls.Server::new(chain, priv_key)
  let now_sec = @async.now() / 1000L
  let conn = @tls.Conn::server(server_cfg, rand=system_rand, now=now_sec)
  let stream : TlsServerStream = {
    tcp,
    conn,
    read_buf: @io.ReaderBuffer::new(),
    scratch: FixedArray::make(16384, b'\x00'),
    plain: b"",
    plain_off: 0,
    write_lock: @async.Semaphore(1),
    closed: false,
  }
  while !stream.conn.is_connected() {
    if stream.conn.is_closed() {
      raise Failure::Failure("TLS handshake closed by peer")
    }
    let n = stream.tcp.read(stream.scratch, offset=0, max_len=16384)
    if n <= 0 {
      raise Failure::Failure("EOF during TLS handshake")
    }
    let view = stream.scratch.unsafe_reinterpret_as_bytes()[0:n]
    let recv_res : Result[Unit, Error] = Ok(stream.conn.receive(view)) catch {
      e => Err(e)
    }
    match recv_res {
      Ok(_) => ()
      Err(e) => {
        ignore(Some(stream.flush_out()) catch { _ => None })
        stream.closed = true
        raise e
      }
    }
    stream.flush_out()
  }
  stream
}

///|
/// Mark the TLS session closed and queue a `close_notify` alert locally.
pub fn TlsServerStream::close(self : TlsServerStream) -> Unit {
  if self.closed {
    return
  }
  self.closed = true
  self.conn.close()
}

///|
/// Send a TLS `close_notify` alert to the peer and mark the stream closed.
pub async fn TlsServerStream::shutdown(self : TlsServerStream) -> Unit {
  if self.closed {
    return
  }
  self.conn.close()
  ignore(Some(self.flush_out()) catch { _ => None })
  self.closed = true
}

///|
#warnings("-alert_internal")
pub impl @io.Reader for TlsServerStream with fn _get_internal_buffer(self) {
  self.read_buf
}

///|
pub impl @io.Reader for TlsServerStream with fn _direct_read(
  self,
  buf,
  offset~,
  max_len~,
) {
  if max_len <= 0 {
    return 0
  }
  while true {
    let avail = self.plain.length() - self.plain_off
    if avail > 0 {
      let n = if avail < max_len { avail } else { max_len }
      for i = 0; i < n; i = i + 1 {
        buf[offset + i] = self.plain.unsafe_get(self.plain_off + i)
      }
      self.plain_off += n
      if self.plain_off >= self.plain.length() {
        self.plain = b""
        self.plain_off = 0
      }
      return n
    }
    let pending = self.conn.read()
    if !pending.is_empty() {
      self.plain = pending
      self.plain_off = 0
      continue
    }
    if self.closed || self.conn.is_closed() {
      return 0
    }
    let n = self.tcp.read(self.scratch, offset=0, max_len=16384)
    if n <= 0 {
      self.closed = true
      return 0
    }
    let view = self.scratch.unsafe_reinterpret_as_bytes()[0:n]
    let recv_res : Result[Unit, Error] = Ok(self.conn.receive(view)) catch {
      e => Err(e)
    }
    match recv_res {
      Ok(_) => ()
      Err(e) => {
        ignore(Some(self.flush_out()) catch { _ => None })
        self.closed = true
        raise e
      }
    }
    self.flush_out()
  }
  0
}

///|
pub impl @io.Writer for TlsServerStream with fn write_once(
  self,
  data,
  offset~,
  len~,
) {
  if len <= 0 {
    return 0
  }
  if self.closed || self.conn.is_closed() {
    raise @io.ReaderClosed
  }
  self.write_lock.acquire()
  defer self.write_lock.release()
  if self.closed || self.conn.is_closed() {
    raise @io.ReaderClosed
  }
  self.conn.write(data[offset:offset + len])
  let out = self.conn.take()
  if !out.is_empty() {
    self.tcp.write(out[:])
  }
  len
}

///|
/// Generate a fresh self-signed ECDSA P-256 X.509 v3 certificate & PKCS#8 private key
/// in PEM format (`(cert_pem, key_pem)`) for loopback TLS testing without external `openssl`.
pub fn generate_self_signed_tls_pem(
  host~ : String = "localhost",
  valid_days~ : Int32 = 1,
) -> (String, String) raise {
  let ec_key = @ecdsa.PrivateKey::generate(@system.source)
  let serial_seed = crypto_rand(8)
  let priv_key = @x509.PrivateKey::Ec(ec_key)
  let now_sec = @async.now() / 1000L
  let days = if valid_days < 1 { 1 } else { valid_days }
  let not_before = now_sec - 3600L
  let not_after = now_sec + days.to_int64() * 86400L
  let serial_arr = FixedArray::make(8, b'\x01')
  for i = 0; i < 8 && i < serial_seed.length(); i = i + 1 {
    serial_arr[i] = serial_seed[i]
  }
  serial_arr[0] = (serial_arr[0].to_int() & 0x7f).to_byte()
  if serial_arr[0] == b'\x00' {
    serial_arr[0] = b'\x01'
  }
  let san : Array[@x509.GeneralName] = [
    @x509.GeneralName::Dns(host),
    @x509.GeneralName::Ip(b"\x7f\x00\x00\x01"),
  ]
  let exts : @x509.Exts = {
    ..@x509.Exts::empty(),
    ca: true,
    san,
    eku: Some([@x509.eku_server_auth]),
  }
  let cert_der = @x509.self_signed(
    key=priv_key,
    cn=host,
    serial=Bytes::from_array(serial_arr[:]),
    not_before~,
    not_after~,
    exts~,
  )
  (@x509.pem_wrap(cert_der[:], label="CERTIFICATE"), priv_key.pkcs8_pem())
}
