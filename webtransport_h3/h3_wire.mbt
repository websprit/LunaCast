// ---------------------------------------------------------------------------
// Wire encoding helpers (no silent clamping)
// ---------------------------------------------------------------------------

///|
fn u64_to_hex(v : UInt64) -> String {
  if v == 0UL {
    return "0"
  }
  let digits = "0123456789abcdef"
  let rev : Array[Char] = []
  let mut x = v
  while x > 0UL {
    rev.push(
      digits.code_unit_at((x & 0xFUL).to_int()).to_int().unsafe_to_char(),
    )
    x = x >> 4
  }
  let sb = StringBuilder(capacity=rev.length())
  for i = rev.length() - 1; i >= 0; i = i - 1 {
    sb.write_char(rev[i])
  }
  sb.to_string()
}

///|
/// Wire encoding error for invalid WebTransport session identifiers.
#derive(Eq, Debug)
pub(all) suberror WtWireError {
  InvalidSessionId(UInt64)
}

///|
/// Return whether `session_id` is a valid client-initiated bidirectional QUIC stream ID within
/// the 62-bit varint domain (`session_id <= MAX_VARINT` and `session_id % 4 == 0`, draft-17 §3.3).
pub fn is_valid_wt_session_id(session_id : UInt64) -> Bool {
  session_id <= MAX_VARINT && (session_id & 3UL) == 0UL
}

///|
/// Encode prefix for a server-initiated WebTransport unidirectional stream (`0x54` + `session_id`).
/// Rejects out-of-range or non-client-bidi `session_id` values instead of silently masking them.
pub fn encode_uni_stream_header(session_id : UInt64) -> Bytes raise WtWireError {
  if !is_valid_wt_session_id(session_id) {
    raise InvalidSessionId(session_id)
  }
  let buf = Buffer(capacity=10)
  @quic.write(buf, uni_type_webtransport)
  @quic.write(buf, session_id)
  buf.to_bytes()
}

///|
/// Encode prefix for a server-initiated WebTransport bidirectional stream (`0x41` + `session_id`).
/// Rejects out-of-range or non-client-bidi `session_id` values instead of silently masking them.
pub fn encode_bidi_stream_header(
  session_id : UInt64,
) -> Bytes raise WtWireError {
  if !is_valid_wt_session_id(session_id) {
    raise InvalidSessionId(session_id)
  }
  let buf = Buffer(capacity=10)
  @quic.write(buf, bidi_frame_webtransport_stream)
  @quic.write(buf, session_id)
  buf.to_bytes()
}

///|
/// Encode an HTTP/3 WebTransport datagram (`Varint(session_id / 4) + payload`).
/// Rejects out-of-range or non-client-bidi `session_id` values instead of truncating bits.
pub fn encode_datagram(
  session_id : UInt64,
  payload : BytesView,
) -> Bytes raise WtWireError {
  if !is_valid_wt_session_id(session_id) {
    raise InvalidSessionId(session_id)
  }
  let qsid = session_id / 4UL
  let buf = Buffer(capacity=8 + payload.length())
  @quic.write(buf, qsid)
  buf.write_bytesview(payload)
  buf.to_bytes()
}

///|
/// Encode UTF-8 truncated cleanly on a Unicode scalar boundary to at most `max_bytes` (draft-17 §6).
fn utf8_encode_bounded(s : String, max_bytes : Int32) -> Bytes {
  let buf = Buffer(
    capacity=if s.length() < max_bytes { s.length() } else { max_bytes },
  )
  for ch in s {
    let cp = ch.to_int()
    let need = if cp < 0x80 {
      1
    } else if cp < 0x800 {
      2
    } else if cp < 0x10000 {
      3
    } else {
      4
    }
    if buf.length() + need > max_bytes {
      break
    }
    if need == 1 {
      buf.write_byte(cp.to_byte())
    } else if need == 2 {
      buf.write_byte((0xc0 | (cp >> 6)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3f)).to_byte())
    } else if need == 3 {
      buf.write_byte((0xe0 | (cp >> 12)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3f)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3f)).to_byte())
    } else {
      buf.write_byte((0xf0 | (cp >> 18)).to_byte())
      buf.write_byte((0x80 | ((cp >> 12) & 0x3f)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3f)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3f)).to_byte())
    }
  }
  buf.to_bytes()
}

///|
/// Strict UTF-8 decoder (draft-17 §6 requires rejecting invalid UTF-8 in `WT_CLOSE_SESSION`).
fn utf8_decode_strict(data : BytesView) -> String? {
  let sb = StringBuilder(capacity=data.length())
  let n = data.length()
  let mut i = 0
  while i < n {
    let b0 = data[i].to_int()
    if b0 < 0x80 {
      sb.write_char(b0.unsafe_to_char())
      i += 1
    } else if (b0 & 0xe0) == 0xc0 {
      if i + 1 >= n {
        return None
      }
      let b1 = data[i + 1].to_int()
      if (b1 & 0xc0) != 0x80 {
        return None
      }
      let cp = ((b0 & 0x1f) << 6) | (b1 & 0x3f)
      if cp < 0x80 {
        return None
      }
      sb.write_char(cp.unsafe_to_char())
      i += 2
    } else if (b0 & 0xf0) == 0xe0 {
      if i + 2 >= n {
        return None
      }
      let b1 = data[i + 1].to_int()
      let b2 = data[i + 2].to_int()
      if (b1 & 0xc0) != 0x80 || (b2 & 0xc0) != 0x80 {
        return None
      }
      let cp = ((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f)
      if cp < 0x800 || (cp >= 0xd800 && cp <= 0xdfff) {
        return None
      }
      sb.write_char(cp.unsafe_to_char())
      i += 3
    } else if (b0 & 0xf8) == 0xf0 {
      if i + 3 >= n {
        return None
      }
      let b1 = data[i + 1].to_int()
      let b2 = data[i + 2].to_int()
      let b3 = data[i + 3].to_int()
      if (b1 & 0xc0) != 0x80 || (b2 & 0xc0) != 0x80 || (b3 & 0xc0) != 0x80 {
        return None
      }
      let cp = ((b0 & 0x07) << 18) |
        ((b1 & 0x3f) << 12) |
        ((b2 & 0x3f) << 6) |
        (b3 & 0x3f)
      if cp < 0x10000 || cp > 0x10ffff {
        return None
      }
      sb.write_char(cp.unsafe_to_char())
      i += 4
    } else {
      return None
    }
  }
  Some(sb.to_string())
}

///|
/// Encode a `WT_CLOSE_SESSION` (0x2843) Capsule wrapped inside an HTTP/3 DATA frame.
/// Truncates `reason` on a UTF-8 character boundary to at most 1024 bytes (draft-17 §6).
pub fn encode_close_capsule_frame(
  error_code : UInt32,
  reason : String,
) -> Bytes {
  let reason_bytes = utf8_encode_bounded(reason, MAX_CLOSE_REASON_BYTES)
  let cap_len = (4 + reason_bytes.length()).to_uint64()
  let cap = Buffer(capacity=12 + reason_bytes.length())
  @quic.write(cap, capsule_close_wt_session)
  @quic.write(cap, cap_len)
  cap.write_byte(((error_code >> 24) & 0xffU).to_byte())
  cap.write_byte(((error_code >> 16) & 0xffU).to_byte())
  cap.write_byte(((error_code >> 8) & 0xffU).to_byte())
  cap.write_byte((error_code & 0xffU).to_byte())
  cap.write_bytesview(reason_bytes[:])
  @http3.Frame::encode(@http3.Frame::Data(cap.to_bytes()))
}

///|
/// Encode a `WT_DRAIN_SESSION` (0x78ae) Capsule wrapped inside an HTTP/3 DATA frame.
pub fn encode_drain_capsule_frame() -> Bytes {
  let cap = Buffer(capacity=8)
  @quic.write(cap, capsule_drain_wt_session)
  @quic.write(cap, 0UL)
  @http3.Frame::encode(@http3.Frame::Data(cap.to_bytes()))
}

///|
fn decode_varint_pair(view : BytesView) -> (UInt64, UInt64, Int32)? {
  let (first, len1) = match @quic.decode(view) {
    Some(v) => v
    None => return None
  }
  let (second, len2) = match @quic.decode(view[len1:]) {
    Some(v) => v
    None => return None
  }
  Some((first, second, len1 + len2))
}

///|
fn is_reserved_h2_frame(ftype : UInt64) -> Bool {
  ftype == 0x02UL || ftype == 0x06UL || ftype == 0x08UL || ftype == 0x09UL
}

///|
fn is_forbidden_on_request_stream(ftype : UInt64) -> Bool {
  is_reserved_h2_frame(ftype) ||
  ftype == h3_frame_cancel_push ||
  ftype == h3_frame_settings ||
  ftype == h3_frame_push_promise ||
  ftype == h3_frame_goaway ||
  ftype == h3_frame_max_push_id
}

///|
fn has_uppercase_ascii(s : String) -> Bool {
  for ch in s {
    let c = ch.to_int()
    if c >= 65 && c <= 90 {
      return true
    }
  }
  false
}

///|
fn concat_bytes(a : Bytes, b : BytesView) -> Bytes {
  if a.length() == 0 {
    return b.to_owned()
  }
  if b.length() == 0 {
    return a
  }
  let buf = Buffer(capacity=a.length() + b.length())
  buf.write_bytesview(a[:])
  buf.write_bytesview(b)
  buf.to_bytes()
}

// ---------------------------------------------------------------------------
// Control stream & SETTINGS (§3.1, §7.1, RFC 9114 §7.2.4)
// ---------------------------------------------------------------------------

///|
fn decode_settings_strict(
  payload : BytesView,
) -> Result[Array[(UInt64, UInt64)], (UInt64, String)] {
  let pairs : Array[(UInt64, UInt64)] = []
  let seen : Map[UInt64, Bool] = Map([])
  let mut off = 0
  let n = payload.length()
  while off < n {
    let (k, v, hlen) = match decode_varint_pair(payload[off:]) {
      Some(t) => t
      None => return Err((h3_frame_error, "truncated SETTINGS payload"))
    }
    off += hlen
    if seen.contains(k) {
      return Err((h3_settings_error, "duplicate SETTINGS identifier"))
    }
    seen[k] = true
    // RFC 9114 §7.2.4.1: HTTP/2 settings 0x02..0x05 are forbidden in HTTP/3.
    if k == 0x02UL || k == 0x03UL || k == 0x04UL || k == 0x05UL {
      return Err((h3_settings_error, "forbidden HTTP/2 setting in HTTP/3"))
    }
    if (
        k == setting_enable_connect_protocol ||
        k == setting_h3_datagram ||
        k == setting_wt_enabled ||
        k == setting_enable_webtransport_draft02
      ) &&
      v > 1UL {
      return Err((h3_settings_error, "boolean HTTP/3 setting must be 0 or 1"))
    }
    pairs.push((k, v))
  }
  Ok(pairs)
}

///|
/// Encode an HTTP/3 `GOAWAY (0x07)` frame for transmission on the server control stream.
pub fn encode_h3_goaway_frame(id : UInt64) -> Bytes raise WtWireError {
  if id > MAX_VARINT {
    raise InvalidSessionId(id)
  }
  let payload = @quic.encode(id)
  let buf = Buffer(capacity=2 + payload.length())
  buf.write_bytesview(@quic.encode(h3_frame_goaway)[:])
  buf.write_bytesview(@quic.encode(payload.length().to_uint64())[:])
  buf.write_bytesview(payload[:])
  buf.to_bytes()
}

///|
/// Encode a single-varint WebTransport flow-control capsule wrapped in an HTTP/3 `DATA` frame.
fn encode_wt_varint_capsule_frame(ctype : UInt64, val : UInt64) -> Bytes {
  let payload = @quic.encode(val)
  let cap = Buffer(capacity=16)
  cap.write_bytesview(@quic.encode(ctype)[:])
  cap.write_bytesview(@quic.encode(payload.length().to_uint64())[:])
  cap.write_bytesview(payload[:])
  let cap_bytes = cap.to_bytes()
  let frame = Buffer(capacity=cap_bytes.length() + 4)
  frame.write_bytesview(@quic.encode(h3_frame_data)[:])
  frame.write_bytesview(@quic.encode(cap_bytes.length().to_uint64())[:])
  frame.write_bytesview(cap_bytes[:])
  frame.to_bytes()
}

///|
fn H3WebTransportServer::feed_control_bytes(
  self : H3WebTransportServer,
  data : BytesView,
  fin : Bool,
) -> Unit {
  if data.length() > 0 {
    if self.control_buf.length() + data.length() > max_control_buf_bytes {
      self.fail_conn(h3_excessive_load, "HTTP/3 control stream buffer exceeded")
      return
    }
    self.control_buf = concat_bytes(self.control_buf, data)
  }
  let mut off = 0
  let n = self.control_buf.length()
  while off < n {
    let view = self.control_buf[off:]
    let (ftype, flen, hlen) = match decode_varint_pair(view) {
      Some(v) => v
      None => break
    }
    if is_reserved_h2_frame(ftype) ||
      ftype == h3_frame_data ||
      ftype == h3_frame_headers ||
      ftype == h3_frame_push_promise ||
      ftype == bidi_frame_webtransport_stream {
      self.fail_conn(
        h3_frame_unexpected,
        "forbidden frame 0x\{u64_to_hex(ftype)} on HTTP/3 control stream",
      )
      return
    }
    if flen > max_control_buf_bytes.to_uint64() {
      self.fail_conn(h3_excessive_load, "HTTP/3 control frame too large")
      return
    }
    let total = hlen + flen.to_int()
    if view.length() < total {
      break
    }
    let payload_view = view[hlen:total]
    off += total

    if !self.control_got_settings {
      if ftype != h3_frame_settings {
        self.fail_conn(
          h3_missing_settings, "first frame on HTTP/3 control stream must be SETTINGS",
        )
        return
      }
      let pairs = match decode_settings_strict(payload_view) {
        Ok(p) => p
        Err((code, msg)) => {
          self.fail_conn(code, msg)
          return
        }
      }
      let mut ecp = false
      let mut dgram = false
      let mut wt_en = false
      let mut wt_max = 0UL
      let mut draft02 = false
      let mut saw_init_data = false
      let mut saw_init_uni = false
      let mut saw_init_bidi = false
      for p in pairs {
        let (k, v) = p
        if k == setting_enable_connect_protocol {
          ecp = v == 1UL
        } else if k == setting_h3_datagram {
          dgram = v == 1UL
        } else if k == setting_wt_enabled {
          wt_en = v == 1UL
          if wt_en && wt_max == 0UL {
            wt_max = 1UL
          }
        } else if k == setting_wt_initial_max_data {
          if v > 0UL {
            saw_init_data = true
          }
        } else if k == setting_wt_initial_max_streams_uni {
          if v > 0UL {
            saw_init_uni = true
          }
        } else if k == setting_wt_initial_max_streams_bidi {
          if v > 0UL {
            saw_init_bidi = true
          }
        } else if k == setting_enable_webtransport_draft02 {
          if v == 1UL {
            draft02 = true
            if wt_max == 0UL {
              wt_max = 1UL
            }
          }
        } else if k == setting_wt_max_sessions_draft07 ||
          k == setting_wt_max_sessions_draft13 {
          if v > wt_max {
            wt_max = v
          }
        }
      }
      // draft-17 §5.1: flow control is enabled when both endpoints send at least one non-zero initial setting.
      self.peer_wt_flow_control = saw_init_data || saw_init_uni || saw_init_bidi
      let ps : PeerH3Settings = {
        enable_connect_protocol: ecp,
        h3_datagram: dgram,
        wt_enabled: wt_en,
        wt_max_sessions: wt_max,
        wt_draft02: draft02,
      }
      self.control_got_settings = true
      self.peer_settings = Some(ps)
      self.push_event(PeerSettings(ps))
      // Release any CONNECT requests that arrived before client SETTINGS (draft-17 §7.1).
      let queued = self.awaiting_settings_order.copy()
      self.awaiting_settings_order.clear()
      for csid in queued {
        self.dispatch_pending_connect(csid)
      }
    } else if ftype == h3_frame_settings {
      self.fail_conn(
        h3_frame_unexpected, "duplicate SETTINGS frame on HTTP/3 control stream",
      )
      return
    } else if ftype == h3_frame_goaway {
      match @quic.decode(payload_view) {
        Some((gid, glen)) if glen == payload_view.length() => {
          if self.peer_goaway_id is Some(prev) && gid > prev {
            self.fail_conn(
              h3_id_error, "HTTP/3 GOAWAY identifier increased beyond previous value",
            )
            return
          }
          self.peer_goaway_id = Some(gid)
          self.push_event(Http3Goaway(gid))
        }
        _ => {
          self.fail_conn(h3_frame_error, "malformed HTTP/3 GOAWAY frame")
          return
        }
      }
    }
  }
  if off > 0 {
    self.control_buf = self.control_buf[off:].to_owned()
  }
  if fin {
    self.fail_conn(
      h3_closed_critical_stream, "peer closed HTTP/3 control stream",
    )
  }
}

///|
/// RFC 9204 §4.3: we advertise QPACK_MAX_TABLE_CAPACITY = 0, so any dynamic-table insertion or
/// non-zero capacity instruction on the QPACK encoder stream is a QPACK_ENCODER_STREAM_ERROR.
fn H3WebTransportServer::feed_qpack_encoder_bytes(
  self : H3WebTransportServer,
  data : BytesView,
  fin : Bool,
) -> Unit {
  for i = 0; i < data.length(); i = i + 1 {
    // Only Set Dynamic Table Capacity = 0 (`0b0010_0000` == 0x20) is legal when capacity == 0.
    if data[i] != b'\x20' {
      self.fail_conn(
        h3_qpack_encoder_stream_error, "QPACK dynamic table instruction with max_table_capacity=0",
      )
      return
    }
  }
  if fin {
    self.fail_conn(
      h3_closed_critical_stream, "peer closed QPACK encoder critical stream",
    )
  }
}
