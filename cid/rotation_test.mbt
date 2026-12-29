///|
test "CID rotation clears the bounded duplicate window and invalidates the old slot" {
  let old = @cid.CidSecret::new(42UL)
  let next = @cid.CidSecret::new(87UL, config_rotation=b'\x01')
  let gen = @cid.CidGenerator::new(
    node_id=37U.to_uint16(),
    worker_slot=b'\x02',
    secret=old,
  )
  let first = gen.try_generate(_ => b"\x00\x00\x00\x00")
  for i in 1..<=4096 {
    let buf = Buffer()
    buf.write_int_be(i)
    ignore(gen.try_generate(_ => buf.to_bytes()))
  }
  let duplicate = Ok(gen.try_generate(_ => b"\x00\x00\x10\x00")) catch {
    e => Err(e)
  }
  assert_true(duplicate is Err(@cid.CollisionExhausted))
  // The oldest entry was evicted, so nonce zero is accepted again.
  assert_eq(gen.try_generate(_ => b"\x00\x00\x00\x00"), first)
  gen.rotate(next)
  let rotated = gen.generate(_ => b"\x00\x00\x00\x00")
  assert_eq(@cid.decode_cid(first, next), None)
  assert_eq(@cid.decode_cid(rotated, old), None)
  guard @cid.decode_cid(rotated, next) is Some(route) else { fail("rotation") }
  assert_eq(
    (route.node_id.to_int(), route.worker_slot, route.config_rotation),
    (37, b'\x02', b'\x01'),
  )
  assert_eq(@cid.decode_cid_at(rotated, -1, next), None)
  assert_eq(@cid.decode_cid_at(rotated, 1, next), None)
  assert_eq(@cid.decode_cid(rotated + b"x", next), None)
}
