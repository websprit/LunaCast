///|
/// Read the server's short control frames. A QMux setup frame may be queued
/// before the pong, so account for independent binary frames as well.
#cfg(not(platform="windows"))
async fn read_wss_control(rx : TlsBufferedRx, expected : Byte) -> Bytes {
  for _ in 0..<8 {
    guard rx.read_exact(2) is Some(hdr) else {
      fail("Missing WSS control frame")
    }
    guard hdr[1].to_int() < 128 else { fail("Masked server frame") }
    let length = match hdr[1].to_int() {
      126 => {
        let ext = rx.read_exact(2).unwrap()
        ext[0].to_int() * 256 + ext[1].to_int()
      }
      127 => fail("Unexpected long frame during handshake")
      n => n
    }
    let payload = rx.read_exact(length).unwrap()
    if hdr[0] == expected {
      return payload
    }
    assert_eq(hdr[0], b'\x82')
  }
  fail("Control frame missing after setup")
}

///|
#cfg(not(platform="windows"))
async test "WSS upgrade, ping and normal close reclaim the peer and connection slot" {
  let tmp = @fs.tmpdir(prefix="lunacast-wss-test-")
  defer @fs.rmdir(tmp, recursive=true)
  let cert = tmp + "/local.pem"
  let key = tmp + "/local.key"
  let code = @process.run(
    "openssl",
    [
      "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
      "-addext", "subjectAltName=DNS:localhost", "-keyout", key, "-out", cert,
    ],
    stderr=@process.redirect_to_file(tmp + "/openssl.log"),
  )
  guard code == 0 else { fail("Cannot create loopback certificate") }
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(allow_unauthenticated=true),
  )
  let ctx = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let serve = group.spawn(() => {
        let (tcp, _) = listener.accept()
        handle_tls_ws_conn(rt, ctx, tcp, cert, key)
      })
      let tcp = @socket.Tcp::connect(listener.addr)
      defer tcp.close()
      let client = @tls.Tls::client(
        tcp,
        host="localhost",
        trust=CustomPemFile(cert),
      )
      defer client.close()
      let head = b"GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
      // Pipeline a masked Ping("ok") into the HTTP read buffer.
      client.write((head + b"\x89\x82\x01\x02\x03\x04\x6e\x69")[:])
      guard tls_read_http1_head_bounded(client) is HeadOk(response, leftover) else {
        fail("WSS upgrade did not return a response")
      }
      assert_true(response.has_prefix("HTTP/1.1 101 "))
      assert_true(
        response.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="),
      )
      let rx : TlsBufferedRx = { conn: client, leftover, off: 0, }
      assert_eq(read_wss_control(rx, b'\x8A'), b"ok")
      assert_eq(rt.active_ws_conns, 1)
      assert_eq(rt.relay.external_peer_count(), 1)
      client.write(b"\x88\x82\x01\x02\x03\x04\x02\xEA"[:])
      assert_eq(read_wss_control(rx, b'\x88'), b"\x03\xE8")
      serve.wait()
      assert_eq(rt.active_ws_conns, 0)
      assert_eq(rt.relay.external_peer_count(), 0)
      assert_true(rt.ws_peers.is_empty())
    })
  })
}
