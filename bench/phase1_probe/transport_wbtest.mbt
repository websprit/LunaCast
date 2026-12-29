///|
test "phase 1 verifies protected payload lengths and stream, reset and datagram delivery" {
  bench_aead("AES-128-GCM", @crypto.suite, 8)
  bench_aead("ChaCha20-Poly1305", @crypto.chacha20, 8)
  let (der, key) = make_self_signed_cert()
  for suite in [@record.Suite::Aes128Gcm, @record.Suite::ChaCha20Poly1305] {
    bench_quic_in_memory("test", [suite], der, key, 16, 1025)
  }
}

///|
async test "phase 1 echoes a datagram and 32 KiB on an ephemeral UDP socket" {
  let (der, key) = make_self_signed_cert()
  @async.with_timeout(15000, () => verify_real_udp_loopback(der, key, chunks=8))
}

///|
async test "phase 1 recovers the lost packet carrying the echo FIN" {
  let (der, key) = make_self_signed_cert()
  @async.with_timeout(15_000, () => {
    verify_real_udp_loopback(der, key, chunks=8, drop_echo_fin=true)
  })
}
