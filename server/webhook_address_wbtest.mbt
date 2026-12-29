///|
test "webhooks keep a bracketed IPv6 Host header separate from the TLS host and numeric port" {
  assert_eq(
    parse_webhook_url("https://[2001:db8::7]"),
    Some((true, "2001:db8::7", 443, "[2001:db8::7]", "/")),
  )
  assert_eq(
    parse_webhook_url("https://[2001:db8::7]:8443/v1/hooks"),
    Some((true, "2001:db8::7", 8443, "[2001:db8::7]:8443", "/v1/hooks")),
  )
  assert_eq(
    parse_webhook_url("http://localhost:8080/room"),
    Some((false, "localhost", 8080, "localhost:8080", "/room")),
  )
  assert_eq(
    extract_ip_from_socket_addr_str("[2001:db8::7]:8443"),
    "2001:db8::7",
  )
  assert_eq(extract_ip_from_socket_addr_str("192.0.2.3:443"), "192.0.2.3")
  assert_eq(extract_ip_from_socket_addr_str("192.0.2.3"), "192.0.2.3")
  for
    host in [
      "", "[]", "[2001:db8::1", "[2001:db8::1]bad", "[2001:db8::1]:65536", "2001:db8::1",
      "host]", "host[", ":1234", "example.test:", "example.test:65536",
    ] {
    assert_true(parse_webhook_url("https://" + host) is None)
  }
}

///|
test "equivalent address spellings parse identically and malformed IPv6 is rejected locally" {
  let compressed = parse_strict_ipv6("2001:db8::c000:201").unwrap()
  let expanded = parse_strict_ipv6("2001:0DB8:0000:0000:0000:0000:C000:0201").unwrap()
  let mixed = parse_strict_ipv6("2001:db8::192.0.2.1").unwrap()
  assert_eq(compressed, expanded)
  assert_eq(compressed, mixed)
  for
    raw in [
      "", ":", "2001:db8:1", "2001:db8::1::2", "2001::1:2:3:4:5:6:7", "abcd:::ef",
      "1:2:3:4:5:6:7:8:9", "12345::", "abcg::", "::192.0.2.256", "::192.0.02.1",
    ] {
    assert_true(parse_strict_ipv6(raw) is None)
    assert_true(is_forbidden_webhook_host_or_ip(raw))
  }
  assert_true(is_forbidden_webhook_host_or_ip("LOCALHOST."))
  assert_true(is_forbidden_webhook_host_or_ip("test.localhost."))
}

///|
async test "webhook resolution enforces the configured loopback policy before dialing" {
  assert_true(
    resolve_verified_webhook_target("http://127.0.0.1:1234/hook", false)
    is Err(_),
  )
  assert_true(
    resolve_verified_webhook_target("https://[::1]/hook", false) is Err(_),
  )
  guard resolve_verified_webhook_target("http://127.0.0.1:1234/hook", true)
    is Ok((tls, addr, name, authority, path)) else {
    fail("explicit loopback delivery was refused")
  }
  assert_false(tls)
  assert_true(@driver.addr_eq(addr, @socket.Addr::parse("127.0.0.1:1234")))
  assert_eq((name, authority, path), ("127.0.0.1", "127.0.0.1:1234", "/hook"))
}
