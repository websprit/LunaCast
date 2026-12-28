///|
pub using @driver {type QuicCongestion}

///|
#derive(Eq, Debug)
pub(all) struct MoqtClientConfig {
  endpoint : String
  server_name : String
  trusted_cert_ders : Array[Bytes]
  insecure_dev_cert : Bool
  auth_jwt : Bytes
  high_throughput : Bool
  quic_cc : QuicCongestion
  implementation : Bytes
}

///|
pub fn MoqtClientConfig::new(
  endpoint : String,
  server_name~ : String = "",
  trusted_cert_ders~ : Array[Bytes] = [],
  insecure_dev_cert~ : Bool = false,
  auth_jwt~ : Bytes = b"",
  high_throughput~ : Bool = false,
  quic_cc~ : QuicCongestion = NewReno,
  implementation~ : Bytes = b"lunacast-client/0.2.13",
) -> MoqtClientConfig {
  {
    endpoint,
    server_name,
    trusted_cert_ders,
    insecure_dev_cert,
    auth_jwt,
    high_throughput,
    quic_cc,
    implementation,
  }
}

///|
/// The controller installed on the local QUIC sender.
pub fn MoqtClient::quic_cc(self : MoqtClient) -> QuicCongestion {
  match self.quic.sender.congestion {
    NewReno => NewReno
    Bbr => Bbr
  }
}
