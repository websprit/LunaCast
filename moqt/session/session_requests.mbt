///|
fn new_lane(sid : UInt64, is_local : Bool, max_body : Int32) -> ReqLane {
  {
    sid,
    reader: @wire.ControlReader::new(max_control_message_size=max_body),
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
    last_auth_tokens: [],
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
    self.release_tx_alias(a)
  }
  for id in lane.fetch_ids {
    self.retire_fetch_target(lane, id)
  }
  lane.fetch_ids.clear()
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
  } else if !lane.local_initiated &&
    lane.responded &&
    !lane.failed &&
    lane.updates_recv == 0 &&
    !lane.local_fin &&
    (
      lane.kind == @wire.msg_publish_namespace ||
      (lane.kind == @wire.msg_publish && lane.publish_done_seen)
    ) {
    // Publisher gracefully ended `PUBLISH_NAMESPACE` (FIN) or `PUBLISH` (`PUBLISH_DONE` + FIN).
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
  let req_params = match msg {
    Subscribe(params~, ..)
    | Publish(params~, ..)
    | Fetch(params~, ..)
    | TrackStatus(params~, ..)
    | PublishNamespace(params~, ..)
    | SubscribeNamespace(params~, ..)
    | SubscribeTracks(params~, ..) => params
    _ => []
  }
  lane.last_auth_tokens = self.process_message_auth_tokens(req_params)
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
    self.release_rejected_lane_rx(lane)
    self.local_fin(lane)
    return
  }
  self.emit(RequestReceived(stream_id=lane.sid, msg~))
}

///|
fn is_update_param_allowed_for_kind(kind : UInt64, ptype : UInt64) -> Bool {
  if kind == @wire.msg_subscribe || kind == @wire.msg_publish {
    ptype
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
    | 0x32UL)
  } else if kind == @wire.msg_fetch {
    ptype is (0x03UL | 0x20UL)
  } else if kind == @wire.msg_publish_namespace {
    ptype == 0x03UL
  } else if kind == @wire.msg_subscribe_namespace {
    ptype is (0x03UL | 0x34UL)
  } else if kind == @wire.msg_subscribe_tracks {
    ptype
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
    | 0x34UL)
  } else {
    false
  }
}

///|
fn MoqtSession::accept_peer_update(
  self : MoqtSession,
  lane : ReqLane,
  rid : UInt64,
  params : Array[@wire.MessageParam],
) -> Unit raise @wire.WireError {
  self.validate_peer_request_id(rid)
  for p in params {
    if !is_update_param_allowed_for_kind(lane.kind, p.ptype) {
      raise @wire.WireError(
        @wire.err_invalid_parameter,
        "parameter 0x\{p.ptype} not allowed in REQUEST_UPDATE for request kind 0x\{lane.kind}",
      )
    }
  }
  lane.last_auth_tokens = self.process_message_auth_tokens(params)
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
          self.release_tx_alias(a)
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
pub fn MoqtSession::on_stream_reset(
  self : MoqtSession,
  sid : UInt64,
  code~ : UInt64 = @wire.reset_delivery_timeout,
) -> Unit {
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
      if self.uni_get(sid) is Some(slot) {
        let sub_info = match slot.lane {
          SubgroupData(r) =>
            Some((r.hdr.track_alias, r.hdr.group_id, r.effective_subgroup_id()))
          FetchData(r) => {
            self.emit(FetchReset(stream_id=sid, request_id=r.request_id, code~))
            None
          }
          _ => None
        }
        self.uni_remove(sid)
        self.act(ReleaseStream(sid))
        if sub_info is Some((ta, gid, sgid)) {
          self.emit(
            SubgroupReset(
              stream_id=sid,
              track_alias=ta,
              group_id=gid,
              subgroup_id=sgid,
              code~,
            ),
          )
        }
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
      self.act(ResetStream(sid, @wire.reset_cancelled))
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
    for p in params {
      if !is_update_param_allowed_for_kind(lane.kind, p.ptype) {
        return false
      }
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
  details~ : Array[@wire.KeyValuePair] = [],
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
      RequestError(error_code~, retry_interval_ms~, reason~, details~),
    )
    if initial {
      lane.responded = true
      lane.failed = true
      lane.complete = false
      self.release_rejected_lane_rx(lane)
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
      self.release_tx_alias(a)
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
