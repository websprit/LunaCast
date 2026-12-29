///|
test "foreign handle allocation wraps, skips occupied slots, and recovers from capacity" {
  let saved = ffi_state.next_handle
  defer {
    ffi_state.next_handle = saved
  }
  let slots : Map[Int32, Int32] = Map([(1, 42)])
  ffi_state.next_handle = 0x3fff_ffff
  assert_eq(alloc_ffi_handle(slots, 11), 0x3fff_ffff)
  assert_eq(alloc_ffi_handle(slots, 12), 2)
  assert_eq(slots.get(1), Some(42))
  while slots.length() < max_ffi_handles {
    assert_true(alloc_ffi_handle(slots, 0) > 0)
  }
  assert_eq(alloc_ffi_handle(slots, 88), -6)
  slots.remove(2)
  assert_true(alloc_ffi_handle(slots, 88) > 0)
  assert_eq(slots.length(), max_ffi_handles)
}
