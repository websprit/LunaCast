///|
/// Two-level QUIC-LB style 8-byte Connection ID codec and zero-allocation UDP packet router.
/// Matches `moonquic/conn.cid_size == 8` (saves 8 bytes of QUIC short-header overhead per packet).
///
/// Authenticated 8-byte layout:
///   Byte 0:      [ConfigRotation: 3 bits (0..6, 7=unrouted) | Version: 5 bits (0x01)]
///   Bytes 1..2:  Obfuscated NodeId (16-bit big-endian, up to 65,535 nodes)
///   Byte 3:      Obfuscated WorkerSlotId (8-bit, up to 256 workers/node)
///   Bytes 4..7:  [Nonce20: 20-bit CSPRNG entropy | Tag12: 12-bit SplitMix64 authenticator]
///
/// Both the 24-bit route mask and the 12-bit authenticator tag are loop-free 64-bit XOR/shift/mul
/// functions so `bpf/cid_reuseport.c` can reproduce bit-identical decoding inside the Linux eBPF
/// verifier while rejecting random 8-byte client DCIDs with 2^-20 false-positive probability.

///|
pub let cid_len : Int32 = 8

///|
pub let cid_version : Byte = b'\x01'

///|
pub let unrouted_config : Byte = b'\x07'

///|
const QUIC_V1 : UInt32 = 0x00000001U

///|
const QUIC_V2 : UInt32 = 0x6b3343cfU

///|
/// Cluster-wide CID obfuscation key material (supports key rotation via config_rotation 0..6).
#valtype
pub(all) struct CidSecret {
  config_rotation : Byte
  key : UInt64
}

///|
/// Construct a `CidSecret`. `config_rotation` must be in `0..=6` (`7` is reserved by RFC 9312 for
/// unrouted CIDs and is clamped to `6` if passed).
pub fn CidSecret::new(
  key : UInt64,
  config_rotation~ : Byte = b'\x00',
) -> CidSecret {
  let rot = config_rotation.to_int() & 0x07
  let safe_rot = (if rot >= 7 { 6 } else { rot }).to_byte()
  { config_rotation: safe_rot, key, }
}

///|
/// Stack-allocated decoded route destination (0 heap allocations).
#valtype
#derive(Eq, Debug)
pub(all) struct RouteTarget {
  node_id : UInt16
  worker_slot : Byte
  config_rotation : Byte
}

///|
/// Zero-allocation routing classification for an incoming raw QUIC UDP datagram.
#valtype
#derive(Eq, Debug)
pub(all) enum PacketRoute {
  Routed(RouteTarget)
  Initial
  Invalid
}

///|
fn splitmix64(z0 : UInt64) -> UInt64 {
  let mut z = z0 + 0x9E3779B97F4A7C15UL
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL
  z ^ (z >> 31)
}

///|
/// Loop-free 24-bit PRF mask over the 20-bit per-CID nonce.
/// Bit-identical to the Linux eBPF helper in `bpf/cid_reuseport.c`.
pub fn derive_mask_24(key : UInt64, nonce20 : UInt32) -> UInt32 {
  let h = splitmix64(key ^ (nonce20 & 0x000FFFFFU).to_uint64())
  (h & 0x00FFFFFFUL).to_uint()
}

///|
/// Loop-free 12-bit integrity tag binding `(rot, node_id, worker_slot, nonce20)` under `key`.
pub fn compute_tag_12(
  key : UInt64,
  rot : Byte,
  node_id : UInt16,
  worker_slot : Byte,
  nonce20 : UInt32,
) -> UInt32 {
  let packed = ((rot.to_uint64() & 0x07UL) << 56) |
    (node_id.to_uint().to_uint64() << 40) |
    (worker_slot.to_uint().to_uint64() << 32) |
    (nonce20 & 0x000FFFFFU).to_uint64()
  let h = splitmix64(key ^ packed ^ 0xA5A5_5A5A_C3C3_3C3CUL)
  ((h >> 52) & 0x0FFFUL).to_uint()
}

///|
fn read_be_u32(buf : BytesView, off : Int32) -> UInt32 {
  let b0 = buf[off].to_uint()
  let b1 = buf[off + 1].to_uint()
  let b2 = buf[off + 2].to_uint()
  let b3 = buf[off + 3].to_uint()
  (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
}

///|
/// Encode an 8-byte server CID using at least 3 bytes of caller-supplied `entropy` (20 bits used).
pub fn encode_cid(
  node_id : UInt16,
  worker_slot : Byte,
  secret : CidSecret,
  entropy : BytesView,
) -> Bytes {
  let rot_int = secret.config_rotation.to_int() & 0x07
  let rot_byte = (if rot_int >= 7 { 6 } else { rot_int }).to_byte()
  let first = ((rot_byte.to_int() << 5) | (cid_version.to_int() & 0x1F)).to_byte()

  let e0 = if entropy.length() > 0 { entropy[0].to_uint() } else { 0U }
  let e1 = if entropy.length() > 1 { entropy[1].to_uint() } else { 0U }
  let e2 = if entropy.length() > 2 { entropy[2].to_uint() } else { 0U }
  let nonce20 = ((e0 << 12) | (e1 << 4) | (e2 >> 4)) & 0x000FFFFFU

  let plain_24 = (node_id.to_uint() << 8) | worker_slot.to_uint()
  let obf_24 = plain_24 ^ derive_mask_24(secret.key, nonce20)
  let tag12 = compute_tag_12(
    secret.key,
    rot_byte,
    node_id,
    worker_slot,
    nonce20,
  )
  let tail32 = (nonce20 << 12) | (tag12 & 0x0FFFU)

  Bytes::from_array([
    first,
    ((obf_24 >> 16) & 0xFFU).to_byte(),
    ((obf_24 >> 8) & 0xFFU).to_byte(),
    (obf_24 & 0xFFU).to_byte(),
    ((tail32 >> 24) & 0xFFU).to_byte(),
    ((tail32 >> 16) & 0xFFU).to_byte(),
    ((tail32 >> 8) & 0xFFU).to_byte(),
    (tail32 & 0xFFU).to_byte(),
  ])
}

///|
/// Decode and authenticate an 8-byte server CID slice starting at `off` in `buf`.
pub fn decode_cid_at(
  buf : BytesView,
  off : Int32,
  secret : CidSecret,
) -> RouteTarget? {
  if off < 0 || buf.length() - off < cid_len {
    return None
  }
  let first = buf[off].to_int()
  let ver = (first & 0x1F).to_byte()
  if ver != cid_version {
    return None
  }
  let rot = ((first >> 5) & 0x07).to_byte()
  if rot == unrouted_config || rot != secret.config_rotation {
    return None
  }
  let obf_24 = (buf[off + 1].to_uint() << 16) |
    (buf[off + 2].to_uint() << 8) |
    buf[off + 3].to_uint()
  let tail32 = read_be_u32(buf, off + 4)
  let nonce20 = (tail32 >> 12) & 0x000FFFFFU
  let got_tag12 = tail32 & 0x0FFFU

  let plain_24 = obf_24 ^ derive_mask_24(secret.key, nonce20)
  let node_id = ((plain_24 >> 8) & 0xFFFFU).to_uint16()
  let worker_slot = (plain_24 & 0xFFU).to_byte()
  let expected_tag12 = compute_tag_12(
    secret.key,
    rot,
    node_id,
    worker_slot,
    nonce20,
  )
  if got_tag12 != expected_tag12 {
    return None
  }
  Some({ node_id, worker_slot, config_rotation: rot, })
}

///|
fn decode_with_fallback(
  buf : BytesView,
  off : Int32,
  secret : CidSecret,
  prev_secret : CidSecret?,
) -> RouteTarget? {
  match decode_cid_at(buf, off, secret) {
    Some(t) => Some(t)
    None =>
      match prev_secret {
        Some(prev) => decode_cid_at(buf, off, prev)
        None => None
      }
  }
}

///|
/// Decode a standalone 8-byte CID.
pub fn decode_cid(cid : BytesView, secret : CidSecret) -> RouteTarget? {
  if cid.length() != cid_len {
    return None
  }
  decode_cid_at(cid, 0, secret)
}

///|
/// Classify an incoming raw UDP QUIC packet directly without heap allocation.
/// - Supports QUIC v1 (RFC 9000) and QUIC v2 (RFC 9369), and handles unknown versions safely per
///   RFC 8999 §5.1 without inspecting version-specific type bits.
/// - When `allow_routed_initial` is `false` (default when `Retry` is off), client `Initial`
///   packets always return `Initial` so random 8B client DCIDs have 0% chance of misrouting.
/// - Non-Initial v1/v2 long-header packets (`0-RTT` / `Handshake` / `Retry`) with unknown CIDs
///   return `Invalid` instead of `Initial`.
pub fn route_udp_packet(
  pkt : BytesView,
  secret : CidSecret,
  prev_secret? : CidSecret,
  allow_routed_initial~ : Bool = false,
) -> PacketRoute {
  let len = pkt.length()
  if len < 1 {
    return Invalid
  }
  let first = pkt[0].to_int()
  let is_long = (first & 0x80) != 0
  if !is_long {
    // 1-RTT Short Header: [first: 1B (fixed bit 0x40 check optional per greasing)][DCID: 8B]...
    if len < 1 + cid_len {
      return Invalid
    }
    match decode_with_fallback(pkt, 1, secret, prev_secret) {
      Some(t) => Routed(t)
      None => Invalid
    }
  } else {
    // Long Header (RFC 8999 §5.1): [first: 1B][version: 4B][dcid_len: 1B][dcid: dcid_len]...
    if len < 7 {
      return Invalid
    }
    let version = read_be_u32(pkt, 1)
    // Version Negotiation packets (version == 0) are never sent by clients (RFC 9000 §6.1).
    if version == 0U {
      return Invalid
    }
    let dcid_len = pkt[5].to_int()
    if dcid_len > 20 || len < 6 + dcid_len {
      return Invalid
    }
    if version != QUIC_V1 && version != QUIC_V2 {
      // Unknown QUIC version: cannot interpret `pkt_type` bits (RFC 8999 §5.1).
      // Route if DCID authenticates; otherwise hand to an Initial worker for Version Negotiation.
      if dcid_len == cid_len {
        if decode_with_fallback(pkt, 6, secret, prev_secret) is Some(t) {
          return Routed(t)
        }
      }
      return Initial
    }
    let pkt_type = (first >> 4) & 0x03
    let is_initial = if version == QUIC_V2 {
      pkt_type == 1
    } else {
      pkt_type == 0
    }
    if is_initial {
      if allow_routed_initial && dcid_len == cid_len {
        if decode_with_fallback(pkt, 6, secret, prev_secret) is Some(t) {
          return Routed(t)
        }
      }
      return Initial
    }
    // Known version non-Initial long packet (0-RTT, Handshake, Retry): MUST carry a valid server CID.
    if dcid_len == cid_len {
      if decode_with_fallback(pkt, 6, secret, prev_secret) is Some(t) {
        return Routed(t)
      }
    }
    Invalid
  }
}

///|
/// Stateful CID generator bound to one `(node_id, worker_slot)` for `moonquic::Endpoint::server(cid=...)`.
pub struct CidGenerator {
  node_id : UInt16
  worker_slot : Byte
  mut secret : CidSecret
  priv mut fallback_seq : UInt32
}

///|
pub fn CidGenerator::new(
  node_id~ : UInt16,
  worker_slot~ : Byte,
  secret~ : CidSecret,
) -> CidGenerator {
  { node_id, worker_slot, secret, fallback_seq: 1U, }
}

///|
pub fn CidGenerator::rotate(
  self : CidGenerator,
  next_secret : CidSecret,
) -> Unit {
  self.secret = next_secret
}

///|
pub fn CidGenerator::generate(
  self : CidGenerator,
  rand : (Int32) -> Bytes,
) -> Bytes {
  let raw = rand(3)
  let entropy = if raw.length() >= 3 {
    raw
  } else {
    let s = self.fallback_seq
    self.fallback_seq = s + 1U
    Bytes::from_array([
      ((s >> 12) & 0xFFU).to_byte(),
      ((s >> 4) & 0xFFU).to_byte(),
      ((s << 4) & 0xF0U).to_byte(),
    ])
  }
  encode_cid(self.node_id, self.worker_slot, self.secret, entropy[:])
}
