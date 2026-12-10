///|
/// Seam 5 (`ClusterDirectory`) core domain models, anti-loop invariants, HRW Rendezvous Hashing,
/// RFC 4648 Base64 codec, and authenticated binary wire codec for cluster state exchange.

///|
pub let default_max_hops : Byte = b'\x04'

///|
pub let default_lease_ttl_ms : UInt64 = 10_000UL

///|
pub let default_max_nodes : Int32 = 1024

///|
pub let default_max_routes : Int32 = 16_384

///|
pub let default_route_link_cost : UInt32 = 100U

///|
let max_hop_path_len : Int32 = 16

///|
let record_magic_node_v1 : UInt16 = 0x4C4E // "LN"

///|
let record_magic_node_v2 : UInt16 = 0x4C4F // "LO"

///|
let record_magic_route_v1 : UInt16 = 0x4C52 // "LR"

///|
let record_magic_route_v2 : UInt16 = 0x4C53 // "LS"

///|
let max_uri_bytes : Int32 = 1024

///|
#derive(Eq, Debug)
pub(all) suberror ClusterError {
  InvalidConfig(String)
  CapacityExceeded(String)
  WireMalformed(String)
  AuthFailed(String)
  IoFailure(String)
}

///|
#derive(Eq, Debug)
pub(all) enum NodeStatus {
  Healthy
  Draining
  Dead
}

///|
pub fn NodeStatus::to_byte(self : NodeStatus) -> Byte {
  match self {
    Healthy => b'\x01'
    Draining => b'\x02'
    Dead => b'\x03'
  }
}

///|
pub fn NodeStatus::from_byte(b : Byte) -> NodeStatus? {
  match b {
    b'\x01' => Some(Healthy)
    b'\x02' => Some(Draining)
    b'\x03' => Some(Dead)
    _ => None
  }
}

///|
/// Cluster-wide node descriptor advertising both client-facing ingress (`public_uri`, used in
/// `GOAWAY(new_session_uri)`) and inter-node Raw QUIC mTLS mesh endpoint (`mesh_addr`).
#derive(Eq, Debug)
pub(all) struct NodeRecord {
  node_id : UInt16
  public_uri : String
  mesh_addr : String
  worker_count : Byte
  status : NodeStatus
  revision : UInt64
  lease_until_ms : UInt64
  /// Monotonic process startup generation (`0UL` for legacy v1 records) fencing zombie writers.
  node_epoch : UInt64
}

///|
/// Origin announcement for an active MOQT namespace prefix published on `origin_node`.
#derive(Eq, Debug)
pub(all) struct RouteOrigin {
  namespace_prefix : @wire.TrackNamespace
  origin_node : UInt16
  hop_count : Byte
  revision : UInt64
  lease_until_ms : UInt64
  /// Explicit loop-prevention hop path (`[origin_node, ...]`, max 16 hops).
  hop_path : Array[UInt16]
  /// Cumulative routing cost (default `+100` per intra-region hop).
  route_cost : UInt32
  /// Startup epoch of `origin_node` (`0UL` for legacy v1 records) fencing stale zombie routes.
  origin_epoch : UInt64
}

///|
/// Compact incremental change pushed from Worker 0's control coroutine to sibling workers.
#derive(Eq, Debug)
pub(all) enum ClusterDelta {
  NodeChanged(NodeRecord)
  NodeExpired(UInt16)
  RoutePublished(RouteOrigin)
  RouteWithdrawn(
    namespace_prefix~ : @wire.TrackNamespace,
    origin_node~ : UInt16,
  )
  SubjectRevoked(SubjectRevocation)
  TrackMuteChanged(TrackMuteRecord)
}

///|
/// Constant-time byte comparison mitigating timing and length side channels on secrets & MAC tags.
/// Compares fixed-length SHA-256 digests so mismatched lengths do not early-return on length alone.
pub fn ct_bytes_eq(a : BytesView, b : BytesView) -> Bool {
  let da = @sha2.hash(a, kind=Sha256)
  let db = @sha2.hash(b, kind=Sha256)
  let mut diff : UInt32 = (a.length() ^ b.length()).reinterpret_as_uint()
  for i = 0; i < 32; i = i + 1 {
    diff = diff | (da.unsafe_get(i).to_uint() ^ db.unsafe_get(i).to_uint())
  }
  diff == 0U
}

///|
/// Compute 32-byte `HMAC-SHA256(key, data)`.
pub fn hmac_sha256(key : BytesView, data : BytesView) -> Bytes {
  @hmac.mac(key, data, fn() { @sha2.Hasher::new(kind=Sha256) })
}

///|
/// Derive a 32-byte domain-separated subkey using `HMAC-SHA256(master, domain)`.
pub fn derive_subkey(master : BytesView, domain : BytesView) -> Bytes {
  hmac_sha256(master, domain)
}

///|
fn splitmix64(x0 : UInt64) -> UInt64 {
  let mut z = x0 + 0x9E37_79B9_7F4A_7C15UL
  z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL
  z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL
  z ^ (z >> 31)
}

///|
fn hash_bytes64(seed : UInt64, v : BytesView) -> UInt64 {
  let mut h = seed ^ 0xCBF2_9CE4_8422_2325UL
  for i = 0; i < v.length(); i = i + 1 {
    h = (h ^ v.unsafe_get(i).to_uint64()) * 0x0000_0100_0000_01B3UL
  }
  splitmix64(h)
}

///|
/// Compute a deterministic 64-bit hash of a `TrackNamespace`.
pub fn hash_namespace(ns : @wire.TrackNamespace) -> UInt64 {
  let mut h = 0x517C_C1B7_2722_0A95UL
  for i = 0; i < ns.parts.length(); i = i + 1 {
    h = hash_bytes64(h, ns.parts[i][:])
    h = splitmix64(h ^ 0xFFUL)
  }
  h
}

///|
/// Compute a deterministic 64-bit hash of a `FullTrackName`.
pub fn hash_full_track(track : @wire.FullTrackName) -> UInt64 {
  let h0 = hash_namespace(track.track_ns)
  hash_bytes64(h0, track.name[:])
}

///|
/// Select the single rendezvous worker (`0 .. worker_count - 1`) responsible for pulling `track`
/// across nodes via Highest Random Weight (HRW) Rendezvous Hashing (§4.1.4).
pub fn select_rendezvous_worker(
  track : @wire.FullTrackName,
  worker_count : Byte,
) -> Byte {
  let n = worker_count.to_int()
  if n <= 1 {
    return b'\x00'
  }
  let base = hash_full_track(track)
  let mut best_slot = 0
  let mut best_score = 0UL
  for w = 0; w < n; w = w + 1 {
    let score = splitmix64(base ^ (w.to_uint64() * 0x9E37_79B9_7F4A_7C15UL))
    if w == 0 || score > best_score {
      best_score = score
      best_slot = w
    }
  }
  best_slot.to_byte()
}

///|
/// Pick a healthy replacement node's `public_uri` via HRW Rendezvous Hashing when `draining_node`
/// initiates `GOAWAY` graceful drain (§7.2), spreading migrating clients evenly across survivors.
pub fn select_migration_target(
  nodes : ArrayView[NodeRecord],
  draining_node : UInt16,
  session_seed : UInt64,
  now_ms : UInt64,
) -> String? {
  let mut best_uri : String? = None
  let mut best_score = 0UL
  for i = 0; i < nodes.length(); i = i + 1 {
    let nd = nodes[i]
    if nd.node_id == draining_node ||
      nd.status != Healthy ||
      nd.public_uri.is_empty() ||
      (nd.lease_until_ms > 0UL && nd.lease_until_ms <= now_ms) {
      continue
    }
    let score = splitmix64(session_seed ^ nd.node_id.to_uint64())
    if best_uri is None || score > best_score {
      best_score = score
      best_uri = Some(nd.public_uri)
    }
  }
  best_uri
}

///|
/// Enforce inter-node loop prevention (`OriginNodeId != local_node` and `hop_count < max_hops`).
pub fn can_accept_cascade_route(
  local_node : UInt16,
  origin_node : UInt16,
  hop_count : Byte,
  max_hops~ : Byte = default_max_hops,
) -> Bool {
  if origin_node == 0 || origin_node == local_node {
    return false
  }
  hop_count.to_int() < max_hops.to_int()
}

///|
/// Check whether `prefix` is a tuple-level prefix of `target_ns`.
pub fn namespace_is_prefix(
  prefix : @wire.TrackNamespace,
  target_ns : @wire.TrackNamespace,
) -> Bool {
  if prefix.parts.length() > target_ns.parts.length() {
    return false
  }
  for i = 0; i < prefix.parts.length(); i = i + 1 {
    if prefix.parts[i] != target_ns.parts[i] {
      return false
    }
  }
  true
}

// ---------------------------------------------------------------------------
// Standard RFC 4648 Base64 codec (used by etcd v3 HTTP JSON gRPC-Gateway)
// ---------------------------------------------------------------------------

///|
let b64_alphabet : Bytes = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

///|
pub fn base64_encode(src : BytesView) -> String {
  let n = src.length()
  if n == 0 {
    return ""
  }
  let sb = StringBuilder::StringBuilder(capacity=(n + 2) / 3 * 4)
  let mut i = 0
  while i + 3 <= n {
    let b0 = src.unsafe_get(i).to_int()
    let b1 = src.unsafe_get(i + 1).to_int()
    let b2 = src.unsafe_get(i + 2).to_int()
    let triple = (b0 << 16) | (b1 << 8) | b2
    sb.write_char(
      b64_alphabet.unsafe_get((triple >> 18) & 0x3F).to_int().unsafe_to_char(),
    )
    sb.write_char(
      b64_alphabet.unsafe_get((triple >> 12) & 0x3F).to_int().unsafe_to_char(),
    )
    sb.write_char(
      b64_alphabet.unsafe_get((triple >> 6) & 0x3F).to_int().unsafe_to_char(),
    )
    sb.write_char(
      b64_alphabet.unsafe_get(triple & 0x3F).to_int().unsafe_to_char(),
    )
    i += 3
  }
  let rem = n - i
  if rem == 1 {
    let b0 = src.unsafe_get(i).to_int()
    sb.write_char(
      b64_alphabet.unsafe_get((b0 >> 2) & 0x3F).to_int().unsafe_to_char(),
    )
    sb.write_char(
      b64_alphabet.unsafe_get((b0 & 0x03) << 4).to_int().unsafe_to_char(),
    )
    sb.write_char('=')
    sb.write_char('=')
  } else if rem == 2 {
    let b0 = src.unsafe_get(i).to_int()
    let b1 = src.unsafe_get(i + 1).to_int()
    let pair = (b0 << 8) | b1
    sb.write_char(
      b64_alphabet.unsafe_get((pair >> 10) & 0x3F).to_int().unsafe_to_char(),
    )
    sb.write_char(
      b64_alphabet.unsafe_get((pair >> 4) & 0x3F).to_int().unsafe_to_char(),
    )
    sb.write_char(
      b64_alphabet.unsafe_get((pair & 0x0F) << 2).to_int().unsafe_to_char(),
    )
    sb.write_char('=')
  }
  sb.to_string()
}

///|
fn b64_val(c : Int32) -> Int32 {
  if c >= 65 && c <= 90 {
    c - 65
  } else if c >= 97 && c <= 122 {
    c - 71
  } else if c >= 48 && c <= 57 {
    c + 4
  } else if c == 43 {
    62
  } else if c == 47 {
    63
  } else {
    -1
  }
}

///|
pub fn base64_decode(s : StringView) -> Bytes raise ClusterError {
  if s.length() == 0 {
    return b""
  }
  let clean : Array[Int32] = Array(capacity=s.length())
  for ch in s {
    let code = ch.to_int()
    if code == 32 || code == 10 || code == 13 || code == 9 {
      continue
    }
    clean.push(code)
  }
  let n = clean.length()
  if n == 0 {
    return b""
  }
  if n % 4 != 0 {
    raise WireMalformed("base64 length is not a multiple of 4")
  }
  let buf = Buffer(capacity=n / 4 * 3)
  let mut i = 0
  while i < n {
    let c0 = clean[i]
    let c1 = clean[i + 1]
    let c2 = clean[i + 2]
    let c3 = clean[i + 3]
    let v0 = b64_val(c0)
    let v1 = b64_val(c1)
    if v0 < 0 || v1 < 0 {
      raise WireMalformed("invalid base64 character")
    }
    if c2 == 61 {
      if c3 != 61 || i + 4 != n {
        raise WireMalformed("invalid base64 '=' padding")
      }
      buf.write_byte(((v0 << 2) | (v1 >> 4)).to_byte())
    } else if c3 == 61 {
      if i + 4 != n {
        raise WireMalformed("invalid base64 '=' padding")
      }
      let v2 = b64_val(c2)
      if v2 < 0 {
        raise WireMalformed("invalid base64 character")
      }
      buf.write_byte(((v0 << 2) | (v1 >> 4)).to_byte())
      buf.write_byte((((v1 & 0x0F) << 4) | (v2 >> 2)).to_byte())
    } else {
      let v2 = b64_val(c2)
      let v3 = b64_val(c3)
      if v2 < 0 || v3 < 0 {
        raise WireMalformed("invalid base64 character")
      }
      buf.write_byte(((v0 << 2) | (v1 >> 4)).to_byte())
      buf.write_byte((((v1 & 0x0F) << 4) | (v2 >> 2)).to_byte())
      buf.write_byte((((v2 & 0x03) << 6) | v3).to_byte())
    }
    i += 4
  }
  buf.to_bytes()
}

// ---------------------------------------------------------------------------
// Compact binary serialization for NodeRecord and RouteOrigin
// ---------------------------------------------------------------------------

///|
fn write_u16_be(buf : Buffer, v : UInt16) -> Unit {
  let u = v.to_uint()
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte((u & 0xFFU).to_byte())
}

///|
fn write_u64_be(buf : Buffer, v : UInt64) -> Unit {
  for shift = 56; shift >= 0; shift = shift - 8 {
    buf.write_byte(((v >> shift) & 0xFFUL).to_byte())
  }
}

///|
fn read_u16_be(v : BytesView, off : Int32) -> UInt16 raise ClusterError {
  if off < 0 || v.length() - off < 2 {
    raise WireMalformed("truncated u16")
  }
  let hi = v.unsafe_get(off).to_uint()
  let lo = v.unsafe_get(off + 1).to_uint()
  ((hi << 8) | lo).to_uint16()
}

///|
fn read_u64_be(v : BytesView, off : Int32) -> UInt64 raise ClusterError {
  if off < 0 || v.length() - off < 8 {
    raise WireMalformed("truncated u64")
  }
  let mut acc = 0UL
  for i = 0; i < 8; i = i + 1 {
    acc = (acc << 8) | v.unsafe_get(off + i).to_uint64()
  }
  acc
}

///|
pub fn string_to_utf8_bytes(s : String) -> Bytes {
  let buf = Buffer(capacity=s.length())
  buf.write_string_utf8(s[:])
  buf.to_bytes()
}

///|
/// Strict RFC 3629 UTF-8 decoder rejecting overlong encodings, UTF-16 surrogates,
/// and code points above `U+10FFFF`.
pub fn decode_utf8_strict(v : BytesView) -> String raise ClusterError {
  let sb = StringBuilder::StringBuilder(capacity=v.length())
  let n = v.length()
  let mut i = 0
  while i < n {
    let b0 = v.unsafe_get(i).to_int()
    if b0 < 0x80 {
      sb.write_char(b0.unsafe_to_char())
      i += 1
    } else if (b0 & 0xE0) == 0xC0 {
      if i + 1 >= n {
        raise WireMalformed("truncated utf-8 sequence")
      }
      let b1 = v.unsafe_get(i + 1).to_int()
      if (b1 & 0xC0) != 0x80 {
        raise WireMalformed("invalid utf-8 continuation")
      }
      let cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F)
      if cp < 0x80 {
        raise WireMalformed("overlong 2-byte utf-8 sequence")
      }
      sb.write_char(cp.unsafe_to_char())
      i += 2
    } else if (b0 & 0xF0) == 0xE0 {
      if i + 2 >= n {
        raise WireMalformed("truncated utf-8 sequence")
      }
      let b1 = v.unsafe_get(i + 1).to_int()
      let b2 = v.unsafe_get(i + 2).to_int()
      if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 {
        raise WireMalformed("invalid utf-8 continuation")
      }
      let cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F)
      if cp < 0x800 {
        raise WireMalformed("overlong 3-byte utf-8 sequence")
      }
      if cp >= 0xD800 && cp <= 0xDFFF {
        raise WireMalformed("utf-8 surrogate code point forbidden")
      }
      sb.write_char(cp.unsafe_to_char())
      i += 3
    } else if (b0 & 0xF8) == 0xF0 {
      if i + 3 >= n {
        raise WireMalformed("truncated utf-8 sequence")
      }
      let b1 = v.unsafe_get(i + 1).to_int()
      let b2 = v.unsafe_get(i + 2).to_int()
      let b3 = v.unsafe_get(i + 3).to_int()
      if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 {
        raise WireMalformed("invalid utf-8 continuation")
      }
      let cp = ((b0 & 0x07) << 18) |
        ((b1 & 0x3F) << 12) |
        ((b2 & 0x3F) << 6) |
        (b3 & 0x3F)
      if cp < 0x10000 || cp > 0x10FFFF {
        raise WireMalformed("invalid 4-byte utf-8 code point")
      }
      sb.write_char(cp.unsafe_to_char())
      i += 4
    } else {
      raise WireMalformed("invalid utf-8 lead byte")
    }
  }
  sb.to_string()
}

///|
/// Validate that a cluster node's advertised `public_uri` (used in `GOAWAY`) is either empty or
/// uses an allowed MOQT/WebTransport scheme (`moqt://` or `https://`) with printable ASCII only.
pub fn is_valid_cluster_public_uri(uri : String) -> Bool {
  if uri.is_empty() {
    return true
  }
  let raw = string_to_utf8_bytes(uri)
  if raw.length() > max_uri_bytes {
    return false
  }
  if !(uri.has_prefix("moqt://") || uri.has_prefix("https://")) {
    return false
  }
  for i = 0; i < raw.length(); i = i + 1 {
    let b = raw.unsafe_get(i).to_int()
    if b <= 0x20 || b >= 0x7F {
      return false
    }
  }
  true
}

///|
/// Seal a binary directory KV record with a 32-byte HMAC-SHA256 integrity envelope (`"LM" || body || mac`)
/// when `auth_secret.length() >= 16`, preventing unauthorized KV tampering / route poisoning.
pub fn seal_directory_value(auth_secret : BytesView, raw : BytesView) -> Bytes {
  if auth_secret.length() < 16 {
    return raw.to_owned()
  }
  let buf = Buffer(capacity=2 + raw.length() + 32)
  buf.write_byte(b'L')
  buf.write_byte(b'M')
  buf.write_bytesview(raw)
  let tag = hmac_sha256(auth_secret, raw)
  buf.write_bytesview(tag[:])
  buf.to_bytes()
}

///|
/// Open and authenticate a directory KV record sealed by `seal_directory_value`.
/// When `auth_secret.length() >= 16`, unsigned or tampered records are strictly rejected (`None`).
pub fn open_directory_value(
  auth_secret : BytesView,
  wire : BytesView,
) -> Bytes? {
  if auth_secret.length() < 16 {
    return Some(wire.to_owned())
  }
  if wire.length() < 34 ||
    wire.unsafe_get(0) != b'L' ||
    wire.unsafe_get(1) != b'M' {
    return None
  }
  let body_end = wire.length() - 32
  let body = wire[2:body_end]
  let rx_tag = wire[body_end:]
  let expected = hmac_sha256(auth_secret, body)
  if !ct_bytes_eq(rx_tag, expected[:]) {
    return None
  }
  Some(body.to_owned())
}

///|
fn write_u32_be(buf : Buffer, v : UInt32) -> Unit {
  buf.write_byte(((v >> 24) & 0xFFU).to_byte())
  buf.write_byte(((v >> 16) & 0xFFU).to_byte())
  buf.write_byte(((v >> 8) & 0xFFU).to_byte())
  buf.write_byte((v & 0xFFU).to_byte())
}

///|
fn read_u32_be(b : BytesView, off : Int32) -> UInt32 raise ClusterError {
  if off + 4 > b.length() {
    raise WireMalformed("unexpected EOF reading u32")
  }
  (b.unsafe_get(off).to_uint() << 24) |
  (b.unsafe_get(off + 1).to_uint() << 16) |
  (b.unsafe_get(off + 2).to_uint() << 8) |
  b.unsafe_get(off + 3).to_uint()
}

///|
pub fn encode_node_record(rec : NodeRecord) -> Bytes raise ClusterError {
  if !is_valid_cluster_public_uri(rec.public_uri) {
    raise InvalidConfig("NodeRecord public_uri must use moqt:// or https://")
  }
  let pub_b = string_to_utf8_bytes(rec.public_uri)
  let mesh_b = string_to_utf8_bytes(rec.mesh_addr)
  if pub_b.length() > max_uri_bytes || mesh_b.length() > max_uri_bytes {
    raise InvalidConfig("node URI or mesh address exceeds 1024 bytes")
  }
  let buf = Buffer(capacity=34 + pub_b.length() + mesh_b.length())
  write_u16_be(buf, record_magic_node_v2)
  write_u16_be(buf, rec.node_id)
  buf.write_byte(rec.worker_count)
  buf.write_byte(rec.status.to_byte())
  write_u64_be(buf, rec.revision)
  write_u64_be(buf, rec.lease_until_ms)
  write_u64_be(buf, rec.node_epoch)
  write_u16_be(buf, pub_b.length().to_uint16())
  buf.write_bytesview(pub_b[:])
  write_u16_be(buf, mesh_b.length().to_uint16())
  buf.write_bytesview(mesh_b[:])
  buf.to_bytes()
}

///|
pub fn decode_node_record(raw : BytesView) -> NodeRecord raise ClusterError {
  if raw.length() < 26 {
    raise WireMalformed("NodeRecord shorter than 26 bytes")
  }
  let magic = read_u16_be(raw, 0)
  let is_v2 = if magic == record_magic_node_v2 {
    true
  } else if magic == record_magic_node_v1 {
    false
  } else {
    raise WireMalformed("NodeRecord magic mismatch")
  }
  if is_v2 && raw.length() < 34 {
    raise WireMalformed("NodeRecord v2 shorter than 34 bytes")
  }
  let node_id = read_u16_be(raw, 2)
  let worker_count = raw.unsafe_get(4)
  guard NodeStatus::from_byte(raw.unsafe_get(5)) is Some(status) else {
    raise WireMalformed("invalid NodeStatus byte")
  }
  let revision = read_u64_be(raw, 6)
  let lease_until_ms = read_u64_be(raw, 14)
  let (node_epoch, pub_len_off) = if is_v2 {
    (read_u64_be(raw, 22), 30)
  } else {
    (0UL, 22)
  }
  let pub_len = read_u16_be(raw, pub_len_off).to_int()
  let pub_off = pub_len_off + 2
  if pub_len > max_uri_bytes || pub_off + pub_len + 2 > raw.length() {
    raise WireMalformed("NodeRecord public_uri length out of bounds")
  }
  let public_uri = decode_utf8_strict(raw[pub_off:pub_off + pub_len])
  if !is_valid_cluster_public_uri(public_uri) {
    raise WireMalformed("NodeRecord public_uri uses forbidden scheme or chars")
  }
  let mesh_off = pub_off + pub_len
  let mesh_len = read_u16_be(raw, mesh_off).to_int()
  if mesh_len > max_uri_bytes || mesh_off + 2 + mesh_len != raw.length() {
    raise WireMalformed("NodeRecord mesh_addr length out of bounds")
  }
  let mesh_addr = decode_utf8_strict(raw[mesh_off + 2:mesh_off + 2 + mesh_len])
  {
    node_id,
    public_uri,
    mesh_addr,
    worker_count,
    status,
    revision,
    lease_until_ms,
    node_epoch,
  }
}

///|
pub fn encode_route_origin(rt : RouteOrigin) -> Bytes raise ClusterError {
  if rt.namespace_prefix.parts.is_empty() ||
    rt.namespace_prefix.parts.length() > 32 {
    raise InvalidConfig("TrackNamespace must have 1..32 parts")
  }
  if rt.hop_path.length() > max_hop_path_len {
    raise InvalidConfig("RouteOrigin hop_path exceeds 16 nodes")
  }
  let buf = Buffer(capacity=80 + rt.hop_path.length() * 2)
  write_u16_be(buf, record_magic_route_v2)
  write_u16_be(buf, rt.origin_node)
  buf.write_byte(rt.hop_count)
  buf.write_byte(rt.namespace_prefix.parts.length().to_byte())
  write_u64_be(buf, rt.revision)
  write_u64_be(buf, rt.lease_until_ms)
  write_u64_be(buf, rt.origin_epoch)
  write_u32_be(buf, rt.route_cost)
  buf.write_byte(rt.hop_path.length().to_byte())
  for i = 0; i < rt.hop_path.length(); i = i + 1 {
    write_u16_be(buf, rt.hop_path[i])
  }
  let mut total_ns = 0
  for i = 0; i < rt.namespace_prefix.parts.length(); i = i + 1 {
    let p = rt.namespace_prefix.parts[i]
    if p.is_empty() || total_ns + p.length() > 4096 {
      raise InvalidConfig("invalid TrackNamespace tuple length")
    }
    total_ns += p.length()
    write_u16_be(buf, p.length().to_uint16())
    buf.write_bytesview(p[:])
  }
  buf.to_bytes()
}

///|
pub fn decode_route_origin(raw : BytesView) -> RouteOrigin raise ClusterError {
  if raw.length() < 22 {
    raise WireMalformed("RouteOrigin shorter than 22 bytes")
  }
  let magic = read_u16_be(raw, 0)
  let is_v2 = if magic == record_magic_route_v2 {
    true
  } else if magic == record_magic_route_v1 {
    false
  } else {
    raise WireMalformed("RouteOrigin magic mismatch")
  }
  if is_v2 && raw.length() < 35 {
    raise WireMalformed("RouteOrigin v2 shorter than 35 bytes")
  }
  let origin_node = read_u16_be(raw, 2)
  let hop_count = raw.unsafe_get(4)
  let part_cnt = raw.unsafe_get(5).to_int()
  if part_cnt <= 0 || part_cnt > 32 {
    raise WireMalformed("RouteOrigin namespace must have 1..32 tuples")
  }
  let revision = read_u64_be(raw, 6)
  let lease_until_ms = read_u64_be(raw, 14)
  let mut off = 22
  let mut origin_epoch = 0UL
  let mut route_cost = hop_count.to_uint() * default_route_link_cost
  let hop_path : Array[UInt16] = []
  if is_v2 {
    origin_epoch = read_u64_be(raw, 22)
    route_cost = read_u32_be(raw, 30)
    let path_len = raw.unsafe_get(34).to_int()
    if path_len > max_hop_path_len || 35 + path_len * 2 > raw.length() {
      raise WireMalformed("RouteOrigin v2 hop_path out of bounds")
    }
    off = 35
    for _p = 0; _p < path_len; _p = _p + 1 {
      hop_path.push(read_u16_be(raw, off))
      off += 2
    }
  } else if origin_node > 0 {
    hop_path.push(origin_node)
  }
  let parts : Array[Bytes] = Array(capacity=part_cnt)
  let mut total_ns = 0
  for i = 0; i < part_cnt; i = i + 1 {
    let plen = read_u16_be(raw, off).to_int()
    off += 2
    if plen <= 0 || total_ns + plen > 4096 || off + plen > raw.length() {
      raise WireMalformed("RouteOrigin tuple out of bounds")
    }
    total_ns += plen
    parts.push(raw[off:off + plen].to_owned())
    off += plen
  }
  if off != raw.length() {
    raise WireMalformed("RouteOrigin trailing garbage bytes")
  }
  {
    namespace_prefix: { parts, },
    origin_node,
    hop_count,
    revision,
    lease_until_ms,
    hop_path,
    route_cost,
    origin_epoch,
  }
}

///|
/// Build a canonical ASCII key string for `(namespace_prefix, origin_node)` inside KV stores.
pub fn route_kv_suffix(
  ns : @wire.TrackNamespace,
  origin_node : UInt16,
) -> String {
  let hex_chars = b"0123456789abcdef"
  let sb = StringBuilder::StringBuilder(capacity=32)
  for i = 0; i < ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('.')
    }
    let p = ns.parts[i]
    for j = 0; j < p.length(); j = j + 1 {
      let b = p.unsafe_get(j).to_int()
      sb.write_char(hex_chars.unsafe_get(b >> 4).to_int().unsafe_to_char())
      sb.write_char(hex_chars.unsafe_get(b & 0x0F).to_int().unsafe_to_char())
    }
  }
  sb.write_char('@')
  sb.write_string(origin_node.to_string())
  sb.to_string()
}
