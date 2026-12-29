///|
/// Sans-I/O MOQT session state machine for `draft-ietf-moq-transport-23`.
///
/// Streams (§6.3, §6.4):
/// - one unidirectional control stream per endpoint, starting with `SETUP`, then only `GOAWAY`;
/// - one bidirectional request stream per request, starting with one of seven request types;
/// - unidirectional data streams (`SUBGROUP_HEADER`, `FETCH_HEADER`, padding) and datagrams.
///
/// The driver feeds bytes in and drains `take_events()` / `take_actions()` after every call.
/// Both queues are bounded; overflow closes the session with `INTERNAL_ERROR`.
///
/// Memory bounds per session (local policy, configurable in `MoqtSession::new`):
/// - data stream readers: `max_data_streams * object_header_limit(max_object_properties)`;
/// - request stream reassembly: `max_request_buffer_bytes` in total (the offending stream is
///   reset with `EXCESSIVE_LOAD` beyond it), plus one control message on the control stream.

///|
#derive(Eq, Debug)
pub(all) enum Role {
  Client
  Server
}

///|
#derive(Eq, Debug)
pub(all) enum Transport {
  WebTransport
  NativeQuic
}

///|
#derive(Eq, Debug)
pub(all) enum SessionState {
  AwaitingSetup
  Established
  Closed(UInt64)
}

///|
#derive(Eq, Debug)
pub(all) enum SessionEvent {
  /// Peer `SETUP` received and accepted.
  SetupComplete(Array[@wire.KeyValuePair])
  /// `GOAWAY` received on the control stream.
  GoawayReceived(new_session_uri~ : Bytes, timeout_ms~ : UInt64)
  /// First message of a peer request stream (Request ID already validated).
  RequestReceived(stream_id~ : UInt64, msg~ : @wire.ControlMsg)
  /// `REQUEST_UPDATE` from the peer; answer with `respond_ok` / `respond_error`.
  RequestUpdateReceived(
    stream_id~ : UInt64,
    request_id~ : UInt64,
    params~ : Array[@wire.MessageParam],
  )
  /// `SUBSCRIBE_OK`, `REQUEST_OK` or `REQUEST_ERROR` answering a local request or update.
  ResponseReceived(stream_id~ : UInt64, msg~ : @wire.ControlMsg)
  /// Other request-stream messages: `PUBLISH_DONE`, `PUBLISH_STATE_NOTIFY`, `NAMESPACE`,
  /// `NAMESPACE_DONE`, `PUBLISH_SKIPPED`, `GOAWAY`.
  StreamMessage(stream_id~ : UInt64, msg~ : @wire.ControlMsg)
  /// Request stream state released. `complete` is false for rejected, failed or reset requests.
  RequestClosed(stream_id~ : UInt64, complete~ : Bool)
  /// Subgroup header decoded on an incoming data stream (§11.3.1).
  SubgroupHeaderReceived(stream_id~ : UInt64, hdr~ : @wire.SubgroupHeader)
  /// Subgroup stream ended with FIN. `end_of_group` repeats the header bit: when true,
  /// `last_object_id` is the last Object of the Group (§11.3.1).
  SubgroupFinished(
    stream_id~ : UInt64,
    track_alias~ : UInt64,
    group_id~ : UInt64,
    subgroup_id~ : UInt64,
    last_object_id~ : UInt64?,
    end_of_group~ : Bool,
  )
  /// Subgroup stream aborted by peer `RESET_STREAM` (§11.3.2).
  SubgroupReset(
    stream_id~ : UInt64,
    track_alias~ : UInt64,
    group_id~ : UInt64,
    subgroup_id~ : UInt64,
    code~ : UInt64,
  )
  /// Fetch stream ended with FIN.
  FetchFinished(stream_id~ : UInt64, request_id~ : UInt64)
  /// A FETCH data stream was reset independently of its request stream.
  FetchReset(stream_id~ : UInt64, request_id~ : UInt64, code~ : UInt64)
}

///|
#derive(Eq, Debug)
pub(all) enum SessionAction {
  /// Append to the local control stream.
  WriteControl(Bytes)
  /// Write to a bidirectional stream; `true` sends FIN after the bytes.
  WriteStream(UInt64, Bytes, Bool)
  ResetStream(UInt64, UInt64)
  StopSending(UInt64, UInt64)
  /// The session holds no more state for this stream.
  ReleaseStream(UInt64)
  CloseSession(UInt64, String)
}

///|
priv enum UniLane {
  PendingHeader(Bytes)
  SubgroupData(@wire.SubgroupReader)
  FetchData(@wire.FetchReader)
  Discard
}

///|
priv struct UniSlot {
  sid : UInt64
  mut lane : UniLane
}

///|
priv struct RxAlias {
  track : @wire.FullTrackName
  mut refs : Int32
}

///|
priv struct TxAlias {
  track : @wire.FullTrackName
  mut refs : Int32
}

///|
priv struct ReqLane {
  sid : UInt64
  reader : @wire.ControlReader
  local_initiated : Bool
  /// Request message type; 0 until the first message of a peer stream arrives.
  mut kind : UInt64
  mut track : @wire.FullTrackName?
  /// Initial response sent (peer lane) or received (local lane).
  mut responded : Bool
  /// Initial response was `REQUEST_ERROR`.
  mut failed : Bool
  mut updates_sent : Int32
  mut updates_recv : Int32
  mut goaway_seen : Bool
  mut publish_done_seen : Bool
  mut local_fin : Bool
  mut peer_fin : Bool
  mut aborted : Bool
  mut complete : Bool
  mut rx_alias : UInt64?
  mut tx_alias : UInt64?
  fetch_ids : Array[UInt64]
  mut fill_descending : Bool
  mut last_auth_tokens : Array[(UInt64, Bytes)]
  mut buffered : Int32
}

///|
/// Sliding window of seen peer Request IDs (index = id >> 1) for duplicate detection (§6.4.2.1)
/// without unbounded state. IDs below `base` count as seen.
priv struct IdWindow {
  mut bits : FixedArray[UInt64]
  mut base : UInt64
}

///|
let id_window_bits : UInt64 = 8192UL

///|
let id_window_words : Int32 = 128

///|
fn IdWindow::new() -> IdWindow {
  { bits: [], base: 0UL, }
}

///|
fn IdWindow::has(self : IdWindow, idx : UInt64) -> Bool {
  let i = (idx & (id_window_bits - 1UL)).to_int()
  (self.bits[i >> 6] & (1UL << (i & 63))) != 0UL
}

///|
fn IdWindow::set(self : IdWindow, idx : UInt64, on : Bool) -> Unit {
  let i = (idx & (id_window_bits - 1UL)).to_int()
  let m = 1UL << (i & 63)
  if on {
    self.bits[i >> 6] = self.bits[i >> 6] | m
  } else {
    self.bits[i >> 6] = self.bits[i >> 6] & m.lnot()
  }
}

///|
/// Record `idx`; returns false when it was already seen.
fn IdWindow::mark(self : IdWindow, idx : UInt64) -> Bool {
  if idx < self.base {
    return false
  }
  // Sequential requests need only a high-water mark. Once we encounter a
  // gap, keep the full window for duplicates and out-of-order deliveries.
  if self.bits.length() == 0 {
    if idx == self.base {
      self.base += 1UL
      return true
    }
    self.bits = FixedArray::make(id_window_words, 0UL)
  }
  if idx - self.base >= id_window_bits {
    let new_base = idx - id_window_bits + 1UL
    let span = new_base - self.base
    if span >= id_window_bits {
      for w = 0; w < id_window_words; w = w + 1 {
        self.bits[w] = 0UL
      }
    } else {
      let mut j = self.base
      while j < new_base {
        self.set(j, false)
        j += 1UL
      }
    }
    self.base = new_base
  }
  if self.has(idx) {
    return false
  }
  self.set(idx, true)
  while self.has(self.base) {
    self.set(self.base, false)
    self.base += 1UL
  }
  true
}

///|
let fast_uni_slots : Int32 = 256

///|
let max_pending_header_bytes : Int32 = 64

///|
pub struct MoqtSession {
  role : Role
  transport : Transport
  priv mut state : SessionState
  priv max_data_streams : Int32
  priv max_request_streams : Int32
  priv max_request_buffer_bytes : Int32
  priv max_object_properties : Int32
  priv max_request_updates : UInt64
  priv max_auth_token_cache_size : UInt64
  priv max_filter_ranges : UInt64
  priv max_pending : Int32
  priv implementation : Bytes
  priv reject_after_goaway : Bool
  priv buffer_before_setup : Bool
  priv pre_setup_bidi : Array[(UInt64, Bytes, Bool)]
  priv mut pre_setup_bytes : Int32
  // control streams
  priv mut peer_control_sid : UInt64?
  priv peer_control : @wire.ControlReader
  priv mut peer_goaway : Bool
  priv mut local_goaway : Bool
  priv mut goaway_deadline_ms : UInt64?
  priv mut peer_max_request_updates : UInt64
  priv mut peer_max_auth_token_cache_size : UInt64
  priv mut peer_max_filter_ranges : UInt64
  priv mut peer_max_control_bytes : Int32
  priv auth_token_cache : Map[UInt64, (UInt64, Bytes)]
  priv mut auth_token_cache_bytes : UInt64
  priv session_auth_tokens : Array[(UInt64, Bytes)]
  // request ids
  priv mut next_request_id : UInt64
  priv peer_ids : IdWindow
  // streams
  priv mut fast_uni : FixedArray[UniSlot?]
  priv overflow_uni : Map[UInt64, UniSlot]
  priv mut discard_ring : FixedArray[UInt64?]
  priv mut discard_pos : Int32
  priv mut uni_count : Int32
  priv mut data_count : Int32
  priv lanes : Map[UInt64, ReqLane]
  priv mut request_buffered : Int32
  // tracks
  priv rx_aliases : Map[UInt64, RxAlias]
  priv tx_aliases : Map[UInt64, TxAlias]
  priv fetch_targets : Map[UInt64, Bool]
  // Successful FETCH requests awaiting their independent data stream.
  priv late_fetch_targets : Map[UInt64, Bool]
  priv mut dg_cache_alias : UInt64
  priv mut dg_cache_valid : Bool
  priv mut dropped_datagrams : UInt64
  priv mut dropped_streams : UInt64
  priv mut events : Array[SessionEvent]
  priv mut actions : Array[SessionAction]
}

///|
/// Create a session.
/// - `max_data_streams`: concurrent data streams decoded; extra streams get `STOP_SENDING`.
/// - `max_request_streams`: concurrent request streams; extra streams are reset. The driver's
///   QUIC `MAX_STREAMS` credit must not exceed twice this value for each direction.
/// - `max_request_updates`: value advertised in `MAX_REQUEST_UPDATES` (0 = unlimited).
pub fn MoqtSession::new(
  role : Role,
  transport~ : Transport = WebTransport,
  max_data_streams~ : Int32 = 64,
  max_request_streams~ : Int32 = 64,
  max_request_buffer_bytes~ : Int32 = 262_144,
  max_object_properties~ : Int32 = @wire.default_max_object_properties,
  max_request_updates~ : UInt64 = 8UL,
  max_auth_token_cache_size~ : UInt64 = 4_096UL,
  max_filter_ranges~ : UInt64 = 16UL,
  max_pending~ : Int32 = 4_096,
  implementation~ : Bytes = b"LunaCast/0.2.14",
  reject_after_goaway~ : Bool = true,
  buffer_before_setup~ : Bool = true,
) -> MoqtSession {
  {
    role,
    transport,
    state: AwaitingSetup,
    max_data_streams,
    max_request_streams,
    max_request_buffer_bytes,
    max_object_properties,
    max_request_updates,
    max_auth_token_cache_size,
    max_filter_ranges,
    max_pending,
    implementation,
    reject_after_goaway,
    buffer_before_setup,
    pre_setup_bidi: [],
    pre_setup_bytes: 0,
    peer_control_sid: None,
    peer_control: @wire.ControlReader::new(),
    peer_goaway: false,
    local_goaway: false,
    goaway_deadline_ms: None,
    peer_max_request_updates: 0UL,
    peer_max_auth_token_cache_size: 0UL,
    peer_max_filter_ranges: 0UL,
    peer_max_control_bytes: @wire.default_max_control_message_bytes,
    auth_token_cache: Map([]),
    auth_token_cache_bytes: 0UL,
    session_auth_tokens: [],
    next_request_id: match role {
      Client => 0UL
      Server => 1UL
    },
    peer_ids: IdWindow::new(),
    fast_uni: [],
    overflow_uni: Map([]),
    discard_ring: [],
    discard_pos: 0,
    uni_count: 0,
    data_count: 0,
    lanes: Map([]),
    request_buffered: 0,
    rx_aliases: Map([]),
    tx_aliases: Map([]),
    fetch_targets: Map([]),
    late_fetch_targets: Map([]),
    dg_cache_alias: 0UL,
    dg_cache_valid: false,
    dropped_datagrams: 0UL,
    dropped_streams: 0UL,
    events: [],
    actions: [],
  }
}

///|
pub fn MoqtSession::state(self : MoqtSession) -> SessionState {
  self.state
}

///|
pub fn MoqtSession::peer_goaway_received(self : MoqtSession) -> Bool {
  self.peer_goaway
}

///|
pub fn MoqtSession::peer_max_filter_ranges(self : MoqtSession) -> UInt64 {
  self.peer_max_filter_ranges
}

///|
pub fn MoqtSession::next_request_id(self : MoqtSession) -> UInt64 {
  self.next_request_id
}

///|
pub fn MoqtSession::has_rx_track_alias(
  self : MoqtSession,
  track_alias : UInt64,
) -> Bool {
  self.rx_aliases.contains(track_alias)
}

///|
pub fn MoqtSession::has_tx_track_alias(
  self : MoqtSession,
  track_alias : UInt64,
) -> Bool {
  self.tx_aliases.contains(track_alias)
}

///|
pub fn MoqtSession::rx_track_for_alias(
  self : MoqtSession,
  track_alias : UInt64,
) -> @wire.FullTrackName? {
  match self.rx_aliases.get(track_alias) {
    Some(e) => Some(e.track)
    None => None
  }
}

///|
pub fn MoqtSession::open_request_streams(self : MoqtSession) -> Int32 {
  self.lanes.length()
}

///|
pub fn MoqtSession::active_data_streams(self : MoqtSession) -> Int32 {
  self.data_count
}

///|
/// Total bytes held by request stream reassembly buffers.
pub fn MoqtSession::request_buffered_bytes(self : MoqtSession) -> Int32 {
  self.request_buffered
}

///|
pub fn MoqtSession::dropped_datagrams(self : MoqtSession) -> UInt64 {
  self.dropped_datagrams
}

///|
pub fn MoqtSession::dropped_streams(self : MoqtSession) -> UInt64 {
  self.dropped_streams
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

///|
fn MoqtSession::drop_pre_setup_stream(self : MoqtSession, sid : UInt64) -> Unit {
  if self.pre_setup_bidi.is_empty() {
    return
  }
  let mut i = 0
  while i < self.pre_setup_bidi.length() {
    if self.pre_setup_bidi[i].0 == sid {
      self.pre_setup_bytes -= self.pre_setup_bidi[i].1.length()
      ignore(self.pre_setup_bidi.remove(i))
    } else {
      i += 1
    }
  }
  if self.pre_setup_bytes < 0 {
    self.pre_setup_bytes = 0
  }
}

///|
fn MoqtSession::distinct_pre_setup_streams(
  self : MoqtSession,
  candidate_sid : UInt64,
) -> (Int32, Bool) {
  let seen : Array[UInt64] = []
  let mut has_cand = false
  for item in self.pre_setup_bidi {
    let s = item.0
    if s == candidate_sid {
      has_cand = true
    }
    let mut dup = false
    for x in seen {
      if x == s {
        dup = true
        break
      }
    }
    if !dup {
      seen.push(s)
    }
  }
  (seen.length(), has_cand)
}

///|
fn MoqtSession::fail(self : MoqtSession, code : UInt64, why : String) -> Unit {
  if self.state is Closed(_) {
    return
  }
  self.pre_setup_bidi.clear()
  self.pre_setup_bytes = 0
  self.state = Closed(code)
  self.actions.push(CloseSession(code, why))
}

///|
/// Queue an event. Overflow means the driver stopped draining: the session closes.
fn MoqtSession::emit(self : MoqtSession, ev : SessionEvent) -> Unit {
  if self.state is Closed(_) {
    return
  }
  if self.events.length() >= self.max_pending {
    self.fail(@wire.err_internal_error, "event queue overflow")
    return
  }
  self.events.push(ev)
}

///|
fn MoqtSession::act(self : MoqtSession, a : SessionAction) -> Unit {
  if self.state is Closed(_) {
    return
  }
  if self.actions.length() >= self.max_pending {
    self.fail(@wire.err_internal_error, "action queue overflow")
    return
  }
  self.actions.push(a)
}

///|
fn is_uni(sid : UInt64) -> Bool {
  (sid & 2UL) != 0UL
}

///|
fn MoqtSession::peer_initiated(self : MoqtSession, sid : UInt64) -> Bool {
  let client_initiated = (sid & 1UL) == 0UL
  match self.role {
    Client => !client_initiated
    Server => client_initiated
  }
}

///|
fn MoqtSession::encode(
  self : MoqtSession,
  msg : @wire.ControlMsg,
) -> Bytes raise @wire.WireError {
  @wire.encode_control_msg(msg, max_body=self.peer_max_control_bytes)
}

///|
fn is_request_type(t : UInt64) -> Bool {
  t == @wire.msg_subscribe ||
  t == @wire.msg_publish ||
  t == @wire.msg_fetch ||
  t == @wire.msg_track_status ||
  t == @wire.msg_publish_namespace ||
  t == @wire.msg_subscribe_namespace ||
  t == @wire.msg_subscribe_tracks
}

///|
fn group_order_descending(params : Array[@wire.MessageParam]) -> Bool {
  @wire.find_param(params, @wire.param_group_order) is Some(U8(b'\x02'))
}

///|
/// Group order for the fill fetch stream requested by `FILL_PARAMETERS`, if present.
fn ReqLane::fill_order(
  self : ReqLane,
  params : Array[@wire.MessageParam],
) -> Bool? {
  match @wire.find_param(params, @wire.param_fill_parameters) {
    Some(Nested(inner)) =>
      match @wire.find_param(inner, @wire.param_group_order) {
        Some(U8(order)) => Some(order == b'\x02')
        _ => Some(self.fill_descending)
      }
    _ => None
  }
}

// ---------------------------------------------------------------------------
// Unidirectional stream table
// ---------------------------------------------------------------------------

///|
fn MoqtSession::is_discard_uni(self : MoqtSession, sid : UInt64) -> Bool {
  for i = 0; i < self.discard_ring.length(); i = i + 1 {
    if self.discard_ring[i] == Some(sid) {
      return true
    }
  }
  false
}

///|
fn MoqtSession::mark_discard_uni(self : MoqtSession, sid : UInt64) -> Unit {
  if self.is_discard_uni(sid) {
    return
  }
  self.uni_remove(sid)
  if self.discard_ring.length() == 0 {
    self.discard_ring = FixedArray::make(fast_uni_slots, None)
  }
  self.discard_ring[self.discard_pos] = Some(sid)
  self.discard_pos = (self.discard_pos + 1) & (fast_uni_slots - 1)
}

///|
fn MoqtSession::clear_discard_uni(self : MoqtSession, sid : UInt64) -> Unit {
  for i = 0; i < self.discard_ring.length(); i = i + 1 {
    if self.discard_ring[i] == Some(sid) {
      self.discard_ring[i] = None
    }
  }
}

///|
fn MoqtSession::uni_get(self : MoqtSession, sid : UInt64) -> UniSlot? {
  // A subscriber may only send control messages. A discarded stream can
  // still precede the first live inbound media stream.
  if self.fast_uni.length() == 0 {
    return if self.is_discard_uni(sid) {
      Some({ sid, lane: Discard, })
    } else {
      None
    }
  }
  let i = ((sid >> 2) & (fast_uni_slots - 1).to_uint64()).to_int()
  match self.fast_uni[i] {
    Some(s) if s.sid == sid => Some(s)
    _ =>
      match self.overflow_uni.get(sid) {
        Some(s) => Some(s)
        None =>
          if self.is_discard_uni(sid) {
            Some({ sid, lane: Discard, })
          } else {
            None
          }
      }
  }
}

///|
fn MoqtSession::uni_put(
  self : MoqtSession,
  sid : UInt64,
  lane : UniLane,
) -> Unit raise @wire.WireError {
  if lane is Discard {
    self.mark_discard_uni(sid)
    return
  }
  self.clear_discard_uni(sid)
  match self.uni_get(sid) {
    Some(s) => {
      s.lane = lane
      return
    }
    None => ()
  }
  // Data and pending-header lanes are bounded by the driver's QUIC MAX_STREAMS credit.
  if self.uni_count >= self.max_data_streams * 4 + 16 {
    raise @wire.WireError(
      @wire.err_internal_error, "unidirectional stream table full",
    )
  }
  if self.fast_uni.length() == 0 {
    self.fast_uni = FixedArray::make(fast_uni_slots, None)
  }
  let slot : UniSlot = { sid, lane, }
  let i = ((sid >> 2) & (fast_uni_slots - 1).to_uint64()).to_int()
  if self.fast_uni[i] is None {
    self.overflow_uni.remove(sid)
    self.fast_uni[i] = Some(slot)
  } else {
    self.overflow_uni[sid] = slot
  }
  self.uni_count += 1
}

///|
fn MoqtSession::uni_remove(self : MoqtSession, sid : UInt64) -> Unit {
  self.clear_discard_uni(sid)
  if self.fast_uni.length() == 0 {
    return
  }
  let i = ((sid >> 2) & (fast_uni_slots - 1).to_uint64()).to_int()
  match self.fast_uni[i] {
    Some(s) if s.sid == sid => {
      if s.lane is (SubgroupData(_) | FetchData(_)) {
        self.data_count -= 1
      }
      self.fast_uni[i] = None
      self.uni_count -= 1
    }
    _ => ()
  }
  if self.overflow_uni.get(sid) is Some(s) {
    if s.lane is (SubgroupData(_) | FetchData(_)) {
      self.data_count -= 1
    }
    self.overflow_uni.remove(sid)
    self.uni_count -= 1
  }
}

// ---------------------------------------------------------------------------
// SETUP and control stream (§6.3, §9.1, §9.2)
// ---------------------------------------------------------------------------
