///|
/// LunaCast 8-byte two-level routing Connection ID codec and zero-allocation UDP packet router.
///
/// Design & constraints:
/// - `moonquic/conn.cid_size` is fixed at 8 bytes. Because QUIC-LB (draft-ietf-quic-load-balancers-22)
///   requires AES-ECB over 5..19 bytes plus a first octet, this package implements a private
///   QUIC-LB-inspired 8-byte layout (NOT interoperable with external QUIC-LB load balancers):
///     Byte 0:     [ConfigRotation: 3 bits (0..6, 7=unrouted) | Check5: 5 bits (routing noise filter)]
///     Bytes 1..3: Obfuscated route = ((node_id: 16 bits << 8) | worker_slot: 8 bits) ^ mask24(key, nonce32)
///     Bytes 4..7: 32-bit CSPRNG Nonce (big-endian; meets the >= 32-bit minimum nonce width)
/// - `Check5` is uniformly distributed (avoiding static version fingerprints in Byte 0) and rejects
///   96.875% of random noise on short/handshake headers. It is a routing integrity check, NOT a
///   cryptographic MAC.
/// - Client `Initial` and `0-RTT` long-header packets carry client-chosen DCIDs (RFC 9000 §7.2 /
///   §17.2.3) and are always classified as `Initial` when `allow_routed_initial == false`, preventing
///   false routing or accidental drop of 0-RTT early data.

///|
pub let cid_len : Int32 = 8

///|
pub let unrouted_config : Byte = b'\x07'

///|
const QUIC_V1 : UInt32 = 0x00000001U

///|
const QUIC_V2 : UInt32 = 0x6b3343cfU

///|
const RECENT_NONCE_CAP : Int32 = 4096

///|
#derive(Eq, Debug)
pub(all) suberror CidError {
  InsufficientEntropy
  CollisionExhausted
}

///|
/// Cluster-wide CID obfuscation key material (supports key rotation via `config_rotation` 0..6).
#valtype
pub struct CidSecret {
  config_rotation : Byte
  key : UInt64
}

///|
/// Construct a `CidSecret`. `config_rotation` must be in `0..=6` (`7` is reserved for unrouted CIDs
/// and is clamped to `6` if passed).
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
/// Loop-free 24-bit obfuscation mask over the 32-bit per-CID nonce.
/// Reproducible in `bpf/cid_reuseport.c` without loops.
pub fn derive_mask_24(key : UInt64, nonce32 : UInt32) -> UInt32 {
  let h = splitmix64(key ^ nonce32.to_uint64())
  (h & 0x00FFFFFFUL).to_uint()
}

///|
/// Loop-free 5-bit routing noise filter binding `(rot, node_id, worker_slot, nonce32)` under `key`.
pub fn compute_check_5(
  key : UInt64,
  rot : Byte,
  node_id : UInt16,
  worker_slot : Byte,
  nonce32 : UInt32,
) -> Byte {
  let packed = ((rot.to_uint64() & 0x07UL) << 56) |
    (node_id.to_uint().to_uint64() << 40) |
    (worker_slot.to_uint().to_uint64() << 32) |
    nonce32.to_uint64()
  let h = splitmix64(key ^ packed ^ 0xA5A5_5A5A_C3C3_3C3CUL)
  ((h >> 59) & 0x1FUL).to_byte()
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
/// Encode an 8-byte server CID using 4 bytes of caller-supplied `entropy` (32-bit nonce).
pub fn try_encode_cid(
  node_id : UInt16,
  worker_slot : Byte,
  secret : CidSecret,
  entropy : BytesView,
) -> Bytes raise CidError {
  if entropy.length() < 4 {
    raise InsufficientEntropy
  }
  let rot_int = secret.config_rotation.to_int() & 0x07
  let rot_byte = (if rot_int >= 7 { 6 } else { rot_int }).to_byte()
  let nonce32 = read_be_u32(entropy, 0)
  let check5 = compute_check_5(
    secret.key,
    rot_byte,
    node_id,
    worker_slot,
    nonce32,
  )
  let first = ((rot_byte.to_int() << 5) | (check5.to_int() & 0x1F)).to_byte()

  let plain_24 = (node_id.to_uint() << 8) | worker_slot.to_uint()
  let obf_24 = plain_24 ^ derive_mask_24(secret.key, nonce32)

  let out = FixedArray::make(8, b'\x00')
  out[0] = first
  out[1] = ((obf_24 >> 16) & 0xFFU).to_byte()
  out[2] = ((obf_24 >> 8) & 0xFFU).to_byte()
  out[3] = (obf_24 & 0xFFU).to_byte()
  out[4] = ((nonce32 >> 24) & 0xFFU).to_byte()
  out[5] = ((nonce32 >> 16) & 0xFFU).to_byte()
  out[6] = ((nonce32 >> 8) & 0xFFU).to_byte()
  out[7] = (nonce32 & 0xFFU).to_byte()
  out.unsafe_reinterpret_as_bytes()
}

///|
/// Decode and validate an 8-byte server CID slice starting at `off` in `buf`.
pub fn decode_cid_at(
  buf : BytesView,
  off : Int32,
  secret : CidSecret,
) -> RouteTarget? {
  if off < 0 || buf.length() - off < cid_len {
    return None
  }
  let first = buf[off].to_int()
  let rot = ((first >> 5) & 0x07).to_byte()
  if rot == unrouted_config || rot != secret.config_rotation {
    return None
  }
  let got_check5 = (first & 0x1F).to_byte()
  let obf_24 = (buf[off + 1].to_uint() << 16) |
    (buf[off + 2].to_uint() << 8) |
    buf[off + 3].to_uint()
  let nonce32 = read_be_u32(buf, off + 4)

  let plain_24 = obf_24 ^ derive_mask_24(secret.key, nonce32)
  let node_id = ((plain_24 >> 8) & 0xFFFFU).to_uint16()
  let worker_slot = (plain_24 & 0xFFU).to_byte()
  let expected_check5 = compute_check_5(
    secret.key,
    rot,
    node_id,
    worker_slot,
    nonce32,
  )
  if got_check5 != expected_check5 {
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
/// - Both `Initial` and `0-RTT` long-header packets carry client-chosen DCIDs (RFC 9000 §17.2.3).
///   When `allow_routed_initial` is `false` (default when `Retry` is off), they always return
///   `Initial` so random client DCIDs have 0% chance of misrouting and 0-RTT is never dropped.
/// - `Handshake` and `Retry` packets for known versions MUST carry a valid server CID.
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
      if dcid_len == cid_len {
        if decode_with_fallback(pkt, 6, secret, prev_secret) is Some(t) {
          return Routed(t)
        }
      }
      return Initial
    }
    let pkt_type = (first >> 4) & 0x03
    // Clients never send Retry packets (QUIC v1 Retry=3, QUIC v2 Retry=0; RFC 9000 §17.2.5).
    let is_retry = if version == QUIC_V2 {
      pkt_type == 0
    } else {
      pkt_type == 3
    }
    if is_retry {
      return Invalid
    }
    // QUIC v1: Initial=0, 0-RTT=1; QUIC v2 (RFC 9369): Initial=1, 0-RTT=2.
    let is_initial_or_0rtt = if version == QUIC_V2 {
      pkt_type == 1 || pkt_type == 2
    } else {
      pkt_type == 0 || pkt_type == 1
    }
    if is_initial_or_0rtt {
      if allow_routed_initial && dcid_len == cid_len {
        if decode_with_fallback(pkt, 6, secret, prev_secret) is Some(t) {
          return Routed(t)
        }
      }
      return Initial
    }
    // Known version Handshake long packet: MUST carry a valid server CID.
    if dcid_len == cid_len {
      if decode_with_fallback(pkt, 6, secret, prev_secret) is Some(t) {
        return Routed(t)
      }
    }
    Invalid
  }
}

///|
/// Stateful CID generator bound to one `(node_id, worker_slot)` with a bounded 4096-entry
/// recent-nonce ring deduplicator and strict CSPRNG requirement (never degrades to a counter).
pub struct CidGenerator {
  node_id : UInt16
  worker_slot : Byte
  priv mut secret : CidSecret
  priv ring : FixedArray[UInt32]
  priv mut ring_len : Int32
  priv mut ring_pos : Int32
  priv seen : Map[UInt32, Bool]
}

///|
pub fn CidGenerator::new(
  node_id~ : UInt16,
  worker_slot~ : Byte,
  secret~ : CidSecret,
) -> CidGenerator {
  {
    node_id,
    worker_slot,
    secret,
    ring: FixedArray::make(RECENT_NONCE_CAP, 0U),
    ring_len: 0,
    ring_pos: 0,
    seen: Map([]),
  }
}

///|
pub fn CidGenerator::rotate(
  self : CidGenerator,
  next_secret : CidSecret,
) -> Unit {
  self.secret = next_secret
  self.ring_len = 0
  self.ring_pos = 0
  self.seen.clear()
}

///|
fn CidGenerator::record_nonce(self : CidGenerator, nonce : UInt32) -> Unit {
  if self.ring_len >= RECENT_NONCE_CAP {
    let evicted = self.ring[self.ring_pos]
    self.seen.remove(evicted)
  } else {
    self.ring_len += 1
  }
  self.ring[self.ring_pos] = nonce
  self.seen[nonce] = true
  self.ring_pos = (self.ring_pos + 1) % RECENT_NONCE_CAP
}

///|
/// Generate a unique 8-byte server CID using 4 bytes from `rand`.
/// Raises `InsufficientEntropy` if `rand(4)` returns fewer than 4 bytes, and retries up to 16 times
/// if the drawn 32-bit nonce collides with a recently issued nonce.
pub fn CidGenerator::try_generate(
  self : CidGenerator,
  rand : (Int32) -> Bytes,
) -> Bytes raise CidError {
  for _attempt = 0; _attempt < 16; _attempt = _attempt + 1 {
    let raw = rand(4)
    if raw.length() < 4 {
      raise InsufficientEntropy
    }
    let nonce = read_be_u32(raw[:], 0)
    if !self.seen.contains(nonce) {
      self.record_nonce(nonce)
      return try_encode_cid(self.node_id, self.worker_slot, self.secret, raw[:])
    }
  }
  raise CollisionExhausted
}

///|
/// Non-raising adapter for `moonquic::Endpoint::server(cid=...)`.
/// Aborts instead of emitting predictable CIDs if the caller's CSPRNG fails.
pub fn CidGenerator::generate(
  self : CidGenerator,
  rand : (Int32) -> Bytes,
) -> Bytes {
  self.try_generate(rand) catch {
    InsufficientEntropy => abort("CSPRNG returned fewer than 4 bytes for CID")
    CollisionExhausted =>
      abort("CSPRNG produced 16 consecutive duplicate CID nonces")
  }
}
