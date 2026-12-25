///|
test "portable driver uses the library's built-in packet protection and async I/O" {
  assert_false(native_io_supported)
  assert_false(packet_cipher_available())
  assert_false(ffi_udp_prepare(0))
  assert_true(ebpf_bytecode_selftest() < 0)
  let secret = @cid.CidSecret::new(1UL)
  assert_true(
    EbpfSteering::try_create(node_id=1, worker_count=2, secret~) is Err(_),
  )
}

///|
test "portable address equality and hashing include family, IP and port" {
  for
    (first, second, other) in [
      ("127.0.0.1:4433", "127.0.0.1:4433", "127.0.0.1:4434"),
      ("[::1]:4433", "[0:0:0:0:0:0:0:1]:4433", "[::2]:4433"),
      ("[::1]:4433", "[::1]:4433", "127.0.0.1:4433"),
    ] {
    let a = @socket.Addr::parse(first)
    let b = @socket.Addr::parse(second)
    let c = @socket.Addr::parse(other)
    assert_true(addr_eq(a, b))
    assert_eq(addr_hash64(a), addr_hash64(b))
    assert_false(addr_eq(a, c))
    assert_true(addr_hash64(a) != addr_hash64(c))
  }
}
