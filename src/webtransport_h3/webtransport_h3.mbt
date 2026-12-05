///|
/// Pure Sans-I/O WebTransport over HTTP/3 server state machine (RFC 9114, RFC 9220, RFC 9297,
/// draft-ietf-webtrans-http3).
///
/// Design invariants:
/// - Zero panics / aborts on arbitrary malformed, truncated, or adversarial peer input.
/// - Single unified `streams` table per connection; once a WT stream header (`0x54`/`0x41`) is
///   classified, subsequent chunks bypass HTTP/3 framing and pass straight through as `BytesView`.
/// - Emits `ReleaseStream(sid)` on stream completion/rejection so QUIC `MAX_STREAMS` credits
///   replenish continuously without hitting the 128-stream ceiling.
/// - Bounded buffering for out-of-order early streams (max 8 streams, 16 KiB total, 1s timeout).

///|
/// HTTP/3 & WebTransport SETTINGS identifiers.
pub let setting_qpack_max_table_capacity : UInt64 = 0x01UL

///|
pub let setting_qpack_blocked_streams : UInt64 = 0x07UL

///|
pub let setting_enable_connect_protocol : UInt64 = 0x08UL

///|
pub let setting_h3_datagram : UInt64 = 0x33UL

///|
pub let setting_enable_webtransport_draft02 : UInt64 = 0x2b603742UL

///|
pub let setting_wt_max_sessions_draft07 : UInt64 = 0xc671706aUL

///|
pub let setting_wt_max_sessions_draft13 : UInt64 = 0x14e9cd29UL

///|
/// HTTP/3 unidirectional stream types and WebTransport signal values.
pub let uni_type_control : UInt64 = 0x00UL

///|
pub let uni_type_push : UInt64 = 0x01UL

///|
pub let uni_type_qpack_encoder : UInt64 = 0x02UL

///|
pub let uni_type_qpack_decoder : UInt64 = 0x03UL

///|
pub let uni_type_webtransport : UInt64 = 0x54UL

///|
pub let bidi_frame_webtransport_stream : UInt64 = 0x41UL

///|
/// HTTP/3 frame types.
let h3_frame_data : UInt64 = 0x00UL

///|
let h3_frame_headers : UInt64 = 0x01UL

///|
let h3_frame_cancel_push : UInt64 = 0x03UL

///|
let h3_frame_settings : UInt64 = 0x04UL

///|
let h3_frame_push_promise : UInt64 = 0x05UL

///|
let h3_frame_goaway : UInt64 = 0x07UL

///|
let h3_frame_max_push_id : UInt64 = 0x0dUL

///|
/// RFC 9297 / draft-ietf-webtrans-http3 Capsule types.
pub let capsule_close_wt_session : UInt64 = 0x2843UL

///|
pub let capsule_drain_wt_session : UInt64 = 0x78aeUL

///|
/// Standard HTTP/3 and WebTransport error codes.
pub let h3_stream_creation_error : UInt64 = 0x0103UL

///|
pub let h3_closed_critical_stream : UInt64 = 0x0104UL

///|
pub let h3_frame_unexpected : UInt64 = 0x0105UL

///|
pub let h3_frame_error : UInt64 = 0x0106UL

///|
pub let h3_excessive_load : UInt64 = 0x0107UL

///|
pub let h3_settings_error : UInt64 = 0x0109UL

///|
pub let h3_missing_settings : UInt64 = 0x010aUL

///|
pub let h3_message_error : UInt64 = 0x010eUL

///|
pub let h3_qpack_decompression_failed : UInt64 = 0x0200UL

///|
pub let wt_buffered_stream_rejected : UInt64 = 0x3994bd84UL

///|
pub let wt_session_gone : UInt64 = 0x170d7b68UL

///|
/// Maximum legal `quarter_stream_id` (`session_id = qsid * 4` must fit in a 62-bit QUIC varint
/// without 64-bit unsigned multiplication overflow).
const MAX_QUARTER_STREAM_ID : UInt64 = 0x0FFF_FFFF_FFFF_FFFFUL

///|
/// Hard memory & timeout ceilings protecting each connection.
let max_varint_pair_bytes : Int32 = 16

///|
let max_header_section_bytes : Int32 = 16_384

///|
let max_control_buf_bytes : Int32 = 16_384

///|
let max_capsule_bytes : Int32 = 4_096

///|
let max_early_streams : Int32 = 8

///|
let max_early_bytes : Int32 = 16_384

///|
pub let default_early_timeout_ms : Int64 = 1_000L

///|
/// Decoded peer HTTP/3 + WebTransport settings.
#derive(Eq, Debug)
pub(all) struct PeerH3Settings {
  enable_connect_protocol : Bool
  h3_datagram : Bool
  wt_max_sessions : UInt64
  wt_draft02 : Bool
}

///|
/// Incoming WebTransport Extended CONNECT request awaiting application approval.
#derive(Eq, Debug)
pub(all) struct SessionRequest {
  session_id : UInt64
  path : String
  authority : String
  origin : String
  draft02 : Bool
  headers : Array[@header.Header]
}

///|
/// Outgoing transport commands emitted by `H3WebTransportServer`.
/// `ReleaseStream(sid)` instructs the QUIC session (`sess.release(sid)`) to reclaim the stream
/// slot and issue `MAX_STREAMS` credit to the peer.
#derive(Eq, Debug)
pub(all) enum WtAction {
  WriteStream(UInt64, Bytes, Bool)
  StopSending(UInt64, UInt64)
  ResetStream(UInt64, UInt64)
  ReleaseStream(UInt64)
  CloseConnection(UInt64, String)
}

///|
/// Application-visible WebTransport events emitted by `H3WebTransportServer`.
/// Stream direction is already resolved by the state machine (`ClientUniData`, `ClientBidiData`,
/// `ServerBidiData`), and payloads on `Datagram` / `*Data` carry zero-copy `BytesView` slices.
#derive(Eq)
pub(all) enum WtEvent {
  PeerSettings(PeerH3Settings)
  SessionRequest(SessionRequest)
  UniStreamOpened(UInt64, UInt64)
  BidiStreamOpened(UInt64, UInt64)
  ClientUniData(UInt64, UInt64, BytesView, Bool)
  ClientBidiData(UInt64, UInt64, BytesView, Bool)
  ServerBidiData(UInt64, UInt64, BytesView, Bool)
  StreamReset(UInt64, UInt64, UInt64)
  Datagram(UInt64, BytesView)
  SessionDraining(UInt64)
  SessionClosed(UInt64, UInt32, String)
  ProtocolError(UInt64, String)
}

///|
priv struct BufferedEarlyStream {
  session_id : UInt64
  is_bidi : Bool
  created_ms : Int64
  chunks : Array[Bytes]
  mut fin : Bool
  mut total_bytes : Int32
}

///|
priv struct ConnectStreamState {
  session_id : UInt64
  mut hdr_buf : Bytes
  mut data_remaining : UInt64
  mut skip_remaining : UInt64
  mut capsule_buf : Bytes
}

///|
priv struct PendingConnect {
  req : SessionRequest
  rest_bytes : Bytes
  fin : Bool
}

///|
priv enum StreamState {
  PendingUniHeader(Bytes)
  UniControl
  UniQpackEncoder
  UniQpackDecoder
  WtClientUni(UInt64)
  WtClientBidi(UInt64)
  WtServerBidi(UInt64)
  PendingBidiHeader(Bytes)
  HttpRequestHead(Bytes)
  WtConnectPending(UInt64)
  WtConnectActive(ConnectStreamState)
  EarlyBuffered
  Ignored
}

///|
/// Single-connection WebTransport over HTTP/3 server state machine.
pub struct H3WebTransportServer {
  max_sessions : UInt64
  priv mut peer_settings : PeerH3Settings?
  priv mut control_seen : Bool
  priv mut control_buf : Bytes
  priv mut control_got_settings : Bool
  priv mut qpack_enc_seen : Bool
  priv mut qpack_dec_seen : Bool
  priv streams : Map[UInt64, StreamState]
  priv pending_connects : Map[UInt64, PendingConnect]
  priv active_sessions : Map[UInt64, Bool]
  priv early_streams : Map[UInt64, BufferedEarlyStream]
  priv mut early_total_bytes : Int32
  priv mut events : Array[WtEvent]
  priv mut actions : Array[WtAction]
}

///|
pub fn H3WebTransportServer::new(
  max_sessions~ : UInt64 = 64UL,
) -> H3WebTransportServer {
  {
    max_sessions,
    peer_settings: None,
    control_seen: false,
    control_buf: b"",
    control_got_settings: false,
    qpack_enc_seen: false,
    qpack_dec_seen: false,
    streams: Map([]),
    pending_connects: Map([]),
    active_sessions: Map([]),
    early_streams: Map([]),
    early_total_bytes: 0,
    events: [],
    actions: [],
  }
}

///|
/// Build the 3 initial HTTP/3 unidirectional streams the server must open after handshake:
/// [0] Control stream (`0x00` + multi-gen WebTransport SETTINGS)
/// [1] QPACK encoder stream (`0x02`)
/// [2] QPACK decoder stream (`0x03`)
pub fn H3WebTransportServer::server_init_streams(
  self : H3WebTransportServer,
) -> Array[Bytes] {
  let pairs : Array[(UInt64, UInt64)] = [
    (setting_qpack_max_table_capacity, 0UL),
    (setting_qpack_blocked_streams, 0UL),
    (setting_enable_connect_protocol, 1UL),
    (setting_h3_datagram, 1UL),
    (setting_enable_webtransport_draft02, 1UL),
    (setting_wt_max_sessions_draft07, self.max_sessions),
    (setting_wt_max_sessions_draft13, self.max_sessions),
  ]
  [
    @http3.control(pairs),
    @quic.encode(uni_type_qpack_encoder),
    @quic.encode(uni_type_qpack_decoder),
  ]
}

///|
pub fn H3WebTransportServer::peer_settings(
  self : H3WebTransportServer,
) -> PeerH3Settings? {
  self.peer_settings
}

///|
pub fn H3WebTransportServer::has_session(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Bool {
  self.active_sessions.contains(session_id)
}

///|
pub fn H3WebTransportServer::active_session_count(
  self : H3WebTransportServer,
) -> Int32 {
  self.active_sessions.length()
}

///|
/// Move out queued events without `.copy()` cloning.
pub fn H3WebTransportServer::take_events(
  self : H3WebTransportServer,
) -> Array[WtEvent] {
  if self.events.length() == 0 {
    return []
  }
  let out = self.events
  self.events = []
  out
}

///|
/// Move out queued actions without `.copy()` cloning.
pub fn H3WebTransportServer::take_actions(
  self : H3WebTransportServer,
) -> Array[WtAction] {
  if self.actions.length() == 0 {
    return []
  }
  let out = self.actions
  self.actions = []
  out
}

///|
fn safe_varint(v : UInt64) -> Bytes {
  @quic.encode(v & 0x3FFF_FFFF_FFFF_FFFFUL)
}

///|
/// Encode prefix for a server-initiated WebTransport unidirectional stream (`0x54` + `session_id`).
pub fn encode_uni_stream_header(session_id : UInt64) -> Bytes {
  let buf = Buffer(capacity=10)
  buf.write_bytesview(safe_varint(uni_type_webtransport)[:])
  buf.write_bytesview(safe_varint(session_id)[:])
  buf.to_bytes()
}

///|
/// Encode prefix for a server-initiated WebTransport bidirectional stream (`0x41` + `session_id`).
pub fn encode_bidi_stream_header(session_id : UInt64) -> Bytes {
  let buf = Buffer(capacity=10)
  buf.write_bytesview(safe_varint(bidi_frame_webtransport_stream)[:])
  buf.write_bytesview(safe_varint(session_id)[:])
  buf.to_bytes()
}

///|
/// Encode an HTTP/3 WebTransport datagram (`Varint(session_id / 4) + payload`).
pub fn encode_datagram(session_id : UInt64, payload : BytesView) -> Bytes {
  let qsid = safe_varint(session_id / 4UL)
  let buf = Buffer(capacity=qsid.length() + payload.length())
  buf.write_bytesview(qsid[:])
  buf.write_bytesview(payload)
  buf.to_bytes()
}

///|
/// Encode a `CLOSE_WEBTRANSPORT_SESSION` (0x2843) Capsule wrapped inside an HTTP/3 DATA frame.
pub fn encode_close_capsule_frame(
  error_code : UInt32,
  reason : String,
) -> Bytes {
  let reason_bytes = utf8_encode(reason)
  let cap_len = (4 + reason_bytes.length()).to_uint64()
  let cap = Buffer(capacity=12 + reason_bytes.length())
  cap.write_bytesview(@quic.encode(capsule_close_wt_session)[:])
  cap.write_bytesview(@quic.encode(cap_len)[:])
  cap.write_byte(((error_code >> 24) & 0xffU).to_byte())
  cap.write_byte(((error_code >> 16) & 0xffU).to_byte())
  cap.write_byte(((error_code >> 8) & 0xffU).to_byte())
  cap.write_byte((error_code & 0xffU).to_byte())
  cap.write_bytesview(reason_bytes[:])
  @http3.Frame::encode(@http3.Frame::Data(cap.to_bytes()))
}

///|
/// Encode a `DRAIN_WEBTRANSPORT_SESSION` (0x78ae) Capsule wrapped inside an HTTP/3 DATA frame.
pub fn encode_drain_capsule_frame() -> Bytes {
  let cap = Buffer(capacity=8)
  cap.write_bytesview(@quic.encode(capsule_drain_wt_session)[:])
  cap.write_bytesview(@quic.encode(0UL)[:])
  @http3.Frame::encode(@http3.Frame::Data(cap.to_bytes()))
}

///|
/// Shared helper decoding `(type_varint, length_varint, header_bytes_consumed)`.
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
/// RFC 9114 §7.2.8: HTTP/2 frame types reserved and forbidden on all HTTP/3 streams.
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

///|
fn utf8_encode(s : String) -> Bytes {
  let buf = Buffer(capacity=s.length())
  for ch in s {
    let cp = ch.to_int()
    if cp < 0x80 {
      buf.write_byte(cp.to_byte())
    } else if cp < 0x800 {
      buf.write_byte((0xc0 | (cp >> 6)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3f)).to_byte())
    } else if cp < 0x10000 {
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
fn utf8_decode_lossy(data : BytesView) -> String {
  let sb = StringBuilder(capacity=data.length())
  let n = data.length()
  let mut i = 0
  while i < n {
    let b0 = data[i].to_int()
    if b0 < 0x80 {
      sb.write_char(b0.unsafe_to_char())
      i += 1
    } else if (b0 & 0xe0) == 0xc0 && i + 1 < n {
      let b1 = data[i + 1].to_int()
      if (b1 & 0xc0) == 0x80 {
        let cp = ((b0 & 0x1f) << 6) | (b1 & 0x3f)
        sb.write_char(if cp >= 0x80 { cp.unsafe_to_char() } else { '\u{FFFD}' })
        i += 2
      } else {
        sb.write_char('\u{FFFD}')
        i += 1
      }
    } else if (b0 & 0xf0) == 0xe0 && i + 2 < n {
      let b1 = data[i + 1].to_int()
      let b2 = data[i + 2].to_int()
      if (b1 & 0xc0) == 0x80 && (b2 & 0xc0) == 0x80 {
        let cp = ((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f)
        if cp >= 0x800 && !(cp >= 0xd800 && cp <= 0xdfff) {
          sb.write_char(cp.unsafe_to_char())
        } else {
          sb.write_char('\u{FFFD}')
        }
        i += 3
      } else {
        sb.write_char('\u{FFFD}')
        i += 1
      }
    } else if (b0 & 0xf8) == 0xf0 && i + 3 < n {
      let b1 = data[i + 1].to_int()
      let b2 = data[i + 2].to_int()
      let b3 = data[i + 3].to_int()
      if (b1 & 0xc0) == 0x80 && (b2 & 0xc0) == 0x80 && (b3 & 0xc0) == 0x80 {
        let cp = ((b0 & 0x07) << 18) |
          ((b1 & 0x3f) << 12) |
          ((b2 & 0x3f) << 6) |
          (b3 & 0x3f)
        if cp >= 0x10000 && cp <= 0x10ffff {
          sb.write_char(cp.unsafe_to_char())
        } else {
          sb.write_char('\u{FFFD}')
        }
        i += 4
      } else {
        sb.write_char('\u{FFFD}')
        i += 1
      }
    } else {
      sb.write_char('\u{FFFD}')
      i += 1
    }
  }
  sb.to_string()
}

///|
fn H3WebTransportServer::fail_conn(
  self : H3WebTransportServer,
  code : UInt64,
  detail : String,
) -> Unit {
  self.events.push(ProtocolError(code, detail))
  self.actions.push(CloseConnection(code, detail))
}

///|
fn H3WebTransportServer::retire_stream(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Unit {
  self.streams.remove(sid)
  self.actions.push(ReleaseStream(sid))
}

///|
/// Clean up all child streams (active passthrough & early buffered) belonging to `session_id`
/// so no entries remain in `self.streams` or `self.early_streams` after session termination.
fn H3WebTransportServer::teardown_session_children(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Unit {
  let dead_early : Array[UInt64] = []
  for sid, entry in self.early_streams {
    if entry.session_id == session_id {
      dead_early.push(sid)
    }
  }
  for sid in dead_early {
    if self.early_streams.get(sid) is Some(entry) {
      self.early_total_bytes -= entry.total_bytes
      self.early_streams.remove(sid)
      self.streams.remove(sid)
      self.actions.push(StopSending(sid, wt_session_gone))
      if entry.is_bidi {
        self.actions.push(ResetStream(sid, wt_session_gone))
      }
      self.actions.push(ReleaseStream(sid))
    }
  }

  let dead_active : Array[(UInt64, Bool)] = []
  for sid, st in self.streams {
    match st {
      WtClientUni(owner) =>
        if owner == session_id {
          dead_active.push((sid, false))
        }
      WtClientBidi(owner) | WtServerBidi(owner) =>
        if owner == session_id {
          dead_active.push((sid, true))
        }
      _ => ()
    }
  }
  for item in dead_active {
    let (sid, is_bidi) = item
    self.streams.remove(sid)
    self.actions.push(StopSending(sid, wt_session_gone))
    if is_bidi {
      self.actions.push(ResetStream(sid, wt_session_gone))
    }
    self.actions.push(ReleaseStream(sid))
  }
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
      ftype == h3_frame_push_promise {
      self.fail_conn(
        h3_frame_unexpected,
        "forbidden frame 0x\{ftype} on HTTP/3 control stream",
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
    let payload = view[hlen:total].to_owned()
    off += total

    if !self.control_got_settings {
      if ftype != h3_frame_settings {
        self.fail_conn(
          h3_missing_settings, "first frame on HTTP/3 control stream must be SETTINGS",
        )
        return
      }
      let pairs = @http3.read_settings(payload) catch {
        e => {
          self.fail_conn(h3_settings_error, e.to_string())
          return
        }
      }
      let mut ecp = false
      let mut dgram = false
      let mut wt_max = 0UL
      let mut draft02 = false
      for p in pairs {
        let (k, v) = p
        if k == setting_enable_connect_protocol {
          ecp = v == 1UL
        } else if k == setting_h3_datagram {
          dgram = v == 1UL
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
      let ps : PeerH3Settings = {
        enable_connect_protocol: ecp,
        h3_datagram: dgram,
        wt_max_sessions: wt_max,
        wt_draft02: draft02,
      }
      self.control_got_settings = true
      self.peer_settings = Some(ps)
      self.events.push(PeerSettings(ps))
    } else if ftype == h3_frame_settings {
      self.fail_conn(
        h3_frame_unexpected, "duplicate SETTINGS frame on HTTP/3 control stream",
      )
      return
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
fn H3WebTransportServer::buffer_early_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  session_id : UInt64,
  is_bidi : Bool,
  initial_data : BytesView,
  fin : Bool,
  now_ms : Int64,
) -> Bool {
  if self.early_streams.length() >= max_early_streams ||
    self.early_total_bytes + initial_data.length() > max_early_bytes {
    self.actions.push(StopSending(sid, wt_buffered_stream_rejected))
    if is_bidi {
      self.actions.push(ResetStream(sid, wt_buffered_stream_rejected))
    }
    return false
  }
  let chunks : Array[Bytes] = []
  if initial_data.length() > 0 {
    chunks.push(initial_data.to_owned())
  }
  self.early_total_bytes += initial_data.length()
  self.early_streams[sid] = {
    session_id,
    is_bidi,
    created_ms: now_ms,
    chunks,
    fin,
    total_bytes: initial_data.length(),
  }
  true
}

///|
fn H3WebTransportServer::append_early_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  data : BytesView,
  fin : Bool,
) -> Unit {
  guard self.early_streams.get(sid) is Some(entry) else { return }
  if self.early_total_bytes + data.length() > max_early_bytes {
    self.early_total_bytes -= entry.total_bytes
    self.early_streams.remove(sid)
    self.actions.push(StopSending(sid, wt_buffered_stream_rejected))
    if entry.is_bidi {
      self.actions.push(ResetStream(sid, wt_buffered_stream_rejected))
    }
    if fin {
      self.retire_stream(sid)
    } else {
      self.streams[sid] = Ignored
    }
    return
  }
  if data.length() > 0 {
    entry.chunks.push(data.to_owned())
    entry.total_bytes += data.length()
    self.early_total_bytes += data.length()
  }
  if fin {
    entry.fin = true
  }
}

///|
/// Evict out-of-order early streams that have waited >= `timeout_ms` (default 1000ms)
/// without a matching Extended CONNECT request. Returns count of evicted streams.
pub fn H3WebTransportServer::expire_early_streams(
  self : H3WebTransportServer,
  now_ms : Int64,
  timeout_ms~ : Int64 = default_early_timeout_ms,
) -> Int32 {
  let expired : Array[UInt64] = []
  for sid, entry in self.early_streams {
    if now_ms - entry.created_ms >= timeout_ms {
      expired.push(sid)
    }
  }
  for sid in expired {
    if self.early_streams.get(sid) is Some(entry) {
      self.early_total_bytes -= entry.total_bytes
      self.early_streams.remove(sid)
      self.actions.push(StopSending(sid, wt_buffered_stream_rejected))
      if entry.is_bidi {
        self.actions.push(ResetStream(sid, wt_buffered_stream_rejected))
      }
      if entry.fin {
        self.retire_stream(sid)
      } else {
        self.streams[sid] = Ignored
      }
    }
  }
  expired.length()
}

///|
fn H3WebTransportServer::classify_uni_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  view : BytesView,
  fin : Bool,
  now_ms : Int64,
) -> Unit {
  let (stype, tlen) = match @quic.decode(view) {
    Some(v) => v
    None => {
      if fin {
        if view.length() > 0 {
          self.fail_conn(h3_frame_error, "truncated unidirectional stream type")
        }
        self.retire_stream(sid)
      } else if view.length() > max_varint_pair_bytes {
        self.streams[sid] = Ignored
        self.actions.push(StopSending(sid, h3_frame_error))
      } else {
        self.streams[sid] = PendingUniHeader(view.to_owned())
      }
      return
    }
  }

  if stype == uni_type_control {
    if self.control_seen {
      self.fail_conn(
        h3_stream_creation_error, "duplicate HTTP/3 control stream",
      )
      return
    }
    self.control_seen = true
    self.streams[sid] = UniControl
    self.feed_control_bytes(view[tlen:], fin)
  } else if stype == uni_type_push {
    // RFC 9114 §6.2.2: only servers may open push streams; client push stream is a protocol error.
    self.fail_conn(
      h3_stream_creation_error, "client opened forbidden HTTP/3 push stream",
    )
  } else if stype == uni_type_qpack_encoder {
    if self.qpack_enc_seen {
      self.fail_conn(h3_stream_creation_error, "duplicate QPACK encoder stream")
      return
    }
    self.qpack_enc_seen = true
    self.streams[sid] = UniQpackEncoder
    if fin {
      self.fail_conn(
        h3_closed_critical_stream, "peer closed QPACK encoder stream",
      )
    }
  } else if stype == uni_type_qpack_decoder {
    if self.qpack_dec_seen {
      self.fail_conn(h3_stream_creation_error, "duplicate QPACK decoder stream")
      return
    }
    self.qpack_dec_seen = true
    self.streams[sid] = UniQpackDecoder
    if fin {
      self.fail_conn(
        h3_closed_critical_stream, "peer closed QPACK decoder stream",
      )
    }
  } else if stype == uni_type_webtransport {
    // Decode second varint (`session_id`) BEFORE inspecting payload length so first packets
    // carrying >64B (e.g., 1200B media chunks!) are never falsely rejected!
    let (session_id, slen) = match @quic.decode(view[tlen:]) {
      Some(v) => v
      None => {
        if fin {
          self.retire_stream(sid)
        } else if view.length() > max_varint_pair_bytes {
          self.streams[sid] = Ignored
          self.actions.push(StopSending(sid, h3_frame_error))
        } else {
          self.streams[sid] = PendingUniHeader(view.to_owned())
        }
        return
      }
    }
    let rest = view[tlen + slen:]
    if self.active_sessions.contains(session_id) {
      self.events.push(UniStreamOpened(session_id, sid))
      if rest.length() > 0 || fin {
        self.events.push(ClientUniData(session_id, sid, rest, fin))
      }
      if fin {
        self.retire_stream(sid)
      } else {
        self.streams[sid] = WtClientUni(session_id)
      }
    } else if self.buffer_early_stream(
        sid, session_id, false, rest, fin, now_ms,
      ) {
      self.streams[sid] = EarlyBuffered
    } else if fin {
      self.retire_stream(sid)
    } else {
      self.streams[sid] = Ignored
    }
    // Unknown or GREASE unidirectional stream (RFC 9114 §6.2.3): safely ignore & release on FIN.
  } else if fin {
    self.retire_stream(sid)
  } else {
    self.streams[sid] = Ignored
  }
}

///|
fn H3WebTransportServer::classify_bidi_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  view : BytesView,
  fin : Bool,
  now_ms : Int64,
) -> Unit {
  let (first_varint, vlen) = match @quic.decode(view) {
    Some(v) => v
    None => {
      if fin {
        if view.length() > 0 {
          self.fail_conn(
            h3_frame_error, "truncated bidirectional stream header",
          )
        }
        self.retire_stream(sid)
      } else if view.length() > max_varint_pair_bytes {
        self.streams[sid] = Ignored
        self.actions.push(ResetStream(sid, h3_frame_error))
      } else {
        self.streams[sid] = PendingBidiHeader(view.to_owned())
      }
      return
    }
  }

  if first_varint == bidi_frame_webtransport_stream {
    let (session_id, slen) = match @quic.decode(view[vlen:]) {
      Some(v) => v
      None => {
        if fin {
          self.retire_stream(sid)
        } else if view.length() > max_varint_pair_bytes {
          self.streams[sid] = Ignored
          self.actions.push(ResetStream(sid, h3_frame_error))
        } else {
          self.streams[sid] = PendingBidiHeader(view.to_owned())
        }
        return
      }
    }
    let rest = view[vlen + slen:]
    if self.active_sessions.contains(session_id) {
      self.events.push(BidiStreamOpened(session_id, sid))
      if rest.length() > 0 || fin {
        self.events.push(ClientBidiData(session_id, sid, rest, fin))
      }
      if fin {
        self.retire_stream(sid)
      } else {
        self.streams[sid] = WtClientBidi(session_id)
      }
    } else if self.buffer_early_stream(sid, session_id, true, rest, fin, now_ms) {
      self.streams[sid] = EarlyBuffered
    } else if fin {
      self.retire_stream(sid)
    } else {
      self.streams[sid] = Ignored
    }
  } else {
    self.parse_http_request_head(sid, view, fin)
  }
}

///|
fn H3WebTransportServer::parse_http_request_head(
  self : H3WebTransportServer,
  sid : UInt64,
  view : BytesView,
  fin : Bool,
) -> Unit {
  let mut off = 0
  let n = view.length()
  while off < n {
    let cur = view[off:]
    let (ftype, flen, hlen) = match decode_varint_pair(cur) {
      Some(v) => v
      None => break
    }
    if is_forbidden_on_request_stream(ftype) {
      self.fail_conn(
        h3_frame_unexpected,
        "forbidden frame 0x\{ftype} on HTTP/3 request stream",
      )
      return
    }
    if ftype == h3_frame_data {
      self.fail_conn(
        h3_frame_unexpected, "DATA frame before HEADERS on HTTP/3 request stream",
      )
      return
    }
    if flen > max_header_section_bytes.to_uint64() {
      let resp = @http3.response("431", [], b"")
      self.actions.push(WriteStream(sid, resp, true))
      if fin {
        self.retire_stream(sid)
      } else {
        self.streams[sid] = Ignored
      }
      return
    }
    let total = hlen + flen.to_int()
    if cur.length() < total {
      break
    }
    let payload = cur[hlen:total].to_owned()
    off += total

    if ftype == h3_frame_headers {
      let fields = @qpack.decode(payload) catch {
        e => {
          self.fail_conn(h3_qpack_decompression_failed, e.detail())
          return
        }
      }
      let mut meth = ""
      let mut scheme = ""
      let mut authority = ""
      let mut path = ""
      let mut protocol = ""
      let mut origin = ""
      let mut draft02 = false
      let regular : Array[@header.Header] = []
      for h in fields {
        let (name, value) = h.ascii()
        match name {
          ":method" => meth = value
          ":scheme" => scheme = value
          ":authority" => authority = value
          ":path" => path = value
          ":protocol" => protocol = value
          _ => {
            if name == "origin" {
              origin = value
            } else if name == "sec-webtransport-http3-draft02" {
              draft02 = true
            }
            regular.push(h)
          }
        }
      }
      if meth == "CONNECT" && protocol == "webtransport" {
        // RFC 9220 §3 & draft-ietf-webtrans-http3: `:scheme` ("https"), `:authority`, and `:path` are mandatory.
        if scheme != "https" || authority == "" || path == "" {
          let resp = @http3.response("400", [], b"")
          self.actions.push(WriteStream(sid, resp, true))
          if fin {
            self.retire_stream(sid)
          } else {
            self.streams[sid] = Ignored
          }
          return
        }
        // Enforce `max_sessions` limit advertised in SETTINGS.
        if self.active_sessions.length().to_uint64() >= self.max_sessions {
          let resp = @http3.response("429", [], b"")
          self.actions.push(WriteStream(sid, resp, true))
          if fin {
            self.retire_stream(sid)
          } else {
            self.streams[sid] = Ignored
          }
          return
        }
        let req : SessionRequest = {
          session_id: sid,
          path,
          authority,
          origin,
          draft02,
          headers: regular,
        }
        let rest = if off < n { view[off:].to_owned() } else { b"" }
        self.pending_connects[sid] = { req, rest_bytes: rest, fin, }
        self.streams[sid] = WtConnectPending(sid)
        self.events.push(SessionRequest(req))
      } else {
        // Non-WebTransport HTTP/3 requests receive a clean 405 Method Not Allowed without scope creep.
        let resp = @http3.response("405", [], b"")
        self.actions.push(WriteStream(sid, resp, true))
        if fin {
          self.retire_stream(sid)
        } else {
          self.streams[sid] = Ignored
        }
      }
      return
    }
    // Unknown / GREASE frame before HEADERS: skip and continue.
  }

  let rem = view[off:]
  if fin {
    if rem.length() > 0 {
      self.fail_conn(
        h3_frame_error, "HTTP/3 request stream ended inside an incomplete frame",
      )
    }
    self.retire_stream(sid)
  } else if rem.length() > max_header_section_bytes + max_varint_pair_bytes {
    let resp = @http3.response("431", [], b"")
    self.actions.push(WriteStream(sid, resp, true))
    self.streams[sid] = Ignored
  } else {
    self.streams[sid] = HttpRequestHead(rem.to_owned())
  }
}

///|
/// Parse HTTP/3 DATA frames on an active WebTransport CONNECT stream and extract RFC 9297 Capsules.
/// `st.hdr_buf` only ever holds at most a partial 16-byte frame header; frame payloads stream directly!
fn H3WebTransportServer::feed_connect_capsule_stream(
  self : H3WebTransportServer,
  st : ConnectStreamState,
  data : BytesView,
  fin : Bool,
) -> Unit {
  if !self.active_sessions.contains(st.session_id) {
    return
  }
  let mut cursor = data
  while cursor.length() > 0 || st.hdr_buf.length() > 0 {
    if st.data_remaining > 0UL {
      if cursor.length() == 0 {
        break
      }
      let avail = cursor.length().to_uint64()
      let take = if avail < st.data_remaining {
        avail.to_int()
      } else {
        st.data_remaining.to_int()
      }
      let chunk = cursor[0:take]
      cursor = cursor[take:]
      st.data_remaining -= take.to_uint64()
      if !self.feed_capsule_bytes(st, chunk) {
        return
      }
      continue
    }
    if st.skip_remaining > 0UL {
      if cursor.length() == 0 {
        break
      }
      let avail = cursor.length().to_uint64()
      let take = if avail < st.skip_remaining {
        avail.to_int()
      } else {
        st.skip_remaining.to_int()
      }
      cursor = cursor[take:]
      st.skip_remaining -= take.to_uint64()
      continue
    }

    // Need a frame header `(ftype, flen)`: combine tiny `st.hdr_buf` if present.
    if st.hdr_buf.length() == 0 {
      if cursor.length() == 0 {
        break
      }
      match decode_varint_pair(cursor) {
        Some((ftype, flen, hlen)) => {
          cursor = cursor[hlen:]
          if is_forbidden_on_request_stream(ftype) {
            self.fail_conn(
              h3_frame_unexpected,
              "forbidden frame 0x\{ftype} on WebTransport CONNECT stream",
            )
            return
          }
          if ftype == h3_frame_data {
            st.data_remaining = flen
          } else {
            st.skip_remaining = flen
          }
        }
        None => {
          if cursor.length() > max_varint_pair_bytes {
            self.fail_conn(
              h3_frame_error, "malformed CONNECT stream frame header",
            )
            return
          }
          st.hdr_buf = cursor.to_owned()
          cursor = b""[:]
          break
        }
      }
    } else {
      let combined = concat_bytes(st.hdr_buf, cursor)
      match decode_varint_pair(combined[:]) {
        Some((ftype, flen, hlen)) => {
          st.hdr_buf = b""
          cursor = combined[hlen:]
          if is_forbidden_on_request_stream(ftype) {
            self.fail_conn(
              h3_frame_unexpected,
              "forbidden frame 0x\{ftype} on WebTransport CONNECT stream",
            )
            return
          }
          if ftype == h3_frame_data {
            st.data_remaining = flen
          } else {
            st.skip_remaining = flen
          }
        }
        None => {
          if combined.length() > max_varint_pair_bytes {
            self.fail_conn(
              h3_frame_error, "malformed CONNECT stream frame header",
            )
            return
          }
          st.hdr_buf = combined
          cursor = b""[:]
          break
        }
      }
    }
  }

  if fin && self.active_sessions.contains(st.session_id) {
    if st.hdr_buf.length() > 0 ||
      st.data_remaining > 0UL ||
      st.skip_remaining > 0UL ||
      st.capsule_buf.length() > 0 {
      self.active_sessions.remove(st.session_id)
      self.teardown_session_children(st.session_id)
      self.retire_stream(st.session_id)
      self.fail_conn(
        h3_frame_error, "WebTransport CONNECT stream ended mid-frame or mid-capsule",
      )
      return
    }
    self.active_sessions.remove(st.session_id)
    self.teardown_session_children(st.session_id)
    self.retire_stream(st.session_id)
    self.events.push(SessionClosed(st.session_id, 0U, ""))
  }
}

///|
/// Parse RFC 9297 Capsule stream (`Varint(type) + Varint(length) + value`).
/// Returns `false` if the session terminated during processing.
fn H3WebTransportServer::feed_capsule_bytes(
  self : H3WebTransportServer,
  st : ConnectStreamState,
  chunk : BytesView,
) -> Bool {
  if st.capsule_buf.length() + chunk.length() > max_capsule_bytes * 2 {
    self.active_sessions.remove(st.session_id)
    self.teardown_session_children(st.session_id)
    self.actions.push(ResetStream(st.session_id, h3_excessive_load))
    self.retire_stream(st.session_id)
    self.events.push(
      SessionClosed(st.session_id, 0U, "capsule buffer exceeded"),
    )
    return false
  }
  st.capsule_buf = concat_bytes(st.capsule_buf, chunk)
  let mut off = 0
  let n = st.capsule_buf.length()
  while off < n {
    let view = st.capsule_buf[off:]
    let (ctype, clen, hlen) = match decode_varint_pair(view) {
      Some(v) => v
      None => break
    }
    if clen > max_capsule_bytes.to_uint64() {
      self.active_sessions.remove(st.session_id)
      self.teardown_session_children(st.session_id)
      self.actions.push(ResetStream(st.session_id, h3_excessive_load))
      self.retire_stream(st.session_id)
      self.events.push(SessionClosed(st.session_id, 0U, "capsule too large"))
      return false
    }
    let total = hlen + clen.to_int()
    if view.length() < total {
      break
    }
    let payload = view[hlen:total]
    off += total

    if ctype == capsule_close_wt_session {
      // CLOSE_WEBTRANSPORT_SESSION MUST carry at least 4 bytes of `Application Error Code`.
      if payload.length() < 4 {
        self.active_sessions.remove(st.session_id)
        self.teardown_session_children(st.session_id)
        self.retire_stream(st.session_id)
        self.fail_conn(
          h3_frame_error, "CLOSE_WEBTRANSPORT_SESSION capsule shorter than 4 bytes",
        )
        return false
      }
      let code = (payload[0].to_uint() << 24) |
        (payload[1].to_uint() << 16) |
        (payload[2].to_uint() << 8) |
        payload[3].to_uint()
      let msg = utf8_decode_lossy(payload[4:])
      st.capsule_buf = b""
      self.active_sessions.remove(st.session_id)
      self.teardown_session_children(st.session_id)
      self.retire_stream(st.session_id)
      self.events.push(SessionClosed(st.session_id, code, msg))
      return false
    } else if ctype == capsule_drain_wt_session {
      if payload.length() != 0 {
        self.active_sessions.remove(st.session_id)
        self.teardown_session_children(st.session_id)
        self.retire_stream(st.session_id)
        self.fail_conn(
          h3_frame_error, "DRAIN_WEBTRANSPORT_SESSION capsule must have empty payload",
        )
        return false
      }
      self.events.push(SessionDraining(st.session_id))
    }
  }
  if off > 0 {
    st.capsule_buf = st.capsule_buf[off:].to_owned()
  }
  true
}

///|
/// Feed incoming QUIC stream data (`sid`, `data`, `fin`) with single-table lookup and zero-copy
/// `BytesView` passthrough on established WebTransport media/control streams.
pub fn H3WebTransportServer::on_stream_data(
  self : H3WebTransportServer,
  sid : UInt64,
  data : Bytes,
  fin : Bool,
  now_ms~ : Int64 = 0L,
) -> Unit {
  match self.streams.get(sid) {
    // Hot path #1: client -> server WebTransport unidirectional stream
    Some(WtClientUni(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.events.push(ClientUniData(session_id, sid, data[:], fin))
      }
      if fin {
        self.retire_stream(sid)
      }
    }
    // Hot path #2: client-initiated WebTransport bidirectional stream
    Some(WtClientBidi(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.events.push(ClientBidiData(session_id, sid, data[:], fin))
      }
      if fin {
        self.retire_stream(sid)
      }
    }
    // Hot path #3: peer reply on server-initiated WebTransport bidirectional stream
    Some(WtServerBidi(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.events.push(ServerBidiData(session_id, sid, data[:], fin))
      }
      if fin {
        self.retire_stream(sid)
      }
    }
    Some(UniControl) => self.feed_control_bytes(data[:], fin)
    Some(UniQpackEncoder) | Some(UniQpackDecoder) =>
      if fin {
        self.fail_conn(
          h3_closed_critical_stream, "peer closed QPACK critical stream",
        )
      }
    Some(WtConnectActive(st)) =>
      self.feed_connect_capsule_stream(st, data[:], fin)
    Some(WtConnectPending(session_id)) =>
      if self.pending_connects.get(session_id) is Some(pc) {
        let combined = concat_bytes(pc.rest_bytes, data[:])
        if combined.length() > max_capsule_bytes {
          ignore(self.reject_session(session_id, status="413"))
          return
        }
        self.pending_connects[session_id] = {
          req: pc.req,
          rest_bytes: combined,
          fin: pc.fin || fin,
        }
      }
    Some(EarlyBuffered) => self.append_early_stream(sid, data[:], fin)
    Some(PendingUniHeader(prev)) => {
      let combined = concat_bytes(prev, data[:])
      self.classify_uni_stream(sid, combined[:], fin, now_ms)
    }
    Some(PendingBidiHeader(prev)) => {
      let combined = concat_bytes(prev, data[:])
      self.classify_bidi_stream(sid, combined[:], fin, now_ms)
    }
    Some(HttpRequestHead(prev)) => {
      let combined = concat_bytes(prev, data[:])
      self.parse_http_request_head(sid, combined[:], fin)
    }
    Some(Ignored) => if fin { self.retire_stream(sid) }
    None => {
      let kind = sid & 3UL
      if kind == 2UL {
        self.classify_uni_stream(sid, data[:], fin, now_ms)
      } else if kind == 0UL {
        self.classify_bidi_stream(sid, data[:], fin, now_ms)
      }
    }
  }
}

///|
/// Register a server-initiated WebTransport bidirectional stream (`sid % 4 == 1`)
/// so incoming bytes from the peer on `sid` emit `ServerBidiData`.
pub fn H3WebTransportServer::register_server_bidi_stream(
  self : H3WebTransportServer,
  session_id : UInt64,
  sid : UInt64,
) -> Bool {
  if !self.active_sessions.contains(session_id) || (sid & 3UL) != 1UL {
    return false
  }
  self.streams[sid] = WtServerBidi(session_id)
  true
}

///|
/// Notify that peer sent `RESET_STREAM` on `sid`, reclaiming all state and QUIC stream quota.
pub fn H3WebTransportServer::on_stream_reset(
  self : H3WebTransportServer,
  sid : UInt64,
  error_code : UInt64,
) -> Unit {
  if self.early_streams.get(sid) is Some(entry) {
    self.early_total_bytes -= entry.total_bytes
    self.early_streams.remove(sid)
  }
  match self.streams.get(sid) {
    Some(UniControl) | Some(UniQpackEncoder) | Some(UniQpackDecoder) => {
      self.streams.remove(sid)
      self.fail_conn(
        h3_closed_critical_stream, "peer reset HTTP/3 critical stream",
      )
    }
    Some(WtConnectActive(st)) => {
      let sess_id = st.session_id
      self.active_sessions.remove(sess_id)
      self.teardown_session_children(sess_id)
      self.retire_stream(sid)
      self.events.push(SessionClosed(sess_id, 0U, "connect reset"))
    }
    Some(WtConnectPending(session_id)) => {
      self.pending_connects.remove(session_id)
      self.teardown_session_children(session_id)
      self.retire_stream(sid)
    }
    Some(WtClientUni(session_id))
    | Some(WtClientBidi(session_id))
    | Some(WtServerBidi(session_id)) => {
      self.retire_stream(sid)
      if self.active_sessions.contains(session_id) {
        self.events.push(StreamReset(session_id, sid, error_code))
      }
    }
    _ => self.retire_stream(sid)
  }
}

///|
/// Feed a received QUIC RFC 9221 datagram carrying an HTTP/3 WebTransport datagram.
/// Guards against 62-bit varint multiplication overflow and yields a zero-copy `BytesView`.
pub fn H3WebTransportServer::on_datagram(
  self : H3WebTransportServer,
  raw : Bytes,
) -> Unit {
  guard @quic.decode(raw[:]) is Some((quarter_stream_id, consumed)) else {
    return
  }
  if quarter_stream_id > MAX_QUARTER_STREAM_ID {
    return
  }
  let session_id = quarter_stream_id * 4UL
  if self.active_sessions.contains(session_id) {
    self.events.push(Datagram(session_id, raw[consumed:]))
  }
}

///|
/// Approve a pending WebTransport Extended CONNECT request, sending HTTP/3 200 OK
/// (without FIN) and flushing any early streams buffered for this `session_id`.
pub fn H3WebTransportServer::accept_session(
  self : H3WebTransportServer,
  session_id : UInt64,
  extra_headers~ : Array[@header.Header] = [],
) -> Bool {
  guard self.pending_connects.get(session_id) is Some(pc) else { return false }
  if self.active_sessions.length().to_uint64() >= self.max_sessions {
    return self.reject_session(session_id, status="429") && false
  }
  self.pending_connects.remove(session_id)

  let resp_headers : Array[@header.Header] = []
  if pc.req.draft02 {
    resp_headers.push(
      @header.Header::of("sec-webtransport-http3-draft", "draft02"),
    )
  }
  for h in extra_headers {
    resp_headers.push(h)
  }
  let resp = @http3.response("200", resp_headers, b"")
  // Extended CONNECT 200 OK MUST NOT send FIN on the CONNECT stream!
  self.actions.push(WriteStream(session_id, resp, false))
  self.active_sessions[session_id] = true

  // Flush any out-of-order early streams that arrived before CONNECT was approved.
  let ready_sids : Array[UInt64] = []
  for sid, entry in self.early_streams {
    if entry.session_id == session_id {
      ready_sids.push(sid)
    }
  }
  for sid in ready_sids {
    if self.early_streams.get(sid) is Some(entry) {
      self.early_total_bytes -= entry.total_bytes
      self.early_streams.remove(sid)
      if entry.is_bidi {
        self.events.push(BidiStreamOpened(session_id, sid))
      } else {
        self.events.push(UniStreamOpened(session_id, sid))
      }
      let mut emitted = false
      let last_idx = entry.chunks.length() - 1
      for i = 0; i < entry.chunks.length(); i = i + 1 {
        let is_fin = entry.fin && i == last_idx
        let chunk_view = entry.chunks[i][:]
        if entry.is_bidi {
          self.events.push(ClientBidiData(session_id, sid, chunk_view, is_fin))
        } else {
          self.events.push(ClientUniData(session_id, sid, chunk_view, is_fin))
        }
        emitted = true
      }
      if entry.fin && !emitted {
        if entry.is_bidi {
          self.events.push(ClientBidiData(session_id, sid, b""[:], true))
        } else {
          self.events.push(ClientUniData(session_id, sid, b""[:], true))
        }
      }
      if entry.fin {
        self.retire_stream(sid)
      } else if entry.is_bidi {
        self.streams[sid] = WtClientBidi(session_id)
      } else {
        self.streams[sid] = WtClientUni(session_id)
      }
    }
  }

  let st : ConnectStreamState = {
    session_id,
    hdr_buf: b"",
    data_remaining: 0UL,
    skip_remaining: 0UL,
    capsule_buf: b"",
  }
  self.streams[session_id] = WtConnectActive(st)
  if pc.rest_bytes.length() > 0 || pc.fin {
    self.feed_connect_capsule_stream(st, pc.rest_bytes[:], pc.fin)
  }
  true
}

///|
/// Reject a pending WebTransport Extended CONNECT request with an HTTP status (e.g., "403", "404").
pub fn H3WebTransportServer::reject_session(
  self : H3WebTransportServer,
  session_id : UInt64,
  status~ : String = "403",
) -> Bool {
  guard self.pending_connects.get(session_id) is Some(pc) else { return false }
  self.pending_connects.remove(session_id)
  let resp = @http3.response(status, [], b"")
  self.actions.push(WriteStream(session_id, resp, true))
  if pc.fin {
    self.retire_stream(session_id)
  } else {
    self.streams[session_id] = Ignored
  }
  self.teardown_session_children(session_id)
  true
}

///|
/// Close an active WebTransport session gracefully by sending `CLOSE_WEBTRANSPORT_SESSION` + FIN
/// and tearing down all associated child streams.
pub fn H3WebTransportServer::close_session(
  self : H3WebTransportServer,
  session_id : UInt64,
  error_code~ : UInt32 = 0U,
  reason~ : String = "",
) -> Bool {
  guard self.active_sessions.contains(session_id) else { return false }
  self.active_sessions.remove(session_id)
  self.teardown_session_children(session_id)
  self.streams[session_id] = Ignored
  let frame = encode_close_capsule_frame(error_code, reason)
  self.actions.push(WriteStream(session_id, frame, true))
  true
}

///|
/// Notify peer that an active WebTransport session is draining (`DRAIN_WEBTRANSPORT_SESSION`).
pub fn H3WebTransportServer::drain_session(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Bool {
  guard self.active_sessions.contains(session_id) else { return false }
  let frame = encode_drain_capsule_frame()
  self.actions.push(WriteStream(session_id, frame, false))
  true
}
