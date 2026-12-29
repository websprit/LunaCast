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
    self.mark_session_terminated(session_id)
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
  self.reject_connect(session_id, status, pc.fin)
  true
}

///|
fn H3WebTransportServer::remove_pending_connect(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Unit {
  self.pending_connects.remove(session_id)
  if !self.control_got_settings {
    for i, sid in self.awaiting_settings_order {
      if sid == session_id {
        ignore(self.awaiting_settings_order.remove(i))
        break
      }
    }
  }
}

///|
fn H3WebTransportServer::reject_connect(
  self : H3WebTransportServer,
  session_id : UInt64,
  status : String,
  fin : Bool,
) -> Unit {
  self.remove_pending_connect(session_id)
  self.mark_session_terminated(session_id)
  self.reject_http_stream(session_id, status, fin)
  self.teardown_session_children(session_id)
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
