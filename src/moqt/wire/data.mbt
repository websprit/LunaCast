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
  // length + status: at most 7 varints (8 bytes each) plus one priority byte.
  max_properties + 57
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
pub fn encode_subgroup_header(
  buf : Buffer,
  hdr : SubgroupHeader,
) -> Unit raise WireError {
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
pub fn encode_fetch_header(
  buf : Buffer,
  request_id : UInt64,
) -> Unit raise WireError {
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
  priv mut finished : Bool
}

///|
pub fn SubgroupReader::new(
  hdr : SubgroupHeader,
  max_properties~ : Int32 = default_max_object_properties,
) -> SubgroupReader {
  {
    hdr,
    max_properties,
    carry: Buffer(capacity=0),
    cur: PendingObject::new(),
    in_payload: false,
    has_prev: false,
    prev_object_id: 0UL,
    subgroup_id: hdr.subgroup_id,
    finished: false,
  }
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

///|
/// Incremental reader for the entries that follow a `FETCH_HEADER`. `descending` reflects the
/// `GROUP_ORDER` of the request (Ascending when absent).
pub struct FetchReader {
  request_id : UInt64
  priv descending : Bool
  priv max_properties : Int32
  priv carry : Buffer
  priv cur : PendingObject
  priv mut in_payload : Bool
  priv mut has_entry : Bool
  priv mut has_object : Bool
  priv mut prior_group : UInt64
  priv mut prior_object : UInt64
  priv mut prior_subgroup : UInt64
  priv mut prior_priority : Byte
  priv mut finished : Bool
}

///|
pub fn FetchReader::new(
  request_id : UInt64,
  descending~ : Bool = false,
  max_properties~ : Int32 = default_max_object_properties,
) -> FetchReader {
  {
    request_id,
    descending,
    max_properties,
    carry: Buffer(capacity=0),
    cur: PendingObject::new(),
    in_payload: false,
    has_entry: false,
    has_object: false,
    prior_group: 0UL,
    prior_object: 0UL,
    prior_subgroup: 0UL,
    prior_priority: b'\x00',
    finished: false,
  }
}

///|
pub fn FetchReader::buffered(self : FetchReader) -> Int32 {
  self.carry.length() + self.cur.props.length()
}

///|
fn add_checked(a : UInt64, b : UInt64) -> UInt64 raise WireError {
  if b > 0xFFFF_FFFF_FFFF_FFFFUL - a {
    raise WireError(err_delta_encoding_overflow, "delta overflow")
  }
  a + b
}

///|
fn FetchReader::group_step(
  self : FetchReader,
  base : UInt64,
  step : UInt64,
) -> UInt64 raise WireError {
  if self.descending {
    if step > base {
      raise WireError(err_delta_encoding_overflow, "Group ID below zero")
    }
    base - step
  } else {
    add_checked(base, step)
  }
}

///|
/// Returns header parse info; `cur.status` holds the indicator for markers.
fn FetchReader::parse_entry(
  self : FetchReader,
  v : BytesView,
) -> HeaderParse? raise WireError {
  let mut off = 0
  guard decode_varint(v) is Some((flags, n0)) else { return None }
  off += n0
  if flags >= 0x80UL {
    let mut group = self.prior_group
    let mut object = self.prior_object
    if flags == fetch_end_of_group || flags == fetch_end_of_track {
      if !self.has_entry {
        raise WireError(
          err_malformed_object, "End of Group/Track without prior object",
        )
      }
      // §11.4.2.2: For both 0x80 (End of Group) and 0x81 (End of Track),
      // the prior Object ID becomes 2^64 - 1.
      self.prior_object = 0xFFFF_FFFF_FFFF_FFFFUL
    } else if flags == fetch_end_of_nonexistent_range ||
      flags == fetch_end_of_unknown_range ||
      flags == fetch_end_of_timed_out_range ||
      flags == fetch_end_of_gone_range {
      guard decode_varint(v[off:]) is Some((gd, n1)) else { return None }
      off += n1
      guard decode_varint(v[off:]) is Some((od, n2)) else { return None }
      off += n2
      if !self.has_entry {
        group = gd
        object = od
      } else {
        group = self.group_step(self.prior_group, gd)
        object = if gd == 0UL {
          add_checked(add_checked(self.prior_object, od), 1UL)
        } else {
          od
        }
      }
      self.prior_group = group
      self.prior_object = object
    } else {
      raise WireError(
        err_malformed_object, "unknown Serialization Flags indicator",
      )
    }
    self.has_entry = true
    self.cur.group_id = group
    self.cur.subgroup_id = 0UL
    self.cur.object_id = object
    self.cur.priority = b'\x00'
    self.cur.status = flags
    self.cur.payload_len = 0
    self.cur.delivered = 0
    return Some({ used: off, props_start: off, props_len: 0, })
  }
  let mode = flags & 0x3UL
  let obj_present = (flags & 0x04UL) != 0UL
  let grp_present = (flags & 0x08UL) != 0UL
  let prio_present = (flags & 0x10UL) != 0UL
  let props_present = (flags & 0x20UL) != 0UL
  let datagram = (flags & 0x40UL) != 0UL
  if !self.has_entry && (!obj_present || !grp_present) {
    raise WireError(
      err_malformed_object, "first fetch object must carry Group and Object ID",
    )
  }
  let mut gdelta = 0UL
  if grp_present {
    guard decode_varint(v[off:]) is Some((gd, n)) else { return None }
    gdelta = gd
    off += n
  }
  let mut subgroup = 0UL
  if !datagram {
    match mode {
      0UL => ()
      1UL | 2UL =>
        if !self.has_object {
          raise WireError(
            err_malformed_object, "prior Subgroup ID does not exist",
          )
        } else if mode == 1UL {
          subgroup = self.prior_subgroup
        } else {
          subgroup = add_checked(self.prior_subgroup, 1UL)
        }
      _ => {
        guard decode_varint(v[off:]) is Some((sg, n)) else { return None }
        subgroup = sg
        off += n
      }
    }
  }
  let mut odelta = 0UL
  if obj_present {
    guard decode_varint(v[off:]) is Some((od, n)) else { return None }
    odelta = od
    off += n
  }
  let mut priority = self.prior_priority
  if prio_present {
    if off >= v.length() {
      return None
    }
    priority = v.unsafe_get(off)
    off += 1
  } else if !self.has_object {
    raise WireError(err_malformed_object, "prior Priority does not exist")
  }
  let mut props_start = off
  let mut props_len = 0
  if props_present {
    guard decode_varint(v[off:]) is Some((pl, n)) else { return None }
    if pl > self.max_properties.to_uint64() {
      raise WireError(
        err_field_length_exceeded, "object properties exceed local limit",
      )
    }
    off += n
    props_start = off
    props_len = pl.to_int()
    if v.length() - off < props_len {
      return None
    }
    off += props_len
  }
  guard decode_varint(v[off:]) is Some((plen, n)) else { return None }
  off += n
  let payload_len = checked_payload_len(plen)
  // All fields are present: resolve IDs (§11.4.1.1).
  let (group, object) = if !self.has_entry {
    (gdelta, odelta)
  } else if grp_present {
    let g = self.group_step(self.prior_group, add_checked(gdelta, 1UL))
    let o = if obj_present {
      odelta
    } else {
      add_checked(self.prior_object, 1UL)
    }
    (g, o)
  } else {
    let o = if obj_present {
      add_checked(add_checked(self.prior_object, odelta), 2UL)
    } else {
      add_checked(self.prior_object, 1UL)
    }
    (self.prior_group, o)
  }
  self.has_entry = true
  self.has_object = true
  self.prior_group = group
  self.prior_object = object
  self.prior_subgroup = subgroup
  self.prior_priority = priority
  self.cur.group_id = group
  self.cur.subgroup_id = subgroup
  self.cur.object_id = object
  self.cur.priority = priority
  self.cur.status = obj_status_normal
  self.cur.payload_len = payload_len
  self.cur.delivered = 0
  Some({ used: off, props_start, props_len, })
}

///|
fn FetchReader::chunk(
  self : FetchReader,
  props : BytesView,
  data : BytesView,
) -> ObjectChunk {
  {
    delivery: Fetch,
    track_alias: 0UL,
    request_id: self.request_id,
    group_id: self.cur.group_id,
    subgroup_id: self.cur.subgroup_id,
    object_id: self.cur.object_id,
    priority: self.cur.priority,
    default_priority: false,
    status: self.cur.status,
    properties: props,
    payload_len: self.cur.payload_len,
    offset: self.cur.delivered,
    data,
  }
}

///|
/// Feed bytes following the `FETCH_HEADER`. FIN inside an entry raises `TRUNCATED_OBJECT`.
pub fn FetchReader::feed(
  self : FetchReader,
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
    let (src, parsed, consumed_from_v) = if self.carry.length() == 0 {
      match self.parse_entry(v) {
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
      match self.parse_entry(joined[:]) {
        Some(p) => {
          self.carry.reset()
          (joined[:], p, p.used - old)
        }
        None => {
          if add == room {
            raise WireError(
              err_malformed_object, "fetch entry header exceeds limit",
            )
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
  if fin {
    if self.in_payload || self.carry.length() > 0 {
      raise WireError(err_truncated_object, "FIN inside a fetch entry")
    }
    self.finished = true
  }
}

// ---------------------------------------------------------------------------
// Datagrams (§11.2.1, §11.5.2)
// ---------------------------------------------------------------------------

///|
/// Parse an `OBJECT_DATAGRAM`. Returns `None` for padding datagrams.
pub fn parse_object_datagram(raw : BytesView) -> ObjectChunk? raise WireError {
  let c = Cursor::new(raw, err_malformed_object)
  let t = c.u64()
  if t == datagram_type_padding {
    return None
  }
  if (t & 0xFFFF_FFFF_FFFF_FFD0UL) != 0UL {
    raise WireError(
      err_invalid_stream_header, "OBJECT_DATAGRAM reserved or unknown bit set",
    )
  }
  let has_props = (t & 0x01UL) != 0UL
  let end_of_group = (t & 0x02UL) != 0UL
  let zero_object_id = (t & 0x04UL) != 0UL
  let default_priority = (t & 0x08UL) != 0UL
  let has_status = (t & 0x20UL) != 0UL
  if has_status && end_of_group {
    raise WireError(
      err_invalid_stream_header, "OBJECT_DATAGRAM STATUS with END_OF_GROUP",
    )
  }
  let track_alias = c.u64()
  let group = c.u64()
  let object = if zero_object_id { 0UL } else { c.u64() }
  let priority = if default_priority { b'\x00' } else { c.byte() }
  let mut props = raw[0:0]
  if has_props {
    props = c.len_view(max_object_payload_bytes, err_malformed_object)
    if props.length() == 0 {
      raise WireError(
        err_malformed_object, "PROPERTIES bit with empty properties",
      )
    }
  }
  let mut status = obj_status_normal
  let mut payload = raw[0:0]
  if has_status {
    status = c.u64()
    validate_status(status, props.length())
    if c.remaining() != 0 {
      raise WireError(
        err_malformed_object, "trailing bytes after Object Status",
      )
    }
  } else {
    payload = raw[c.off:]
  }
  Some({
    delivery: Datagram,
    track_alias,
    request_id: 0UL,
    group_id: group,
    subgroup_id: 0UL,
    object_id: object,
    priority,
    default_priority,
    status,
    properties: props,
    payload_len: payload.length(),
    offset: 0,
    data: payload,
  })
}

///|
/// Datagram encode input.
#valtype
pub(all) struct DatagramObject {
  track_alias : UInt64
  group_id : UInt64
  object_id : UInt64
  /// `None` sets DEFAULT_PRIORITY.
  priority : Byte?
  end_of_group : Bool
  /// `Some(status)` sends an Object Status instead of a payload.
  status : UInt64?
  properties : BytesView
  payload : BytesView
}

///|
/// Zero-boxing `OBJECT_DATAGRAM` encoder taking scalar flags directly.
pub fn encode_datagram_raw(
  buf : Buffer,
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  default_priority : Bool,
  priority : Byte,
  end_of_group : Bool,
  has_status : Bool,
  status : UInt64,
  properties : BytesView,
  payload : BytesView,
) -> Unit raise WireError {
  let mut t = 0UL
  if properties.length() > 0 {
    t = t | 0x01UL
  }
  if end_of_group {
    t = t | 0x02UL
  }
  if object_id == 0UL {
    t = t | 0x04UL
  }
  if default_priority {
    t = t | 0x08UL
  }
  if has_status {
    if end_of_group {
      raise WireError(
        err_internal_error, "STATUS datagram cannot set END_OF_GROUP",
      )
    }
    if payload.length() > 0 {
      raise WireError(
        err_internal_error, "STATUS datagram cannot carry payload",
      )
    }
    validate_status(status, properties.length())
    t = t | 0x20UL
  }
  write_varint(buf, t)
  write_varint(buf, track_alias)
  write_varint(buf, group_id)
  if object_id != 0UL {
    write_varint(buf, object_id)
  }
  if !default_priority {
    buf.write_byte(priority)
  }
  if properties.length() > 0 {
    write_len_bytes(buf, properties)
  }
  if has_status {
    write_varint(buf, status)
  } else {
    buf.write_bytesview(payload)
  }
}

///|
pub fn encode_object_datagram(
  buf : Buffer,
  d : DatagramObject,
) -> Unit raise WireError {
  let (default_prio, prio) = match d.priority {
    None => (true, b'\x00')
    Some(p) => (false, p)
  }
  let (has_st, st) = match d.status {
    None => (false, obj_status_normal)
    Some(s) => (true, s)
  }
  encode_datagram_raw(
    buf,
    d.track_alias,
    d.group_id,
    d.object_id,
    default_prio,
    prio,
    d.end_of_group,
    has_st,
    st,
    d.properties,
    d.payload,
  )
}

// ---------------------------------------------------------------------------
// Writers that track delta state
// ---------------------------------------------------------------------------

///|
/// Serializes objects on one Subgroup stream, computing Object ID deltas.
pub struct SubgroupWriter {
  hdr : SubgroupHeader
  priv mut has_prev : Bool
  priv mut prev_object_id : UInt64
}

///|
pub fn SubgroupWriter::new(hdr : SubgroupHeader) -> SubgroupWriter {
  { hdr, has_prev: false, prev_object_id: 0UL, }
}

///|
pub fn SubgroupWriter::write_header(
  self : SubgroupWriter,
  buf : Buffer,
) -> Unit raise WireError {
  encode_subgroup_header(buf, self.hdr)
}

///|
/// Write the delta/properties/length prefix of one object without copying `payload`.
/// For non-empty payloads (`payload_len > 0`), the caller streams `payload_len` bytes
/// immediately after the written prefix. For empty payloads, `status` is encoded inline.
pub fn SubgroupWriter::write_object_prefix(
  self : SubgroupWriter,
  buf : Buffer,
  object_id : UInt64,
  properties : BytesView,
  payload_len : Int32,
  status~ : UInt64 = obj_status_normal,
) -> Unit raise WireError {
  if payload_len < 0 {
    raise WireError(err_internal_error, "negative payload length")
  }
  let delta = if self.has_prev {
    if object_id <= self.prev_object_id {
      raise WireError(
        err_internal_error, "Object IDs must increase within a subgroup",
      )
    }
    object_id - self.prev_object_id - 1UL
  } else {
    object_id
  }
  if properties.length() > 0 && !self.hdr.has_properties {
    raise WireError(
      err_internal_error, "properties require the PROPERTIES header bit",
    )
  }
  if payload_len > 0 && status != obj_status_normal {
    raise WireError(
      err_internal_error, "non-normal status requires an empty payload",
    )
  }
  validate_status(status, properties.length())
  write_varint(buf, delta)
  if self.hdr.has_properties {
    write_len_bytes(buf, properties)
  }
  write_varint(buf, payload_len.to_uint64())
  if payload_len == 0 {
    write_varint(buf, status)
  }
  self.has_prev = true
  self.prev_object_id = object_id
}

///|
/// Write one object. Object IDs must strictly increase; `status` applies only to empty payloads.
pub fn SubgroupWriter::write_object(
  self : SubgroupWriter,
  buf : Buffer,
  object_id : UInt64,
  properties : BytesView,
  payload : BytesView,
  status~ : UInt64 = obj_status_normal,
) -> Unit raise WireError {
  self.write_object_prefix(
    buf,
    object_id,
    properties,
    payload.length(),
    status~,
  )
  if payload.length() > 0 {
    buf.write_bytesview(payload)
  }
}

///|
/// Serializes objects on one Fetch stream using the smallest Serialization Flags encoding.
pub struct FetchWriter {
  priv descending : Bool
  priv mut has_entry : Bool
  priv mut has_object : Bool
  priv mut prior_group : UInt64
  priv mut prior_object : UInt64
  priv mut prior_subgroup : UInt64
  priv mut prior_priority : Byte
}

///|
pub fn FetchWriter::new(descending~ : Bool = false) -> FetchWriter {
  {
    descending,
    has_entry: false,
    has_object: false,
    prior_group: 0UL,
    prior_object: 0UL,
    prior_subgroup: 0UL,
    prior_priority: b'\x00',
  }
}

///|
/// Write one fetched object. `subgroup_id == None` marks a Datagram-mode object.
pub fn FetchWriter::write_object(
  self : FetchWriter,
  buf : Buffer,
  group_id : UInt64,
  subgroup_id : UInt64?,
  object_id : UInt64,
  priority : Byte,
  properties : BytesView,
  payload : BytesView,
) -> Unit raise WireError {
  let mut flags = 0UL
  let mut write_group : UInt64? = None
  let mut write_object_field : UInt64? = None
  let mut write_subgroup : UInt64? = None
  if !self.has_entry {
    flags = flags | 0x0CUL
    write_group = Some(group_id)
    write_object_field = Some(object_id)
  } else {
    let same_group = group_id == self.prior_group
    if !same_group {
      let step = if self.descending {
        if group_id >= self.prior_group {
          raise WireError(
            err_internal_error, "descending fetch requires decreasing groups",
          )
        }
        self.prior_group - group_id
      } else {
        if group_id <= self.prior_group {
          raise WireError(
            err_internal_error, "ascending fetch requires increasing groups",
          )
        }
        group_id - self.prior_group
      }
      flags = flags | 0x08UL
      write_group = Some(step - 1UL)
      if self.prior_object != 0xFFFF_FFFF_FFFF_FFFFUL &&
        object_id == self.prior_object + 1UL {
        ()
      } else {
        flags = flags | 0x04UL
        write_object_field = Some(object_id)
      }
    } else if self.prior_object != 0xFFFF_FFFF_FFFF_FFFFUL &&
      object_id == self.prior_object + 1UL {
      ()
    } else {
      if self.prior_object > 0xFFFF_FFFF_FFFF_FFFDUL ||
        object_id < self.prior_object + 2UL {
        raise WireError(
          err_internal_error, "Object IDs must increase within a group",
        )
      }
      flags = flags | 0x04UL
      write_object_field = Some(object_id - self.prior_object - 2UL)
    }
  }
  match subgroup_id {
    None => flags = flags | 0x40UL
    Some(sg) =>
      if sg == 0UL {
        ()
      } else if self.has_object && sg == self.prior_subgroup {
        flags = flags | 0x01UL
      } else if self.has_object &&
        self.prior_subgroup != 0xFFFF_FFFF_FFFF_FFFFUL &&
        sg == self.prior_subgroup + 1UL {
        flags = flags | 0x02UL
      } else {
        flags = flags | 0x03UL
        write_subgroup = Some(sg)
      }
  }
  if !self.has_object || priority != self.prior_priority {
    flags = flags | 0x10UL
  }
  if properties.length() > 0 {
    flags = flags | 0x20UL
  }
  write_varint(buf, flags)
  if write_group is Some(g) {
    write_varint(buf, g)
  }
  if write_subgroup is Some(s) {
    write_varint(buf, s)
  }
  if write_object_field is Some(o) {
    write_varint(buf, o)
  }
  if (flags & 0x10UL) != 0UL {
    buf.write_byte(priority)
  }
  if properties.length() > 0 {
    write_len_bytes(buf, properties)
  }
  write_varint(buf, payload.length().to_uint64())
  buf.write_bytesview(payload)
  self.has_entry = true
  self.has_object = true
  self.prior_group = group_id
  self.prior_object = object_id
  self.prior_subgroup = match subgroup_id {
    Some(sg) => sg
    None => 0UL
  }
  self.prior_priority = priority
}

///|
/// Write an End of Group (`0x80`) or End of Track (`0x81`) indicator.
pub fn FetchWriter::write_end(
  self : FetchWriter,
  buf : Buffer,
  end_of_track : Bool,
) -> Unit raise WireError {
  if !self.has_entry {
    raise WireError(
      err_internal_error, "End of Group/Track requires a prior object",
    )
  }
  if end_of_track {
    write_varint(buf, fetch_end_of_track)
  } else {
    write_varint(buf, fetch_end_of_group)
  }
  // §11.4.2.2: The prior Object ID becomes 2^64 - 1 after End of Group or Track.
  self.prior_object = 0xFFFF_FFFF_FFFF_FFFFUL
}

///|
/// Write an End of Range indicator (`0x8C`, `0x10C`, `0x20C`, or `0x40C`, §11.4.2).
pub fn FetchWriter::write_end_of_range(
  self : FetchWriter,
  buf : Buffer,
  indicator : UInt64,
  group_id : UInt64,
  object_id : UInt64,
) -> Unit raise WireError {
  if indicator != fetch_end_of_nonexistent_range &&
    indicator != fetch_end_of_unknown_range &&
    indicator != fetch_end_of_timed_out_range &&
    indicator != fetch_end_of_gone_range {
    raise WireError(err_internal_error, "invalid End of Range indicator")
  }
  let (gd, od) = if !self.has_entry {
    (group_id, object_id)
  } else if group_id == self.prior_group {
    if object_id <= self.prior_object {
      raise WireError(
        err_internal_error, "End of Range Object ID must advance in same group",
      )
    }
    (0UL, object_id - self.prior_object - 1UL)
  } else {
    let step = if self.descending {
      if group_id >= self.prior_group {
        raise WireError(
          err_internal_error, "descending End of Range requires decreasing group",
        )
      }
      self.prior_group - group_id
    } else {
      if group_id <= self.prior_group {
        raise WireError(
          err_internal_error, "ascending End of Range requires increasing group",
        )
      }
      group_id - self.prior_group
    }
    (step, object_id)
  }
  write_varint(buf, indicator)
  write_varint(buf, gd)
  write_varint(buf, od)
  self.has_entry = true
  self.prior_group = group_id
  self.prior_object = object_id
}
