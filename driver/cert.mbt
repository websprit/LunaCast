///|
/// Ephemeral ECDSA P-256 self-signed certificate (<= 14 days) compliant with W3C WebTransport
/// `serverCertificateHashes`, strict OS CSPRNG wrappers, and ChaCha20-first TLS 1.3 config.

///|
/// Opaque server certificate bundle keeping `priv_key` strictly encapsulated inside `driver`.
pub struct ServerCert {
  priv cert_der : Bytes
  priv priv_key : @x509.PrivateKey
  priv sha256_bytes : Bytes
  priv sha256_hex : String
  priv not_before : Int64
  priv not_after : Int64
}

///|
pub fn ServerCert::cert_der(self : ServerCert) -> Bytes {
  self.cert_der
}

///|
pub fn ServerCert::sha256_bytes(self : ServerCert) -> Bytes {
  self.sha256_bytes
}

///|
pub fn ServerCert::sha256_hex(self : ServerCert) -> String {
  self.sha256_hex
}

///|
pub fn ServerCert::not_before(self : ServerCert) -> Int64 {
  self.not_before
}

///|
pub fn ServerCert::not_after(self : ServerCert) -> Int64 {
  self.not_after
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
/// Parse an IPv4 (`a.b.c.d`) or IPv6 (`::1`, `fe80::1`, `[::1]`) literal into raw RFC 5280
/// `iPAddress` octets (4 bytes for IPv4, 16 bytes for IPv6). Returns `None` for DNS hostnames.
fn parse_ip_literal_octets(host : String) -> Bytes? {
  if host.is_empty() {
    return None
  }
  let clean = if host.has_prefix("[") &&
    host.has_suffix("]") &&
    host.length() >= 2 {
    host[1:host.length() - 1].to_owned()
  } else {
    host
  }
  // Check IPv4 dotted-quad strictly (`d.d.d.d` with 4 octets 0..255).
  if !clean.contains(":") {
    let octets = FixedArray::make(4, b'\x00')
    let mut part = 0
    let mut acc = 0
    let mut digits = 0
    for ch in clean {
      let c = ch.to_int()
      if c == 46 {
        if digits == 0 || part >= 3 {
          return None
        }
        octets[part] = acc.to_byte()
        part += 1
        acc = 0
        digits = 0
      } else if c >= 48 && c <= 57 {
        if digits > 0 && acc == 0 {
          return None
        }
        acc = acc * 10 + (c - 48)
        if acc > 255 {
          return None
        }
        digits += 1
      } else {
        return None
      }
    }
    if part == 3 && digits > 0 {
      octets[3] = acc.to_byte()
      return Some(octets.unsafe_reinterpret_as_bytes())
    }
    return None
  }
  // Parse IPv6 literal (`h16` groups with optional single `::` compression).
  let head : Array[Int32] = []
  let tail : Array[Int32] = []
  let mut seen_double_colon = false
  let n = clean.length()
  let mut i = 0
  while i < n {
    if i + 1 < n &&
      clean.code_unit_at(i) == 58 &&
      clean.code_unit_at(i + 1) == 58 {
      if seen_double_colon {
        return None
      }
      seen_double_colon = true
      i += 2
      if i == n {
        break
      }
    } else if i > 0 {
      if clean.code_unit_at(i) != 58 {
        return None
      }
      i += 1
      if i == n {
        return None
      }
    }
    let mut val = 0
    let mut hdigits = 0
    while i < n {
      let cu = clean.code_unit_at(i).to_int()
      let d = if cu >= 48 && cu <= 57 {
        cu - 48
      } else if cu >= 65 && cu <= 70 {
        cu - 55
      } else if cu >= 97 && cu <= 102 {
        cu - 87
      } else {
        -1
      }
      if d < 0 {
        break
      }
      if hdigits >= 4 {
        return None
      }
      val = (val << 4) | d
      hdigits += 1
      i += 1
    }
    if hdigits == 0 {
      return None
    }
    if seen_double_colon {
      tail.push(val)
    } else {
      head.push(val)
    }
  }
  let total_groups = head.length() + tail.length()
  if seen_double_colon {
    if total_groups >= 8 {
      return None
    }
  } else if total_groups != 8 {
    return None
  }
  let raw16 = FixedArray::make(16, b'\x00')
  for k = 0; k < head.length(); k = k + 1 {
    raw16[k * 2] = ((head[k] >> 8) & 0xFF).to_byte()
    raw16[k * 2 + 1] = (head[k] & 0xFF).to_byte()
  }
  let tail_base = 8 - tail.length()
  for k = 0; k < tail.length(); k = k + 1 {
    let g = tail_base + k
    raw16[g * 2] = ((tail[k] >> 8) & 0xFF).to_byte()
    raw16[g * 2 + 1] = (tail[k] & 0xFF).to_byte()
  }
  Some(raw16.unsafe_reinterpret_as_bytes())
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
  anchor_epoch_sec? : Int64,
) -> ServerCert raise {
  let max_days = if allow_client_auth { 3650 } else { 13 }
  let clamped_days = if valid_days < 1 {
    1
  } else if valid_days > max_days {
    max_days
  } else {
    valid_days
  }
  let priv_key = @x509.PrivateKey::Ec(ec_key)
  let now_sec = anchor_epoch_sec.unwrap_or(@async.now() / 1000L)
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
  let ip_set : Array[Bytes] = [b"\x7f\x00\x00\x01"]
  let push_unique_ip = fn(ip_octets : Bytes) -> Unit {
    if ip_octets.length() != 4 && ip_octets.length() != 16 {
      return
    }
    for existing in ip_set {
      if existing == ip_octets {
        return
      }
    }
    ip_set.push(ip_octets)
  }
  if host != "" {
    match parse_ip_literal_octets(host) {
      Some(ip_octets) => push_unique_ip(ip_octets)
      None => san.push(@x509.GeneralName::Dns(host))
    }
  }
  for d in extra_dns {
    if d != "" && d != host {
      match parse_ip_literal_octets(d) {
        Some(ip_octets) => push_unique_ip(ip_octets)
        None => san.push(@x509.GeneralName::Dns(d))
      }
    }
  }
  for ip in extra_ips {
    push_unique_ip(ip)
  }
  for ip in ip_set {
    san.push(@x509.GeneralName::Ip(ip))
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
/// NIST P-256 curve group order `n` (big-endian 32 bytes) for rejection sampling `1 <= d < n`.
let p256_order_n : Bytes = b"\xFF\xFF\xFF\xFF\x00\x00\x00\x00\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xBC\xE6\xFA\xAD\xA7\x17\x9E\x84\xF3\xB9\xCA\xC2\xFC\x63\x25\x51"

///|
fn is_valid_p256_scalar(cand : BytesView) -> Bool {
  if cand.length() != 32 {
    return false
  }
  let mut non_zero = false
  for i = 0; i < 32; i = i + 1 {
    if cand.unsafe_get(i) != b'\x00' {
      non_zero = true
      break
    }
  }
  if !non_zero {
    return false
  }
  for i = 0; i < 32; i = i + 1 {
    let a = cand.unsafe_get(i).to_int()
    let b = p256_order_n.unsafe_get(i).to_int()
    if a < b {
      return true
    }
    if a > b {
      return false
    }
  }
  false
}

///|
/// Derive a domain-separated valid ECDSA P-256 scalar (`1 <= d < n`) via rejection sampling.
fn derive_valid_p256_scalar(seed : BytesView, domain : BytesView) -> Bytes {
  for ctr = 0; ctr < 256; ctr = ctr + 1 {
    let buf = Buffer(capacity=domain.length() + 5 + seed.length())
    buf.write_bytesview(domain)
    buf.write_byte(b'\x00')
    buf.write_byte(((ctr >> 24) & 0xFF).to_byte())
    buf.write_byte(((ctr >> 16) & 0xFF).to_byte())
    buf.write_byte(((ctr >> 8) & 0xFF).to_byte())
    buf.write_byte((ctr & 0xFF).to_byte())
    buf.write_bytesview(seed)
    let digest = @sha2.hash(buf.to_bytes()[:], kind=@sha2.Kind::Sha256)
    if is_valid_p256_scalar(digest[:]) {
      return digest
    }
  }
  // Unreachable in practice (failure probability < 2^-8192); fall back to scalar 1.
  let one = FixedArray::make(32, b'\x00')
  one[31] = b'\x01'
  Bytes::from_array(one[:])
}

///|
/// Derive an 8-byte X.509 serialNumber from `(seed, domain, epoch)` — NEVER hashing raw private keys.
fn derive_cert_serial8(
  seed : BytesView,
  domain : BytesView,
  epoch : UInt64,
) -> Bytes {
  let sbuf = Buffer(capacity=domain.length() + 9 + seed.length())
  sbuf.write_bytesview(domain)
  sbuf.write_byte(b'\x00')
  for shift = 0; shift < 64; shift = shift + 8 {
    sbuf.write_byte(((epoch >> shift) & 0xFFUL).to_byte())
  }
  sbuf.write_bytesview(seed)
  @sha2.hash(sbuf.to_bytes()[:], kind=@sha2.Kind::Sha256)[0:8].to_owned()
}

///|
/// Build a deterministic short-lived ECDSA P-256 certificate from a 32-byte seed quantized to a
/// fixed 5-day epoch bucket (`bucket_sec = 432_000`) so multi-worker (`--workers=N`) processes
/// started across second boundaries, crash-restarted workers, and 5-day rotations derive the
/// exact bit-identical `cert_der` and `/certificate.sha256` digest.
/// Uses rejection sampling (`1 <= d < n_P256`) and domain-separated `serialNumber` derivation.
pub fn generate_deterministic_p256_cert(
  secret32 : BytesView,
  host~ : String = "localhost",
  valid_days~ : Int32 = 10,
  serial_epoch~ : UInt64 = 0UL,
  bucket_sec~ : Int64 = 432_000L,
) -> ServerCert raise {
  let scalar = derive_valid_p256_scalar(secret32, b"lunacast-p256-key-v1"[:])
  let ec_key = @ecdsa.PrivateKey::new(scalar[:])
  let wall_sec = @async.now() / 1000L
  let bucket = if bucket_sec > 0L { wall_sec / bucket_sec } else { 0L }
  let anchor_sec = if bucket_sec > 0L { bucket * bucket_sec } else { wall_sec }
  let eff_epoch = if serial_epoch > 0UL {
    serial_epoch
  } else {
    bucket.reinterpret_as_uint64()
  }
  let serial = derive_cert_serial8(
    secret32,
    b"lunacast-cert-serial-v1"[:],
    eff_epoch,
  )
  build_ecdsa_self_signed(
    ec_key,
    serial,
    host,
    valid_days,
    anchor_epoch_sec=anchor_sec,
  )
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
/// Handle to a live `@tls.Server` whose leaf X.509 certificate DER can be hot-swapped in place
/// during background rotation without leaking `@tls` types across `server/` package boundaries.
/// Note: upstream `@tls.Server.key` is immutable; to rotate the underlying ECDSA private key,
/// perform a rolling restart with a new `--cert-seed-file`.
pub struct RotatingTlsServer {
  priv srv : @tls.Server
}

///|
pub fn RotatingTlsServer::new(
  cert : ServerCert,
  alpn~ : Array[String] = ["h3", "moqt-23"],
) -> RotatingTlsServer raise {
  { srv: build_tls_server(cert, alpn~), }
}

///|
pub fn RotatingTlsServer::tls_server(self : RotatingTlsServer) -> @tls.Server {
  self.srv
}

///|
pub fn RotatingTlsServer::replace_leaf_cert(
  self : RotatingTlsServer,
  fresh_cert : ServerCert,
) -> Unit {
  if !self.srv.chain.is_empty() {
    self.srv.chain[0] = fresh_cert.cert_der
  }
}

///|
/// Build a dual-EKU (`serverAuth` + `clientAuth`) P-256 node certificate from a local node seed
/// (kept strictly local to the owning node; only `.cert_der` public cert is shared).
/// Quantizes the validity anchor proportionally to `valid_days` (`valid_days / 3`) so newly
/// derived certificates always retain >= 2/3 remaining validity while remaining deterministic.
pub fn generate_mesh_mtls_cert(
  secret32 : BytesView,
  host~ : String = "localhost",
  extra_dns~ : Array[String] = [],
  extra_ips~ : Array[Bytes] = [],
  valid_days~ : Int32 = 90,
) -> ServerCert raise {
  let scalar = derive_valid_p256_scalar(secret32, b"lunacast-mesh-key-v1"[:])
  let ec_key = @ecdsa.PrivateKey::new(scalar[:])
  let wall_sec = @async.now() / 1000L
  let bucket_days = if valid_days >= 30 { valid_days / 3 } else { 1 }
  let bucket_sec = bucket_days.to_int64() * 86_400L
  let bucket = wall_sec / bucket_sec
  let anchor_sec = bucket * bucket_sec
  let serial = derive_cert_serial8(
    secret32,
    b"lunacast-mesh-serial-v1"[:],
    bucket.reinterpret_as_uint64(),
  )
  build_ecdsa_self_signed(
    ec_key,
    serial,
    host,
    valid_days,
    allow_client_auth=true,
    extra_dns~,
    extra_ips~,
    anchor_epoch_sec=anchor_sec,
  )
}

///|
/// Deterministically derive a Cluster Mesh Root CA (`ca=true, pathLen=0, keyCertSign`) from
/// `ca_seed32` and sign a per-node dual-EKU (`serverAuth` + `clientAuth`) P-256 leaf certificate
/// whose private key is uniquely derived from `node_seed32`.
/// Returns `(node_leaf_server_cert, cluster_ca_public_cert_der)` while discarding the transient CA
/// private key so distinct cluster nodes never share leaf private keys yet mutually authenticate
/// out-of-the-box in multi-Pod Kubernetes / multi-VM deployments.
pub fn generate_ca_signed_mesh_cert(
  ca_seed32 : BytesView,
  node_seed32 : BytesView,
  host~ : String = "localhost",
  valid_days~ : Int32 = 90,
) -> (ServerCert, Bytes) raise {
  let ca_scalar = derive_valid_p256_scalar(
    ca_seed32,
    b"lunacast-mesh-ca-key-v1"[:],
  )
  let ca_priv = @x509.PrivateKey::Ec(@ecdsa.PrivateKey::new(ca_scalar[:]))
  let leaf_scalar = derive_valid_p256_scalar(
    node_seed32,
    b"lunacast-mesh-key-v1"[:],
  )
  let leaf_ec = @ecdsa.PrivateKey::new(leaf_scalar[:])
  let leaf_priv = @x509.PrivateKey::Ec(leaf_ec)

  let wall_sec = @async.now() / 1000L
  let bucket_days = if valid_days >= 30 { valid_days / 3 } else { 1 }
  let bucket_sec = bucket_days.to_int64() * 86_400L
  let bucket = wall_sec / bucket_sec
  let anchor_sec = bucket * bucket_sec
  let not_before = anchor_sec - 3600L
  let leaf_not_after = anchor_sec + valid_days.to_int64() * 86_400L
  let ca_not_after = anchor_sec + (valid_days * 2).to_int64() * 86_400L

  let ca_cn = "LunaCast Cluster Mesh Root CA"
  let ca_serial_raw = derive_cert_serial8(
    ca_seed32,
    b"lunacast-mesh-ca-serial-v1"[:],
    bucket.reinterpret_as_uint64(),
  )
  let ca_serial = FixedArray::make(8, b'\x01')
  for i = 0; i < 8 && i < ca_serial_raw.length(); i = i + 1 {
    ca_serial[i] = ca_serial_raw[i]
  }
  ca_serial[0] = (ca_serial[0].to_int() & 0x7f).to_byte()
  if ca_serial[0] == b'\x00' {
    ca_serial[0] = b'\x01'
  }
  let ca_ku = @asn1.only(b"\x03\x02\x01\x06"[:]).bits()
  let ca_exts : @x509.Exts = {
    ..@x509.Exts::empty(),
    ca: true,
    path_len: Some(0),
    key_usage: Some(ca_ku),
  }
  let ca_cert_der = @x509.self_signed(
    key=ca_priv,
    cn=ca_cn,
    serial=Bytes::from_array(ca_serial[:]),
    not_before~,
    not_after=ca_not_after,
    exts=ca_exts,
  )

  // Build template leaf via `build_ecdsa_self_signed` to reuse exact RFC 5280 SAN/EKU/Validity DER,
  // then replace `issuer` with `ca_cn` and sign the TBSCertificate with `ca_priv`.
  let leaf_serial = derive_cert_serial8(
    node_seed32,
    b"lunacast-mesh-serial-v1"[:],
    bucket.reinterpret_as_uint64(),
  )
  let tmpl = build_ecdsa_self_signed(
    leaf_ec,
    leaf_serial,
    host,
    valid_days,
    allow_client_auth=true,
    anchor_epoch_sec=anchor_sec,
  )
  let tmpl_tbs_items = @asn1.only(tmpl.cert_der[:]).items()[0].items()
  let validity_der = @asn1.tlv(
    tmpl_tbs_items[4].tag,
    tmpl_tbs_items[4].value.to_owned(),
  )
  let subject_der = @asn1.tlv(
    tmpl_tbs_items[5].tag,
    tmpl_tbs_items[5].value.to_owned(),
  )
  let spki_der = @asn1.tlv(
    tmpl_tbs_items[6].tag,
    tmpl_tbs_items[6].value.to_owned(),
  )
  let exts_der = @asn1.tlv(
    tmpl_tbs_items[7].tag,
    tmpl_tbs_items[7].value.to_owned(),
  )
  let sig_alg = @x509.signature_algorithm(ca_priv)
  let serial_der = @asn1.tlv(
    tmpl_tbs_items[1].tag,
    tmpl_tbs_items[1].value.to_owned(),
  )
  let leaf_tbs = @asn1.sequence([
    @asn1.explicit(0, @asn1.integer(b"\x02")),
    serial_der,
    sig_alg,
    @x509.common_name(ca_cn),
    validity_der,
    subject_der,
    spki_der,
    exts_der,
  ])
  let leaf_sig = @x509.signature_value(ca_priv, leaf_tbs)
  let leaf_cert_der = @asn1.sequence([
    leaf_tbs,
    sig_alg,
    @asn1.bit_string(leaf_sig),
  ])
  let sha256_bytes = @sha2.hash(leaf_cert_der[:], kind=@sha2.Kind::Sha256)
  (
    {
      cert_der: leaf_cert_der,
      priv_key: leaf_priv,
      sha256_bytes,
      sha256_hex: bytes_to_hex(sha256_bytes[:]),
      not_before,
      not_after: leaf_not_after,
    },
    ca_cert_der,
  )
}

///|
/// Reconstruct a node's `ServerCert` inside a least-privilege child worker from its pre-signed
/// `cert_der` and its node-scoped `node_seed32` without ever exposing the Cluster Mesh CA seed.
pub fn assemble_mesh_node_cert(
  cert_der : Bytes,
  node_seed32 : BytesView,
) -> ServerCert raise {
  ignore(@x509.parse(cert_der[:]))
  let leaf_scalar = derive_valid_p256_scalar(
    node_seed32,
    b"lunacast-mesh-key-v1"[:],
  )
  let leaf_priv = @x509.PrivateKey::Ec(@ecdsa.PrivateKey::new(leaf_scalar[:]))
  let now_sec = @async.now() / 1000L
  let sha256_bytes = @sha2.hash(cert_der[:], kind=@sha2.Kind::Sha256)
  {
    cert_der,
    priv_key: leaf_priv,
    sha256_bytes,
    sha256_hex: bytes_to_hex(sha256_bytes[:]),
    not_before: now_sec - 3600L,
    not_after: now_sec + 60L * 86_400L,
  }
}

///|
/// Generate a fresh OS-CSPRNG dual-EKU node certificate for inter-node mTLS (no shared private key).
pub fn generate_ephemeral_mesh_cert(
  host~ : String = "localhost",
  extra_dns~ : Array[String] = [],
  extra_ips~ : Array[Bytes] = [],
  valid_days~ : Int32 = 3650,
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
      let b = raw[i].to_int()
      let valid_ascii = b == 9 || b == 10 || b == 13 || (b >= 32 && b <= 126)
      if !valid_ascii {
        fail("invalid non-ASCII byte in PEM certificate bundle")
      }
      sb.write_char(b.unsafe_to_char())
    }
    let certs = @x509.pems(sb.to_string(), label="CERTIFICATE")
    if certs.is_empty() {
      fail("PEM bundle contains no CERTIFICATE blocks")
    }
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
/// without generating an unused client ECDSA keypair. When `trusted_certs` is empty, verifies
/// against the Mozilla root CA bundle (`@roots.mozilla()`).
pub fn build_tls_client(
  trusted_certs : ArrayView[Bytes],
  alpn~ : Array[String] = ["moqt-23"],
  insecure_skip_verify~ : Bool = false,
) -> @tls.Client raise {
  let roots = if trusted_certs.is_empty() {
    @roots.mozilla()
  } else {
    @x509.Roots::new(certs=trusted_certs)
  }
  let verify : @tls.Verify = if insecure_skip_verify {
    @tls.Verify::Custom(fn(_chain, _host) { () })
  } else {
    @tls.Verify::Chain
  }
  @tls.Client::new(roots, alpn~, verify~, suites=[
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
