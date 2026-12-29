///|
test "certificate SANs separate IPv4, IPv6 and DNS names and reject non-literal syntax" {
  let ipv6 = b"\x20\x01\x0d\xb8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xaf"
  for host in ["[2001:DB8::af]", "2001:db8:0:0:0:0:0:00Af"] {
    assert_eq(parse_ip_literal_octets(host), Some(ipv6))
  }
  assert_eq(parse_ip_literal_octets("::"), Some(Bytes::make(16, b'\x00')))
  assert_eq(parse_ip_literal_octets("10.20.30.40"), Some(b"\x0a\x14\x1e\x28"))
  for
    bad in [
      "", "[]", "01.2.3.4", "1..2.3", "1.2.3.4.5", "256.1.1.1", "a:b", "a:b:c:d:e:f:0:",
      "a::b::c", "a:::b", "12345::", "a::g", "a::f!", "1:2:3:4:5:6:7::8", "1:2:3:4:5:6:7:8:9",
    ] {
    assert_eq(parse_ip_literal_octets(bad), None)
  }
  let leaf = generate_mesh_mtls_cert(
    Bytes::make(32, b'\x11')[:],
    host="node.test",
    extra_dns=["", "node.test", "peer.test", "[2001:DB8::af]", "127.0.0.1"],
    extra_ips=[b"\x01", ipv6, b"\x0a\x14\x1e\x28"],
  )
  let cert = @x509.parse(leaf.cert_der()[:])
  assert_true(cert.matches("node.test"))
  assert_true(cert.matches("peer.test"))
  let ips = cert.exts.san.filter_map(item => {
    match item {
      Ip(raw) => Some(raw)
      _ => None
    }
  })
  assert_eq(ips, [b"\x7f\x00\x00\x01", ipv6, b"\x0a\x14\x1e\x28"])
}

///|
test "trust loader accepts DER, PEM bundles and empty files and rejects invalid blocks" {
  let short = generate_ephemeral_cert(valid_days=0)
  let long = generate_ephemeral_cert(valid_days=100)
  assert_eq(short.not_after() - short.not_before(), 86400L + 3600L)
  assert_eq(long.not_after() - long.not_before(), 13L * 86400L + 3600L)
  let a = short.cert_der()
  let b = long.cert_der()
  let pem = @utf8.encode(@x509.pem_wrap(a[:]) + "\r\n" + @x509.pem_wrap(b[:]))
  assert_eq(parse_trusted_certs(b""[:]), [])
  assert_eq(parse_trusted_certs(a[:]), [a])
  assert_eq(parse_trusted_certs(pem[:]), [a, b])
  for
    raw in [
      b"-----BEGIN TEST-----\n-----END TEST-----", b"-----BEGIN \xff", b"\x30\x00",
    ] {
    assert_true((Some(parse_trusted_certs(raw[:])) catch { _ => None }) is None)
  }
  assert_eq(crypto_rand(0), b"")
  assert_eq(system_rand(0), b"")
}

///|
test "IPv6 proxy envelopes retain address and packet boundaries across both directions" {
  let secret = Bytes::make(80, b'\x47')
  let peer = @socket.Addr::parse("[2001:db8::1]:443")
  let payload = b"\x00\xffmedia"
  assert_eq(socket_addr_token_bytes(peer), @utf8.encode(peer.to_string()))
  for dir in [b"r2w", b"w2r"] {
    let frame = encode_udp_proxy_envelope(
      peer,
      payload[:],
      auth_key=secret[:],
      dir_tag=dir[:],
    )
    assert_eq(frame[2], b'\x16')
    guard decode_udp_proxy_envelope(
        frame[:],
        auth_key=secret[:],
        dir_tag=dir[:],
      )
      is Some((address, raw)) else {
      fail("IPv6 envelope rejected")
    }
    assert_true(addr_eq(address, peer))
    assert_eq(raw, payload)
    assert_true(
      decode_udp_proxy_envelope(
        frame[:],
        auth_key=secret[:],
        dir_tag=b"other"[:],
      )
      is None,
    )
    for end in 0..<frame.length() {
      assert_true(
        decode_udp_proxy_envelope(
          frame[:end],
          auth_key=secret[:],
          dir_tag=dir[:],
        )
        is None,
      )
    }
  }
  let plain = encode_udp_proxy_envelope(peer, payload[:])
  assert_eq(plain[2], b'\x06')
  assert_true(decode_udp_proxy_envelope(plain[:], auth_key=secret[:]) is None)
  for bad in [b"not-an-address", b"invalid\npeer"] {
    let header = b"LU\x16" + Bytes::make(1, bad.length().to_byte()) + bad
    let tag = proxy_hmac_tag16(secret[:], b"r2w"[:], header[:], payload[:])
    let frame = header + tag + payload
    assert_true(decode_udp_proxy_envelope(frame[:], auth_key=secret[:]) is None)
  }
}

///|
test "optional eBPF steering reports unsupported hosts and tolerates repeated teardown" {
  assert_true(format_ebpf_errno(-1).contains("privilege"))
  assert_true(format_ebpf_errno(95).contains("unsupported"))
  assert_true(format_ebpf_errno(-22).contains("errno=22"))
  assert_true(ebpf_send_worker_fd("", 0, -1, b"") is Err(_))
  let secret = random_cid_secret()
  assert_true(
    EbpfSteering::try_create(
      node_id=1,
      worker_count=1,
      secret~,
      sock_name="test",
      auth_token=b"short",
    )
    is Err(_),
  )
  for previous in [None, Some(random_cid_secret())] {
    let token = if previous is None { b"" } else { Bytes::make(32, b'\x52') }
    match
      EbpfSteering::try_create(
        node_id=1,
        worker_count=1,
        secret~,
        prev_secret?=previous,
        auth_token=token,
      ) {
      Ok(live) => {
        live.set_draining(true)
        live.set_worker_alive(0, false)
        live.close()
        live.close()
        assert_eq(live.poll_accept_worker(), -2)
      }
      Err(message) => assert_false(message.is_empty())
    }
  }
  let closed : EbpfSteering = { handle: 0UL, }
  closed.close()
  closed.set_draining(true)
  closed.set_worker_alive(0, true)
  assert_true(closed.attach_local_fd(0, -1) is Err(_))
  assert_eq(closed.poll_accept_worker(), -2)
}
