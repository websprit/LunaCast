///|
async fn test_read_head(
  bytes : Bytes,
  max_bytes~ : Int32 = 64,
  timeout_ms~ : Int64 = 1000L,
) -> HttpHeadReadResult {
  let src = @io.MemoryReader(w => w.write(bytes))
  defer src.close()
  tls_read_http1_head_bounded(src, max_bytes~, timeout_ms~)
}

///|
async test "WSS accepts a delimiter split at the header limit and keeps the first frame" {
  for n in [1021, 1022, 1023, 1024] {
    let input = Bytes::make(n, b'h') + b"\r\n\r\nnext"
    guard test_read_head(input, max_bytes=n) is HeadOk(head, tail) else {
      fail("header of exactly \{n} bytes rejected")
    }
    assert_eq(head.length(), n)
    assert_eq(tail, b"next")
    assert_true(test_read_head(input, max_bytes=n - 1) is HeadTooLarge)
  }
  assert_true(test_read_head(b"GET", timeout_ms=0L) is HeadClosed)
  assert_true(test_read_head(b"GET") is HeadClosed)
  assert_true(test_read_head(b"\xff\r\n\r\n") is HeadClosed)
  assert_true(test_read_head(b"abc\r\n\r\n", max_bytes=2) is HeadTooLarge)
  let (rx, tx) = @io.pipe()
  defer tx.close()
  defer rx.close()
  assert_true(tls_read_http1_head_bounded(rx, timeout_ms=25L) is HeadClosed)
}

///|
async test "WSS exact reads use the upgrade tail before the socket and report EOF in a split frame" {
  for finish in [true, false] {
    let src = @io.MemoryReader(w => w.write(if finish { b"defg" } else { b"d" }))
    defer src.close()
    let rx = { conn: src, leftover: b"abc", off: 0, }
    assert_eq(rx.read_exact(0), Some(b""))
    assert_eq(rx.read_exact(1), Some(b"a"))
    if finish {
      assert_eq(rx.read_exact(4), Some(b"bcde"))
      assert_true(rx.leftover.is_empty())
      assert_eq(rx.read_exact(2), Some(b"fg"))
    } else {
      assert_eq(rx.read_exact(4), None)
    }
  }
}

///|
test "WSS close code mapping, handshake keys and QMUX control boundaries" {
  let codes : Array[@websocket.CloseCode] = [
    Normal,
    GoingAway,
    ProtocolError,
    UnsupportedData,
    Abnormal,
    InvalidFramePayload,
    PolicyViolation,
    MessageTooBig,
    MissingExtension,
    InternalError,
    Other(4011),
  ]
  assert_eq(codes.map(ws_close_code_u16), [
    1000, 1001, 1002, 1003, 1006, 1007, 1008, 1009, 1010, 1011, 4011,
  ])
  assert_eq(encode_base64_std(b"a"[:]), "YQ==")
  assert_false(is_valid_rfc6455_ws_key("!!!!!!!!!!!!!!!!!!!!!!!!"))
  assert_true(
    parse_http1_head("GET /ws HTTP/1.1\nHost: localhost")
    is Some(("GET", "/ws", _)),
  )
  for
    data in [
      b"\x02\x01", b"\x02\x01\x02\x03", b"\x03\x01", b"\x03\x01\x02\x03", b"\x05\xff",
      b"\x06",
    ] {
    assert_true(decode_qmux_frame(data[:]) is None)
  }
}

///|
async test "two consecutive WSS probes require an echoed nonce and keep the same SFU peer" {
  with_wss_cases([()], (rt, client, _) => {
    client.write(
      b"GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
    )
    guard tls_read_http1_head_bounded(client) is HeadOk(head, leftover) else {
      fail("missing upgrade")
    }
    assert_true(head.has_prefix("HTTP/1.1 101 "))
    let rx = { conn: client, leftover, off: 0, }
    let peer = rt.ws_peers.values().to_array()[0]
    for _ in 0..<2 {
      peer.probe_requested = true
      let nonce = read_wss_control(rx, b'\x89')
      assert_eq(nonce.length(), 12)
      assert_false(peer.probe_requested)
      client.write(b"\x8a\x8c\x00\x00\x00\x00" + nonce)
    }
    assert_eq(rt.ws_peers.length(), 1)
    client.write(b"\x88\x80\x00\x00\x00\x00")
    assert_eq(read_wss_control(rx, b'\x88'), b"\x03\xe8")
  })
}

///|
async test "WSS refuses oversized fragmented messages even when each fragment fits" {
  let half = Bytes::make(262144, b'a')
  let a = b"\x02\xff\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00" + half
  let b = b"\x80\xff\x00\x00\x00\x00\x00\x04\x00\x01\x00\x00\x00\x00" +
    half +
    b"b"
  check_wss_closes([(a + b, b"\x03\xf1qmux frame exceeds 512 KiB cap")])
}

///|
async test "WSS closes on invalid length or nested fragments without retaining a peer" {
  with_wss_cases(
    [
      b"\x82\xff\x80\x00\x00\x00\x00\x00\x00\x00", b"\x02\x80\x00\x00\x00\x00\x82\x80\x00\x00\x00\x00",
    ],
    (rt, client, data) => {
      client.write(
        b"GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
      )
      guard tls_read_http1_head_bounded(client) is HeadOk(_, leftover) else {
        fail("missing upgrade")
      }
      let rx = { conn: client, leftover, off: 0, }
      assert_eq(rt.active_ws_conns, 1)
      client.write(data)
      while rx.read_exact(2) is Some(frame) {
        assert_eq(frame[0], b'\x82')
        ignore(rx.read_exact(frame[1].to_int()))
      }
    },
  )
}
