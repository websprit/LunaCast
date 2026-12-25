///|
test "RTMPS rejects unsupported TLS before binding even with plaintext enabled" {
  let relay = "--relay-addr=127.0.0.1:4433"
  let cert = "--tls-cert-file=cert.pem"
  let key = "--tls-key-file=key.pem"
  let insecure = "--allow-insecure-rtmp"
  guard parse_ingest_opts([relay][:]) is Ok(opts) else {
    fail("loopback RTMP must be available without TLS")
  }
  assert_true(opts.validate_listener(false) is Ok(_))
  opts.tls_cert_file = "cert.pem"
  assert_true(opts.validate_listener(true) is Err(_))
  opts.tls_key_file = "key.pem"
  opts.allow_insecure_rtmp = true
  assert_true(opts.validate_listener(true) is Ok(_))
  guard opts.validate_listener(false) is Err(message) else {
    fail("RTMPS cannot downgrade to plaintext")
  }
  assert_true(message.contains("RTMPS"))
  assert_eq(
    parse_ingest_opts([relay, cert, key, insecure][:]) is Ok(_),
    rtmps_accept is Some(_),
  )
  assert_true(parse_ingest_opts([relay, cert, insecure][:]) is Err(_))
  assert_true(
    parse_ingest_opts([relay, "--rtmp-listen=0.0.0.0:1935"][:]) is Err(_),
  )
}
