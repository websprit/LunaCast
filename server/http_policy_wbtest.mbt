///|
test "authority parser checks bracketed addresses, delimiters and both port bounds" {
  assert_eq(
    parse_host_port_strict("[2001:DB8::abcd]:65535"),
    Some(("[2001:db8::abcd]", Some(65535))),
  )
  assert_eq(
    parse_host_port_strict("[::ffff:192.0.2.1]"),
    Some(("[::ffff:192.0.2.1]", None)),
  )
  assert_true(verify_origin_policy([], true, Some("http://host:1")))
  assert_false(
    verify_origin_policy(["wrong", "bad origin"], true, Some("https://host")),
  )
  for
    raw in [
      "[::1", "[::1]no", "[::1]:", "[::1]:70000", "]", "a:b:c", ":1", "a:123456",
      "a:0", "a:09", "a b", "a\tb", "a\u007f", "[invalid]", "[1::2::3]",
    ] {
    assert_true(parse_host_port_strict(raw[:]) is None, msg=raw)
  }
  for origin in ["host", "://host", "ftp://host", "https://[invalid]"] {
    assert_false(verify_origin_policy(["*"], true, Some(origin)), msg=origin)
  }
  assert_false(is_loopback_bind_addr("[::1"))
}

///|
test "admin host policy distinguishes listener scopes and rejects ambiguous paths" {
  let loopback_cfg = lifecycle_config()
  let public_cfg = loopback_cfg.with_overrides(admin_http="0.0.0.0:8443")
  let req : @http.Request = { meth: Get, path: "/livez", headers: Map([]), }
  let host = @http.CaseInsensitiveString("Host")
  assert_false(check_admin_host_origin(req, loopback_cfg))
  assert_true(check_admin_host_origin(req, public_cfg))
  req.headers[host] = "service.example:8443"
  assert_true(check_admin_host_origin(req, public_cfg))
  assert_false(check_admin_host_origin(req, loopback_cfg))
  req.headers[host] = "host:65536"
  assert_false(check_admin_host_origin(req, public_cfg))
  req.headers[host] = "[::1]:80"
  assert_true(check_admin_host_origin(req, loopback_cfg))
  for
    path in [
      "", "rooms", "/room\\name", "/room\u0000", "/room\n", "/room\u007f",
    ] {
    assert_true(has_unsafe_http_path(path))
  }
}

///|
test "WebTransport protocol selection skips quoted parameters and escaped list delimiters" {
  let proto = b"moqt-23"
  for
    raw in [
      b" \t, ", b"\"another\";name=\"x,\\\"moqt-23\\\"\"", b"\"moqt-23", b"\"moqt-23\\\"\"",
    ] {
    assert_false(sf_list_contains_string(raw[:], proto[:]))
  }
  assert_true(
    sf_list_contains_string(
      b"\"first\";note=\"a,b\\\"c\", \"moqt-23\""[:],
      proto[:],
    ),
  )
  assert_true(sf_list_contains_string(b"\"a\\\\b\""[:], b"a\\b"[:]))
}

///|
test "webhook validation classifies transitional IP ranges and numeric host labels" {
  for
    address in [
      "100::1", "2001::1", "2001:2::1", "2001:10::1", "2001:20::1", "2001:db8::1",
      "2002:7f00:1::1", "::ffff:0:127.0.0.1",
    ] {
    assert_true(is_forbidden_webhook_host_or_ip(address), msg=address)
  }
  assert_true(looks_like_ambiguous_numeric_host(""))
  assert_true(looks_like_ambiguous_numeric_host("192..1"))
  assert_false(looks_like_ambiguous_numeric_host("0xunit.example"))
  assert_false(looks_like_ambiguous_numeric_host("collector.example"))
  assert_false(is_forbidden_webhook_host_or_ip("2606:4700:4700::1111"))
}
