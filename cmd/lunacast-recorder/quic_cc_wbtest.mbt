///|
async test "recorder propagates the default and selected QUIC congestion controller" {
  assert_true(recorder_help().contains("--quic-cc=newreno|bbr"))
  let addr = "--addr=127.0.0.1:4433"
  for
    (args, expected) in [
      ([addr], "newreno"),
      ([addr, "--quic-cc=newreno"], "newreno"),
      ([addr, "--quic-cc=bbr"], "bbr"),
      ([addr, "--quic-cc", "bbr"], "bbr"),
    ] {
    guard parse_rec_opts(args[:]) is Ok(o) else {
      fail("valid QUIC congestion option rejected")
    }
    let cfg = build_rec_client_config(o)
    assert_eq(cfg.quic_cc.name(), expected)
  }
  for bad in ["--quic-cc", "--quic-cc=", "--quic-cc=unknown"] {
    assert_true(parse_rec_opts([addr, bad][:]) is Err(_))
  }
}
