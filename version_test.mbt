///|
test "public version has numeric major, minor and patch components" {
  let parts = @lunacast.version().split(".").to_array()
  assert_eq(parts.length(), 3)
  for part in parts {
    assert_false(part.is_empty())
    assert_true(part.iter().all(c => c >= '0' && c <= '9'))
    assert_true(part.length() == 1 || !part.has_prefix("0"))
  }
}
