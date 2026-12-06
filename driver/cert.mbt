///|
/// Ephemeral ECDSA P-256 self-signed certificate (<= 14 days) compliant with W3C WebTransport
/// `serverCertificateHashes`, strict OS CSPRNG wrappers, and ChaCha20-first TLS 1.3 config.

///|
pub(all) struct ServerCert {
  cert_der : Bytes
  priv_key : @x509.PrivateKey
  sha256_bytes : Bytes
  sha256_hex : String
  not_before : Int64
  not_after : Int64
}

///|
pub fn bytes_to_hex(data : BytesView) -> String {
  let hex_chars = "0123456789abcdef"
  let sb = StringBuilder(capacity=data.length() * 2)
  for i = 0; i < data.length(); i = i + 1 {
    let b = data[i].to_int()
    sb.write_char(
      hex_chars.code_unit_at((b >> 4) & 0x0f).to_int().unsafe_to_char(),
    )
    sb.write_char(hex_chars.code_unit_at(b & 0x0f).to_int().unsafe_to_char())
  }
  sb.to_string()
}

///|
/// Strict OS CSPRNG byte generator. Raises on entropy source failure (never degrades to a PRNG).
pub fn crypto_rand(n : Int32) -> Bytes raise {
  if n <= 0 {
    return b""
  }
  @moonseed.bytes(n, @system.source)
}

///|
/// Non-raising adapter for `@conn.Endpoint::server(rand=...)` and `@conn.Client::new(...)`.
/// Fails closed (aborts) if the OS CSPRNG fails rather than issuing weak TLS keys or CIDs.
pub fn system_rand(n : Int32) -> Bytes {
  if n <= 0 {
    return b""
  }
  @moonseed.bytes(n, @system.source) catch {
    _ => abort("OS CSPRNG (@system.source) unavailable")
  }
}

///|
/// Generate a fresh 64-bit random `CidSecret` directly from the OS CSPRNG.
pub fn random_cid_secret(
  config_rotation~ : Byte = b'\x00',
) -> @cid.CidSecret raise {
  let raw = crypto_rand(8)
  let mut key = 0UL
  for i = 0; i < 8; i = i + 1 {
    key = (key << 8) | raw[i].to_uint64()
  }
  @cid.CidSecret::new(key, config_rotation~)
}

///|
fn build_ecdsa_self_signed(
  ec_key : @ecdsa.PrivateKey,
  serial_seed : Bytes,
  host : String,
  valid_days : Int32,
  allow_client_auth~ : Bool = false,
  extra_dns~ : Array[String] = [],
  extra_ips~ : Array[Bytes] = [],
) -> ServerCert raise {
  let clamped_days = if valid_days < 1 {
    1
  } else if valid_days > 13 {
    13
  } else {
    valid_days
  }
  let priv_key = @x509.PrivateKey::Ec(ec_key)
  let now_sec = @async.now() / 1000L
  let not_before = now_sec - 3600L
  let not_after = now_sec + clamped_days.to_int64() * 86400L

  // Positive 8-byte ASN.1 INTEGER serial (MSB cleared, non-zero leading byte)
  let serial_arr = FixedArray::make(8, b'\x01')
  for i = 0; i < 8 && i < serial_seed.length(); i = i + 1 {
    serial_arr[i] = serial_seed[i]
  }
  serial_arr[0] = (serial_arr[0].to_int() & 0x7f).to_byte()
  if serial_arr[0] == b'\x00' {
    serial_arr[0] = b'\x01'
  }

  // RFC 5280 §4.2.1.6: dNSName MUST NOT hold an IP literal; IP literals belong in iPAddress.
  let san : Array[@x509.GeneralName] = []
  if host != "" && host != "127.0.0.1" && host != "::1" {
    san.push(@x509.GeneralName::Dns(host))
  }
  for d in extra_dns {
    if d != "" && d != host {
      san.push(@x509.GeneralName::Dns(d))
    }
  }
  san.push(@x509.GeneralName::Ip(b"\x7f\x00\x00\x01"))
  for ip in extra_ips {
    if ip.length() == 4 || ip.length() == 16 {
      san.push(@x509.GeneralName::Ip(ip))
    }
  }

  let eku_list : Array[String] = if allow_client_auth {
    [@x509.eku_server_auth, @x509.eku_client_auth]
  } else {
    [@x509.eku_server_auth]
  }
  let exts : @x509.Exts = { ..@x509.Exts::empty(), san, eku: Some(eku_list), }
  let cn = if host == "" { "localhost" } else { host }
  let cert_der = @x509.self_signed(
    key=priv_key,
    cn~,
    serial=Bytes::from_array(serial_arr[:]),
    not_before~,
    not_after~,
    exts~,
  )
  let sha256_bytes = @sha2.hash(cert_der[:], kind=@sha2.Kind::Sha256)
  {
    cert_der,
    priv_key,
    sha256_bytes,
    sha256_hex: bytes_to_hex(sha256_bytes[:]),
    not_before,
    not_after,
  }
}

///|
/// Generate a short-lived (default 10 days, strictly <= 14 days per W3C WebTransport)
/// ECDSA P-256 self-signed leaf certificate for `host` and `127.0.0.1`.
pub fn generate_ephemeral_cert(
  host~ : String = "localhost",
  valid_days~ : Int32 = 10,
) -> ServerCert raise {
  let ec_key = @ecdsa.PrivateKey::generate(@system.source)
  let serial = crypto_rand(8)
  build_ecdsa_self_signed(ec_key, serial, host, valid_days)
}

///|
/// Build a deterministic short-lived ECDSA P-256 certificate from a 32-byte P-256 scalar
/// (used for multi-process benchmarks where server and client share a known trust anchor).
pub fn generate_deterministic_p256_cert(
  secret32 : BytesView,
  host~ : String = "localhost",
  valid_days~ : Int32 = 10,
) -> ServerCert raise {
  let ec_key = @ecdsa.PrivateKey::new(secret32)
  let serial = @sha2.hash(secret32, kind=@sha2.Kind::Sha256)[0:8].to_owned()
  build_ecdsa_self_signed(ec_key, serial, host, valid_days)
}

///|
/// Build a `@tls.Server` enforcing ChaCha20-Poly1305 first (2.96x faster in pure MoonBit).
pub fn build_tls_server(
  cert : ServerCert,
  alpn~ : Array[String] = ["h3", "moqt-23"],
) -> @tls.Server raise {
  @tls.Server::new([cert.cert_der], cert.priv_key, alpn~, suites=[
    @record.Suite::ChaCha20Poly1305,
    @record.Suite::Aes128Gcm,
    @record.Suite::Aes256Gcm,
  ])
}

///|
/// Build a dual-EKU (`serverAuth` + `clientAuth`) P-256 node certificate from a local private
/// scalar (kept strictly local to the owning node; only `.cert_der` public cert is shared).
pub fn generate_mesh_mtls_cert(
  secret32 : BytesView,
  host~ : String = "localhost",
  extra_dns~ : Array[String] = [],
  extra_ips~ : Array[Bytes] = [],
  valid_days~ : Int32 = 10,
) -> ServerCert raise {
  let ec_key = @ecdsa.PrivateKey::new(secret32)
  let serial = @sha2.hash(secret32, kind=@sha2.Kind::Sha256)[0:8].to_owned()
  build_ecdsa_self_signed(
    ec_key,
    serial,
    host,
    valid_days,
    allow_client_auth=true,
    extra_dns~,
    extra_ips~,
  )
}

///|
/// Generate a fresh OS-CSPRNG dual-EKU node certificate for inter-node mTLS (no shared private key).
pub fn generate_ephemeral_mesh_cert(
  host~ : String = "localhost",
  extra_dns~ : Array[String] = [],
  extra_ips~ : Array[Bytes] = [],
  valid_days~ : Int32 = 10,
) -> ServerCert raise {
  let ec_key = @ecdsa.PrivateKey::generate(@system.source)
  let serial = crypto_rand(8)
  build_ecdsa_self_signed(
    ec_key,
    serial,
    host,
    valid_days,
    allow_client_auth=true,
    extra_dns~,
    extra_ips~,
  )
}

///|
/// Parse one or more X.509 public certificates from PEM (`-----BEGIN CERTIFICATE-----`) or raw DER.
pub fn parse_trusted_certs(raw : BytesView) -> Array[Bytes] raise {
  if raw.length() == 0 {
    return []
  }
  // Check for PEM ASCII header "-----BEGIN "
  let is_pem = raw.length() >= 11 &&
    raw[0] == b'-' &&
    raw[1] == b'-' &&
    raw[2] == b'-' &&
    raw[3] == b'-' &&
    raw[4] == b'-'
  if is_pem {
    let sb = StringBuilder(capacity=raw.length())
    for i = 0; i < raw.length(); i = i + 1 {
      sb.write_char(raw[i].to_int().unsafe_to_char())
    }
    let certs = @x509.pems(sb.to_string(), label="CERTIFICATE")
    for c in certs {
      ignore(@x509.parse(c[:]))
    }
    certs
  } else {
    let der = raw.to_owned()
    ignore(@x509.parse(der[:]))
    [der]
  }
}

///|
/// Build a standard one-way `@tls.Client` verifying server certificates against `trusted_certs`
/// without generating an unused client ECDSA keypair.
pub fn build_tls_client(
  trusted_certs : ArrayView[Bytes],
  alpn~ : Array[String] = ["moqt-23"],
) -> @tls.Client raise {
  let roots = @x509.Roots::new(certs=trusted_certs)
  @tls.Client::new(roots, alpn~, suites=[
    @record.Suite::ChaCha20Poly1305,
    @record.Suite::Aes128Gcm,
    @record.Suite::Aes256Gcm,
  ])
}

///|
/// Build a mutual-TLS (`Ask::Required`) `@tls.Server` verifying client certificates against
/// `trusted_peer_certs` with ChaCha20-Poly1305 prioritized first.
pub fn build_mtls_server(
  cert : ServerCert,
  trusted_peer_certs : ArrayView[Bytes],
  alpn~ : Array[String] = ["moqt-23"],
) -> @tls.Server raise {
  let roots = @x509.Roots::new(certs=trusted_peer_certs)
  let client_auth = @tls.ClientAuth::new(mode=Required, roots~)
  @tls.Server::new([cert.cert_der], cert.priv_key, alpn~, client_auth~, suites=[
    @record.Suite::ChaCha20Poly1305,
    @record.Suite::Aes128Gcm,
    @record.Suite::Aes256Gcm,
  ])
}

///|
/// Build a mutual-TLS `@tls.Client` presenting `cert` and verifying server certificates against
/// `trusted_peer_certs` with ChaCha20-Poly1305 prioritized first.
pub fn build_mtls_client(
  cert : ServerCert,
  trusted_peer_certs : ArrayView[Bytes],
  alpn~ : Array[String] = ["moqt-23"],
) -> @tls.Client raise {
  let roots = @x509.Roots::new(certs=trusted_peer_certs)
  @tls.Client::new(roots, alpn~, cert=[cert.cert_der], cert_key=cert.priv_key, suites=[
    @record.Suite::ChaCha20Poly1305,
    @record.Suite::Aes128Gcm,
    @record.Suite::Aes256Gcm,
  ])
}
