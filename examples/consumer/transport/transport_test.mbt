///|
test "configure a verifying QUIC client and the default server" {
  let cc = @driver.QuicCongestion::parse("bbr")
  let config = @client.MoqtClientConfig::new("127.0.0.1:4433", quic_cc=cc)
  assert_eq(config.quic_cc.name(), "bbr")
  assert_false(config.insecure_dev_cert)
  ignore(cc.to_moonquic())
  ignore(@server.LunaCastConfig::default())
}
