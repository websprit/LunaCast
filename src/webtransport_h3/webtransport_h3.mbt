///|
/// Pure Sans-I/O WebTransport over HTTP/3 server state machine
/// (RFC 9114, RFC 9204, RFC 9220, RFC 9297, draft-ietf-webtrans-http3-17 + legacy draft compat).
///
/// Key invariants:
/// - Zero panics / aborts on arbitrary malformed, truncated, or adversarial peer input.
/// - Once `fail_conn` runs, `closed` becomes true and further inputs are ignored.
/// - Advertises `SETTINGS_WT_ENABLED (0x20b8933b) = 1` (draft-17) alongside legacy Chrome draft
///   settings, and accepts both `:protocol = "webtransport-h3"` and `:protocol = "webtransport"`.
/// - Without WebTransport flow-control capsules enabled, `max_sessions` defaults to 1 (draft-17 §5.1),
///   rejecting additional CONNECT streams with `H3_REQUEST_REJECTED`.
/// - Enforces bounded memory on every pre-session surface: `early_streams` (8 streams / 16 KiB / 1s),
///   `pending_connects` (default 4), `request_heads` (default 8), and bounded event/action queues.
/// - Fast direct-indexed stream table (`fast_streams`, 64 slots) avoids `Map` hashing on hot WT streams.

///|
/// HTTP/3 & WebTransport SETTINGS identifiers (RFC 9114 / RFC 9220 / draft-ietf-webtrans-http3-17).
pub let setting_qpack_max_table_capacity : UInt64 = 0x01UL

///|
pub let setting_qpack_blocked_streams : UInt64 = 0x07UL

///|
pub let setting_enable_connect_protocol : UInt64 = 0x08UL

///|
pub let setting_h3_datagram : UInt64 = 0x33UL

///|
pub let setting_wt_enabled : UInt64 = 0x20b8933bUL

///|
pub let setting_wt_initial_max_data : UInt64 = 0x2b61UL

///|
pub let setting_wt_initial_max_streams_uni : UInt64 = 0x2b64UL

///|
pub let setting_wt_initial_max_streams_bidi : UInt64 = 0x2b65UL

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
/// RFC 9297 / draft-ietf-webtrans-http3-17 Capsule types.
pub let capsule_close_wt_session : UInt64 = 0x2843UL

///|
pub let capsule_drain_wt_session : UInt64 = 0x78aeUL

///|
/// Standard HTTP/3, QPACK, and WebTransport error codes.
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
pub let h3_id_error : UInt64 = 0x0108UL

///|
pub let h3_settings_error : UInt64 = 0x0109UL

///|
pub let h3_missing_settings : UInt64 = 0x010aUL

///|
pub let h3_request_rejected : UInt64 = 0x010bUL

///|
pub let h3_message_error : UInt64 = 0x010eUL

///|
pub let h3_qpack_decompression_failed : UInt64 = 0x0200UL

///|
pub let h3_qpack_encoder_stream_error : UInt64 = 0x0201UL

///|
pub let h3_qpack_decoder_stream_error : UInt64 = 0x0202UL

///|
pub let wt_buffered_stream_rejected : UInt64 = 0x3994bd84UL

///|
pub let wt_session_gone : UInt64 = 0x170d7b68UL

///|
pub let wt_flow_control_error : UInt64 = 0x045d4487UL

///|
pub let wt_alpn_error : UInt64 = 0x0817b3ddUL

///|
pub let wt_requirements_not_met : UInt64 = 0x212c0d48UL

///|
const WT_APP_ERR_FIRST : UInt64 = 0x52e4a40fa8dbUL

///|
const WT_APP_ERR_LAST : UInt64 = 0x52e5ac983162UL

///|
const MAX_VARINT : UInt64 = 0x3FFF_FFFF_FFFF_FFFFUL

///|
const MAX_QUARTER_STREAM_ID : UInt64 = 0x0FFF_FFFF_FFFF_FFFFUL

///|
const MAX_CLOSE_REASON_BYTES : Int32 = 1_024

///|
const FAST_STREAM_SLOTS : Int32 = 64

///|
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
let default_max_pending_connects : Int32 = 4

///|
let default_max_request_heads : Int32 = 8

///|
let default_max_queue : Int32 = 4_096

///|
pub let default_early_timeout_ms : Int64 = 1_000L

///|
/// Map a 32-bit WebTransport application error code into the HTTP/3 error space (draft-17 §4.4).
pub fn wt_app_code_to_h3(code : UInt32) -> UInt64 {
  let n = code.to_uint64()
  WT_APP_ERR_FIRST + n + n / 0x1eUL
}

///|
/// Map an HTTP/3 error code back to a 32-bit WebTransport application error code (draft-17 §4.4).
/// Returns `None` if `h3_code` is outside the range or hits a reserved `0x1f * N + 0x21` codepoint.
pub fn h3_code_to_wt_app(h3_code : UInt64) -> UInt32? {
  if h3_code < WT_APP_ERR_FIRST || h3_code > WT_APP_ERR_LAST {
    return None
  }
  if (h3_code - 0x21UL) % 0x1fUL == 0UL {
    return None
  }
  let shifted = h3_code - WT_APP_ERR_FIRST
  Some((shifted - shifted / 0x1fUL).to_uint())
}

///|
/// Decoded peer HTTP/3 + WebTransport settings.
#derive(Eq, Debug)
pub(all) struct PeerH3Settings {
  enable_connect_protocol : Bool
  h3_datagram : Bool
  wt_enabled : Bool
  wt_max_sessions : UInt64
  wt_draft02 : Bool
}

///|
/// Incoming WebTransport Extended CONNECT request awaiting application approval.
#derive(Eq, Debug)
pub(all) struct SessionRequest {
  session_id : UInt64
  protocol : String
  path : String
  authority : String
  origin : String
  draft02 : Bool
  headers : Array[@header.Header]
}

///|
/// Outgoing transport commands emitted by `H3WebTransportServer`.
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
  emitted : Bool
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
  WtConnectClosedAfterCapsule
  EarlyBuffered
  Ignored
}

///|
priv struct FastStreamSlot {
  sid : UInt64
  mut state : StreamState
}

///|
/// Single-connection WebTransport over HTTP/3 server state machine.
pub struct H3WebTransportServer {
  max_sessions : UInt64
  priv allowed_origins : Array[String]
  priv require_origin : Bool
  priv max_pending_connects : Int32
  priv max_request_heads : Int32
  priv mut closed : Bool
  priv mut peer_settings : PeerH3Settings?
  priv mut control_seen : Bool
  priv mut control_buf : Bytes
  priv mut control_got_settings : Bool
  priv mut qpack_enc_seen : Bool
  priv mut qpack_dec_seen : Bool
  priv fast_streams : FixedArray[FastStreamSlot?]
  priv overflow_streams : Map[UInt64, StreamState]
  priv mut request_head_count : Int32
  priv pending_connects : Map[UInt64, PendingConnect]
  priv awaiting_settings_order : Array[UInt64]
  priv active_sessions : Map[UInt64, Bool]
  priv early_streams : Map[UInt64, BufferedEarlyStream]
  priv mut early_total_bytes : Int32
  priv mut events : Array[WtEvent]
  priv mut actions : Array[WtAction]
}

///|
/// Create a WebTransport over HTTP/3 server state machine.
/// - `max_sessions` defaults to `1` per draft-17 §5.1 (flow-control capsules not enabled).
/// - `allowed_origins`: if non-empty, any request carrying an `Origin` header must match one entry
///   (otherwise HTTP 403). If `require_origin` is true, requests lacking `Origin` also get 403.
pub fn H3WebTransportServer::new(
  max_sessions~ : UInt64 = 1UL,
  allowed_origins~ : Array[String] = [],
  require_origin~ : Bool = false,
  max_pending_connects~ : Int32 = default_max_pending_connects,
  max_request_heads~ : Int32 = default_max_request_heads,
) -> H3WebTransportServer {
  {
    max_sessions: if max_sessions == 0UL {
      1UL
    } else {
      max_sessions
    },
    allowed_origins,
    require_origin,
    max_pending_connects: if max_pending_connects < 1 {
      1
    } else {
      max_pending_connects
    },
    max_request_heads: if max_request_heads < 1 {
      1
    } else {
      max_request_heads
    },
    closed: false,
    peer_settings: None,
    control_seen: false,
    control_buf: b"",
    control_got_settings: false,
    qpack_enc_seen: false,
    qpack_dec_seen: false,
    fast_streams: FixedArray::make(FAST_STREAM_SLOTS, None),
    overflow_streams: Map([]),
    request_head_count: 0,
    pending_connects: Map([]),
    awaiting_settings_order: [],
    active_sessions: Map([]),
    early_streams: Map([]),
    early_total_bytes: 0,
    events: [],
    actions: [],
  }
}

///|
/// Build the 3 initial HTTP/3 unidirectional streams the server opens after handshake:
/// [0] Control stream (`0x00` + draft-17 & legacy browser-compatible SETTINGS)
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
    (setting_wt_enabled, 1UL),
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
pub fn H3WebTransportServer::is_closed(self : H3WebTransportServer) -> Bool {
  self.closed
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
pub fn H3WebTransportServer::pending_connect_count(
  self : H3WebTransportServer,
) -> Int32 {
  self.pending_connects.length()
}

///|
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

// ---------------------------------------------------------------------------
// Direct-indexed fast stream table (64 slots + Map overflow)
// ---------------------------------------------------------------------------

///|
fn fast_slot_index(sid : UInt64) -> Int32 {
  ((sid >> 2) & (FAST_STREAM_SLOTS - 1).to_uint64()).to_int()
}

///|
fn H3WebTransportServer::stream_get(
  self : H3WebTransportServer,
  sid : UInt64,
) -> StreamState? {
  let idx = fast_slot_index(sid)
  match self.fast_streams[idx] {
    Some(slot) if slot.sid == sid => Some(slot.state)
    _ => self.overflow_streams.get(sid)
  }
}

///|
fn H3WebTransportServer::stream_set(
  self : H3WebTransportServer,
  sid : UInt64,
  st : StreamState,
) -> Unit {
  let prev_is_head = self.stream_get(sid) is Some(HttpRequestHead(_))
  let next_is_head = st is HttpRequestHead(_)
  if !prev_is_head && next_is_head {
    self.request_head_count += 1
  } else if prev_is_head && !next_is_head {
    self.request_head_count -= 1
  }
  let idx = fast_slot_index(sid)
  match self.fast_streams[idx] {
    Some(slot) if slot.sid == sid => slot.state = st
    None => self.fast_streams[idx] = Some({ sid, state: st, })
    Some(_) => self.overflow_streams[sid] = st
  }
}

///|
fn H3WebTransportServer::stream_remove(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Unit {
  let idx = fast_slot_index(sid)
  match self.fast_streams[idx] {
    Some(slot) if slot.sid == sid => {
      if slot.state is HttpRequestHead(_) {
        self.request_head_count -= 1
      }
      self.fast_streams[idx] = None
      return
    }
    _ => ()
  }
  if self.overflow_streams.get(sid) is Some(prev) {
    if prev is HttpRequestHead(_) {
      self.request_head_count -= 1
    }
    self.overflow_streams.remove(sid)
  }
}

///|
fn H3WebTransportServer::collect_session_children(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Array[(UInt64, Bool)] {
  let out : Array[(UInt64, Bool)] = []
  for i = 0; i < FAST_STREAM_SLOTS; i = i + 1 {
    if self.fast_streams[i] is Some(slot) {
      match slot.state {
        WtClientUni(owner) if owner == session_id => out.push((slot.sid, false))
        WtClientBidi(owner) | WtServerBidi(owner) if owner == session_id =>
          out.push((slot.sid, true))
        _ => ()
      }
    }
  }
  for sid, st in self.overflow_streams {
    match st {
      WtClientUni(owner) if owner == session_id => out.push((sid, false))
      WtClientBidi(owner) | WtServerBidi(owner) if owner == session_id =>
        out.push((sid, true))
      _ => ()
    }
  }
  out
}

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
fn write_varint_checked(buf : Buffer, v : UInt64) -> Bool {
  if v > MAX_VARINT {
    return false
  }
  @quic.write(buf, v)
  true
}

///|
/// Encode prefix for a server-initiated WebTransport unidirectional stream (`0x54` + `session_id`).
pub fn encode_uni_stream_header(session_id : UInt64) -> Bytes {
  let buf = Buffer(capacity=10)
  @quic.write(buf, uni_type_webtransport)
  if !write_varint_checked(buf, session_id) {
    abort("session_id exceeds 62-bit QUIC varint")
  }
  buf.to_bytes()
}

///|
/// Encode prefix for a server-initiated WebTransport bidirectional stream (`0x41` + `session_id`).
pub fn encode_bidi_stream_header(session_id : UInt64) -> Bytes {
  let buf = Buffer(capacity=10)
  @quic.write(buf, bidi_frame_webtransport_stream)
  if !write_varint_checked(buf, session_id) {
    abort("session_id exceeds 62-bit QUIC varint")
  }
  buf.to_bytes()
}

///|
/// Encode an HTTP/3 WebTransport datagram (`Varint(session_id / 4) + payload`).
pub fn encode_datagram(session_id : UInt64, payload : BytesView) -> Bytes {
  let qsid = session_id / 4UL
  let buf = Buffer(capacity=8 + payload.length())
  if !write_varint_checked(buf, qsid) {
    abort("quarter_stream_id exceeds 62-bit QUIC varint")
  }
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
fn is_valid_wt_session_id(session_id : UInt64) -> Bool {
  // WebTransport session IDs are client-initiated bidirectional stream IDs (RFC 9000 §2.1).
  (session_id & 3UL) == 0UL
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
// Unified state transition & teardown helpers
// ---------------------------------------------------------------------------

///|
fn H3WebTransportServer::push_event(
  self : H3WebTransportServer,
  ev : WtEvent,
) -> Unit {
  if self.events.length() >= default_max_queue {
    self.fail_conn(h3_excessive_load, "event queue limit exceeded")
    return
  }
  self.events.push(ev)
}

///|
fn H3WebTransportServer::push_action(
  self : H3WebTransportServer,
  act : WtAction,
) -> Unit {
  if self.actions.length() >= default_max_queue &&
    !(act is CloseConnection(_, _)) {
    self.fail_conn(h3_excessive_load, "action queue limit exceeded")
    return
  }
  self.actions.push(act)
}

///|
fn H3WebTransportServer::fail_conn(
  self : H3WebTransportServer,
  code : UInt64,
  detail : String,
) -> Unit {
  if self.closed {
    return
  }
  self.closed = true
  self.events.push(ProtocolError(code, detail))
  self.actions.push(CloseConnection(code, detail))
}

///|
fn H3WebTransportServer::retire_stream(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Unit {
  self.stream_remove(sid)
  self.push_action(ReleaseStream(sid))
}

///|
fn H3WebTransportServer::reject_http_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  status : String,
  fin : Bool,
) -> Unit {
  let resp = @http3.response(status, [], b"")
  self.push_action(WriteStream(sid, resp, true))
  if fin {
    self.retire_stream(sid)
  } else {
    self.stream_set(sid, Ignored)
  }
}

///|
fn H3WebTransportServer::reset_bidi_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  code : UInt64,
  fin : Bool,
) -> Unit {
  self.push_action(ResetStream(sid, code))
  self.push_action(StopSending(sid, code))
  if fin {
    self.retire_stream(sid)
  } else {
    self.stream_set(sid, Ignored)
  }
}

///|
fn H3WebTransportServer::evict_early_entry(
  self : H3WebTransportServer,
  sid : UInt64,
  err_code : UInt64,
  force_retire : Bool,
) -> Unit {
  guard self.early_streams.get(sid) is Some(entry) else { return }
  self.early_total_bytes -= entry.total_bytes
  self.early_streams.remove(sid)
  self.push_action(StopSending(sid, err_code))
  if entry.is_bidi {
    self.push_action(ResetStream(sid, err_code))
  }
  if force_retire || entry.fin {
    self.retire_stream(sid)
  } else {
    self.stream_set(sid, Ignored)
  }
}

///|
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
    self.evict_early_entry(sid, wt_session_gone, true)
  }
  for item in self.collect_session_children(session_id) {
    let (sid, is_bidi) = item
    self.stream_remove(sid)
    self.push_action(StopSending(sid, wt_session_gone))
    if is_bidi {
      self.push_action(ResetStream(sid, wt_session_gone))
    }
    self.push_action(ReleaseStream(sid))
  }
}

///|
/// Unified active-session teardown used by peer CLOSE, peer FIN, reset, and capsule errors.
fn H3WebTransportServer::terminate_active_session(
  self : H3WebTransportServer,
  session_id : UInt64,
  code : UInt32,
  reason : String,
  send_fin~ : Bool = false,
  reset_code? : UInt64,
  keep_closed_after_capsule~ : Bool = false,
) -> Unit {
  self.active_sessions.remove(session_id)
  self.teardown_session_children(session_id)
  match reset_code {
    Some(rc) => {
      self.push_action(ResetStream(session_id, rc))
      self.push_action(StopSending(session_id, rc))
      self.retire_stream(session_id)
    }
    None => {
      if send_fin {
        self.push_action(WriteStream(session_id, b"", true))
      }
      if keep_closed_after_capsule {
        self.push_action(StopSending(session_id, wt_session_gone))
        self.stream_set(session_id, WtConnectClosedAfterCapsule)
      } else {
        self.retire_stream(session_id)
      }
    }
  }
  self.push_event(SessionClosed(session_id, code, reason))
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
fn H3WebTransportServer::dispatch_pending_connect(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Unit {
  guard self.pending_connects.get(sid) is Some(pc) else { return }
  if pc.emitted {
    return
  }
  // draft-17 §3.1: require peer SETTINGS_H3_DATAGRAM == 1 for WebTransport sessions.
  let dgram_ok = match self.peer_settings {
    Some(ps) => ps.h3_datagram
    None => false
  }
  if !dgram_ok {
    self.pending_connects.remove(sid)
    self.teardown_session_children(sid)
    self.reset_bidi_stream(sid, h3_message_error, pc.fin)
    return
  }
  if self.active_sessions.length().to_uint64() >= self.max_sessions {
    self.pending_connects.remove(sid)
    self.teardown_session_children(sid)
    // draft-17 §5.1: reset excess CONNECT streams with H3_REQUEST_REJECTED.
    self.reset_bidi_stream(sid, h3_request_rejected, pc.fin)
    return
  }
  // Origin verification (draft-17 §3.2 MUST).
  if (self.require_origin && pc.req.origin == "") ||
    (
      self.allowed_origins.length() > 0 &&
      pc.req.origin != "" &&
      !self.allowed_origins.contains(pc.req.origin)
    ) {
    self.pending_connects.remove(sid)
    self.teardown_session_children(sid)
    self.reject_http_stream(sid, "403", pc.fin)
    return
  }
  self.pending_connects[sid] = { ..pc, emitted: true, }
  self.push_event(SessionRequest(pc.req))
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
      for p in pairs {
        let (k, v) = p
        if k == setting_enable_connect_protocol {
          ecp = v == 1UL
        } else if k == setting_h3_datagram {
          dgram = v == 1UL
        } else if k == setting_wt_enabled {
          wt_en = v == 1UL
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

// ---------------------------------------------------------------------------
// Early stream buffering (bounded: 8 streams / 16 KiB / 1s)
// ---------------------------------------------------------------------------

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
    self.push_action(StopSending(sid, wt_buffered_stream_rejected))
    if is_bidi {
      self.push_action(ResetStream(sid, wt_buffered_stream_rejected))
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
    self.evict_early_entry(sid, wt_buffered_stream_rejected, fin)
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
pub fn H3WebTransportServer::expire_early_streams(
  self : H3WebTransportServer,
  now_ms : Int64,
  timeout_ms~ : Int64 = default_early_timeout_ms,
) -> Int32 {
  if self.closed {
    return 0
  }
  let expired : Array[UInt64] = []
  for sid, entry in self.early_streams {
    if now_ms - entry.created_ms >= timeout_ms {
      expired.push(sid)
    }
  }
  for sid in expired {
    self.evict_early_entry(sid, wt_buffered_stream_rejected, false)
  }
  expired.length()
}

// ---------------------------------------------------------------------------
// Stream classification & Extended CONNECT parsing
// ---------------------------------------------------------------------------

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
        self.stream_set(sid, Ignored)
        self.push_action(StopSending(sid, h3_frame_error))
      } else {
        self.stream_set(sid, PendingUniHeader(view.to_owned()))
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
    self.stream_set(sid, UniControl)
    self.feed_control_bytes(view[tlen:], fin)
  } else if stype == uni_type_push {
    self.fail_conn(
      h3_stream_creation_error, "client opened forbidden HTTP/3 push stream",
    )
  } else if stype == uni_type_qpack_encoder {
    if self.qpack_enc_seen {
      self.fail_conn(h3_stream_creation_error, "duplicate QPACK encoder stream")
      return
    }
    self.qpack_enc_seen = true
    self.stream_set(sid, UniQpackEncoder)
    self.feed_qpack_encoder_bytes(view[tlen:], fin)
  } else if stype == uni_type_qpack_decoder {
    if self.qpack_dec_seen {
      self.fail_conn(h3_stream_creation_error, "duplicate QPACK decoder stream")
      return
    }
    self.qpack_dec_seen = true
    self.stream_set(sid, UniQpackDecoder)
    if fin {
      self.fail_conn(
        h3_closed_critical_stream, "peer closed QPACK decoder stream",
      )
    }
  } else if stype == uni_type_webtransport {
    let (session_id, slen) = match @quic.decode(view[tlen:]) {
      Some(v) => v
      None => {
        if fin {
          self.retire_stream(sid)
        } else if view.length() > max_varint_pair_bytes {
          self.stream_set(sid, Ignored)
          self.push_action(StopSending(sid, h3_frame_error))
        } else {
          self.stream_set(sid, PendingUniHeader(view.to_owned()))
        }
        return
      }
    }
    if !is_valid_wt_session_id(session_id) {
      self.fail_conn(
        h3_id_error, "WebTransport uni stream references non-client-bidi session_id",
      )
      return
    }
    let rest = view[tlen + slen:]
    if self.active_sessions.contains(session_id) {
      self.push_event(UniStreamOpened(session_id, sid))
      if rest.length() > 0 || fin {
        self.push_event(ClientUniData(session_id, sid, rest, fin))
      }
      if fin {
        self.retire_stream(sid)
      } else {
        self.stream_set(sid, WtClientUni(session_id))
      }
    } else if self.buffer_early_stream(
        sid, session_id, false, rest, fin, now_ms,
      ) {
      self.stream_set(sid, EarlyBuffered)
    } else if fin {
      self.retire_stream(sid)
    } else {
      self.stream_set(sid, Ignored)
    }
  } else if fin {
    self.retire_stream(sid)
  } else {
    self.stream_set(sid, Ignored)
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
        self.reset_bidi_stream(sid, h3_frame_error, false)
      } else {
        self.stream_set(sid, PendingBidiHeader(view.to_owned()))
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
          self.reset_bidi_stream(sid, h3_frame_error, false)
        } else {
          self.stream_set(sid, PendingBidiHeader(view.to_owned()))
        }
        return
      }
    }
    if !is_valid_wt_session_id(session_id) {
      self.fail_conn(
        h3_id_error, "WebTransport bidi stream references non-client-bidi session_id",
      )
      return
    }
    let rest = view[vlen + slen:]
    if self.active_sessions.contains(session_id) {
      self.push_event(BidiStreamOpened(session_id, sid))
      if rest.length() > 0 || fin {
        self.push_event(ClientBidiData(session_id, sid, rest, fin))
      }
      if fin {
        self.retire_stream(sid)
      } else {
        self.stream_set(sid, WtClientBidi(session_id))
      }
    } else if self.buffer_early_stream(sid, session_id, true, rest, fin, now_ms) {
      self.stream_set(sid, EarlyBuffered)
    } else if fin {
      self.retire_stream(sid)
    } else {
      self.stream_set(sid, Ignored)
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
    if is_forbidden_on_request_stream(ftype) ||
      ftype == bidi_frame_webtransport_stream {
      self.fail_conn(
        h3_frame_unexpected,
        "forbidden frame 0x\{u64_to_hex(ftype)} on HTTP/3 request stream",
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
      self.reject_http_stream(sid, "431", fin)
      return
    }
    let total = hlen + flen.to_int()
    if cur.length() < total {
      break
    }
    let payload_view = cur[hlen:total]
    off += total

    if ftype == h3_frame_headers {
      let fields = @qpack.decode(payload_view.to_owned()) catch {
        e => {
          self.fail_conn(h3_qpack_decompression_failed, e.detail())
          return
        }
      }
      // Strict RFC 9114 §4.3 / RFC 9220 §3 pseudo-header & field-name validation.
      let mut meth : String? = None
      let mut scheme : String? = None
      let mut authority : String? = None
      let mut path : String? = None
      let mut protocol : String? = None
      let mut origin = ""
      let mut draft02 = false
      let mut saw_regular = false
      let regular : Array[@header.Header] = []
      for h in fields {
        let (name, value) = h.ascii()
        if name.length() == 0 || has_uppercase_ascii(name) {
          self.reset_bidi_stream(sid, h3_message_error, fin)
          return
        }
        if name.has_prefix(":") {
          if saw_regular {
            self.reset_bidi_stream(sid, h3_message_error, fin)
            return
          }
          match name {
            ":method" =>
              if meth is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                meth = Some(value)
              }
            ":scheme" =>
              if scheme is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                scheme = Some(value)
              }
            ":authority" =>
              if authority is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                authority = Some(value)
              }
            ":path" =>
              if path is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                path = Some(value)
              }
            ":protocol" =>
              if protocol is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                protocol = Some(value)
              }
            _ => {
              // Unknown pseudo-header is malformed per RFC 9114 §4.3.
              self.reset_bidi_stream(sid, h3_message_error, fin)
              return
            }
          }
        } else {
          saw_regular = true
          if name == "origin" {
            origin = value
          } else if name == "sec-webtransport-http3-draft02" {
            draft02 = true
          }
          regular.push(h)
        }
      }
      let m = match meth {
        Some(v) => v
        None => {
          self.reset_bidi_stream(sid, h3_message_error, fin)
          return
        }
      }
      // RFC 9220 §3: `:protocol` is ONLY permitted on CONNECT requests.
      if m != "CONNECT" && protocol is Some(_) {
        self.reset_bidi_stream(sid, h3_message_error, fin)
        return
      }
      let proto = protocol.unwrap_or("")
      if m == "CONNECT" &&
        (proto == "webtransport-h3" || proto == "webtransport") {
        let sc = scheme.unwrap_or("")
        let au = authority.unwrap_or("")
        let pa = path.unwrap_or("")
        if sc != "https" || au == "" || pa == "" {
          self.reject_http_stream(sid, "400", fin)
          return
        }
        if self.pending_connects.length() >= self.max_pending_connects {
          self.reset_bidi_stream(sid, h3_request_rejected, fin)
          return
        }
        let req : SessionRequest = {
          session_id: sid,
          protocol: proto,
          path: pa,
          authority: au,
          origin,
          draft02,
          headers: regular,
        }
        let rest = if off < n { view[off:].to_owned() } else { b"" }
        self.pending_connects[sid] = {
          req,
          rest_bytes: rest,
          fin,
          emitted: false,
        }
        self.stream_set(sid, WtConnectPending(sid))
        if self.control_got_settings {
          self.dispatch_pending_connect(sid)
        } else {
          // draft-17 §7.1: hold CONNECT until client SETTINGS arrive.
          self.awaiting_settings_order.push(sid)
        }
      } else {
        self.reject_http_stream(sid, "405", fin)
      }
      return
    }
    // Unknown / GREASE frame before HEADERS: skip zero-copy without `to_owned()`.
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
    self.reject_http_stream(sid, "431", false)
  } else {
    let already_head = self.stream_get(sid) is Some(HttpRequestHead(_))
    if !already_head && self.request_head_count >= self.max_request_heads {
      self.reset_bidi_stream(sid, h3_request_rejected, false)
      return
    }
    self.stream_set(sid, HttpRequestHead(rem.to_owned()))
  }
}

// ---------------------------------------------------------------------------
// Active CONNECT Capsule stream (RFC 9297 + draft-17 §6)
// ---------------------------------------------------------------------------

///|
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
        // draft-17 §6: any additional data after WT_CLOSE_SESSION MUST reset with H3_MESSAGE_ERROR!
        if cursor.length() > 0 &&
          self.stream_get(st.session_id) is Some(WtConnectClosedAfterCapsule) {
          self.reset_bidi_stream(st.session_id, h3_message_error, fin)
        }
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

    if st.hdr_buf.length() == 0 {
      if cursor.length() == 0 {
        break
      }
      match decode_varint_pair(cursor) {
        Some((ftype, flen, hlen)) => {
          cursor = cursor[hlen:]
          if is_forbidden_on_request_stream(ftype) ||
            ftype == bidi_frame_webtransport_stream {
            self.fail_conn(
              h3_frame_unexpected,
              "forbidden frame 0x\{u64_to_hex(ftype)} on WebTransport CONNECT stream",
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
          if is_forbidden_on_request_stream(ftype) ||
            ftype == bidi_frame_webtransport_stream {
            self.fail_conn(
              h3_frame_unexpected,
              "forbidden frame 0x\{u64_to_hex(ftype)} on WebTransport CONNECT stream",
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
    // draft-17 §6: clean CONNECT FIN closes our send side too and emits code=0, reason="".
    self.terminate_active_session(st.session_id, 0U, "", send_fin=true)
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
    self.terminate_active_session(
      st.session_id,
      0U,
      "capsule buffer exceeded",
      reset_code=h3_excessive_load,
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
      self.terminate_active_session(
        st.session_id,
        0U,
        "capsule too large",
        reset_code=h3_excessive_load,
      )
      return false
    }
    let total = hlen + clen.to_int()
    if view.length() < total {
      break
    }
    let payload = view[hlen:total]
    off += total

    if ctype == capsule_close_wt_session {
      if payload.length() < 4 {
        self.active_sessions.remove(st.session_id)
        self.teardown_session_children(st.session_id)
        self.retire_stream(st.session_id)
        self.fail_conn(
          h3_frame_error, "WT_CLOSE_SESSION capsule shorter than 4 bytes",
        )
        return false
      }
      let reason_raw = payload[4:]
      // draft-17 §6: reason > 1024B or invalid UTF-8 MUST reset CONNECT with H3_MESSAGE_ERROR.
      if reason_raw.length() > MAX_CLOSE_REASON_BYTES {
        self.terminate_active_session(
          st.session_id,
          0U,
          "close reason exceeds 1024 bytes",
          reset_code=h3_message_error,
        )
        return false
      }
      let msg = match utf8_decode_strict(reason_raw) {
        Some(s) => s
        None => {
          self.terminate_active_session(
            st.session_id,
            0U,
            "close reason invalid UTF-8",
            reset_code=h3_message_error,
          )
          return false
        }
      }
      let code = (payload[0].to_uint() << 24) |
        (payload[1].to_uint() << 16) |
        (payload[2].to_uint() << 8) |
        payload[3].to_uint()
      let trailing = off < n
      st.capsule_buf = b""
      if trailing {
        // draft-17 §6: extra bytes after WT_CLOSE_SESSION MUST reset with H3_MESSAGE_ERROR.
        self.terminate_active_session(
          st.session_id,
          code,
          msg,
          reset_code=h3_message_error,
        )
      } else {
        self.terminate_active_session(
          st.session_id,
          code,
          msg,
          send_fin=true,
          keep_closed_after_capsule=true,
        )
      }
      return false
    } else if ctype == capsule_drain_wt_session {
      if payload.length() != 0 {
        self.active_sessions.remove(st.session_id)
        self.teardown_session_children(st.session_id)
        self.retire_stream(st.session_id)
        self.fail_conn(
          h3_frame_error, "WT_DRAIN_SESSION capsule must have empty payload",
        )
        return false
      }
      self.push_event(SessionDraining(st.session_id))
    }
    // draft-17 §5.1: ignore unknown or flow-control capsules when flow control is not enabled.
  }
  if off > 0 {
    st.capsule_buf = st.capsule_buf[off:].to_owned()
  }
  true
}

// ---------------------------------------------------------------------------
// Public ingress & application control API
// ---------------------------------------------------------------------------

///|
/// Feed incoming QUIC stream data (`sid`, `data`, `fin`).
/// Hot established WebTransport streams resolve in O(1) via `fast_streams` with zero-copy `BytesView`.
pub fn H3WebTransportServer::on_stream_data(
  self : H3WebTransportServer,
  sid : UInt64,
  data : Bytes,
  fin : Bool,
  now_ms~ : Int64 = 0L,
) -> Unit {
  if self.closed {
    return
  }
  match self.stream_get(sid) {
    Some(WtClientUni(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.push_event(ClientUniData(session_id, sid, data[:], fin))
      }
      if fin {
        self.retire_stream(sid)
      }
    }
    Some(WtClientBidi(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.push_event(ClientBidiData(session_id, sid, data[:], fin))
      }
      if fin {
        self.retire_stream(sid)
      }
    }
    Some(WtServerBidi(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.push_event(ServerBidiData(session_id, sid, data[:], fin))
      }
      if fin {
        self.retire_stream(sid)
      }
    }
    Some(UniControl) => self.feed_control_bytes(data[:], fin)
    Some(UniQpackEncoder) => self.feed_qpack_encoder_bytes(data[:], fin)
    Some(UniQpackDecoder) =>
      if fin {
        self.fail_conn(
          h3_closed_critical_stream, "peer closed QPACK decoder critical stream",
        )
      }
    Some(WtConnectActive(st)) =>
      self.feed_connect_capsule_stream(st, data[:], fin)
    Some(WtConnectClosedAfterCapsule) =>
      if data.length() > 0 {
        self.reset_bidi_stream(sid, h3_message_error, fin)
      } else if fin {
        self.retire_stream(sid)
      }
    Some(WtConnectPending(session_id)) =>
      if self.pending_connects.get(session_id) is Some(pc) {
        let combined = concat_bytes(pc.rest_bytes, data[:])
        if combined.length() > max_capsule_bytes {
          ignore(self.reject_session(session_id, status="413"))
          return
        }
        self.pending_connects[session_id] = {
          ..pc,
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
pub fn H3WebTransportServer::register_server_bidi_stream(
  self : H3WebTransportServer,
  session_id : UInt64,
  sid : UInt64,
) -> Bool {
  if self.closed ||
    !self.active_sessions.contains(session_id) ||
    (sid & 3UL) != 1UL {
    return false
  }
  self.stream_set(sid, WtServerBidi(session_id))
  true
}

///|
pub fn H3WebTransportServer::on_stream_reset(
  self : H3WebTransportServer,
  sid : UInt64,
  error_code : UInt64,
) -> Unit {
  if self.closed {
    return
  }
  if self.early_streams.get(sid) is Some(entry) {
    self.early_total_bytes -= entry.total_bytes
    self.early_streams.remove(sid)
  }
  match self.stream_get(sid) {
    Some(UniControl) | Some(UniQpackEncoder) | Some(UniQpackDecoder) => {
      self.stream_remove(sid)
      self.fail_conn(
        h3_closed_critical_stream, "peer reset HTTP/3 critical stream",
      )
    }
    Some(WtConnectActive(st)) =>
      self.terminate_active_session(
        st.session_id,
        0U,
        "connect reset",
        send_fin=true,
      )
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
        self.push_event(StreamReset(session_id, sid, error_code))
      }
    }
    _ => self.retire_stream(sid)
  }
}

///|
/// Feed a received QUIC datagram carrying an HTTP/3 WebTransport datagram.
/// Requires peer `SETTINGS_H3_DATAGRAM == 1` (draft-17 §3.1).
pub fn H3WebTransportServer::on_datagram(
  self : H3WebTransportServer,
  raw : Bytes,
) -> Unit {
  if self.closed {
    return
  }
  let dgram_ok = match self.peer_settings {
    Some(ps) => ps.h3_datagram
    None => false
  }
  if !dgram_ok {
    return
  }
  guard @quic.decode(raw[:]) is Some((quarter_stream_id, consumed)) else {
    return
  }
  if quarter_stream_id > MAX_QUARTER_STREAM_ID {
    return
  }
  let session_id = quarter_stream_id * 4UL
  if self.active_sessions.contains(session_id) {
    self.push_event(Datagram(session_id, raw[consumed:]))
  }
}

///|
pub fn H3WebTransportServer::accept_session(
  self : H3WebTransportServer,
  session_id : UInt64,
  extra_headers~ : Array[@header.Header] = [],
) -> Bool {
  if self.closed {
    return false
  }
  guard self.pending_connects.get(session_id) is Some(pc) else { return false }
  if !pc.emitted {
    return false
  }
  if self.active_sessions.length().to_uint64() >= self.max_sessions {
    self.pending_connects.remove(session_id)
    self.teardown_session_children(session_id)
    self.reset_bidi_stream(session_id, h3_request_rejected, pc.fin)
    return false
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
  self.push_action(WriteStream(session_id, resp, false))
  self.active_sessions[session_id] = true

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
        self.push_event(BidiStreamOpened(session_id, sid))
      } else {
        self.push_event(UniStreamOpened(session_id, sid))
      }
      let mut emitted = false
      let last_idx = entry.chunks.length() - 1
      for i = 0; i < entry.chunks.length(); i = i + 1 {
        let is_fin = entry.fin && i == last_idx
        let chunk_view = entry.chunks[i][:]
        if entry.is_bidi {
          self.push_event(ClientBidiData(session_id, sid, chunk_view, is_fin))
        } else {
          self.push_event(ClientUniData(session_id, sid, chunk_view, is_fin))
        }
        emitted = true
      }
      if entry.fin && !emitted {
        if entry.is_bidi {
          self.push_event(ClientBidiData(session_id, sid, b""[:], true))
        } else {
          self.push_event(ClientUniData(session_id, sid, b""[:], true))
        }
      }
      if entry.fin {
        self.retire_stream(sid)
      } else if entry.is_bidi {
        self.stream_set(sid, WtClientBidi(session_id))
      } else {
        self.stream_set(sid, WtClientUni(session_id))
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
  self.stream_set(session_id, WtConnectActive(st))
  if pc.rest_bytes.length() > 0 || pc.fin {
    self.feed_connect_capsule_stream(st, pc.rest_bytes[:], pc.fin)
  }
  true
}

///|
pub fn H3WebTransportServer::reject_session(
  self : H3WebTransportServer,
  session_id : UInt64,
  status~ : String = "403",
) -> Bool {
  if self.closed {
    return false
  }
  guard self.pending_connects.get(session_id) is Some(pc) else { return false }
  self.pending_connects.remove(session_id)
  self.reject_http_stream(session_id, status, pc.fin)
  self.teardown_session_children(session_id)
  true
}

///|
pub fn H3WebTransportServer::close_session(
  self : H3WebTransportServer,
  session_id : UInt64,
  error_code~ : UInt32 = 0U,
  reason~ : String = "",
) -> Bool {
  if self.closed {
    return false
  }
  guard self.active_sessions.contains(session_id) else { return false }
  self.active_sessions.remove(session_id)
  self.teardown_session_children(session_id)
  self.stream_set(session_id, Ignored)
  let frame = encode_close_capsule_frame(error_code, reason)
  self.push_action(WriteStream(session_id, frame, true))
  self.push_action(StopSending(session_id, wt_session_gone))
  true
}

///|
pub fn H3WebTransportServer::drain_session(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Bool {
  if self.closed {
    return false
  }
  guard self.active_sessions.contains(session_id) else { return false }
  let frame = encode_drain_capsule_frame()
  self.push_action(WriteStream(session_id, frame, false))
  true
}
