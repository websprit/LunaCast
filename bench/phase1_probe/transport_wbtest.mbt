///|
test "phase 1 verifies protected payload lengths and stream, reset and datagram delivery" {
  assert_eq(elapsed_seconds(0L), 0.001)
  assert_eq(elapsed_seconds(1500L), 1.5)
  let (der, key) = make_self_signed_cert()
  for suite in [@record.Suite::Aes128Gcm, @record.Suite::ChaCha20Poly1305] {
    bench_quic_in_memory("test", [suite], der, key, 16, 1025)
  }
}

///|
async test "phase 1 probe runs both suites and echoes 32 KiB over loopback" {
  @async.with_timeout(15000, () => {
    run_probe(packets=8, memory_chunks=4, udp_chunks=8)
  })
}

///|
test "in-memory probe recovers a lost single-packet transfer" {
  let (der, key) = make_self_signed_cert()
  bench_quic_in_memory(
    "loss",
    [Aes128Gcm],
    der,
    key,
    1,
    512,
    drop_first_packet=true,
  )
}

///|
test "probe fails before measuring throughput for a mismatched certificate name" {
  let (der, key) = make_self_signed_cert()
  let err = try {
    bench_quic_in_memory(
      "identity",
      [Aes128Gcm],
      der,
      key,
      1,
      512,
      host="other.invalid",
    )
    ""
  } catch {
    e => e.to_string()
  }
  assert_true(err.contains("QUIC handshake failed"), msg=err)
}

///|
async test "phase 1 recovers the lost packet carrying the echo FIN" {
  let (der, key) = make_self_signed_cert()
  @async.with_timeout(15_000, () => {
    verify_real_udp_loopback(der, key, chunks=8, drop_echo_fin=true)
  })
}
