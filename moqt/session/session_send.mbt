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
        lane.fill_descending = group_order_descending(params)
        if lane.fill_order(params) is Some(desc) {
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
    if lane.fill_order(params) is Some(desc) {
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
