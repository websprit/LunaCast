///|
test "S3 URL validation keeps the IPv6 authority, port and object prefix distinct" {
  for
    endpoint in [
      "s3://example.org", "https://", "https://example.org/#a", "https://a@b", "https://[::",
      "https://[::1]suffix", "https://[::1]:", "https://[]", "https://::1", "https://a:65536",
      "https://a:n", "https://a:0", "https://files.local", "https://[abcd:1]", "https://[not-a-host]",
      "https://:443",
    ] {
    assert_true(validate_s3_endpoint(endpoint) is Err(_), msg=endpoint)
  }
  assert_eq(
    parse_s3_url("https://[::1]/data/"),
    Some((true, "::1", 443, "[::1]", "/data/")),
  )
  assert_eq(
    validate_s3_endpoint("http://[::1]:65535/prefix", allow_insecure_s3=true),
    Ok((false, "::1", 65535, "[::1]:65535", "/prefix")),
  )
  assert_eq(extract_addr_ip_only("[::1]:443"), "::1")
  assert_true(is_loopback_ip_literal("::1"))
  assert_false(is_loopback_ip_literal("2001:DB8::A"))
  assert_true(is_forbidden_s3_host("64:ff9b::1"))
  assert_true(is_forbidden_s3_host("[::1]"))
  for ip in ["127.1", "1.0.0.256", "01.0.0.1"] {
    assert_true(parse_ipv4_4bytes(ip) is None)
  }
  for
    ip in [
      "not-an-address", "1::2::3", "1:2:3:4:5:6:7::8", "1:2:3", "12345::1", "ff::z",
    ] {
    assert_true(parse_ipv6_16bytes(ip) is None)
  }
}

///|
test "S3 environment configuration requires both values and a well formed target" {
  let access = "LUNACAST_S3_ACCESS_KEY"
  let secret = "LUNACAST_S3_SECRET_KEY"
  let old_access = @env.get_env_var(access)
  let old_secret = @env.get_env_var(secret)
  let restore = fn(name : String, value : String?) {
    match value {
      None => @env.unset_env_var(name)
      Some(v) => @env.set_env_var(name, v)
    }
  }
  defer restore(access, old_access)
  defer restore(secret, old_secret)
  @env.set_env_var(access, "fixture")
  @env.unset_env_var(secret)
  let endpoint = "https://objects.example.org"
  assert_true(S3Config::from_env(endpoint, "records") is Err(_))
  @env.set_env_var(secret, "fixture-secret")
  assert_true(S3Config::from_env(endpoint, "bucket\n") is Err(_))
  assert_true(S3Config::from_env(endpoint, "records", region="") is Err(_))
  assert_true(
    S3Config::from_env("http://objects.example.org", "bucket") is Err(_),
  )
  guard S3Config::from_env(endpoint, "records") is Ok(cfg) else {
    fail("valid configuration failed")
  }
  assert_eq(cfg.region, "us-east-1")
  assert_true(cfg.access_key == "fixture" && cfg.secret_key == "fixture-secret")
}

///|
test "S3 XML text and canonical URLs handle UTF-8, markup and reserved characters" {
  assert_eq(
    sigv4_percent_encode("a+b/音 x", keep_slash=true),
    "a%2Bb/%E9%9F%B3%20x",
  )
  assert_eq(xml_escape_text("a&<b>\r\n"), "a&amp;&lt;b&gt;")
  assert_true(extract_xml_tag("<ID>truncated", "ID") is None)
  assert_true(extract_xml_tag("<Empty/>", "ID") is None)
  assert_eq(format_amz_date_utc(0L), "19700101T000000Z")
  assert_eq(format_amz_date_utc(951_782_400L), "20000229T000000Z")
}

///|
async test "S3 response reads stop on EOF and cap a response without a length" {
  assert_eq(
    parse_content_length_and_chunked("Content-Length: 123456"),
    (65_536, false),
  )
  assert_eq(
    parse_content_length_and_chunked("Content-Length: 12x"),
    (-1, false),
  )
  for head in ["HTTP/1.1 20", "HTTP/1.0 2O0", "invalid"] {
    assert_eq(s3_http_status(head), 0)
  }
  let keep_alive = @io.MemoryReader(w => {
    w.write(b"HTTP/1.1 204 No Content\r\n\r\n")
    @async.sleep(10_000)
  })
  defer keep_alive.close()
  let response = @async.with_timeout(1000, () => {
    read_bounded_http_response(keep_alive)
  })
  assert_eq(parse_http_status_etag_body(response[:]), (204, "", ""))
  let eof = @io.MemoryReader(w => w.write(b"HTTP/1.0 204 OK\r\n\r\n"))
  defer eof.close()
  assert_eq(
    parse_http_status_etag_body(read_bounded_http_response(eof)[:]),
    (204, "", ""),
  )
  let large = @io.MemoryReader(w => {
    w.write(b"HTTP/1.1 500 Error\r\n\r\n")
    w.write(Bytes::make(70_000, b'x'))
  })
  defer large.close()
  assert_eq(read_bounded_http_response(large).length(), 65_536)
}

///|
test "S3 chunk sizes count octets, including a code point split over two chunks" {
  let headers = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nETag: abc\r\n\r\n"
  let body = b"a;id=1\r\n0123456789\r\nA\r\nabcdefghij\r\n1\r\n\xe9\r\n2\r\n\x9f\xb3\r\n0\r\n\r\n"
  assert_eq(
    parse_http_status_etag_body((headers + body)[:]),
    (200, "abc", "0123456789abcdefghij音"),
  )
  assert_eq(
    parse_http_status_etag_body((headers + b"0\r\n\r\n")[:]),
    (200, "abc", ""),
  )
  for
    incomplete in [
      b"abc", b"\r\n", b"g\r\n", b"b\r\nshort", b"7fffffff\r\n", b"0\r\n", b"1\r\na\r\n",
    ] {
    assert_eq(
      parse_http_status_etag_body((headers + incomplete)[:]),
      (0, "", ""),
    )
  }
}
