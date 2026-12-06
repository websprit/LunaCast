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
  priv mut last_was_object : Bool
  priv mut prior_group : UInt64
  priv mut prior_object : UInt64
  priv mut prior_subgroup : UInt64
  priv mut prior_priority : Byte
  priv mut track_ended : Bool
  priv mut finished : Bool
}

///|
pub fn FetchReader::new(
  request_id : UInt64,
  descending~ : Bool = false,
  max_properties~ : Int32 = default_max_object_properties,
) -> FetchReader {
  let safe_max_props = if max_properties < 0 { 0 } else { max_properties }
  {
    request_id,
    descending,
    max_properties: safe_max_props,
    carry: Buffer(capacity=0),
    cur: PendingObject::new(),
    in_payload: false,
    has_entry: false,
    has_object: false,
    last_was_object: false,
    prior_group: 0UL,
    prior_object: 0UL,
    prior_subgroup: 0UL,
    prior_priority: b'\x00',
    track_ended: false,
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
  if self.track_ended {
    raise WireError(
      err_malformed_object, "trailing fetch entry after EndOfTrack",
    )
  }
  let mut off = 0
  guard decode_varint(v) is Some((flags, n0)) else { return None }
  off += n0
  if flags >= 0x80UL {
    let mut group = self.prior_group
    let mut object = self.prior_object
    if flags == fetch_end_of_group || flags == fetch_end_of_track {
      if !self.has_entry ||
        (flags == fetch_end_of_group && !self.last_was_object) {
        raise WireError(
          err_malformed_object, "End of Group/Track without immediately preceding object",
        )
      }
      if flags == fetch_end_of_track {
        self.track_ended = true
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
    self.last_was_object = false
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
    validate_object_properties(v[props_start:props_start + props_len])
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
  self.last_was_object = true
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
    end_of_group: self.cur.status == fetch_end_of_group,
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
  if self.carry.length() > object_header_limit(self.max_properties) {
    raise WireError(err_malformed_object, "fetch entry header exceeds limit")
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
    validate_object_properties(props)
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
    end_of_group: end_of_group || status == obj_status_end_of_group,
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
) -> Unit {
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
  priv mut last_was_object : Bool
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
    last_was_object: false,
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
  self.last_was_object = true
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
  if !self.has_entry || (!end_of_track && !self.last_was_object) {
    raise WireError(
      err_internal_error, "End of Group/Track requires a prior object",
    )
  }
  if end_of_track {
    write_varint(buf, fetch_end_of_track)
  } else {
    write_varint(buf, fetch_end_of_group)
  }
  self.last_was_object = false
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
  self.last_was_object = false
  self.prior_group = group_id
  self.prior_object = object_id
}
