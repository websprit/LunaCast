///|
/// Read the server's short control frames. A QMux setup frame may be queued
/// before the pong, so account for independent binary frames as well.
async fn[S : @io.Reader] read_wss_control(
  rx : TlsBufferedRx[S],
  expected : Byte,
) -> Bytes {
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
/// Reuse a single slot. The next upgrade must succeed even when the previous
/// client never replied to a server-initiated Close.
async fn[T] with_wss_cases(
  cases : Array[T],
  origins~ : Array[String] = [],
  exercise : async (WorkerRuntime, @tls.Tls, T) -> Unit,
) -> Unit {
  let tmp = @fs.tmpdir(prefix="lunacast-wss-test-")
  defer @fs.rmdir(tmp, recursive=true)
  let cert = tmp + "/local.pem"
  let key = tmp + "/local.key"
  let (cert_pem, key_pem) = @driver.generate_self_signed_tls_pem(
    host="localhost",
  )
  @fs.write_file(cert, cert_pem)
  @fs.write_file(key, key_pem)
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      allow_unauthenticated=true,
      max_client_connections=1,
      allowed_origins=origins,
    ),
  )
  let ctx = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  for item in cases {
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
        exercise(rt, client, item)
        serve.wait()
        assert_eq(rt.active_ws_conns, 0)
        assert_eq(rt.relay.external_peer_count(), 0)
        assert_true(rt.ws_peers.is_empty())
        assert_false(rt.at_client_limit())
      })
    })
  }
}

///|
async fn check_wss_closes(cases : Array[(Bytes, Bytes)]) -> Unit {
  with_wss_cases(cases, (rt, client, pair) => {
    let (request, expected) = pair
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
    let rx : TlsBufferedRx[@tls.Tls] = { conn: client, leftover, off: 0, }
    assert_eq(read_wss_control(rx, b'\x8A'), b"ok")
    assert_eq(rt.active_ws_conns, 1)
    assert_eq(rt.relay.external_peer_count(), 1)
    assert_eq(rt.ws_peers.length(), 1)
    assert_true(rt.at_client_limit())
    client.write(request[:])
    assert_eq(read_wss_control(rx, b'\x88'), expected)
  })
}

///|
async test "WSS releases a partial upgrade and its write lock after a peer disconnect or TLS error" {
  let dir = @fs.tmpdir(prefix="lunacast-wss-abort-")
  defer @fs.rmdir(dir, recursive=true)
  let cert_file = dir + "/loopback.pem"
  let key_file = dir + "/loopback.key"
  let (cert, key) = @driver.generate_self_signed_tls_pem(host="localhost")
  @fs.write_file(cert_file, cert)
  @fs.write_file(key_file, key, permission=0o600)
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  for stage in ["handshake", "header", "read error"] {
    @async.with_timeout(5000, () => {
      @async.with_task_group(group => {
        let serve = group.spawn(() => {
          let (tcp, _) = listener.accept()
          if stage != "read error" {
            handle_tls_ws_conn(rt, ctx, tcp, cert_file, key_file)
            return
          }
          defer tcp.close()
          let tls = @driver.TlsServerStream::accept(tcp, cert_file~, key_file~)
          defer tls.close()
          // Synchronize with the application reader. The final handshake
          // flight can otherwise arrive together with the trailing bytes.
          @io.Writer::write(tls, b"ready")
          assert_true(tls_read_http1_head_bounded(tls) is HeadClosed)
          let lock = @async.Semaphore(1)
          for _ in 0..<2 {
            assert_false(tls_write_serialized(tls, lock, b"response"[:]))
          }
        })
        let tcp = @socket.Tcp::connect(listener.addr)
        defer tcp.close()
        if stage == "handshake" {
          tcp.close()
          serve.wait()
        } else {
          let client = @tls.Tls::client(
            tcp,
            host="localhost",
            trust=CustomPemFile(cert_file),
          )
          defer client.close()
          client.write(b"GET /ws HTTP/1.1\r\nHost: localhost")
          if stage == "header" {
            client.close()
            tcp.close()
          } else {
            // Plain HTTP following an encrypted partial header is a TLS failure.
            assert_eq(@io.Reader::read_exactly(client, 5), b"ready")
            tcp.write(b"GET / HTTP/1.1\r\n\r\n")
          }
          serve.wait()
        }
        assert_eq(rt.active_ws_conns, 0)
        assert_eq(rt.relay.external_peer_count(), 0)
        assert_true(rt.ws_peers.is_empty())
      })
    })
  }
}

///|
async test "WSS upgrade, ping and normal close reclaim the peer and connection slot" {
  check_wss_closes([(b"\x88\x82\x01\x02\x03\x04\x02\xEA", b"\x03\xE8")])
}

///|
async test "WSS server close carries the exact code and reason and releases the only slot" {
  check_wss_closes([
    // A masked text message is not a binary QMUX frame (1003).
    (
      b"\x81\x81\x01\x02\x03\x04\x79", b"\x03\xEBqmux-v1 requires binary websocket frames",
    ),
    // Reassemble a truncated QMUX stream header before rejecting it (1002).
    (
      b"\x02\x81\x01\x02\x03\x04\x00\x80\x81\x01\x02\x03\x04\x06", b"\x03\xEAmalformed qmux-v1 frame",
    ),
    // A length of 512 KiB + 1 must be rejected without waiting for the body (1009).
    (
      b"\x82\xFF\x00\x00\x00\x00\x00\x08\x00\x01\x01\x02\x03\x04", b"\x03\xF1qmux frame exceeds 512 KiB cap",
    ),
    // Reconnect after all three errors and perform a normal close.
    (b"\x88\x82\x01\x02\x03\x04\x02\xEA", b"\x03\xE8"),
  ])
}

///|
async test "WSS rejects malformed control frames without consuming the next connection slot" {
  check_wss_closes([
    (b"\x82\x00", b"\x03\xEA"), // client messages must be masked
    (b"\x09\x80\x01\x02\x03\x04", b"\x03\xEA"), // fragmented ping
    (b"\x89\xFE\x00\x7E\x01\x02\x03\x04", b"\x03\xEA"), // 126-byte ping
    (b"\x8B\x80\x01\x02\x03\x04", b"\x03\xEA"), // reserved control opcode
  ])
}

///|
test "WSS unmasked egress selects the shortest legal payload length" {
  for
    (size, header) in [
      (0, b"\x82\x00"),
      (125, b"\x82\x7D"),
      (126, b"\x82\x7E\x00\x7E"),
      (65535, b"\x82\x7E\xFF\xFF"),
      (65536, b"\x82\x7F\x00\x00\x00\x00\x00\x01\x00\x00"),
    ] {
    let data = Bytes::make(size, b'\xD3')
    let wire = encode_rfc6455_server_frame(b'\x02', data[:])
    assert_true(wire == header + data)
  }
}

///|
async test "WSS HTTPS fingerprint endpoint and upgrade refusals do not allocate a media peer" {
  let good = "Origin: https://watch.test\r\n"
  let other = "Origin: https://other.test\r\n"
  let cert = "/certificate.sha256 HTTP/1.1\r\n"
  let ws = "GET /ws HTTP/1.1\r\n"
  let large = Bytes::make(max_ws_http_head_bytes + 1, b'X')
  let requests = [
    ("GET " + cert + good, 200),
    ("HEAD " + cert + other, 200),
    ("OPTIONS " + cert + good, 204),
    ("OPTIONS " + cert + other, 204),
    ("POST " + cert, 405),
    ("GET /readyz HTTP/1.1\r\n", 404),
    ("GET /other//route HTTP/1.1\r\n", 400),
    ("GET /ws HTTP/1.1\r\nbad-heading\r\n", 400),
    (ws + other, 403),
    (ws, 403),
    (ws + good, 400),
    (ws + good + "Connection: Upgrade\r\n", 503),
    ("", 431),
  ]
  with_wss_cases(requests, origins=["https://watch.test"], (rt, client, item) => {
    let (request, status) = item
    rt.draining = status == 503
    let bytes = if status == 431 {
      large
    } else {
      @cluster.string_to_utf8_bytes(request + "Host: localhost\r\n\r\n")
    }
    client.write(bytes[:])
    guard tls_read_http1_head_bounded(client) is HeadOk(h, tail) else {
      fail("missing HTTP response for \{request}")
    }
    assert_true(h.has_prefix("HTTP/1.1 \{status} "))
    if status == 200 || status == 204 {
      assert_eq(
        h.contains("Access-Control-Allow-Origin: https://watch.test"),
        request.contains(good),
      )
      assert_false(h.contains("https://other.test"))
    }
    if status == 200 {
      let expected = @cluster.string_to_utf8_bytes(rt.cert.sha256_hex())
      assert_true(h.contains("Content-Length: \{expected.length()}"))
      assert_true(h.contains("Cache-Control: no-store"))
      let rx : TlsBufferedRx[@tls.Tls] = {
        conn: client,
        leftover: tail,
        off: 0,
      }
      if request.has_prefix("HEAD") {
        assert_true(rx.read_exact(1) is None)
      } else {
        assert_eq(rx.read_exact(expected.length()), Some(expected))
      }
    }
    assert_eq(rt.active_ws_conns, 0)
  })
}

///|
test "WSS HTTP head parsing merges Connection tokens and rejects incomplete requests" {
  let raw = "GET /ws HTTP/1.1\r\nConnection: keep-alive\r\nConnection: Upgrade"
  guard parse_http1_head(raw) is Some(("GET", "/ws", headers)) else {
    fail("valid upgrade rejected")
  }
  assert_eq(headers.get("connection"), Some("keep-alive, Upgrade"))
  for invalid in ["", "GET /ws", "GET /ws HTTP/2", raw + "\u0000", raw + "\r"] {
    assert_true(parse_http1_head(invalid) is None)
  }
}

///|
async test "WSS enforces the fragment limit and allows a control frame between fragments" {
  let prefix = Buffer()
  prefix.write_bytesview(b"\x02\x80\x01\x02\x03\x04"[:])
  for _ in 1..<(max_ws_fragments_per_msg - 1) {
    prefix.write_bytesview(b"\x00\x80\x01\x02\x03\x04"[:])
  }
  // A Pong is not a data fragment. At the limit the empty message reaches
  // QMUX (1002), while one extra continuation is refused by WebSocket (1009).
  prefix.write_bytesview(b"\x8A\x80\x01\x02\x03\x04"[:])
  let start = prefix.to_bytes()
  let last = b"\x80\x80\x01\x02\x03\x04"
  check_wss_closes([
    (start + last, b"\x03\xEAmalformed qmux-v1 frame"),
    (
      start + b"\x00\x80\x01\x02\x03\x04" + last,
      b"\x03\xF1qmux frame exceeds 512 KiB cap",
    ),
  ])
}
