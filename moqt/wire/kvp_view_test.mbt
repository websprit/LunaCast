///|
test "a KVP view advances across non-minimal integers and preserves byte slices" {
  let data = hex("8002 8000 01 8002 abcd 00 00")
  let first = @wire.read_kvp(data[:], 0UL, @wire.err_malformed_object)
  assert_eq(first.key, 2UL)
  assert_eq(first.integer, 0UL)
  assert_eq(first.consumed, 4)
  let second = @wire.read_kvp(
    data[first.consumed:],
    first.key,
    @wire.err_malformed_object,
  )
  assert_eq(second.key, 3UL)
  assert_eq(second.bytes, b"\xAB\xCD"[:])
  assert_eq(second.consumed, 5)
  let last = @wire.read_kvp(data[9:], second.key, @wire.err_malformed_object)
  assert_eq(last.key, 3UL)
  assert_eq(last.bytes.length(), 0)
  assert_eq(last.consumed, 2)
}

///|
test "a KVP view checks truncation, delta overflow and declared byte length" {
  for v in [b"", b"\x80", b"\x00\xFF", b"\x01\x02A"] {
    assert_eq(err_code(() => @wire.read_kvp(v[:], 0UL, 123UL)), 123UL)
  }
  assert_eq(
    err_code(() => @wire.read_kvp(b"\x01"[:], 0xFFFF_FFFF_FFFF_FFFFUL, 123UL)),
    @wire.err_delta_encoding_overflow,
  )
  assert_eq(
    err_code(() => @wire.read_kvp(b"\x01\xC1\x00\x00"[:], 0UL, 123UL)),
    @wire.err_field_length_exceeded,
  )
}

///|
test "vi64 accepts every leading byte at exactly the declared width" {
  for head in 0..<256 {
    let mut width = 1
    let mut mask = 128
    while mask > 0 && (head & mask) != 0 {
      width += 1
      mask = mask >> 1
    }
    let buf = Buffer()
    buf.write_byte(head.to_byte())
    for _ in 1..<width {
      assert_eq(@wire.decode_varint(buf.to_bytes()[:]), None)
      buf.write_byte(b'\x00')
    }
    let value = if mask == 0 {
      0UL
    } else {
      (head & (mask - 1)).to_uint64() << ((width - 1) * 8)
    }
    assert_eq(@wire.decode_varint(buf.to_bytes()[:]), Some((value, width)))
  }
}
