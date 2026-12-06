///|
/// MOQT data plane for `draft-ietf-moq-transport-23` (§11).
///
/// Memory model: payload bytes are never reassembled. Readers deliver each object as one or more
/// zero-copy `ObjectChunk`s that point into the caller's input. Only object headers that straddle
/// a chunk boundary are copied, so a reader holds at most `object_header_limit(max_properties)`
/// bytes regardless of the declared payload length.

///|
/// Unidirectional stream types (§6.4.1, Table 2).
pub let stream_type_fetch_header : UInt64 = 0x05UL

///|
pub let stream_type_padding : UInt64 = 0x132B3E28UL

///|
/// Padding datagram type (§11.5.2).
pub let datagram_type_padding : UInt64 = 0x132B3E29UL

///|
/// Object Status values (§11.1.1).
pub let obj_status_normal : UInt64 = 0x0UL

///|
pub let obj_status_end_of_group : UInt64 = 0x3UL

///|
pub let obj_status_end_of_track : UInt64 = 0x4UL

///|
/// Fetch stream indicators (§11.4.1, Table 8). Delivered in `ObjectChunk::status` for
/// `Delivery::Fetch` markers.
pub let fetch_end_of_group : UInt64 = 0x80UL

///|
pub let fetch_end_of_track : UInt64 = 0x81UL

///|
pub let fetch_end_of_nonexistent_range : UInt64 = 0x8CUL

///|
pub let fetch_end_of_unknown_range : UInt64 = 0x10CUL

///|
pub let fetch_end_of_timed_out_range : UInt64 = 0x20CUL

///|
pub let fetch_end_of_gone_range : UInt64 = 0x40CUL

///|
/// Default cap on buffered Object Properties per object (local policy).
pub let default_max_object_properties : Int32 = 4_096

///|
/// Largest payload length accepted for one object (offsets are `Int32`).
pub let max_object_payload_bytes : Int32 = 0x7FFF_FFFF

///|
/// Upper bound on the bytes a data reader buffers for one straddling object header.
pub fn object_header_limit(max_properties : Int32) -> Int32 {
  // flags/delta + group delta + subgroup + object delta + priority + props length + payload
  // length + status: at most 7 `vi64`s (9 bytes each) plus one priority byte.
  max_properties + 64
}

///|
#valtype
#derive(Eq, Debug)
pub(all) enum SubgroupIdMode {
  Zero
  FirstObjectId
  Explicit
}

///|
/// `SUBGROUP_HEADER` (§11.3.1). When `default_priority` is set, `priority` is 0 and the
/// consumer applies the publisher priority from the subscription.
#valtype
#derive(Eq, Debug)
pub(all) struct SubgroupHeader {
  has_properties : Bool
  subgroup_id_mode : SubgroupIdMode
  end_of_group : Bool
  default_priority : Bool
  first_object : Bool
  track_alias : UInt64
  group_id : UInt64
  subgroup_id : UInt64
  priority : Byte
}

///|
/// Parsed beginning of a unidirectional stream.
#derive(Eq, Debug)
pub(all) enum UniStreamHeader {
  /// The stream starts with `SETUP`; no bytes are consumed so the control reader sees the
  /// full message.
  ControlStream
  Subgroup(SubgroupHeader)
  FetchStream(UInt64)
  PaddingStream
}

///|
#valtype
#derive(Eq, Debug)
pub(all) enum Delivery {
  Subgroup
  Datagram
  Fetch
}

///|
/// Zero-copy piece of one object. The first piece of an object has `offset == 0` and carries
/// the complete `properties`; later pieces carry empty `properties`. `payload_len` is the full
/// object payload length, so the last piece satisfies `offset + data.length() == payload_len`.
/// For `Delivery::Fetch`, `request_id` identifies the stream and `track_alias` is 0; markers
/// (End of Group/Track/Range) carry the indicator value in `status` and an empty payload.
#valtype
#derive(Eq, Debug)
pub(all) struct ObjectChunk {
  delivery : Delivery
  track_alias : UInt64
  request_id : UInt64
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  priority : Byte
  default_priority : Bool
  end_of_group : Bool
  status : UInt64
  properties : BytesView
  payload_len : Int32
  offset : Int32
  data : BytesView
}

///|
pub fn ObjectChunk::is_first(self : ObjectChunk) -> Bool {
  self.offset == 0
}

///|
pub fn ObjectChunk::is_last(self : ObjectChunk) -> Bool {
  self.offset + self.data.length() == self.payload_len
}

///|
fn checked_payload_len(n : UInt64) -> Int32 raise WireError {
  if n > max_object_payload_bytes.to_uint64() {
    raise WireError(
      err_field_length_exceeded, "object payload exceeds 2^31-1 bytes",
    )
  }
  n.to_int()
}

///|
fn validate_status(status : UInt64, props_len : Int32) -> Unit raise WireError {
  if status != obj_status_normal &&
    status != obj_status_end_of_group &&
    status != obj_status_end_of_track {
    raise WireError(err_invalid_object_status, "unknown object status")
  }
  if status != obj_status_normal && props_len > 0 {
    raise WireError(
      err_invalid_object_status, "properties on non-normal object",
    )
  }
}

///|
/// Zero-allocation structural validation of serialized Object Properties KVPs (§8.3, §11.1).
/// Prevents malformed KVP blobs from being forwarded raw across relay fanout and crashing peers.
fn validate_object_properties(props : BytesView) -> Unit raise WireError {
  if props.length() > 0 {
    each_kvp(props, err_malformed_object, fn(_k, _iv, _bv) { () })
  }
}

// ---------------------------------------------------------------------------
// Stream header (§6.4.1, §11.3.1, §11.4.1, §11.5.1)
// ---------------------------------------------------------------------------

///|
/// Parse the stream type and data stream header. `None` means more bytes are needed.
pub fn parse_uni_stream_header(
  view : BytesView,
) -> (UniStreamHeader, Int32)? raise WireError {
  guard decode_varint(view) is Some((t, tlen)) else { return None }
  if t == msg_setup {
    return Some((ControlStream, 0))
  }
  if t == stream_type_padding {
    return Some((PaddingStream, tlen))
  }
  if t == stream_type_fetch_header {
    guard decode_varint(view[tlen:]) is Some((rid, rlen)) else { return None }
    return Some((FetchStream(rid), tlen + rlen))
  }
  if t >= 0x80UL || (t & 0x10UL) == 0UL {
    raise WireError(
      err_invalid_stream_header,
      "unknown unidirectional stream type 0x\{t}",
    )
  }
  let mode = match (t >> 1) & 0x3UL {
    0UL => SubgroupIdMode::Zero
    1UL => SubgroupIdMode::FirstObjectId
    2UL => SubgroupIdMode::Explicit
    _ => raise WireError(err_invalid_stream_header, "reserved SUBGROUP_ID_MODE")
  }
  let mut off = tlen
  guard decode_varint(view[off:]) is Some((track_alias, n1)) else {
    return None
  }
  off += n1
  guard decode_varint(view[off:]) is Some((group, n2)) else { return None }
  off += n2
  let mut subgroup = 0UL
  if mode == Explicit {
    guard decode_varint(view[off:]) is Some((sg, n3)) else { return None }
    subgroup = sg
    off += n3
  }
  let default_priority = (t & 0x20UL) != 0UL
  let mut priority = b'\x00'
  if !default_priority {
    if off >= view.length() {
      return None
    }
    priority = view.unsafe_get(off)
    off += 1
  }
  let hdr : SubgroupHeader = {
    has_properties: (t & 0x01UL) != 0UL,
    subgroup_id_mode: mode,
    end_of_group: (t & 0x08UL) != 0UL,
    default_priority,
    first_object: (t & 0x40UL) != 0UL,
    track_alias,
    group_id: group,
    subgroup_id: subgroup,
    priority,
  }
  Some((Subgroup(hdr), off))
}

///|
/// Encode a `SUBGROUP_HEADER`.
pub fn encode_subgroup_header(buf : Buffer, hdr : SubgroupHeader) -> Unit {
  let mode_bits = match hdr.subgroup_id_mode {
    Zero => 0UL
    FirstObjectId => 1UL
    Explicit => 2UL
  }
  let mut t = 0x10UL | (mode_bits << 1)
  if hdr.has_properties {
    t = t | 0x01UL
  }
  if hdr.end_of_group {
    t = t | 0x08UL
  }
  if hdr.default_priority {
    t = t | 0x20UL
  }
  if hdr.first_object {
    t = t | 0x40UL
  }
  write_varint(buf, t)
  write_varint(buf, hdr.track_alias)
  write_varint(buf, hdr.group_id)
  if hdr.subgroup_id_mode == Explicit {
    write_varint(buf, hdr.subgroup_id)
  }
  if !hdr.default_priority {
    buf.write_byte(hdr.priority)
  }
}

///|
/// Encode a `FETCH_HEADER`.
pub fn encode_fetch_header(buf : Buffer, request_id : UInt64) -> Unit {
  write_varint(buf, stream_type_fetch_header)
  write_varint(buf, request_id)
}

// ---------------------------------------------------------------------------
// Shared streaming machinery
// ---------------------------------------------------------------------------

///|
/// Object metadata decoded from an object header, before payload delivery.
priv struct PendingObject {
  mut group_id : UInt64
  mut subgroup_id : UInt64
  mut object_id : UInt64
  mut priority : Byte
  mut status : UInt64
  mut payload_len : Int32
  mut delivered : Int32
  mut props : Bytes
  mut props_sent : Bool
}

///|
fn PendingObject::new() -> PendingObject {
  {
    group_id: 0UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x00',
    status: 0UL,
    payload_len: 0,
    delivered: 0,
    props: b"",
    props_sent: true,
  }
}

///|
/// Object header parse result: header length in bytes and the properties slice (relative to the
/// parsed view). `None` means more bytes are needed.
priv struct HeaderParse {
  used : Int32
  props_start : Int32
  props_len : Int32
}

// ---------------------------------------------------------------------------
// Subgroup stream reader (§11.3)
// ---------------------------------------------------------------------------

///|
/// Incremental reader for the objects that follow a `SUBGROUP_HEADER`.
pub struct SubgroupReader {
  hdr : SubgroupHeader
  priv max_properties : Int32
  priv carry : Buffer
  priv cur : PendingObject
  priv mut in_payload : Bool
  priv mut has_prev : Bool
  priv mut prev_object_id : UInt64
  priv mut subgroup_id : UInt64
  priv mut stream_ended : Bool
  priv mut finished : Bool
}

///|
pub fn SubgroupReader::new(
  hdr : SubgroupHeader,
  max_properties~ : Int32 = default_max_object_properties,
) -> SubgroupReader {
  let safe_max_props = if max_properties < 0 { 0 } else { max_properties }
  {
    hdr,
    max_properties: safe_max_props,
    carry: Buffer(capacity=0),
    cur: PendingObject::new(),
    in_payload: false,
    has_prev: false,
    prev_object_id: 0UL,
    subgroup_id: hdr.subgroup_id,
    stream_ended: false,
    finished: false,
  }
}

///|
/// Effective Subgroup ID (reflects the first object's Object ID when `SUBGROUP_ID_MODE == FirstObjectId`).
pub fn SubgroupReader::effective_subgroup_id(self : SubgroupReader) -> UInt64 {
  self.subgroup_id
}

///|
/// Object ID of the last object fully parsed on this stream.
pub fn SubgroupReader::last_object_id(self : SubgroupReader) -> UInt64? {
  if self.has_prev {
    Some(self.prev_object_id)
  } else {
    None
  }
}

///|
/// Bytes currently held for a straddling object header.
pub fn SubgroupReader::buffered(self : SubgroupReader) -> Int32 {
  self.carry.length() + self.cur.props.length()
}

///|
fn SubgroupReader::parse_object_header(
  self : SubgroupReader,
  v : BytesView,
) -> HeaderParse? raise WireError {
  if self.stream_ended {
    raise WireError(
      err_malformed_object, "trailing object after EndOfGroup/EndOfTrack",
    )
  }
  let mut off = 0
  guard decode_varint(v) is Some((delta, n0)) else { return None }
  off += n0
  let mut props_start = 0
  let mut props_len = 0
  if self.hdr.has_properties {
    guard decode_varint(v[off:]) is Some((pl, n1)) else { return None }
    if pl > self.max_properties.to_uint64() {
      raise WireError(
        err_field_length_exceeded, "object properties exceed local limit",
      )
    }
    off += n1
    props_start = off
    props_len = pl.to_int()
    if v.length() - off < props_len {
      return None
    }
    validate_object_properties(v[props_start:props_start + props_len])
    off += props_len
  }
  guard decode_varint(v[off:]) is Some((plen, n2)) else { return None }
  off += n2
  let payload_len = checked_payload_len(plen)
  let mut status = obj_status_normal
  if payload_len == 0 {
    guard decode_varint(v[off:]) is Some((st, n3)) else { return None }
    off += n3
    status = st
  }
  validate_status(status, props_len)
  // Object ID: first object = delta; later = prev + delta + 1 (overflow => error).
  let object_id = if self.has_prev {
    if self.prev_object_id == 0xFFFF_FFFF_FFFF_FFFFUL ||
      delta > 0xFFFF_FFFF_FFFF_FFFEUL - self.prev_object_id {
      raise WireError(err_delta_encoding_overflow, "Object ID overflow")
    }
    self.prev_object_id + delta + 1UL
  } else {
    delta
  }
  if !self.has_prev && self.hdr.subgroup_id_mode == FirstObjectId {
    self.subgroup_id = object_id
  }
  if status == obj_status_end_of_group || status == obj_status_end_of_track {
    self.stream_ended = true
  }
  self.has_prev = true
  self.prev_object_id = object_id
  self.cur.group_id = self.hdr.group_id
  self.cur.subgroup_id = self.subgroup_id
  self.cur.object_id = object_id
  self.cur.priority = self.hdr.priority
  self.cur.status = status
  self.cur.payload_len = payload_len
  self.cur.delivered = 0
  Some({ used: off, props_start, props_len, })
}

///|
fn SubgroupReader::chunk(
  self : SubgroupReader,
  props : BytesView,
  data : BytesView,
) -> ObjectChunk {
  {
    delivery: Subgroup,
    track_alias: self.hdr.track_alias,
    request_id: 0UL,
    group_id: self.cur.group_id,
    subgroup_id: self.cur.subgroup_id,
    object_id: self.cur.object_id,
    priority: self.cur.priority,
    default_priority: self.hdr.default_priority,
    end_of_group: self.cur.status == obj_status_end_of_group,
    status: self.cur.status,
    properties: props,
    payload_len: self.cur.payload_len,
    offset: self.cur.delivered,
    data,
  }
}

///|
/// Feed bytes following the stream header. FIN inside an object raises `TRUNCATED_OBJECT`.
pub fn SubgroupReader::feed(
  self : SubgroupReader,
  input : BytesView,
  fin : Bool,
  on_object : (ObjectChunk) -> Unit,
) -> Unit raise WireError {
  if self.finished {
    if input.length() > 0 {
      raise WireError(err_protocol_violation, "data after FIN")
    }
    return
  }
  let mut v = input
  while true {
    if self.in_payload {
      let left = self.cur.payload_len - self.cur.delivered
      let take = if v.length() < left { v.length() } else { left }
      if take == 0 {
        break
      }
      let props = if self.cur.props_sent {
        v[0:0]
      } else {
        self.cur.props_sent = true
        self.cur.props[:]
      }
      on_object(self.chunk(props, v[0:take]))
      self.cur.delivered += take
      v = v[take:]
      if self.cur.delivered == self.cur.payload_len {
        self.in_payload = false
        self.cur.props = b""
      }
      continue
    }
    if v.length() == 0 {
      break
    }
    // Parse the next object header, either directly from `v` or from carry + `v`.
    let (src, parsed, consumed_from_v) = if self.carry.length() == 0 {
      match self.parse_object_header(v) {
        Some(p) => (v, p, p.used)
        None => {
          self.carry.write_bytesview(v)
          v = v[v.length():]
          break
        }
      }
    } else {
      let old = self.carry.length()
      let room = object_header_limit(self.max_properties) - old
      let add = if v.length() < room { v.length() } else { room }
      self.carry.write_bytesview(v[0:add])
      let joined = self.carry.to_bytes()
      match self.parse_object_header(joined[:]) {
        Some(p) => {
          self.carry.reset()
          (joined[:], p, p.used - old)
        }
        None => {
          if add == room {
            raise WireError(err_malformed_object, "object header exceeds limit")
          }
          v = v[add:]
          break
        }
      }
    }
    v = v[consumed_from_v:]
    let props = src[parsed.props_start:parsed.props_start + parsed.props_len]
    if self.cur.payload_len == 0 {
      on_object(self.chunk(props, v[0:0]))
      continue
    }
    let take = if v.length() < self.cur.payload_len {
      v.length()
    } else {
      self.cur.payload_len
    }
    if take > 0 {
      on_object(self.chunk(props, v[0:take]))
      self.cur.delivered = take
      v = v[take:]
      self.cur.props_sent = true
    } else {
      self.cur.props = props.to_owned()
      self.cur.props_sent = false
    }
    if self.cur.delivered < self.cur.payload_len {
      self.in_payload = true
      if take > 0 {
        self.cur.props = b""
      }
    }
  }
  if self.carry.length() > object_header_limit(self.max_properties) {
    raise WireError(err_malformed_object, "object header exceeds limit")
  }
  if fin {
    if self.in_payload || self.carry.length() > 0 {
      raise WireError(err_truncated_object, "FIN inside an object")
    }
    self.finished = true
  }
}

// ---------------------------------------------------------------------------
// Fetch stream reader (§11.4)
// ---------------------------------------------------------------------------
