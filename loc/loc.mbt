///|
/// `draft-ietf-moq-loc-05` (Low Overhead Media Container) Object Property codec.
///
/// - Property IDs (LOC-05 §2.3): TIMESCALE 0x08, VIDEO_FRAME_MARKING 0x09, AUDIO_LEVEL 0x0C,
///   VIDEO_CONFIG 0x0D, AUDIO_CONFIG 0x0F, TIMESTAMP 0x10, CODEC_STRING 0x11.
/// - Properties are MOQT Key-Value-Pairs; parsing reuses `@wire.read_kvp` and ignores unknown
///   types, as required for relays (draft-23 §8.4).
/// - `LocFastMeta` holds only scalars (24 bytes, no reference-counted fields), so it can be passed
///   along the forwarding path without heap traffic.

///|
pub let prop_timescale : UInt64 = 0x08UL

///|
pub let prop_video_frame_marking : UInt64 = 0x09UL

///|
/// MOQT `IMMUTABLE_PROPERTIES` container (draft-23 §10.7).
pub let prop_immutable_properties : UInt64 = 0x0BUL

///|
pub let prop_audio_level : UInt64 = 0x0CUL

///|
pub let prop_video_config : UInt64 = 0x0DUL

///|
pub let prop_audio_config : UInt64 = 0x0FUL

///|
pub let prop_timestamp : UInt64 = 0x10UL

///|
pub let prop_codec_string : UInt64 = 0x11UL

///|
const FLAG_HAS_TIMESCALE : UInt64 = 0x01UL

///|
const FLAG_HAS_TIMESTAMP : UInt64 = 0x02UL

///|
const FLAG_HAS_VIDEO_MARKING : UInt64 = 0x04UL

///|
const FLAG_HAS_AUDIO_LEVEL : UInt64 = 0x08UL

///|
const FLAG_LIVE_AUDIO : UInt64 = 0x80UL

///|
/// A LOC property violates its definition (the track is malformed, draft-23 §12.1).
#derive(Eq, Debug)
pub(all) suberror LocError {
  LocError(String)
}

///|
/// Hot per-object LOC metadata in three scalars.
///
/// `packed` layout:
/// - bits 0..3:   presence flags
/// - bits 4..6:   frame marking length (1..4 bytes)
/// - bit 7:       application-specific live audio hint
/// - bits 8..15:  marking byte 0 (`S E I D B TID` per RFC 9626)
/// - bits 16..23: marking byte 1 (`LID`)
/// - bits 24..31: marking byte 2 (`TL0PICIDX`)
/// - bits 32..39: audio level byte (`V` + 7-bit level, RFC 6464)
/// - bits 40..47: marking byte 3
#valtype
#derive(Eq, Debug)
pub(all) struct LocFastMeta {
  timescale : UInt64
  timestamp : UInt64
  packed : UInt64
}

///|
/// Zero-copy views of the configuration properties.
#valtype
#derive(Eq, Debug)
pub(all) struct LocConfigRefs {
  video_config : BytesView
  audio_config : BytesView
  codec_string : BytesView
}

///|
pub fn LocFastMeta::empty() -> LocFastMeta {
  { timescale: 0UL, timestamp: 0UL, packed: 0UL, }
}

///|
/// Build metadata. Frame marking bytes follow RFC 9626: `marking` holds 1..4 bytes as given on
/// the wire; use `frame_marking_byte0` to compose the first byte.
pub fn LocFastMeta::build(
  timescale? : UInt64,
  timestamp? : UInt64,
  marking? : BytesView,
  audio_level? : Byte,
) -> LocFastMeta raise LocError {
  let mut p = 0UL
  let ts = match timescale {
    Some(v) => {
      p = p | FLAG_HAS_TIMESCALE
      v
    }
    None => 0UL
  }
  let tv = match timestamp {
    Some(v) => {
      p = p | FLAG_HAS_TIMESTAMP
      v
    }
    None => 0UL
  }
  match marking {
    Some(m) =>
      p = p |
        (pack_marking(m) catch {
          @wire.WireError(_, why) => raise LocError(why)
        })
    None => ()
  }
  match audio_level {
    Some(b) => p = p | FLAG_HAS_AUDIO_LEVEL | (b.to_uint64() << 32)
    None => ()
  }
  { timescale: ts, timestamp: tv, packed: p, }
}

///|
/// Compose RFC 9626 byte 0: `S E I D B TID(3)`.
pub fn frame_marking_byte0(
  start_of_frame~ : Bool = true,
  end_of_frame~ : Bool = true,
  independent~ : Bool = false,
  discardable~ : Bool = false,
  base_layer_sync~ : Bool = false,
  temporal_id~ : Byte = b'\x00',
) -> Byte {
  let mut b = temporal_id.to_int() & 0x07
  if start_of_frame {
    b = b | 0x80
  }
  if end_of_frame {
    b = b | 0x40
  }
  if independent {
    b = b | 0x20
  }
  if discardable {
    b = b | 0x10
  }
  if base_layer_sync {
    b = b | 0x08
  }
  b.to_byte()
}

///|
fn pack_marking(m : BytesView) -> UInt64 raise @wire.WireError {
  let n = m.length()
  if n < 1 || n > 4 {
    raise @wire.WireError(0UL, "VIDEO_FRAME_MARKING must be 1..4 bytes")
  }
  let mut p = FLAG_HAS_VIDEO_MARKING | (n.to_uint64() << 4)
  p = p | (m.unsafe_get(0).to_uint64() << 8)
  if n >= 2 {
    p = p | (m.unsafe_get(1).to_uint64() << 16)
  }
  if n >= 3 {
    p = p | (m.unsafe_get(2).to_uint64() << 24)
  }
  if n >= 4 {
    p = p | (m.unsafe_get(3).to_uint64() << 40)
  }
  p
}

///|
pub fn LocFastMeta::has_timescale(self : LocFastMeta) -> Bool {
  (self.packed & FLAG_HAS_TIMESCALE) != 0UL
}

///|
pub fn LocFastMeta::has_timestamp(self : LocFastMeta) -> Bool {
  (self.packed & FLAG_HAS_TIMESTAMP) != 0UL
}

///|
pub fn LocFastMeta::has_video_marking(self : LocFastMeta) -> Bool {
  (self.packed & FLAG_HAS_VIDEO_MARKING) != 0UL
}

///|
pub fn LocFastMeta::marking_len(self : LocFastMeta) -> Int32 {
  ((self.packed >> 4) & 0x7UL).to_int()
}

///|
fn LocFastMeta::marking_byte(self : LocFastMeta, i : Int32) -> Byte {
  let shift = match i {
    0 => 8
    1 => 16
    2 => 24
    _ => 40
  }
  ((self.packed >> shift) & 0xFFUL).to_byte()
}

///|
pub fn LocFastMeta::is_independent(self : LocFastMeta) -> Bool {
  self.has_video_marking() && (self.marking_byte(0).to_int() & 0x20) != 0
}

///|
pub fn LocFastMeta::is_discardable(self : LocFastMeta) -> Bool {
  self.has_video_marking() && (self.marking_byte(0).to_int() & 0x10) != 0
}

///|
pub fn LocFastMeta::base_layer_sync(self : LocFastMeta) -> Bool {
  self.has_video_marking() && (self.marking_byte(0).to_int() & 0x08) != 0
}

///|
pub fn LocFastMeta::temporal_id(self : LocFastMeta) -> Byte {
  (self.marking_byte(0).to_int() & 0x07).to_byte()
}

///|
/// `LID` (byte 1); `None` for the 1-byte short form.
pub fn LocFastMeta::layer_id(self : LocFastMeta) -> Byte? {
  if self.marking_len() >= 2 {
    Some(self.marking_byte(1))
  } else {
    None
  }
}

///|
/// `TL0PICIDX` (byte 2); `None` when absent.
pub fn LocFastMeta::tl0_pic_idx(self : LocFastMeta) -> Byte? {
  if self.marking_len() >= 3 {
    Some(self.marking_byte(2))
  } else {
    None
  }
}

///|
/// A bridge that learns the media kind after PUBLISH carries the exact
/// LunaCast audio property on its objects. AUDIO_LEVEL alone is not a hint.
pub fn LocFastMeta::is_live_audio(self : LocFastMeta) -> Bool {
  (self.packed & FLAG_LIVE_AUDIO) != 0UL
}

///|
pub fn LocFastMeta::has_audio_level(self : LocFastMeta) -> Bool {
  (self.packed & FLAG_HAS_AUDIO_LEVEL) != 0UL
}

///|
pub fn LocFastMeta::voice_activity(self : LocFastMeta) -> Bool {
  self.has_audio_level() && ((self.packed >> 32) & 0x80UL) != 0UL
}

///|
/// Audio level in -dBov (0 = loudest, 127 = silence), per RFC 6464.
pub fn LocFastMeta::audio_level_dbov(self : LocFastMeta) -> Byte {
  ((self.packed >> 32) & 0x7FUL).to_byte()
}

///|
/// Normalize media timestamp to microseconds (`LOC-05` §2.3.1: defaults to `1_000_000` Hz when
/// `TIMESCALE` is absent, or inherits track-level `default_timescale`).
pub fn LocFastMeta::timestamp_us(
  self : LocFastMeta,
  default_timescale~ : UInt64 = 1_000_000UL,
) -> UInt64? {
  if !self.has_timestamp() {
    return None
  }
  let ts_scale = if self.has_timescale() {
    self.timescale
  } else {
    default_timescale
  }
  if ts_scale == 0UL {
    return None
  }
  if ts_scale == 1_000_000UL {
    return Some(self.timestamp)
  }
  // Overflow-safe `(timestamp * 1_000_000) / ts_scale`: split quotient & remainder without wrap.
  let sec = self.timestamp / ts_scale
  let rem = self.timestamp % ts_scale
  let max_u64 = 0xFFFF_FFFF_FFFF_FFFFUL
  if sec > max_u64 / 1_000_000UL {
    return Some(max_u64)
  }
  let base_us = sec * 1_000_000UL
  let frac_us = if rem <= max_u64 / 1_000_000UL {
    rem * 1_000_000UL / ts_scale
  } else {
    let denom = ts_scale / 1_000_000UL
    if denom == 0UL {
      0UL
    } else {
      rem / denom
    }
  }
  if frac_us > max_u64 - base_us {
    Some(max_u64)
  } else {
    Some(base_us + frac_us)
  }
}

///|
fn seen_once(seen : UInt64, bit : UInt64) -> UInt64 raise @wire.WireError {
  if (seen & bit) != 0UL {
    raise @wire.WireError(0UL, "duplicate LOC property")
  }
  seen | bit
}

///|
/// Parse the hot LOC properties from Object Properties without allocation. Unknown properties
/// are skipped; known properties must appear at most once and match their definition.
/// Searches both outer mutable properties and single-level `IMMUTABLE_PROPERTIES (0x0B)` per
/// `draft-ietf-moq-transport-23` §10.7 and `draft-ietf-moq-loc-05` §3.1.2.
pub fn parse_loc_properties(props : BytesView) -> LocFastMeta raise LocError {
  scan_loc_properties(props, LocFastMeta::empty(), false) catch {
    @wire.WireError(_, why) => raise LocError(why)
  }
}

///|
/// Carry the scalar accumulator through at most one immutable block. Keeping
/// these fields local avoids boxing mutable variables in visitor closures.
fn scan_loc_properties(
  props : BytesView,
  initial : LocFastMeta,
  nested : Bool,
) -> LocFastMeta raise @wire.WireError {
  let mut timescale = initial.timescale
  let mut timestamp = initial.timestamp
  let mut packed = initial.packed
  let mut saw_immutable = false
  let mut offset = 0
  let mut prev = 0UL
  while offset < props.length() {
    let kv = @wire.read_kvp(props[offset:], prev, @wire.err_malformed_object)
    let k = kv.key
    prev = k
    offset += kv.consumed
    if k == prop_timescale {
      packed = seen_once(packed, FLAG_HAS_TIMESCALE)
      timescale = kv.integer
    } else if k == prop_timestamp {
      packed = seen_once(packed, FLAG_HAS_TIMESTAMP)
      timestamp = kv.integer
    } else if k == prop_audio_level {
      if kv.integer > 0xFFUL {
        raise @wire.WireError(0UL, "AUDIO_LEVEL exceeds 8 bits")
      }
      packed = seen_once(packed, FLAG_HAS_AUDIO_LEVEL) | (kv.integer << 32)
    } else if k == prop_video_frame_marking {
      if (packed & FLAG_HAS_VIDEO_MARKING) != 0UL {
        raise @wire.WireError(0UL, "duplicate LOC property")
      }
      packed = packed | pack_marking(kv.bytes)
    } else if k == prop_immutable_properties {
      if nested {
        raise @wire.WireError(
          @wire.err_malformed_object, "nested IMMUTABLE_PROPERTIES",
        )
      }
      if saw_immutable {
        raise @wire.WireError(
          @wire.err_malformed_object, "duplicate IMMUTABLE_PROPERTIES",
        )
      }
      saw_immutable = true
      let inner = scan_loc_properties(
        kv.bytes,
        { timescale, timestamp, packed, },
        true,
      )
      timescale = inner.timescale
      timestamp = inner.timestamp
      packed = inner.packed
    } else if @wire.lunacast_audio_track is BytesPair(key, marker) &&
      k == key &&
      kv.bytes == marker[:] {
      packed = packed | FLAG_LIVE_AUDIO
    }
  }
  { timescale, timestamp, packed, }
}

///|
/// Zero-copy lookup of the configuration properties (`0x0D`, `0x0F`, `0x11`).
/// Searches both mutable properties and `IMMUTABLE_PROPERTIES (0x0B)`, rejecting duplicates and
/// nested `0x0B` containers per `draft-ietf-moq-transport-23` §10.7 and `draft-ietf-moq-loc-05`.
pub fn extract_loc_configs(props : BytesView) -> LocConfigRefs raise LocError {
  let mut video_config = props[0:0]
  let mut audio_config = props[0:0]
  let mut codec_string = props[0:0]
  let mut saw_vc = false
  let mut saw_ac = false
  let mut saw_cs = false
  let mut saw_immutable = false
  // One suspended suffix suffices because immutable blocks cannot nest.
  // Track presence separately so an empty config still counts as a property.
  let mut remaining = props
  let mut outer_tail = props[0:0]
  let mut nested = false
  let mut prev = 0UL
  while nested || !remaining.is_empty() {
    if remaining.is_empty() {
      remaining = outer_tail
      prev = prop_immutable_properties
      nested = false
      continue
    }
    let kv = @wire.read_kvp(remaining, prev, @wire.err_malformed_object) catch {
      @wire.WireError(_, why) => raise LocError(why)
    }
    remaining = remaining[kv.consumed:]
    prev = kv.key
    if kv.key == prop_immutable_properties {
      if nested {
        raise LocError("nested IMMUTABLE_PROPERTIES")
      }
      if saw_immutable {
        raise LocError("duplicate IMMUTABLE_PROPERTIES")
      }
      saw_immutable = true
      nested = true
      outer_tail = remaining
      remaining = kv.bytes
      prev = 0UL
    } else if kv.key == prop_video_config {
      if saw_vc {
        raise LocError("duplicate LOC Video Config property")
      }
      saw_vc = true
      video_config = kv.bytes
    } else if kv.key == prop_audio_config {
      if saw_ac {
        raise LocError("duplicate LOC Audio Config property")
      }
      saw_ac = true
      audio_config = kv.bytes
    } else if kv.key == prop_codec_string {
      if saw_cs {
        raise LocError("duplicate LOC Codec String property")
      }
      saw_cs = true
      codec_string = kv.bytes
    }
  }
  { video_config, audio_config, codec_string, }
}

///|
/// Append LOC properties in ascending type order. `extra` carries other properties (e.g. MOQT
/// properties) that are merged in order; their types must not collide with LOC types.
pub fn encode_loc_properties(
  buf : Buffer,
  meta : LocFastMeta,
  configs? : LocConfigRefs,
  extra~ : Array[@wire.KeyValuePair] = [],
) -> Unit raise @wire.WireError {
  let kvps : Array[@wire.KeyValuePair] = []
  if meta.has_timescale() {
    kvps.push(IntPair(prop_timescale, meta.timescale))
  }
  if meta.has_video_marking() {
    let n = meta.marking_len()
    let m = Buffer(capacity=n)
    for i = 0; i < n; i = i + 1 {
      m.write_byte(meta.marking_byte(i))
    }
    kvps.push(BytesPair(prop_video_frame_marking, m.to_bytes()))
  }
  if meta.has_audio_level() {
    kvps.push(IntPair(prop_audio_level, (meta.packed >> 32) & 0xFFUL))
  }
  if meta.is_live_audio() {
    kvps.push(@wire.lunacast_audio_track)
  }
  if meta.has_timestamp() {
    kvps.push(IntPair(prop_timestamp, meta.timestamp))
  }
  match configs {
    Some(c) => {
      if c.video_config.length() > 0 {
        kvps.push(BytesPair(prop_video_config, c.video_config.to_owned()))
      }
      if c.audio_config.length() > 0 {
        kvps.push(BytesPair(prop_audio_config, c.audio_config.to_owned()))
      }
      if c.codec_string.length() > 0 {
        kvps.push(BytesPair(prop_codec_string, c.codec_string.to_owned()))
      }
    }
    None => ()
  }
  for kv in extra {
    let k = kv.key()
    if k == prop_timescale ||
      k == prop_video_frame_marking ||
      k == prop_audio_level ||
      k == prop_video_config ||
      k == prop_audio_config ||
      k == prop_timestamp ||
      k == prop_codec_string {
      raise @wire.WireError(
        @wire.err_internal_error, "extra property collides with a LOC type",
      )
    }
    kvps.push(kv)
  }
  @wire.encode_kvps(buf, kvps)
}
