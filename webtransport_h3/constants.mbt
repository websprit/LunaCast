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
pub let capsule_wt_max_data : UInt64 = 0x190B4D3DUL

///|
pub let capsule_wt_max_stream_data_forbidden : UInt64 = 0x190B4D3EUL

///|
pub let capsule_wt_max_streams_bidi : UInt64 = 0x190B4D3FUL

///|
pub let capsule_wt_max_streams_uni : UInt64 = 0x190B4D40UL

///|
pub let capsule_wt_data_blocked : UInt64 = 0x190B4D41UL

///|
pub let capsule_wt_stream_data_blocked_forbidden : UInt64 = 0x190B4D42UL

///|
pub let capsule_wt_streams_blocked_bidi : UInt64 = 0x190B4D43UL

///|
pub let capsule_wt_streams_blocked_uni : UInt64 = 0x190B4D44UL

///|
let default_wt_initial_max_data : UInt64 = 1_048_576UL

///|
let default_wt_initial_max_streams_uni : UInt64 = 128UL

///|
let default_wt_initial_max_streams_bidi : UInt64 = 128UL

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
const MAX_WT_STREAMS : UInt64 = 0x1000_0000_0000_0000UL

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
  SessionMaxData(UInt64, UInt64)
  SessionMaxStreams(UInt64, Bool, UInt64)
  SessionFlowBlocked(UInt64, UInt64, UInt64)
  Http3Goaway(UInt64)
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
  mut capsule_skip_remaining : UInt64
  mut capsule_buf : Bytes
  mut peer_max_data : UInt64
  mut peer_max_streams_bidi : UInt64
  mut peer_max_streams_uni : UInt64
  mut local_rx_data_consumed : UInt64
  mut local_max_data_sent : UInt64
  mut local_closed_uni_streams : UInt64
  mut local_max_streams_uni_sent : UInt64
  mut local_closed_bidi_streams : UInt64
  mut local_max_streams_bidi_sent : UInt64
}

///|
priv struct PendingConnect {
  req : SessionRequest
  has_origin : Bool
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
  WtBidiReadClosed(UInt64)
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
  priv mut peer_wt_flow_control : Bool
  priv mut control_seen : Bool
  priv mut control_buf : Bytes
  priv mut control_got_settings : Bool
  priv mut peer_goaway_id : UInt64?
  priv mut qpack_enc_seen : Bool
  priv mut qpack_dec_seen : Bool
  priv fast_streams : FixedArray[FastStreamSlot?]
  priv overflow_streams : Map[UInt64, StreamState]
  priv ignored_streams : Map[UInt64, Bool]
  priv closed_sessions : Map[UInt64, Bool]
  priv mut request_head_count : Int32
  priv pending_connects : Map[UInt64, PendingConnect]
  priv awaiting_settings_order : Array[UInt64]
  priv active_sessions : Map[UInt64, Bool]
  priv early_streams : Map[UInt64, BufferedEarlyStream]
  priv mut early_total_bytes : Int32
  priv mut events : Array[WtEvent]
  priv mut actions : Array[WtAction]
}
