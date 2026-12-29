///|
/// White-box unit tests for `cluster/{etcd,redis,gossip}.mbt` internal protocol helpers.

///|
test "etcd prefix_range_end_bytes and increment_key_bytes handle carry and 0xFF edge cases" {
  assert_eq(prefix_range_end_bytes(b"/lunacast/"), b"/lunacast0")
  assert_eq(prefix_range_end_bytes(b"ab\xFF"), b"ac")
  assert_eq(prefix_range_end_bytes(b"\xFF\xFF"), b"\x00")
  assert_eq(increment_key_bytes(b"key"), b"key\x00")
}

///|
test "etcd_keepalive_alive parses both nested result.TTL and top-level TTL safely" {
  let ok_nested : Json = { "result": { "TTL": Json::string("15") } }
  assert_true(etcd_keepalive_alive(ok_nested))

  let ok_num : Json = { "TTL": Json::number(10.0) }
  assert_true(etcd_keepalive_alive(ok_num))

  let expired : Json = { "result": { "TTL": Json::string("0") } }
  assert_false(etcd_keepalive_alive(expired))
  assert_false(etcd_keepalive_alive({ "result": { "TTL": true } }))

  let with_err : Json = {
    "error": Json::string("lease not found"),
    "result": { "TTL": Json::string("10") },
  }
  assert_false(etcd_keepalive_alive(with_err))
  assert_false(etcd_keepalive_alive(Json::null()))
}

///|
test "redis parse_decimal_int64 handles sign, bounds, overflow, and malformed text" {
  assert_eq(parse_decimal_int64("0"[:]), 0L)
  assert_eq(parse_decimal_int64("6379"[:]), 6379L)
  assert_eq(parse_decimal_int64("-42"[:]), -42L)
  assert_eq(
    parse_decimal_int64("9223372036854775807"[:]),
    9_223_372_036_854_775_807L,
  )

  let overflow_ok = (Some(parse_decimal_int64("9223372036854775808"[:])) catch {
      _ => None
    })
    is None
  assert_true(overflow_ok)
  let empty_ok = (Some(parse_decimal_int64(""[:])) catch { _ => None }) is None
  assert_true(empty_ok)
  let lone_minus_ok = (Some(parse_decimal_int64("-"[:])) catch { _ => None })
    is None
  assert_true(lone_minus_ok)
  let non_digit_ok = (Some(parse_decimal_int64("12x"[:])) catch { _ => None })
    is None
  assert_true(non_digit_ok)
}

///|
test "redis split_host_port and encode_resp_command support IPv4, hostname, and bracketed IPv6" {
  assert_eq(split_host_port("127.0.0.1:6379"), ("127.0.0.1", 6379))
  assert_eq(split_host_port("redis.internal:16379"), ("redis.internal", 16379))
  assert_eq(split_host_port("[::1]:6379"), ("::1", 6379))

  assert_true((Some(split_host_port("")) catch { _ => None }) is None)
  assert_true(
    (Some(split_host_port("127.0.0.1:0")) catch { _ => None }) is None,
  )
  assert_true(
    (Some(split_host_port("127.0.0.1:65536")) catch { _ => None }) is None,
  )
  assert_true((Some(split_host_port("[::1]6379")) catch { _ => None }) is None)
  assert_true((Some(split_host_port(":6379")) catch { _ => None }) is None)

  let cmd = encode_resp_command([b"SET", b"k", b"val"][:])
  assert_eq(cmd, b"*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$3\r\nval\r\n")
}

///|
test "gossip_addr_eq and clamp_gossip_ttl enforce address equality and bounded TTL" {
  let a1 = @socket.Addr::parse("127.0.0.1:7001"[:])
  let a2 = @socket.Addr::parse("127.0.0.1:7001"[:])
  let a3 = @socket.Addr::parse("127.0.0.1:7002"[:])
  let v6 = @socket.Addr::parse("[::1]:7001"[:])
  assert_true(gossip_addr_eq(a1, a2))
  assert_false(gossip_addr_eq(a1, a3))
  assert_false(gossip_addr_eq(a1, v6))
  assert_true(gossip_addr_eq(v6, @socket.Addr::parse("[::1]:7001"[:])))

  assert_eq(clamp_gossip_ttl(0UL, 15_000UL), 15_000UL)
  assert_eq(clamp_gossip_ttl(5_000UL, 15_000UL), 5_000UL)
  assert_eq(
    clamp_gossip_ttl(99_999_999UL, 15_000UL),
    gossip_max_relative_ttl_ms,
  )
}
