///|
/// White-box unit tests for `server/admin_http.mbt` authentication and drain URI validation.

///|
test "verify_admin_token checks constant-time Bearer and X-LunaCast-Token headers" {
  let empty_hdrs : Map[@http.CaseInsensitiveString, String] = Map([])
  assert_false(verify_admin_token(empty_hdrs, "s3cr3t"))
  assert_false(verify_admin_token(empty_hdrs, ""))

  let bearer_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("Authorization"), "Bearer s3cr3t"),
  ])
  assert_true(verify_admin_token(bearer_hdrs, "s3cr3t"))
  assert_false(verify_admin_token(bearer_hdrs, "s3cr3t2"))
  assert_false(verify_admin_token(bearer_hdrs, ""))

  let bad_prefix : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("authorization"), "Basic s3cr3t"),
  ])
  assert_false(verify_admin_token(bad_prefix, "s3cr3t"))

  let custom_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("X-LunaCast-Token"), "tok-abc-123"),
  ])
  assert_true(verify_admin_token(custom_hdrs, "tok-abc-123"))
  assert_false(verify_admin_token(custom_hdrs, "tok-abc-124"))
}

///|
test "is_valid_drain_uri enforces scheme, length cap, and printable ASCII" {
  assert_true(is_valid_drain_uri(""))
  assert_true(is_valid_drain_uri("moqt://edge-2.example.com:4433"))
  assert_true(is_valid_drain_uri("https://edge-2.example.com/moq"))

  // Forbidden schemes
  assert_false(is_valid_drain_uri("http://edge-2.example.com/moq"))
  assert_false(is_valid_drain_uri("ws://edge-2.example.com/moq"))
  assert_false(is_valid_drain_uri("javascript:alert(1)"))

  // Forbidden whitespace and ASCII control characters
  assert_false(is_valid_drain_uri("moqt://edge-2.example.com:4433 /bad"))
  assert_false(is_valid_drain_uri("moqt://edge-2.example.com\r\nX-Inject: 1"))
  assert_false(is_valid_drain_uri("https://edge-2.example.com/\u007f"))

  // Boundary: exact 1024 bytes accepted, 1025 bytes rejected
  let sb_ok = StringBuilder(capacity=1024)
  sb_ok.write_string("https://")
  for _i = 0; _i < 1016; _i = _i + 1 {
    sb_ok.write_char('a')
  }
  assert_true(is_valid_drain_uri(sb_ok.to_string()))
  sb_ok.write_char('b')
  assert_false(is_valid_drain_uri(sb_ok.to_string()))
}
