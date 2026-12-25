///|
#valtype
priv struct Vi64 {
  value : UInt64
  size : Int32
}

///|
/// A zero size means incomplete input. Keep this common path unboxed even
/// when the caller only needs the next integer in a property block.
fn read_vi64(view : BytesView) -> Vi64 {
  if view.is_empty() {
    return { value: 0UL, size: 0, }
  }
  let first = view.unsafe_get(0).to_int()
  if first < 0x80 {
    return { value: first.to_uint64(), size: 1, }
  }
  // The first octet's leading ones count the following octets, including
  // 0xFF followed by a full eight-byte integer. Ignore the high 24 bits.
  let extra = (first ^ 0xFF).clz() - 24
  if view.length() <= extra {
    return { value: 0UL, size: 0, }
  }
  let mut acc = (first & (0x7F >> extra)).to_uint64()
  for i in 1..<=extra {
    acc = (acc << 8) | view.unsafe_get(i).to_uint64()
  }
  { value: acc, size: extra + 1, }
}

///|
/// One decoded key-value pair. Even keys carry an integer and odd keys
/// borrow their bytes from the input. The unused field is zero or empty.
#valtype
pub struct KvpView {
  key : UInt64
  integer : UInt64
  bytes : BytesView
  consumed : Int32
}

///|
/// Decode the first pair in a non-empty suffix of a property block. Pass
/// zero as the first previous key. Advance by `consumed` after each pair.
pub fn read_kvp(
  view : BytesView,
  previous : UInt64,
  trunc_code : UInt64,
) -> KvpView raise WireError {
  let delta = read_vi64(view)
  if delta.size == 0 {
    raise WireError(trunc_code, "truncated varint")
  }
  if delta.value > 0xFFFF_FFFF_FFFF_FFFFUL - previous {
    raise WireError(err_delta_encoding_overflow, "Key-Value-Pair type overflow")
  }
  let key = previous + delta.value
  let v = read_vi64(view[delta.size:])
  if v.size == 0 {
    raise WireError(trunc_code, "truncated varint")
  }
  let off = delta.size + v.size
  if (key & 1UL) == 0UL {
    return { key, integer: v.value, bytes: view[0:0], consumed: off, }
  }
  if v.value > max_kvp_value_bytes.to_uint64() {
    raise WireError(
      err_field_length_exceeded,
      "length-prefixed field exceeds \{max_kvp_value_bytes} bytes",
    )
  }
  let len = v.value.to_int()
  if view.length() - off < len {
    raise WireError(trunc_code, "truncated length-prefixed field")
  }
  { key, integer: 0UL, bytes: view[off:off + len], consumed: off + len, }
}
