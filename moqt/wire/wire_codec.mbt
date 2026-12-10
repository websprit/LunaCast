///|
fn namespace_bytes(ns : TrackNamespace) -> Int32 raise WireError {
  if ns.parts.length() > max_namespace_fields {
    raise WireError(
      err_invalid_track_namespace, "more than 32 namespace fields",
    )
  }
  let mut total = 0
  for p in ns.parts {
    if p.length() == 0 {
      raise WireError(err_invalid_track_namespace, "empty namespace field")
    }
    total += p.length()
    if total > max_full_track_name_bytes {
      raise WireError(
        err_field_length_exceeded, "track namespace exceeds 4096 bytes",
      )
    }
  }
  total
}

///|
fn write_namespace(buf : Buffer, ns : TrackNamespace) -> Unit raise WireError {
  ignore(namespace_bytes(ns))
  write_varint(buf, ns.parts.length().to_uint64())
  for p in ns.parts {
    write_len_bytes(buf, p[:])
  }
}

///|
fn Cursor::track_ns(self : Cursor) -> TrackNamespace raise WireError {
  let count = self.u64()
  if count > max_namespace_fields.to_uint64() {
    raise WireError(
      err_invalid_track_namespace, "more than 32 namespace fields",
    )
  }
  let n = count.to_int()
  let parts : Array[Bytes] = Array(capacity=n)
  let mut total = 0
  for _i = 0; _i < n; _i = _i + 1 {
    let f = self.len_view(max_full_track_name_bytes, err_field_length_exceeded)
    if f.length() == 0 {
      raise WireError(err_invalid_track_namespace, "empty namespace field")
    }
    total += f.length()
    if total > max_full_track_name_bytes {
      raise WireError(
        err_field_length_exceeded, "track namespace exceeds 4096 bytes",
      )
    }
    parts.push(f.to_owned())
  }
  { parts, }
}

///|
fn validate_track_name(
  ns_bytes : Int32,
  name : BytesView,
) -> Unit raise WireError {
  if name.length() == 0 {
    raise WireError(err_protocol_violation, "empty track name")
  }
  if ns_bytes + name.length() > max_full_track_name_bytes {
    raise WireError(
      err_field_length_exceeded, "full track name exceeds 4096 bytes",
    )
  }
}

///|
fn write_full_track(buf : Buffer, t : FullTrackName) -> Unit raise WireError {
  let nsb = namespace_bytes(t.track_ns)
  validate_track_name(nsb, t.name[:])
  write_namespace(buf, t.track_ns)
  write_len_bytes(buf, t.name[:])
}

///|
fn Cursor::full_track(self : Cursor) -> FullTrackName raise WireError {
  let ns = self.track_ns()
  let nsb = namespace_bytes(ns)
  let name = self.len_view(max_full_track_name_bytes, err_field_length_exceeded)
  validate_track_name(nsb, name)
  { track_ns: ns, name: name.to_owned(), }
}

///|
fn Cursor::suffix_and_name(
  self : Cursor,
) -> (TrackNamespace, Bytes) raise WireError {
  let ns = self.track_ns()
  let nsb = namespace_bytes(ns)
  let name = self.len_view(max_full_track_name_bytes, err_field_length_exceeded)
  validate_track_name(nsb, name)
  (ns, name.to_owned())
}

// ---------------------------------------------------------------------------
// Key-Value-Pairs (§8.3)
// ---------------------------------------------------------------------------

///|
/// Encode KVPs in ascending type order using `Delta Type`. Rejects parity mismatches and
/// values longer than 65535 bytes.
pub fn encode_kvps(
  buf : Buffer,
  kvps : Array[KeyValuePair],
) -> Unit raise WireError {
  let sorted : Array[KeyValuePair] = Array(capacity=kvps.length())
  for kv in kvps {
    match kv {
      IntPair(k, _) =>
        if (k & 1UL) != 0UL {
          raise WireError(
            err_malformed_key_value, "IntPair requires an even type",
          )
        }
      BytesPair(k, b) =>
        if (k & 1UL) != 1UL || b.length() > max_kvp_value_bytes {
          raise WireError(
            err_malformed_key_value, "BytesPair requires an odd type and <= 65535 bytes",
          )
        }
    }
    sorted.push(kv)
  }
  // Stable insertion sort: N is small and duplicates of unknown types keep their order.
  for i = 1; i < sorted.length(); i = i + 1 {
    let item = sorted[i]
    let ikey = item.key()
    let mut j = i - 1
    while j >= 0 && sorted[j].key() > ikey {
      sorted[j + 1] = sorted[j]
      j -= 1
    }
    sorted[j + 1] = item
  }
  let mut prev = 0UL
  for kv in sorted {
    let k = kv.key()
    write_varint(buf, k - prev)
    prev = k
    match kv {
      IntPair(_, v) => write_varint(buf, v)
      BytesPair(_, b) => write_len_bytes(buf, b[:])
    }
  }
}

///|
/// Visit KVPs spanning all of `view` without allocation. `trunc_code` selects the termination
/// code for truncation (e.g. `MALFORMED_MESSAGE` vs `MALFORMED_OBJECT`).
pub fn each_kvp(
  view : BytesView,
  trunc_code : UInt64,
  f : (UInt64, UInt64, BytesView) -> Unit raise WireError,
) -> Unit raise WireError {
  let c = Cursor::new(view, trunc_code)
  let mut prev = 0UL
  while c.remaining() > 0 {
    let delta = c.u64()
    if delta > 0xFFFF_FFFF_FFFF_FFFFUL - prev {
      raise WireError(
        err_delta_encoding_overflow, "Key-Value-Pair type overflow",
      )
    }
    let k = prev + delta
    prev = k
    if (k & 1UL) == 0UL {
      f(k, c.u64(), view[0:0])
    } else {
      let v = c.len_view(max_kvp_value_bytes, err_field_length_exceeded)
      f(k, 0UL, v)
    }
  }
}

///|
/// Decode KVPs spanning all of `view` into an owned array.
pub fn decode_kvps(
  view : BytesView,
  trunc_code : UInt64,
) -> Array[KeyValuePair] raise WireError {
  let out : Array[KeyValuePair] = []
  each_kvp(view, trunc_code, fn(k, iv, bv) {
    if (k & 1UL) == 0UL {
      out.push(IntPair(k, iv))
    } else {
      out.push(BytesPair(k, bv.to_owned()))
    }
  })
  out
}

// ---------------------------------------------------------------------------
// Message Parameters (§9.19)
// ---------------------------------------------------------------------------

///|
priv enum ParamKind {
  KVarInt
  KU8
  KLoc
  KLenBytes
  KNamespace
  KLocFilter
  KNested
}

///|
fn param_kind(t : UInt64) -> ParamKind? {
  match t {
    0x02UL | 0x04UL | 0x06UL | 0x08UL | 0x0AUL | 0x32UL | 0x36UL =>
      Some(KVarInt)
    0x11UL | 0x20UL | 0x22UL | 0x35UL => Some(KU8)
    0x09UL => Some(KLoc)
    0x03UL | 0x25UL | 0x26UL | 0x27UL | 0x28UL | 0x29UL => Some(KLenBytes)
    0x34UL => Some(KNamespace)
    0x21UL => Some(KLocFilter)
    0x23UL => Some(KNested)
    _ => None
  }
}

///|
/// Parameter types permitted in each message (§9.3-§9.17) and inside `FILL_PARAMETERS`
/// (§9.19.15). `msg_type == param_fill_parameters` selects the nested scope.
fn param_allowed(msg_type : UInt64, t : UInt64) -> Bool {
  if msg_type == msg_subscribe {
    t
    is (0x02UL
    | 0x03UL
    | 0x04UL
    | 0x06UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x23UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x32UL
    | 0x35UL)
  } else if msg_type == msg_subscribe_ok || msg_type == msg_request_ok {
    t is (0x08UL | 0x09UL)
  } else if msg_type == msg_publish {
    t
    is (0x02UL
    | 0x03UL
    | 0x06UL
    | 0x08UL
    | 0x09UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x23UL
    | 0x36UL)
  } else if msg_type == msg_publish_state_notify {
    t is (0x09UL | 0x11UL | 0x21UL)
  } else if msg_type == msg_fetch {
    t
    is (0x03UL
    | 0x0AUL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x35UL)
  } else if msg_type == msg_track_status {
    t is (0x03UL | 0x35UL)
  } else if msg_type == msg_publish_namespace ||
    msg_type == msg_subscribe_namespace {
    t == 0x03UL
  } else if msg_type == msg_subscribe_tracks {
    t
    is (0x02UL
    | 0x03UL
    | 0x06UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x23UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x29UL
    | 0x35UL)
  } else if msg_type == msg_request_update {
    t
    is (0x02UL
    | 0x03UL
    | 0x06UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x23UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x29UL
    | 0x32UL
    | 0x34UL)
  } else if msg_type == param_fill_parameters {
    t is (0x0AUL | 0x20UL | 0x21UL | 0x22UL | 0x25UL | 0x26UL | 0x27UL | 0x28UL)
  } else {
    false
  }
}

///|
fn loc_filter_field_count(ft : UInt64) -> Int32? {
  match ft {
    0UL => Some(0)
    1UL => Some(1)
    2UL => Some(2)
    3UL => Some(3)
    4UL => Some(4)
    5UL => Some(0)
    _ => None
  }
}

///|
fn write_param_value(
  buf : Buffer,
  scope : UInt64,
  p : MessageParam,
) -> Unit raise WireError {
  let kind = match param_kind(p.ptype) {
    Some(k) => k
    None => raise WireError(err_invalid_parameter, "unknown parameter type")
  }
  match (kind, p.value) {
    (KVarInt, VarInt(v)) => write_varint(buf, v)
    (KU8, U8(b)) => {
      if p.ptype == param_group_order && b != b'\x01' && b != b'\x02' {
        raise WireError(err_invalid_parameter, "GROUP_ORDER must be 1 or 2")
      }
      if (p.ptype == param_paused || p.ptype == param_include_properties) &&
        b > b'\x01' {
        raise WireError(
          err_invalid_parameter, "PAUSED/INCLUDE_PROPERTIES must be 0 or 1",
        )
      }
      buf.write_byte(b)
    }
    (KLoc, Loc(l)) => {
      write_varint(buf, l.group)
      write_varint(buf, l.object)
    }
    (KLenBytes, LenBytes(b)) => write_len_bytes(buf, b[:])
    (KNamespace, Namespace(ns)) => write_namespace(buf, ns)
    (KLocFilter, LocFilter(lf)) => {
      let n = match loc_filter_field_count(lf.filter_type) {
        Some(n) => n
        None =>
          raise WireError(err_invalid_parameter, "unknown Location Filter Type")
      }
      if n >= 3 && lf.end_group_delta > 0xFFFF_FFFF_FFFF_FFFFUL - lf.start_group {
        raise WireError(
          err_delta_encoding_overflow, "LOCATION_FILTER EndGroup overflow",
        )
      }
      write_varint(buf, lf.filter_type)
      if n >= 1 {
        write_varint(buf, lf.start_group)
      }
      if n >= 2 {
        write_varint(buf, lf.start_object)
      }
      if n >= 3 {
        write_varint(buf, lf.end_group_delta)
      }
      if n >= 4 {
        write_varint(buf, lf.end_object)
      }
    }
    (KNested, Nested(inner)) => {
      if scope == param_fill_parameters {
        raise WireError(err_invalid_parameter, "FILL_PARAMETERS cannot nest")
      }
      encode_params(buf, param_fill_parameters, inner)
    }
    _ =>
      raise WireError(
        err_invalid_parameter, "parameter value does not match its type",
      )
  }
}

///|
/// Encode `Number of Parameters + Parameters` for message `scope`, sorted ascending by type.
pub fn encode_params(
  buf : Buffer,
  scope : UInt64,
  params : Array[MessageParam],
) -> Unit raise WireError {
  let sorted : Array[MessageParam] = Array(capacity=params.length())
  for p in params {
    if !param_allowed(scope, p.ptype) {
      raise WireError(
        err_invalid_parameter, "parameter not allowed in this message",
      )
    }
    sorted.push(p)
  }
  for i = 1; i < sorted.length(); i = i + 1 {
    let item = sorted[i]
    let mut j = i - 1
    while j >= 0 && sorted[j].ptype > item.ptype {
      sorted[j + 1] = sorted[j]
      j -= 1
    }
    sorted[j + 1] = item
  }
  for i = 1; i < sorted.length(); i = i + 1 {
    if sorted[i].ptype == sorted[i - 1].ptype &&
      sorted[i].ptype != param_authorization_token &&
      !is_range_filter_param(sorted[i].ptype) {
      raise WireError(err_invalid_parameter, "duplicate parameter")
    }
  }
  write_varint(buf, sorted.length().to_uint64())
  let mut prev = 0UL
  for p in sorted {
    write_varint(buf, p.ptype - prev)
    prev = p.ptype
    write_param_value(buf, scope, p)
  }
}

///|
fn Cursor::params(
  self : Cursor,
  scope : UInt64,
) -> Array[MessageParam] raise WireError {
  let count = self.u64()
  // Each parameter occupies at least two bytes; reject counts that cannot fit.
  if count > (self.remaining() / 2).to_uint64() {
    raise WireError(
      err_malformed_message, "parameter count exceeds message body",
    )
  }
  let n = count.to_int()
  let out : Array[MessageParam] = Array(capacity=n)
  let mut prev = 0UL
  for i = 0; i < n; i = i + 1 {
    let delta = self.u64()
    if delta > 0xFFFF_FFFF_FFFF_FFFFUL - prev {
      raise WireError(err_delta_encoding_overflow, "parameter type overflow")
    }
    let t = prev + delta
    if i > 0 &&
      t == prev &&
      t != param_authorization_token &&
      !is_range_filter_param(t) {
      raise WireError(err_invalid_parameter, "duplicate parameter")
    }
    prev = t
    if !param_allowed(scope, t) {
      raise WireError(err_invalid_parameter, "parameter 0x\{t} not allowed")
    }
    let value = match param_kind(t) {
      Some(KVarInt) => VarInt(self.u64())
      Some(KU8) => {
        let b = self.byte()
        if t == param_group_order && b != b'\x01' && b != b'\x02' {
          raise WireError(err_invalid_parameter, "GROUP_ORDER must be 1 or 2")
        }
        if (t == param_paused || t == param_include_properties) && b > b'\x01' {
          raise WireError(
            err_invalid_parameter, "PAUSED/INCLUDE_PROPERTIES must be 0 or 1",
          )
        }
        U8(b)
      }
      Some(KLoc) => {
        let g = self.u64()
        Loc({ group: g, object: self.u64(), })
      }
      Some(KLenBytes) =>
        LenBytes(
          self.len_view(0x7FFF_FFFF, err_field_length_exceeded).to_owned(),
        )
      Some(KNamespace) => Namespace(self.track_ns())
      Some(KLocFilter) => {
        let ft = self.u64()
        let nf = match loc_filter_field_count(ft) {
          Some(nf) => nf
          None =>
            raise WireError(
              err_invalid_parameter, "unknown Location Filter Type",
            )
        }
        let f0 = if nf >= 1 { self.u64() } else { 0UL }
        let f1 = if nf >= 2 { self.u64() } else { 0UL }
        let f2 = if nf >= 3 { self.u64() } else { 0UL }
        let f3 = if nf >= 4 { self.u64() } else { 0UL }
        if nf >= 3 && f2 > 0xFFFF_FFFF_FFFF_FFFFUL - f0 {
          raise WireError(
            err_delta_encoding_overflow, "LOCATION_FILTER EndGroup overflow",
          )
        }
        LocFilter({
          filter_type: ft,
          start_group: f0,
          start_object: f1,
          end_group_delta: f2,
          end_object: f3,
        })
      }
      Some(KNested) => {
        if scope == param_fill_parameters {
          raise WireError(err_invalid_parameter, "FILL_PARAMETERS cannot nest")
        }
        Nested(self.params(param_fill_parameters))
      }
      None => raise WireError(err_invalid_parameter, "unknown parameter")
    }
    out.push({ ptype: t, value, })
  }
  out
}

///|
/// Look up a parameter by type.
pub fn find_param(params : Array[MessageParam], t : UInt64) -> ParamValue? {
  for p in params {
    if p.ptype == t {
      return Some(p.value)
    }
  }
  None
}

// ---------------------------------------------------------------------------
// Control message encode / decode
// ---------------------------------------------------------------------------

///|
fn write_reason(buf : Buffer, reason : Bytes) -> Unit raise WireError {
  if reason.length() > max_reason_phrase_bytes {
    raise WireError(
      err_field_length_exceeded, "reason phrase exceeds 1024 bytes",
    )
  }
  write_len_bytes(buf, reason[:])
}

///|
fn write_control_body(buf : Buffer, msg : ControlMsg) -> Unit raise WireError {
  match msg {
    Setup(opts) => encode_kvps(buf, opts)
    Goaway(new_session_uri~, timeout_ms~) => {
      if new_session_uri.length() > max_goaway_uri_bytes {
        raise WireError(
          err_field_length_exceeded, "GOAWAY URI exceeds 8192 bytes",
        )
      }
      write_len_bytes(buf, new_session_uri[:])
      write_varint(buf, timeout_ms)
    }
    Subscribe(request_id~, track~, params~)
    | Fetch(request_id~, track~, params~)
    | TrackStatus(request_id~, track~, params~) => {
      write_varint(buf, request_id)
      write_full_track(buf, track)
      encode_params(buf, msg.msg_type(), params)
    }
    SubscribeOk(track_alias~, params~, track_properties~) => {
      write_varint(buf, track_alias)
      encode_params(buf, msg_subscribe_ok, params)
      encode_kvps(buf, track_properties)
    }
    PublishStateNotify(params~) =>
      encode_params(buf, msg_publish_state_notify, params)
    Publish(request_id~, track~, track_alias~, params~, track_properties~) => {
      write_varint(buf, request_id)
      write_full_track(buf, track)
      write_varint(buf, track_alias)
      encode_params(buf, msg_publish, params)
      encode_kvps(buf, track_properties)
    }
    PublishDone(status_code~, stream_count~, reason~) => {
      write_varint(buf, status_code)
      write_varint(buf, stream_count)
      write_reason(buf, reason)
    }
    PublishNamespace(request_id~, prefix~, params~)
    | SubscribeNamespace(request_id~, prefix~, params~)
    | SubscribeTracks(request_id~, prefix~, params~) => {
      write_varint(buf, request_id)
      write_namespace(buf, prefix)
      encode_params(buf, msg.msg_type(), params)
    }
    Namespace(suffix~, params~) => {
      write_namespace(buf, suffix)
      encode_params(buf, msg_namespace, params)
    }
    NamespaceDone(suffix~) => write_namespace(buf, suffix)
    PublishSkipped(suffix~, name~) =>
      write_full_track(buf, { track_ns: suffix, name, })
    RequestUpdate(request_id~, params~) => {
      write_varint(buf, request_id)
      encode_params(buf, msg_request_update, params)
    }
    RequestOk(params~, track_properties~) => {
      encode_params(buf, msg_request_ok, params)
      encode_kvps(buf, track_properties)
    }
    RequestError(error_code~, retry_interval_ms~, reason~, details~) => {
      write_varint(buf, error_code)
      write_varint(buf, retry_interval_ms)
      write_reason(buf, reason)
      encode_kvps(buf, details)
    }
  }
}

///|
/// Encode a framed control message. Raises `FIELD_LENGTH_EXCEEDED` when the body exceeds
/// `max_body` (the peer's `MAX_CONTROL_MESSAGE_SIZE`).
pub fn encode_control_msg(
  msg : ControlMsg,
  max_body~ : Int32 = default_max_control_message_bytes,
) -> Bytes raise WireError {
  let body = Buffer(capacity=64)
  write_control_body(body, msg)
  let blen = body.length()
  if blen > max_body {
    raise WireError(
      err_field_length_exceeded, "control message exceeds peer limit",
    )
  }
  let out = Buffer(capacity=blen + 12)
  write_varint(out, msg.msg_type())
  write_varint(out, blen.to_uint64())
  out.write_bytesview(body.to_bytes()[:])
  out.to_bytes()
}

///|
fn decode_control_body(
  t : UInt64,
  body : BytesView,
) -> ControlMsg raise WireError {
  let c = Cursor::new(body, err_malformed_message)
  let msg = if t == msg_setup {
    let opts = decode_kvps(body, err_malformed_message)
    c.off = body.length()
    Setup(opts)
  } else if t == msg_goaway {
    let uri = c
      .len_view(max_goaway_uri_bytes, err_field_length_exceeded)
      .to_owned()
    Goaway(new_session_uri=uri, timeout_ms=c.u64())
  } else if t == msg_subscribe || t == msg_fetch || t == msg_track_status {
    let request_id = c.u64()
    let track = c.full_track()
    let params = c.params(t)
    if t == msg_subscribe {
      Subscribe(request_id~, track~, params~)
    } else if t == msg_fetch {
      Fetch(request_id~, track~, params~)
    } else {
      TrackStatus(request_id~, track~, params~)
    }
  } else if t == msg_subscribe_ok {
    let track_alias = c.u64()
    let params = c.params(t)
    let props = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    SubscribeOk(track_alias~, params~, track_properties=props)
  } else if t == msg_publish_state_notify {
    PublishStateNotify(params=c.params(t))
  } else if t == msg_publish {
    let request_id = c.u64()
    let track = c.full_track()
    let track_alias = c.u64()
    let params = c.params(t)
    let props = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    Publish(request_id~, track~, track_alias~, params~, track_properties=props)
  } else if t == msg_publish_done {
    let status_code = c.u64()
    let stream_count = c.u64()
    let reason = c
      .len_view(max_reason_phrase_bytes, err_field_length_exceeded)
      .to_owned()
    PublishDone(status_code~, stream_count~, reason~)
  } else if t == msg_publish_namespace ||
    t == msg_subscribe_namespace ||
    t == msg_subscribe_tracks {
    let request_id = c.u64()
    let prefix = c.track_ns()
    let params = c.params(t)
    if t == msg_publish_namespace {
      PublishNamespace(request_id~, prefix~, params~)
    } else if t == msg_subscribe_namespace {
      SubscribeNamespace(request_id~, prefix~, params~)
    } else {
      SubscribeTracks(request_id~, prefix~, params~)
    }
  } else if t == msg_namespace {
    let suffix = c.track_ns()
    Namespace(suffix~, params=c.params(t))
  } else if t == msg_namespace_done {
    NamespaceDone(suffix=c.track_ns())
  } else if t == msg_publish_skipped {
    let (suffix, name) = c.suffix_and_name()
    PublishSkipped(suffix~, name~)
  } else if t == msg_request_update {
    let request_id = c.u64()
    RequestUpdate(request_id~, params=c.params(t))
  } else if t == msg_request_ok {
    let params = c.params(t)
    let props = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    RequestOk(params~, track_properties=props)
  } else if t == msg_request_error {
    let error_code = c.u64()
    let retry_interval_ms = c.u64()
    let reason = c
      .len_view(max_reason_phrase_bytes, err_field_length_exceeded)
      .to_owned()
    let details = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    if error_code == req_err_redirect &&
      !details.iter().any(fn(kv) { kv.key() == 0x01UL }) {
      raise WireError(err_malformed_message, "REDIRECT without REDIRECT detail")
    }
    RequestError(error_code~, retry_interval_ms~, reason~, details~)
  } else {
    raise WireError(
      err_unexpected_message,
      "unknown control message type 0x\{t}",
    )
  }
  c.finish()
  msg
}

///|
/// Decode one framed control message from the front of `view`.
/// Returns `None` when more bytes are needed, otherwise the message and bytes consumed.
pub fn decode_control_msg(
  view : BytesView,
  max_body~ : Int32 = default_max_control_message_bytes,
) -> (ControlMsg, Int32)? raise WireError {
  guard decode_varint(view) is Some((t, tlen)) else { return None }
  guard decode_varint(view[tlen:]) is Some((blen, llen)) else { return None }
  if blen > max_body.to_uint64() {
    raise WireError(
      err_field_length_exceeded, "control message exceeds MAX_CONTROL_MESSAGE_SIZE",
    )
  }
  let hlen = tlen + llen
  let bl = blen.to_int()
  if view.length() - hlen < bl {
    return None
  }
  Some((decode_control_body(t, view[hlen:hlen + bl]), hlen + bl))
}

///|
/// Incremental control/request stream reader. Bytes are buffered only while a message is
/// incomplete, and the buffer grows with received bytes rather than the declared length.
pub struct ControlReader {
  priv carry : Buffer
  priv max_body : Int32
}

///|
/// Construct a protocol-compliant control/request stream reader (`draft-23` §5.1.1 enforces
/// `MAX_CONTROL_MESSAGE_SIZE >= 65535`). Values below `min_max_control_message_bytes` are raised
/// to the protocol floor; use `ControlReader::with_local_budget` only for explicit local sub-64KiB
/// parsing caps.
pub fn ControlReader::new(
  max_control_message_size~ : Int32 = default_max_control_message_bytes,
) -> ControlReader {
  let clamped = if max_control_message_size < default_max_control_message_bytes {
    default_max_control_message_bytes
  } else {
    max_control_message_size
  }
  { carry: Buffer(capacity=0), max_body: clamped, }
}

///|
/// Construct a `ControlReader` with an explicit local byte budget (`>= 1`), decoupled from the
/// wire-negotiated `MAX_CONTROL_MESSAGE_SIZE` protocol minimum (`65535`).
pub fn ControlReader::with_local_budget(
  local_max_body_bytes : Int32,
) -> ControlReader {
  let clamped = if local_max_body_bytes < 1 { 1 } else { local_max_body_bytes }
  { carry: Buffer(capacity=0), max_body: clamped, }
}

///|
/// Bytes currently held for an incomplete message.
pub fn ControlReader::buffered(self : ControlReader) -> Int32 {
  self.carry.length()
}

///|
/// Feed stream bytes; `on_msg` receives each complete message in order. A FIN inside a
/// message raises `MALFORMED_MESSAGE`.
pub fn ControlReader::feed(
  self : ControlReader,
  chunk : BytesView,
  fin : Bool,
  on_msg : (ControlMsg) -> Unit raise WireError,
) -> Unit raise WireError {
  if self.carry.length() == 0 {
    let mut off = 0
    while off < chunk.length() {
      match decode_control_msg(chunk[off:], max_body=self.max_body) {
        Some((msg, used)) => {
          off += used
          on_msg(msg)
        }
        None => break
      }
    }
    if off < chunk.length() {
      self.carry.write_bytesview(chunk[off:])
    }
  } else {
    self.carry.write_bytesview(chunk)
    let data = self.carry.to_bytes()
    self.carry.reset()
    let mut off = 0
    while off < data.length() {
      match decode_control_msg(data[off:], max_body=self.max_body) {
        Some((msg, used)) => {
          off += used
          on_msg(msg)
        }
        None => break
      }
    }
    if off < data.length() {
      self.carry.write_bytesview(data[off:])
    }
  }
  // Header (up to two 9-byte `vi64`s) + maximum body is the hard ceiling for buffered bytes.
  if self.carry.length() > self.max_body + 18 {
    raise WireError(
      err_field_length_exceeded, "control message exceeds MAX_CONTROL_MESSAGE_SIZE",
    )
  }
  if fin && self.carry.length() > 0 {
    raise WireError(
      err_malformed_message, "stream ended inside a control message",
    )
  }
}
