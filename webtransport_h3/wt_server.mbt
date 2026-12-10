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
    peer_wt_flow_control: false,
    control_seen: false,
    control_buf: b"",
    control_got_settings: false,
    peer_goaway_id: None,
    qpack_enc_seen: false,
    qpack_dec_seen: false,
    fast_streams: FixedArray::make(FAST_STREAM_SLOTS, None),
    overflow_streams: Map([]),
    ignored_streams: Map([]),
    closed_sessions: Map([]),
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
    // draft-17 §3.1: SETTINGS_WT_ENABLED (0x20b8933b) is a boolean (0 or 1); > 1 is H3_SETTINGS_ERROR.
    (setting_wt_enabled, 1UL),
    (setting_enable_webtransport_draft02, 1UL),
    (setting_wt_max_sessions_draft07, self.max_sessions),
    (setting_wt_max_sessions_draft13, self.max_sessions),
  ]
  if self.max_sessions > 1UL {
    // draft-17 §5.1: SETTINGS_WT_ENABLED > 1 MUST advertise all three initial flow-control settings.
    pairs.push((setting_wt_initial_max_data, default_wt_initial_max_data))
    pairs.push(
      (setting_wt_initial_max_streams_uni, default_wt_initial_max_streams_uni),
    )
    pairs.push(
      (setting_wt_initial_max_streams_bidi, default_wt_initial_max_streams_bidi),
    )
  }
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
  // Pack stream ordinal `(sid >> 2)` with direction bit `((sid >> 1) & 1)` so all 64 slots are utilized.
  (((sid >> 2 << 1) | ((sid >> 1) & 1UL)) & (FAST_STREAM_SLOTS - 1).to_uint64()).to_int()
}

///|
fn H3WebTransportServer::effective_max_sessions(
  self : H3WebTransportServer,
) -> UInt64 {
  // draft-17 §5.1: concurrent sessions > 1 require negotiated WebTransport flow-control settings
  // (or legacy draft-07/13 explicit max_sessions > 1 from peer).
  let legacy_multi = match self.peer_settings {
    Some(ps) => ps.wt_max_sessions > 1UL
    None => false
  }
  if self.max_sessions > 1UL && (self.peer_wt_flow_control || legacy_multi) {
    self.max_sessions
  } else {
    1UL
  }
}

///|
fn H3WebTransportServer::stream_get(
  self : H3WebTransportServer,
  sid : UInt64,
) -> StreamState? {
  let idx = fast_slot_index(sid)
  match self.fast_streams[idx] {
    Some(slot) if slot.sid == sid => Some(slot.state)
    _ =>
      match self.overflow_streams.get(sid) {
        Some(st) => Some(st)
        None => if self.is_ignored_stream(sid) { Some(Ignored) } else { None }
      }
  }
}

///|
fn H3WebTransportServer::stream_set(
  self : H3WebTransportServer,
  sid : UInt64,
  st : StreamState,
) -> Unit {
  if st is Ignored {
    self.mark_ignored_stream(sid)
    return
  }
  self.clear_ignored_stream(sid)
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
    None => {
      self.overflow_streams.remove(sid)
      self.fast_streams[idx] = Some({ sid, state: st, })
    }
    Some(_) => self.overflow_streams[sid] = st
  }
}

///|
fn H3WebTransportServer::stream_remove(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Unit {
  self.clear_ignored_stream(sid)
  let idx = fast_slot_index(sid)
  match self.fast_streams[idx] {
    Some(slot) if slot.sid == sid => {
      if slot.state is HttpRequestHead(_) {
        self.request_head_count -= 1
      }
      self.fast_streams[idx] = None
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
        WtClientBidi(owner) | WtServerBidi(owner) | WtBidiReadClosed(owner) if owner ==
          session_id => out.push((slot.sid, true))
        _ => ()
      }
    }
  }
  for sid, st in self.overflow_streams {
    match st {
      WtClientUni(owner) if owner == session_id => out.push((sid, false))
      WtClientBidi(owner) | WtServerBidi(owner) | WtBidiReadClosed(owner) if owner ==
        session_id => out.push((sid, true))
      _ => ()
    }
  }
  out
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
  self.mark_session_terminated(session_id)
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
    self.mark_session_terminated(sid)
    self.teardown_session_children(sid)
    self.reset_bidi_stream(sid, h3_message_error, pc.fin)
    return
  }
  if self.active_sessions.length().to_uint64() >= self.effective_max_sessions() {
    self.pending_connects.remove(sid)
    self.mark_session_terminated(sid)
    self.teardown_session_children(sid)
    // draft-17 §5.1: reset excess CONNECT streams with H3_REQUEST_REJECTED.
    self.reset_bidi_stream(sid, h3_request_rejected, pc.fin)
    return
  }
  // Origin verification (draft-17 §3.2 MUST).
  if !self.is_origin_allowed(pc.has_origin, pc.req.origin) {
    self.pending_connects.remove(sid)
    self.mark_session_terminated(sid)
    self.teardown_session_children(sid)
    self.reject_http_stream(sid, "403", pc.fin)
    return
  }
  self.pending_connects[sid] = { ..pc, emitted: true, }
  self.push_event(SessionRequest(pc.req))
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
  if self.is_session_terminated(session_id) {
    self.push_action(StopSending(sid, wt_session_gone))
    if is_bidi {
      self.push_action(ResetStream(sid, wt_session_gone))
    }
    return false
  }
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
        self.replenish_wt_credits(session_id, data.length(), fin, false)
      }
      if fin {
        self.retire_stream(sid)
      }
    }
    Some(WtClientBidi(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.push_event(ClientBidiData(session_id, sid, data[:], fin))
        self.replenish_wt_credits(session_id, data.length(), false, fin)
      }
      if fin {
        // Keep bidirectional stream bound to `session_id` while server write half may stay open.
        self.stream_set(sid, WtBidiReadClosed(session_id))
      }
    }
    Some(WtServerBidi(session_id)) => {
      if self.active_sessions.contains(session_id) {
        self.push_event(ServerBidiData(session_id, sid, data[:], fin))
        self.replenish_wt_credits(session_id, data.length(), false, false)
      }
      if fin {
        self.stream_set(sid, WtBidiReadClosed(session_id))
      }
    }
    Some(WtBidiReadClosed(_)) => ()
    Some(UniControl) => self.feed_control_bytes(data[:], fin)
    Some(UniQpackEncoder) => self.feed_qpack_encoder_bytes(data[:], fin)
    Some(UniQpackDecoder) =>
      if data.length() > 0 {
        self.fail_conn(
          h3_qpack_decoder_stream_error, "unexpected instructions on QPACK decoder stream with zero dynamic table",
        )
      } else if fin {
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
    Some(WtClientUni(session_id)) => {
      self.retire_stream(sid)
      if self.active_sessions.contains(session_id) {
        self.push_event(StreamReset(session_id, sid, error_code))
        self.replenish_wt_credits(session_id, 0, true, false)
      }
    }
    Some(WtClientBidi(session_id)) => {
      self.retire_stream(sid)
      if self.active_sessions.contains(session_id) {
        self.push_event(StreamReset(session_id, sid, error_code))
        self.replenish_wt_credits(session_id, 0, false, true)
      }
    }
    Some(WtServerBidi(session_id)) | Some(WtBidiReadClosed(session_id)) => {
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
  // RFC 9297 §5.2: silently drop datagrams carrying out-of-range quarter_stream_id.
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
  if self.active_sessions.length().to_uint64() >= self.effective_max_sessions() {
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

  let st : ConnectStreamState = {
    session_id,
    hdr_buf: b"",
    data_remaining: 0UL,
    skip_remaining: 0UL,
    capsule_skip_remaining: 0UL,
    capsule_buf: b"",
    peer_max_data: 0UL,
    peer_max_streams_bidi: 0UL,
    peer_max_streams_uni: 0UL,
    local_rx_data_consumed: 0UL,
    local_max_data_sent: default_wt_initial_max_data,
    local_closed_uni_streams: 0UL,
    local_max_streams_uni_sent: default_wt_initial_max_streams_uni,
    local_closed_bidi_streams: 0UL,
    local_max_streams_bidi_sent: default_wt_initial_max_streams_bidi,
  }
  self.stream_set(session_id, WtConnectActive(st))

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
          self.replenish_wt_credits(
            session_id,
            chunk_view.length(),
            false,
            is_fin,
          )
        } else {
          self.push_event(ClientUniData(session_id, sid, chunk_view, is_fin))
          self.replenish_wt_credits(
            session_id,
            chunk_view.length(),
            is_fin,
            false,
          )
        }
        emitted = true
      }
      if entry.fin && !emitted {
        if entry.is_bidi {
          self.push_event(ClientBidiData(session_id, sid, b""[:], true))
          self.replenish_wt_credits(session_id, 0, false, true)
        } else {
          self.push_event(ClientUniData(session_id, sid, b""[:], true))
          self.replenish_wt_credits(session_id, 0, true, false)
        }
      }
      if entry.fin {
        if entry.is_bidi {
          self.stream_set(sid, WtBidiReadClosed(session_id))
        } else {
          self.retire_stream(sid)
        }
      } else if entry.is_bidi {
        self.stream_set(sid, WtClientBidi(session_id))
      } else {
        self.stream_set(sid, WtClientUni(session_id))
      }
    }
  }

  if pc.rest_bytes.length() > 0 || pc.fin {
    self.feed_connect_capsule_stream(st, pc.rest_bytes[:], pc.fin)
  }
  self.active_sessions.contains(session_id)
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
  self.mark_session_terminated(session_id)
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
  self.mark_session_terminated(session_id)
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

///|
/// Emit a `WT_MAX_DATA (0x190B4D3D)` session flow-control credit update capsule (draft-17 §5.3).
pub fn H3WebTransportServer::send_wt_max_data(
  self : H3WebTransportServer,
  session_id : UInt64,
  max_data : UInt64,
) -> Bool {
  if self.closed || max_data > MAX_VARINT {
    return false
  }
  guard self.active_sessions.contains(session_id) else { return false }
  let frame = encode_wt_varint_capsule_frame(capsule_wt_max_data, max_data)
  self.push_action(WriteStream(session_id, frame, false))
  true
}

///|
/// Emit a `WT_MAX_STREAMS` (`0x190B4D3F` bidi / `0x190B4D40` uni) session credit update capsule.
pub fn H3WebTransportServer::send_wt_max_streams(
  self : H3WebTransportServer,
  session_id : UInt64,
  is_bidi~ : Bool,
  max_streams : UInt64,
) -> Bool {
  if self.closed || max_streams > MAX_WT_STREAMS {
    return false
  }
  guard self.active_sessions.contains(session_id) else { return false }
  let ctype = if is_bidi {
    capsule_wt_max_streams_bidi
  } else {
    capsule_wt_max_streams_uni
  }
  let frame = encode_wt_varint_capsule_frame(ctype, max_streams)
  self.push_action(WriteStream(session_id, frame, false))
  true
}
