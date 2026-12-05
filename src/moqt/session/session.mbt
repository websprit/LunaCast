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
  /// Fetch stream ended with FIN.
  FetchFinished(stream_id~ : UInt64, request_id~ : UInt64)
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
  mut buffered : Int32
}

///|
/// Sliding window of seen peer Request IDs (index = id >> 1) for duplicate detection (§6.4.2.1)
/// without unbounded state. IDs below `base` count as seen.
priv struct IdWindow {
  bits : FixedArray[UInt64]
  mut base : UInt64
}

///|
let id_window_bits : UInt64 = 1024UL

///|
fn IdWindow::new() -> IdWindow {
  { bits: FixedArray::make(16, 0UL), base: 0UL, }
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
  if idx - self.base >= id_window_bits {
    let new_base = idx - id_window_bits + 1UL
    let span = new_base - self.base
    if span >= id_window_bits {
      for w = 0; w < 16; w = w + 1 {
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
  priv mut peer_max_control_bytes : Int32
  // request ids
  priv mut next_request_id : UInt64
  priv peer_ids : IdWindow
  // streams
  priv fast_uni : FixedArray[UniSlot?]
  priv overflow_uni : Map[UInt64, UniSlot]
  priv mut uni_count : Int32
  priv mut data_count : Int32
  priv lanes : Map[UInt64, ReqLane]
  priv mut request_buffered : Int32
  // tracks
  priv rx_aliases : Map[UInt64, RxAlias]
  priv tx_aliases : Map[UInt64, @wire.FullTrackName]
  priv fetch_targets : Map[UInt64, Bool]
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
  max_pending~ : Int32 = 4_096,
  implementation~ : Bytes = b"LunaCast/0.1.0",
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
    peer_max_control_bytes: @wire.default_max_control_message_bytes,
    next_request_id: match role {
      Client => 0UL
      Server => 1UL
    },
    peer_ids: IdWindow::new(),
    fast_uni: FixedArray::make(fast_uni_slots, None),
    overflow_uni: Map([]),
    uni_count: 0,
    data_count: 0,
    lanes: Map([]),
    request_buffered: 0,
    rx_aliases: Map([]),
    tx_aliases: Map([]),
    fetch_targets: Map([]),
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

///|
pub fn MoqtSession::take_events(self : MoqtSession) -> Array[SessionEvent] {
  if self.events.length() == 0 {
    return []
  }
  let out = self.events
  self.events = []
  out
}

///|
pub fn MoqtSession::take_actions(self : MoqtSession) -> Array[SessionAction] {
  if self.actions.length() == 0 {
    return []
  }
  let out = self.actions
  self.actions = []
  out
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
fn fill_order(params : Array[@wire.MessageParam]) -> Bool? {
  match @wire.find_param(params, @wire.param_fill_parameters) {
    Some(Nested(inner)) => Some(group_order_descending(inner))
    _ => None
  }
}

// ---------------------------------------------------------------------------
// Unidirectional stream table
// ---------------------------------------------------------------------------

///|
fn MoqtSession::uni_get(self : MoqtSession, sid : UInt64) -> UniSlot? {
  let i = ((sid >> 2) & (fast_uni_slots - 1).to_uint64()).to_int()
  match self.fast_uni[i] {
    Some(s) if s.sid == sid => Some(s)
    _ => self.overflow_uni.get(sid)
  }
}

///|
fn MoqtSession::uni_put(
  self : MoqtSession,
  sid : UInt64,
  lane : UniLane,
) -> Unit raise @wire.WireError {
  match self.uni_get(sid) {
    Some(s) => {
      s.lane = lane
      return
    }
    None => ()
  }
  // Data and discard lanes are bounded by the driver's QUIC MAX_STREAMS credit.
  if self.uni_count >= self.max_data_streams * 4 + 16 {
    raise @wire.WireError(
      @wire.err_internal_error, "unidirectional stream table full",
    )
  }
  let slot : UniSlot = { sid, lane, }
  let i = ((sid >> 2) & (fast_uni_slots - 1).to_uint64()).to_int()
  if self.fast_uni[i] is None {
    self.fast_uni[i] = Some(slot)
  } else {
    self.overflow_uni[sid] = slot
  }
  self.uni_count += 1
}

///|
fn MoqtSession::uni_remove(self : MoqtSession, sid : UInt64) -> Unit {
  let i = ((sid >> 2) & (fast_uni_slots - 1).to_uint64()).to_int()
  match self.fast_uni[i] {
    Some(s) if s.sid == sid => {
      if s.lane is (SubgroupData(_) | FetchData(_)) {
        self.data_count -= 1
      }
      self.fast_uni[i] = None
      self.uni_count -= 1
    }
    _ =>
      match self.overflow_uni.get(sid) {
        Some(s) => {
          if s.lane is (SubgroupData(_) | FetchData(_)) {
            self.data_count -= 1
          }
          self.overflow_uni.remove(sid)
          self.uni_count -= 1
        }
        None => ()
      }
  }
}

// ---------------------------------------------------------------------------
// SETUP and control stream (§6.3, §9.1, §9.2)
// ---------------------------------------------------------------------------

///|
/// Build the local `SETUP` message for the start of the local control stream.
/// `extra_options` may carry `PATH` / `AUTHORITY` (client on native QUIC only) or extensions.
pub fn MoqtSession::build_setup(
  self : MoqtSession,
  extra_options~ : Array[@wire.KeyValuePair] = [],
) -> Bytes raise @wire.WireError {
  let opts : Array[@wire.KeyValuePair] = []
  if self.implementation.length() > 0 {
    opts.push(
      BytesPair(@wire.setup_opt_moqt_implementation, self.implementation),
    )
  }
  if self.max_request_updates > 0UL {
    opts.push(
      IntPair(@wire.setup_opt_max_request_updates, self.max_request_updates),
    )
  }
  for kv in extra_options {
    let k = kv.key()
    if (k == @wire.setup_opt_path || k == @wire.setup_opt_authority) &&
      (self.role == Server || self.transport == WebTransport) {
      raise @wire.WireError(
        @wire.err_internal_error, "PATH/AUTHORITY only from a native QUIC client",
      )
    }
    opts.push(kv)
  }
  @wire.encode_control_msg(Setup(opts))
}

///|
fn MoqtSession::apply_peer_setup(
  self : MoqtSession,
  opts : Array[@wire.KeyValuePair],
) -> Unit raise @wire.WireError {
  for kv in opts {
    match kv {
      BytesPair(k, _) if k == @wire.setup_opt_path =>
        if self.role == Client || self.transport == WebTransport {
          raise @wire.WireError(@wire.err_invalid_path, "PATH not allowed here")
        }
      BytesPair(k, _) if k == @wire.setup_opt_authority =>
        if self.role == Client || self.transport == WebTransport {
          raise @wire.WireError(
            @wire.err_invalid_authority, "AUTHORITY not allowed here",
          )
        }
      IntPair(k, v) if k == @wire.setup_opt_max_request_updates =>
        self.peer_max_request_updates = v
      BytesPair(k, b) if k == @wire.setup_opt_max_control_message_size => {
        let v = match @wire.decode_varint(b[:]) {
          Some((v, n)) if n == b.length() => v
          _ =>
            raise @wire.WireError(
              @wire.err_malformed_key_value, "MAX_CONTROL_MESSAGE_SIZE is not one varint",
            )
        }
        if v < @wire.default_max_control_message_bytes.to_uint64() {
          raise @wire.WireError(
            @wire.err_malformed_key_value, "MAX_CONTROL_MESSAGE_SIZE below 65535",
          )
        }
        self.peer_max_control_bytes = if v > 0x7FFF_0000UL {
          0x7FFF_0000
        } else {
          v.to_int()
        }
      }
      _ => ()
    }
  }
}

///|
fn MoqtSession::on_control_msg(
  self : MoqtSession,
  msg : @wire.ControlMsg,
) -> Unit raise @wire.WireError {
  match msg {
    Setup(opts) => {
      if self.state != AwaitingSetup {
        raise @wire.WireError(@wire.err_unexpected_message, "duplicate SETUP")
      }
      self.apply_peer_setup(opts)
      self.state = Established
      self.emit(SetupComplete(opts))
      if !self.pre_setup_bidi.is_empty() {
        let queued = self.pre_setup_bidi.copy()
        self.pre_setup_bidi.clear()
        self.pre_setup_bytes = 0
        for item in queued {
          if self.state is Closed(_) {
            break
          }
          let (qsid, qbytes, qfin) = item
          self.bidi_data(qsid, qbytes[:], qfin)
        }
      }
    }
    _ if self.state == AwaitingSetup =>
      raise @wire.WireError(
        @wire.err_unexpected_message, "control stream must start with SETUP",
      )
    Goaway(new_session_uri~, timeout_ms~) => {
      if self.peer_goaway {
        raise @wire.WireError(@wire.err_unexpected_message, "duplicate GOAWAY")
      }
      if self.role == Server && new_session_uri.length() > 0 {
        raise @wire.WireError(
          @wire.err_role_violation, "client GOAWAY with New Session URI",
        )
      }
      self.peer_goaway = true
      self.emit(GoawayReceived(new_session_uri~, timeout_ms~))
    }
    _ =>
      raise @wire.WireError(
        @wire.err_unexpected_message, "message not allowed on the control stream",
      )
  }
}

///|
/// Send `GOAWAY` on the control stream. A client always sends an empty URI. After
/// `timeout_ms` (if non-zero), `on_timer` closes the session with `GOAWAY_TIMEOUT` while
/// requests remain open.
pub fn MoqtSession::send_goaway(
  self : MoqtSession,
  now_ms~ : UInt64,
  new_session_uri~ : Bytes = b"",
  timeout_ms~ : UInt64 = 0UL,
) -> Bool {
  if self.state != Established || self.local_goaway {
    return false
  }
  if self.role == Client && new_session_uri.length() > 0 {
    return false
  }
  let bytes = @wire.encode_control_msg(Goaway(new_session_uri~, timeout_ms~)) catch {
    _ => return false
  }
  self.actions.push(WriteControl(bytes))
  self.local_goaway = true
  if timeout_ms > 0UL {
    self.goaway_deadline_ms = Some(now_ms + timeout_ms)
  }
  true
}

///|
/// Drive timers. Closes with `GOAWAY_TIMEOUT` once the local GOAWAY deadline passes while
/// request streams remain open (§6.6.1).
pub fn MoqtSession::on_timer(self : MoqtSession, now_ms : UInt64) -> Unit {
  match self.goaway_deadline_ms {
    Some(d) if now_ms >= d && self.lanes.length() > 0 =>
      self.fail(
        @wire.err_goaway_timeout, "requests still open after GOAWAY timeout",
      )
    _ => ()
  }
}

// ---------------------------------------------------------------------------
// Unidirectional streams (§6.4.1, §11)
// ---------------------------------------------------------------------------

///|
/// Feed bytes received on a peer-initiated unidirectional stream. Objects are delivered to
/// `on_object` as zero-copy chunks of `chunk`.
pub fn MoqtSession::on_uni_stream_data(
  self : MoqtSession,
  sid : UInt64,
  chunk : BytesView,
  fin : Bool,
  on_object : (@wire.ObjectChunk) -> Unit,
  on_subgroup_header~ : (@wire.SubgroupHeader) -> Unit = _ => (),
) -> Unit {
  if self.state is Closed(_) {
    return
  }
  self.uni_data(sid, chunk, fin, on_object, on_subgroup_header) catch {
    WireError(code, why) => self.fail(code, why)
  }
}

///|
fn MoqtSession::uni_data(
  self : MoqtSession,
  sid : UInt64,
  chunk : BytesView,
  fin : Bool,
  on_object : (@wire.ObjectChunk) -> Unit,
  on_subgroup_header : (@wire.SubgroupHeader) -> Unit,
) -> Unit raise @wire.WireError {
  if !is_uni(sid) || !self.peer_initiated(sid) {
    raise @wire.WireError(
      @wire.err_protocol_violation, "not a peer unidirectional stream",
    )
  }
  if self.peer_control_sid == Some(sid) {
    self.peer_control.feed(chunk, false, fn(m) raise @wire.WireError {
      self.on_control_msg(m)
    })
    if fin {
      raise @wire.WireError(
        @wire.err_closed_control_stream, "peer closed the control stream",
      )
    }
    return
  }
  match self.uni_get(sid) {
    None => self.classify_uni(sid, chunk, fin, on_object, on_subgroup_header)
    Some(slot) =>
      match slot.lane {
        PendingHeader(prev) => {
          let joined = Buffer(capacity=prev.length() + chunk.length())
          joined.write_bytesview(prev[:])
          joined.write_bytesview(chunk)
          self.uni_remove(sid)
          self.classify_uni(
            sid,
            joined.to_bytes()[:],
            fin,
            on_object,
            on_subgroup_header,
          )
        }
        SubgroupData(r) => {
          r.feed(chunk, fin, on_object)
          if fin {
            self.finish_subgroup(sid, r)
          }
        }
        FetchData(r) => {
          r.feed(chunk, fin, on_object)
          if fin {
            self.uni_remove(sid)
            self.act(ReleaseStream(sid))
            self.emit(FetchFinished(stream_id=sid, request_id=r.request_id))
          }
        }
        Discard =>
          if fin {
            self.uni_remove(sid)
            self.act(ReleaseStream(sid))
          }
      }
  }
}

///|
fn MoqtSession::finish_subgroup(
  self : MoqtSession,
  sid : UInt64,
  r : @wire.SubgroupReader,
) -> Unit {
  self.uni_remove(sid)
  self.act(ReleaseStream(sid))
  self.emit(
    SubgroupFinished(
      stream_id=sid,
      track_alias=r.hdr.track_alias,
      group_id=r.hdr.group_id,
      subgroup_id=r.hdr.subgroup_id,
      last_object_id=r.last_object_id(),
      end_of_group=r.hdr.end_of_group,
    ),
  )
}

///|
/// Stop reading a data stream and ignore its remaining bytes.
fn MoqtSession::drop_uni(
  self : MoqtSession,
  sid : UInt64,
  code : UInt64,
  fin : Bool,
) -> Unit raise @wire.WireError {
  self.dropped_streams += 1UL
  if fin {
    self.act(ReleaseStream(sid))
  } else {
    self.act(StopSending(sid, code))
    self.uni_put(sid, Discard)
  }
}

///|
fn MoqtSession::classify_uni(
  self : MoqtSession,
  sid : UInt64,
  view : BytesView,
  fin : Bool,
  on_object : (@wire.ObjectChunk) -> Unit,
  on_subgroup_header : (@wire.SubgroupHeader) -> Unit,
) -> Unit raise @wire.WireError {
  match @wire.parse_uni_stream_header(view) {
    None =>
      if fin {
        if view.length() == 0 {
          self.act(ReleaseStream(sid))
        } else {
          raise @wire.WireError(
            @wire.err_invalid_stream_header, "stream ended inside its header",
          )
        }
      } else if view.length() > 0 {
        if view.length() > max_pending_header_bytes {
          raise @wire.WireError(
            @wire.err_invalid_stream_header, "stream header too long",
          )
        }
        self.uni_put(sid, PendingHeader(view.to_owned()))
      }
    Some((ControlStream, _)) => {
      if self.peer_control_sid is Some(_) {
        raise @wire.WireError(
          @wire.err_unexpected_message, "second peer control stream",
        )
      }
      self.peer_control_sid = Some(sid)
      self.peer_control.feed(view, false, fn(m) raise @wire.WireError {
        self.on_control_msg(m)
      })
      if fin {
        raise @wire.WireError(
          @wire.err_closed_control_stream, "peer closed the control stream",
        )
      }
    }
    Some((PaddingStream, _)) => self.drop_uni(sid, @wire.reset_cancelled, fin)
    Some((Subgroup(h), used)) =>
      if self.state != Established {
        self.drop_uni(sid, @wire.reset_cancelled, fin)
      } else if !self.rx_aliases.contains(h.track_alias) {
        // §3.1.3.1: data for an unknown Track Alias MAY be dropped.
        self.drop_uni(sid, @wire.reset_cancelled, fin)
      } else if self.data_count >= self.max_data_streams {
        self.drop_uni(sid, @wire.reset_excessive_load, fin)
      } else {
        let r = @wire.SubgroupReader::new(
          h,
          max_properties=self.max_object_properties,
        )
        self.uni_put(sid, SubgroupData(r))
        self.data_count += 1
        on_subgroup_header(h)
        self.emit(SubgroupHeaderReceived(stream_id=sid, hdr=h))
        r.feed(view[used:], fin, on_object)
        if fin {
          self.finish_subgroup(sid, r)
        }
      }
    Some((FetchStream(rid), used)) =>
      match self.fetch_targets.get(rid) {
        None => self.drop_uni(sid, @wire.reset_cancelled, fin)
        Some(_) if self.data_count >= self.max_data_streams =>
          self.drop_uni(sid, @wire.reset_excessive_load, fin)
        Some(desc) => {
          let r = @wire.FetchReader::new(
            rid,
            descending=desc,
            max_properties=self.max_object_properties,
          )
          self.uni_put(sid, FetchData(r))
          self.data_count += 1
          r.feed(view[used:], fin, on_object)
          if fin {
            self.uni_remove(sid)
            self.act(ReleaseStream(sid))
            self.emit(FetchFinished(stream_id=sid, request_id=rid))
          }
        }
      }
  }
}

///|
/// Stop reading a peer data stream (e.g. the subscription is no longer of interest).
pub fn MoqtSession::stop_data_stream(
  self : MoqtSession,
  sid : UInt64,
  code~ : UInt64 = @wire.reset_cancelled,
) -> Bool {
  match self.uni_get(sid) {
    Some(slot) => {
      if slot.lane is (SubgroupData(_) | FetchData(_)) {
        self.data_count -= 1
      }
      slot.lane = Discard
      self.actions.push(StopSending(sid, code))
      true
    }
    None => false
  }
}

///|
/// Zero-copy handler for one received datagram. Datagrams for unknown Track Aliases are
/// dropped (§3.1.3.1) and counted.
pub fn MoqtSession::on_datagram(
  self : MoqtSession,
  raw : BytesView,
  on_object : (@wire.ObjectChunk) -> Unit,
) -> Unit {
  if self.state != Established {
    self.dropped_datagrams += 1UL
    return
  }
  let parsed = @wire.parse_object_datagram(raw) catch {
    WireError(code, why) => {
      self.fail(code, why)
      return
    }
  }
  match parsed {
    None => ()
    Some(obj) => {
      let known = if self.dg_cache_valid &&
        self.dg_cache_alias == obj.track_alias {
        true
      } else if self.rx_aliases.contains(obj.track_alias) {
        self.dg_cache_alias = obj.track_alias
        self.dg_cache_valid = true
        true
      } else {
        false
      }
      if known {
        on_object(obj)
      } else {
        self.dropped_datagrams += 1UL
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Track aliases (§3.1.3)
// ---------------------------------------------------------------------------

///|
fn MoqtSession::register_rx_alias(
  self : MoqtSession,
  track_alias : UInt64,
  track : @wire.FullTrackName,
) -> Unit raise @wire.WireError {
  match self.rx_aliases.get(track_alias) {
    Some(e) =>
      if e.track == track {
        e.refs += 1
      } else {
        raise @wire.WireError(
          @wire.err_duplicate_track_alias,
          "Track Alias \{track_alias} already used by another track",
        )
      }
    None => self.rx_aliases[track_alias] = { track, refs: 1, }
  }
}

///|
fn MoqtSession::release_rx_alias(
  self : MoqtSession,
  track_alias : UInt64,
) -> Unit {
  match self.rx_aliases.get(track_alias) {
    Some(e) => {
      e.refs -= 1
      if e.refs <= 0 {
        self.rx_aliases.remove(track_alias)
        if self.dg_cache_alias == track_alias {
          self.dg_cache_valid = false
        }
      }
    }
    None => ()
  }
}

///|
fn MoqtSession::claim_tx_alias(
  self : MoqtSession,
  track_alias : UInt64,
  track : @wire.FullTrackName,
) -> Bool {
  match self.tx_aliases.get(track_alias) {
    Some(t) => t == track
    None => {
      self.tx_aliases[track_alias] = track
      true
    }
  }
}

// ---------------------------------------------------------------------------
// Request streams (§6.4.2, §9)
// ---------------------------------------------------------------------------

///|
fn new_lane(sid : UInt64, is_local : Bool, max_body : Int32) -> ReqLane {
  {
    sid,
    reader: @wire.ControlReader::new(max_body~),
    local_initiated: is_local,
    kind: 0UL,
    track: None,
    responded: false,
    failed: false,
    updates_sent: 0,
    updates_recv: 0,
    goaway_seen: false,
    publish_done_seen: false,
    local_fin: false,
    peer_fin: false,
    aborted: false,
    complete: true,
    rx_alias: None,
    tx_alias: None,
    fetch_ids: [],
    buffered: 0,
  }
}

///|
fn MoqtSession::validate_peer_request_id(
  self : MoqtSession,
  rid : UInt64,
) -> Unit raise @wire.WireError {
  let expect = match self.role {
    Client => 1UL
    Server => 0UL
  }
  if (rid & 1UL) != expect {
    raise @wire.WireError(
      @wire.err_invalid_request_id, "Request ID parity does not match the peer role",
    )
  }
  if !self.peer_ids.mark(rid >> 1) {
    raise @wire.WireError(
      @wire.err_invalid_request_id,
      "duplicate Request ID \{rid}",
    )
  }
}

///|
fn MoqtSession::cleanup_lane(self : MoqtSession, lane : ReqLane) -> Unit {
  if !self.lanes.contains(lane.sid) {
    return
  }
  self.lanes.remove(lane.sid)
  self.request_buffered -= lane.buffered
  if lane.rx_alias is Some(a) {
    self.release_rx_alias(a)
  }
  if lane.tx_alias is Some(a) {
    self.tx_aliases.remove(a)
  }
  for id in lane.fetch_ids {
    self.fetch_targets.remove(id)
  }
  self.act(ReleaseStream(lane.sid))
  if lane.kind != 0UL {
    self.emit(RequestClosed(stream_id=lane.sid, complete=lane.complete))
  }
}

///|
fn MoqtSession::maybe_cleanup(self : MoqtSession, lane : ReqLane) -> Unit {
  if lane.local_fin && lane.peer_fin {
    self.cleanup_lane(lane)
  }
}

///|
fn MoqtSession::local_fin(self : MoqtSession, lane : ReqLane) -> Unit {
  lane.local_fin = true
  self.maybe_cleanup(lane)
}

///|
fn MoqtSession::abort_lane(
  self : MoqtSession,
  lane : ReqLane,
  code : UInt64,
) -> Unit {
  lane.aborted = true
  lane.complete = false
  self.request_buffered -= lane.buffered
  lane.buffered = 0
  if !lane.local_fin {
    self.act(ResetStream(lane.sid, code))
    lane.local_fin = true
  }
  if !lane.peer_fin {
    self.act(StopSending(lane.sid, code))
    lane.peer_fin = true
  }
  self.cleanup_lane(lane)
}

///|
/// Feed bytes received on a bidirectional request stream.
pub fn MoqtSession::on_bidi_stream_data(
  self : MoqtSession,
  sid : UInt64,
  chunk : BytesView,
  fin : Bool,
) -> Unit {
  if self.state is Closed(_) {
    return
  }
  self.bidi_data(sid, chunk, fin) catch {
    WireError(code, why) => self.fail(code, why)
  }
}

///|
fn MoqtSession::bidi_data(
  self : MoqtSession,
  sid : UInt64,
  chunk : BytesView,
  fin : Bool,
) -> Unit raise @wire.WireError {
  if is_uni(sid) {
    raise @wire.WireError(
      @wire.err_protocol_violation, "unidirectional stream on the bidirectional path",
    )
  }
  if self.state == AwaitingSetup && self.buffer_before_setup {
    if !self.peer_initiated(sid) {
      return
    }
    // Never buffer for a stream that was already aborted before SETUP.
    if self.lanes.get(sid) is Some(existing) && existing.aborted {
      if fin {
        existing.peer_fin = true
        self.maybe_cleanup(existing)
      }
      return
    }
    let byte_cap = if self.max_request_buffer_bytes < 16_384 {
      self.max_request_buffer_bytes
    } else {
      16_384
    }
    let (distinct_cnt, already_queued) = self.distinct_pre_setup_streams(sid)
    let stream_ok = already_queued || distinct_cnt < 8
    let bytes_ok = chunk.length() <= byte_cap - self.pre_setup_bytes &&
      self.pre_setup_bidi.length() < 64
    if stream_ok && bytes_ok {
      self.pre_setup_bidi.push((sid, chunk.to_owned(), fin))
      self.pre_setup_bytes += chunk.length()
      return
    }
    // Overflow: discard any previously buffered chunks for `sid` before rejecting it!
    self.drop_pre_setup_stream(sid)
  }
  let lane = match self.lanes.get(sid) {
    Some(l) => l
    None => {
      if !self.peer_initiated(sid) {
        // Local streams are registered by `send_request`; late bytes after release are ignored.
        return
      }
      if self.lanes.length() >= self.max_request_streams * 2 {
        raise @wire.WireError(
          @wire.err_internal_error, "request stream table full",
        )
      }
      let l = new_lane(sid, false, @wire.default_max_control_message_bytes)
      self.lanes[sid] = l
      if self.state != Established ||
        self.lanes.length() > self.max_request_streams {
        // §6.3: requests before SETUP MAY be reset; excess streams are shed.
        l.aborted = true
        l.complete = false
        self.act(ResetStream(sid, @wire.reset_excessive_load))
        self.act(StopSending(sid, @wire.reset_excessive_load))
        l.local_fin = true
      }
      l
    }
  }
  if lane.aborted {
    if fin {
      lane.peer_fin = true
      self.maybe_cleanup(lane)
    }
    return
  }
  let before = lane.reader.buffered()
  lane.reader.feed(chunk, fin, fn(m) raise @wire.WireError {
    self.on_lane_msg(lane, m)
  })
  if self.state is Closed(_) || !self.lanes.contains(sid) {
    return
  }
  let after = lane.reader.buffered()
  self.request_buffered += after - before
  lane.buffered = after
  if self.request_buffered > self.max_request_buffer_bytes {
    self.abort_lane(lane, @wire.reset_excessive_load)
    return
  }
  if fin {
    self.on_peer_fin(lane)
  }
}

///|
fn MoqtSession::on_peer_fin(self : MoqtSession, lane : ReqLane) -> Unit {
  lane.peer_fin = true
  if lane.local_initiated {
    // Responder FIN: the request is complete only if every required message arrived (§6.4.2.2).
    let required_seen = lane.responded &&
      (
        lane.failed ||
        lane.kind != @wire.msg_subscribe ||
        lane.publish_done_seen
      )
    if !required_seen {
      lane.complete = false
    }
    if !lane.local_fin {
      self.act(WriteStream(lane.sid, b"", true))
      lane.local_fin = true
    }
  } else if lane.kind == 0UL && !lane.local_fin {
    // Peer opened and closed a stream without a request.
    self.act(WriteStream(lane.sid, b"", true))
    lane.local_fin = true
  }
  self.maybe_cleanup(lane)
}

///|
fn MoqtSession::on_lane_msg(
  self : MoqtSession,
  lane : ReqLane,
  msg : @wire.ControlMsg,
) -> Unit raise @wire.WireError {
  if lane.aborted {
    return
  }
  if !lane.local_initiated && lane.failed {
    // The request was rejected and the local direction is finished; ignore trailing messages.
    return
  }
  if lane.local_initiated {
    self.on_responder_msg(lane, msg)
  } else if lane.kind == 0UL {
    self.on_first_request(lane, msg)
  } else {
    self.on_requester_msg(lane, msg)
  }
}

///|
fn MoqtSession::on_first_request(
  self : MoqtSession,
  lane : ReqLane,
  msg : @wire.ControlMsg,
) -> Unit raise @wire.WireError {
  let t = msg.msg_type()
  if !is_request_type(t) {
    raise @wire.WireError(
      @wire.err_unexpected_message, "request stream must start with a request",
    )
  }
  let rid = match msg.request_id() {
    Some(r) => r
    None =>
      raise @wire.WireError(@wire.err_unexpected_message, "missing Request ID")
  }
  self.validate_peer_request_id(rid)
  lane.kind = t
  match msg {
    Subscribe(track~, ..) => lane.track = Some(track)
    Publish(track~, track_alias~, params~, ..) => {
      self.register_rx_alias(track_alias, track)
      lane.rx_alias = Some(track_alias)
      lane.track = Some(track)
      if fill_order(params) is Some(desc) {
        self.fetch_targets[rid] = desc
        lane.fetch_ids.push(rid)
      }
    }
    _ => ()
  }
  if self.local_goaway && self.reject_after_goaway {
    // §9.2: after sending GOAWAY an endpoint MAY reject new requests with GOING_AWAY.
    let rej = self.encode(
      RequestError(
        error_code=@wire.req_err_going_away,
        retry_interval_ms=0UL,
        reason=b"going away",
        details=[],
      ),
    )
    self.act(WriteStream(lane.sid, rej, true))
    lane.responded = true
    lane.failed = true
    lane.complete = false
    self.local_fin(lane)
    return
  }
  self.emit(RequestReceived(stream_id=lane.sid, msg~))
}

///|
fn MoqtSession::accept_peer_update(
  self : MoqtSession,
  lane : ReqLane,
  rid : UInt64,
  params : Array[@wire.MessageParam],
) -> Unit raise @wire.WireError {
  self.validate_peer_request_id(rid)
  if self.max_request_updates > 0UL &&
    lane.updates_recv.to_uint64() >= self.max_request_updates {
    raise @wire.WireError(
      @wire.err_too_many_request_updates, "MAX_REQUEST_UPDATES exceeded",
    )
  }
  lane.updates_recv += 1
  self.emit(RequestUpdateReceived(stream_id=lane.sid, request_id=rid, params~))
}

///|
fn MoqtSession::on_update_response(
  self : MoqtSession,
  lane : ReqLane,
  msg : @wire.ControlMsg,
) -> Unit raise @wire.WireError {
  if lane.updates_sent <= 0 {
    raise @wire.WireError(
      @wire.err_unexpected_message, "response without an outstanding REQUEST_UPDATE",
    )
  }
  lane.updates_sent -= 1
  self.emit(ResponseReceived(stream_id=lane.sid, msg~))
}

///|
/// Messages from the requester on a peer-initiated stream (we are the responder).
fn MoqtSession::on_requester_msg(
  self : MoqtSession,
  lane : ReqLane,
  msg : @wire.ControlMsg,
) -> Unit raise @wire.WireError {
  let peer_publishes = lane.kind == @wire.msg_publish
  match msg {
    RequestUpdate(request_id~, params~) => {
      if lane.kind == @wire.msg_track_status {
        raise @wire.WireError(
          @wire.err_unexpected_message, "REQUEST_UPDATE for TRACK_STATUS",
        )
      }
      self.accept_peer_update(lane, request_id, params)
    }
    Goaway(..) =>
      raise @wire.WireError(
        @wire.err_protocol_violation, "GOAWAY from the sender of a request",
      )
    PublishDone(..) if peer_publishes => {
      if lane.publish_done_seen {
        raise @wire.WireError(
          @wire.err_unexpected_message, "duplicate PUBLISH_DONE",
        )
      }
      lane.publish_done_seen = true
      self.emit(StreamMessage(stream_id=lane.sid, msg~))
    }
    PublishStateNotify(..) if peer_publishes =>
      self.emit(StreamMessage(stream_id=lane.sid, msg~))
    PublishStateNotify(..) if lane.kind == @wire.msg_subscribe =>
      raise @wire.WireError(
        @wire.err_role_violation, "PUBLISH_STATE_NOTIFY sent to the publisher",
      )
    RequestOk(..) | RequestError(..) if peer_publishes =>
      self.on_update_response(lane, msg)
    _ =>
      raise @wire.WireError(
        @wire.err_unexpected_message, "unexpected message from the requester",
      )
  }
}

///|
/// Messages from the responder on a locally initiated stream (we are the requester).
fn MoqtSession::on_responder_msg(
  self : MoqtSession,
  lane : ReqLane,
  msg : @wire.ControlMsg,
) -> Unit raise @wire.WireError {
  match msg {
    Goaway(..) => {
      if lane.goaway_seen {
        raise @wire.WireError(
          @wire.err_unexpected_message, "duplicate GOAWAY on request stream",
        )
      }
      lane.goaway_seen = true
      self.emit(StreamMessage(stream_id=lane.sid, msg~))
      return
    }
    _ => ()
  }
  if !lane.responded {
    match msg {
      SubscribeOk(track_alias~, ..) if lane.kind == @wire.msg_subscribe => {
        match lane.track {
          Some(t) => self.register_rx_alias(track_alias, t)
          None => ()
        }
        lane.rx_alias = Some(track_alias)
        lane.responded = true
      }
      RequestOk(track_properties~, ..) if lane.kind != @wire.msg_subscribe => {
        if track_properties.length() > 0 &&
          lane.kind != @wire.msg_fetch &&
          lane.kind != @wire.msg_track_status {
          raise @wire.WireError(
            @wire.err_invalid_field, "Track Properties not allowed in this REQUEST_OK",
          )
        }
        lane.responded = true
      }
      RequestError(..) => {
        lane.responded = true
        lane.failed = true
        lane.complete = false
        for id in lane.fetch_ids {
          self.fetch_targets.remove(id)
        }
        lane.fetch_ids.clear()
        if lane.tx_alias is Some(a) {
          self.tx_aliases.remove(a)
          lane.tx_alias = None
        }
      }
      _ =>
        raise @wire.WireError(
          @wire.err_unexpected_message, "unexpected first response",
        )
    }
    self.emit(ResponseReceived(stream_id=lane.sid, msg~))
    return
  }
  if lane.failed {
    raise @wire.WireError(
      @wire.err_unexpected_message, "message after REQUEST_ERROR",
    )
  }
  match msg {
    RequestOk(..) | RequestError(..) => self.on_update_response(lane, msg)
    PublishDone(..) if lane.kind == @wire.msg_subscribe => {
      if lane.publish_done_seen {
        raise @wire.WireError(
          @wire.err_unexpected_message, "duplicate PUBLISH_DONE",
        )
      }
      lane.publish_done_seen = true
      self.emit(StreamMessage(stream_id=lane.sid, msg~))
    }
    PublishStateNotify(..) if lane.kind == @wire.msg_subscribe =>
      self.emit(StreamMessage(stream_id=lane.sid, msg~))
    Namespace(..) | NamespaceDone(..) if lane.kind ==
      @wire.msg_subscribe_namespace =>
      self.emit(StreamMessage(stream_id=lane.sid, msg~))
    PublishSkipped(..) if lane.kind == @wire.msg_subscribe_tracks =>
      self.emit(StreamMessage(stream_id=lane.sid, msg~))
    RequestUpdate(request_id~, params~) if lane.kind == @wire.msg_publish =>
      self.accept_peer_update(lane, request_id, params)
    _ =>
      raise @wire.WireError(
        @wire.err_unexpected_message, "unexpected message from the responder",
      )
  }
}

///|
/// Handle `RESET_STREAM` from the peer on any stream.
pub fn MoqtSession::on_stream_reset(self : MoqtSession, sid : UInt64) -> Unit {
  if self.state is Closed(_) {
    return
  }
  try {
    if is_uni(sid) {
      if self.peer_control_sid == Some(sid) {
        raise @wire.WireError(
          @wire.err_closed_control_stream, "peer reset the control stream",
        )
      }
      if self.uni_get(sid) is Some(_) {
        self.uni_remove(sid)
        self.act(ReleaseStream(sid))
      }
    } else {
      self.drop_pre_setup_stream(sid)
      match self.lanes.get(sid) {
        Some(lane) => {
          lane.complete = false
          lane.peer_fin = true
          if !lane.local_fin {
            self.act(ResetStream(sid, @wire.reset_cancelled))
            lane.local_fin = true
          }
          self.cleanup_lane(lane)
        }
        None => ()
      }
    }
  } catch {
    WireError(code, why) => self.fail(code, why)
  }
}

///|
/// Handle `STOP_SENDING` from the peer on a request stream: reset the local direction.
pub fn MoqtSession::on_stop_sending(self : MoqtSession, sid : UInt64) -> Unit {
  if self.state is Closed(_) {
    return
  }
  self.drop_pre_setup_stream(sid)
  match self.lanes.get(sid) {
    Some(lane) if !lane.local_fin => {
      self.actions.push(ResetStream(sid, @wire.reset_cancelled))
      lane.complete = false
      self.local_fin(lane)
    }
    _ => ()
  }
}

// ---------------------------------------------------------------------------
// Local request API
// ---------------------------------------------------------------------------

///|
fn MoqtSession::local_op(
  self : MoqtSession,
  f : () -> Bool raise @wire.WireError,
) -> Bool {
  if self.state is Closed(_) {
    return false
  }
  // Local operations only raise for invalid local inputs (e.g. oversized fields); they are
  // reported as `false` without touching session state.
  f() catch {
    WireError(_) => false
  }
}

///|
/// Open a request on locally initiated bidirectional stream `sid`. `msg` must be one of the
/// seven request types and carry `request_id == next_request_id()`.
pub fn MoqtSession::send_request(
  self : MoqtSession,
  sid : UInt64,
  msg : @wire.ControlMsg,
  fin~ : Bool = false,
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    if self.peer_goaway || is_uni(sid) || self.peer_initiated(sid) {
      return false
    }
    if self.lanes.contains(sid) ||
      self.lanes.length() >= self.max_request_streams {
      return false
    }
    let t = msg.msg_type()
    if !is_request_type(t) || msg.request_id() != Some(self.next_request_id) {
      return false
    }
    let rid = self.next_request_id
    let lane = new_lane(sid, true, @wire.default_max_control_message_bytes)
    lane.kind = t
    let bytes = self.encode(msg)
    match msg {
      Subscribe(track~, params~, ..) => {
        lane.track = Some(track)
        if fill_order(params) is Some(desc) {
          lane.fetch_ids.push(rid)
          self.fetch_targets[rid] = desc
        }
      }
      Publish(track~, track_alias~, ..) => {
        if !self.claim_tx_alias(track_alias, track) {
          return false
        }
        lane.tx_alias = Some(track_alias)
        lane.track = Some(track)
      }
      Fetch(params~, ..) => {
        lane.fetch_ids.push(rid)
        self.fetch_targets[rid] = group_order_descending(params)
      }
      _ => ()
    }
    self.lanes[sid] = lane
    self.next_request_id = rid + 2UL
    self.act(WriteStream(sid, bytes, fin))
    lane.local_fin = fin
    true
  })
}

///|
/// Send `REQUEST_UPDATE` on `sid`. Allowed for local requests other than `TRACK_STATUS`, and
/// for peer `PUBLISH` subscriptions (§9.5). Returns the consumed Request ID.
pub fn MoqtSession::send_request_update(
  self : MoqtSession,
  sid : UInt64,
  params : Array[@wire.MessageParam],
) -> UInt64? {
  let mut out : UInt64? = None
  let ok = self.local_op(fn() raise @wire.WireError {
    guard self.lanes.get(sid) is Some(lane) else { return false }
    if lane.local_fin || lane.aborted || lane.failed {
      return false
    }
    let allowed = if lane.local_initiated {
      lane.kind != @wire.msg_track_status
    } else {
      lane.kind == @wire.msg_publish && lane.responded
    }
    if !allowed {
      return false
    }
    if self.peer_max_request_updates > 0UL &&
      lane.updates_sent.to_uint64() >= self.peer_max_request_updates {
      return false
    }
    let rid = self.next_request_id
    let bytes = self.encode(RequestUpdate(request_id=rid, params~))
    if fill_order(params) is Some(desc) {
      lane.fetch_ids.push(rid)
      self.fetch_targets[rid] = desc
    }
    self.next_request_id = rid + 2UL
    lane.updates_sent += 1
    self.act(WriteStream(sid, bytes, false))
    out = Some(rid)
    true
  })
  if ok {
    out
  } else {
    None
  }
}

///|
fn MoqtSession::responder_lane(self : MoqtSession, sid : UInt64) -> ReqLane? {
  match self.lanes.get(sid) {
    Some(l) if !l.local_initiated && l.kind != 0UL && !l.aborted && !l.local_fin =>
      Some(l)
    _ => None
  }
}

///|
/// Accept a peer `SUBSCRIBE` with `SUBSCRIBE_OK`.
pub fn MoqtSession::respond_subscribe_ok(
  self : MoqtSession,
  sid : UInt64,
  track_alias : UInt64,
  params~ : Array[@wire.MessageParam] = [],
  track_properties~ : Array[@wire.KeyValuePair] = [],
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    guard self.responder_lane(sid) is Some(lane) else { return false }
    if lane.kind != @wire.msg_subscribe || lane.responded {
      return false
    }
    guard lane.track is Some(track) else { return false }
    let bytes = self.encode(
      SubscribeOk(track_alias~, params~, track_properties~),
    )
    if !self.claim_tx_alias(track_alias, track) {
      return false
    }
    lane.tx_alias = Some(track_alias)
    lane.responded = true
    self.act(WriteStream(sid, bytes, false))
    true
  })
}

///|
/// Send `REQUEST_OK`: the initial response to a peer non-SUBSCRIBE request, otherwise the
/// response to the oldest outstanding peer `REQUEST_UPDATE`.
pub fn MoqtSession::respond_ok(
  self : MoqtSession,
  sid : UInt64,
  params~ : Array[@wire.MessageParam] = [],
  track_properties~ : Array[@wire.KeyValuePair] = [],
  fin~ : Bool = false,
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    guard self.lanes.get(sid) is Some(lane) else { return false }
    if lane.aborted || lane.local_fin {
      return false
    }
    let initial = !lane.local_initiated &&
      lane.kind != 0UL &&
      !lane.responded &&
      lane.kind != @wire.msg_subscribe
    if !initial && lane.updates_recv <= 0 {
      return false
    }
    let bytes = self.encode(RequestOk(params~, track_properties~))
    if initial {
      lane.responded = true
    } else {
      lane.updates_recv -= 1
    }
    self.act(WriteStream(sid, bytes, fin))
    if fin {
      self.local_fin(lane)
    }
    true
  })
}

///|
/// Send `REQUEST_ERROR`: rejects a peer request (followed by FIN), otherwise answers the oldest
/// outstanding peer `REQUEST_UPDATE`.
pub fn MoqtSession::respond_error(
  self : MoqtSession,
  sid : UInt64,
  error_code : UInt64,
  reason~ : Bytes = b"",
  retry_interval_ms~ : UInt64 = 0UL,
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    guard self.lanes.get(sid) is Some(lane) else { return false }
    if lane.aborted || lane.local_fin {
      return false
    }
    let initial = !lane.local_initiated && lane.kind != 0UL && !lane.responded
    if !initial && lane.updates_recv <= 0 {
      return false
    }
    let bytes = self.encode(
      RequestError(error_code~, retry_interval_ms~, reason~, details=[]),
    )
    if initial {
      lane.responded = true
      lane.failed = true
      lane.complete = false
      self.act(WriteStream(sid, bytes, true))
      self.local_fin(lane)
    } else {
      lane.updates_recv -= 1
      self.act(WriteStream(sid, bytes, false))
    }
    true
  })
}

///|
fn MoqtSession::is_publisher_lane(lane : ReqLane) -> Bool {
  if lane.local_initiated {
    lane.kind == @wire.msg_publish && lane.responded && !lane.failed
  } else {
    lane.kind == @wire.msg_subscribe && lane.responded && !lane.failed
  }
}

///|
/// Send `PUBLISH_DONE` and FIN on a subscription where the local endpoint is the publisher.
pub fn MoqtSession::send_publish_done(
  self : MoqtSession,
  sid : UInt64,
  status_code : UInt64,
  stream_count : UInt64,
  reason~ : Bytes = b"",
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    guard self.lanes.get(sid) is Some(lane) else { return false }
    if lane.aborted || lane.local_fin || !MoqtSession::is_publisher_lane(lane) {
      return false
    }
    let bytes = self.encode(PublishDone(status_code~, stream_count~, reason~))
    self.act(WriteStream(sid, bytes, true))
    if lane.tx_alias is Some(a) {
      self.tx_aliases.remove(a)
      lane.tx_alias = None
    }
    self.local_fin(lane)
    true
  })
}

///|
/// Send `PUBLISH_STATE_NOTIFY` on a subscription where the local endpoint is the publisher.
pub fn MoqtSession::send_publish_state_notify(
  self : MoqtSession,
  sid : UInt64,
  params : Array[@wire.MessageParam],
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    guard self.lanes.get(sid) is Some(lane) else { return false }
    if lane.aborted || lane.local_fin || !MoqtSession::is_publisher_lane(lane) {
      return false
    }
    let bytes = self.encode(PublishStateNotify(params~))
    self.act(WriteStream(sid, bytes, false))
    true
  })
}

///|
/// Send `NAMESPACE`, `NAMESPACE_DONE` (peer `SUBSCRIBE_NAMESPACE`) or `PUBLISH_SKIPPED`
/// (peer `SUBSCRIBE_TRACKS`) after the request was accepted.
pub fn MoqtSession::send_namespace_msg(
  self : MoqtSession,
  sid : UInt64,
  msg : @wire.ControlMsg,
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    guard self.responder_lane(sid) is Some(lane) else { return false }
    if !lane.responded || lane.failed {
      return false
    }
    let ok = match msg {
      Namespace(..) | NamespaceDone(..) =>
        lane.kind == @wire.msg_subscribe_namespace
      PublishSkipped(..) => lane.kind == @wire.msg_subscribe_tracks
      _ => false
    }
    if !ok {
      return false
    }
    let bytes = self.encode(msg)
    self.act(WriteStream(sid, bytes, false))
    true
  })
}

///|
/// Send `GOAWAY` on a peer request stream to migrate that request (§9.2).
pub fn MoqtSession::send_request_goaway(
  self : MoqtSession,
  sid : UInt64,
  new_session_uri~ : Bytes = b"",
  timeout_ms~ : UInt64 = 0UL,
) -> Bool {
  self.local_op(fn() raise @wire.WireError {
    guard self.responder_lane(sid) is Some(lane) else { return false }
    if lane.goaway_seen || (self.role == Client && new_session_uri.length() > 0) {
      return false
    }
    let bytes = self.encode(Goaway(new_session_uri~, timeout_ms~))
    lane.goaway_seen = true
    self.act(WriteStream(sid, bytes, false))
    true
  })
}

///|
/// Send FIN on the local direction of a request stream.
pub fn MoqtSession::finish_stream(self : MoqtSession, sid : UInt64) -> Bool {
  self.local_op(fn() {
    guard self.lanes.get(sid) is Some(lane) else { return false }
    if lane.local_fin {
      return false
    }
    self.act(WriteStream(sid, b"", true))
    self.local_fin(lane)
    true
  })
}

///|
/// Cancel a request: reset the local direction and stop the peer direction (§6.4.2.3).
pub fn MoqtSession::cancel_request(self : MoqtSession, sid : UInt64) -> Bool {
  self.local_op(fn() {
    guard self.lanes.get(sid) is Some(lane) else { return false }
    self.abort_lane(lane, @wire.reset_cancelled)
    true
  })
}
