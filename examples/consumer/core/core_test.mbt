///|
test "read a complete MOQT integer and defer a fragmented one" {
  assert_eq(@cid.cid_len, 8)
  assert_eq(@wire.decode_varint(b"\x80"[:]), None)
  assert_eq(@wire.decode_varint(b"\x80\x80"[:]), Some((128UL, 2)))
}
