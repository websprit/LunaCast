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
  let mut has_extra_auth_cache_sz = false
  let mut has_extra_filter_ranges = false
  for kv in extra_options {
    if kv.key() == @wire.setup_opt_max_auth_token_cache_size {
      has_extra_auth_cache_sz = true
    } else if kv.key() == @wire.setup_opt_max_filter_ranges {
      has_extra_filter_ranges = true
    }
  }
  if self.max_auth_token_cache_size > 0UL && !has_extra_auth_cache_sz {
    opts.push(
      IntPair(
        @wire.setup_opt_max_auth_token_cache_size,
        self.max_auth_token_cache_size,
      ),
    )
  }
  if self.max_filter_ranges > 0UL && !has_extra_filter_ranges {
    opts.push(
      IntPair(@wire.setup_opt_max_filter_ranges, self.max_filter_ranges),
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
  let mut saw_path = false
  let mut saw_authority = false
  let mut saw_max_updates = false
  let mut saw_max_auth_cache = false
  let mut saw_max_filter_ranges = false
  let mut saw_max_ctrl = false
  for kv in opts {
    match kv {
      BytesPair(k, _) if k == @wire.setup_opt_path => {
        if saw_path {
          raise @wire.WireError(
            @wire.err_malformed_key_value, "duplicate PATH setup option",
          )
        }
        saw_path = true
        if self.role == Client || self.transport == WebTransport {
          raise @wire.WireError(@wire.err_invalid_path, "PATH not allowed here")
        }
      }
      BytesPair(k, _) if k == @wire.setup_opt_authority => {
        if saw_authority {
          raise @wire.WireError(
            @wire.err_malformed_key_value, "duplicate AUTHORITY setup option",
          )
        }
        saw_authority = true
        if self.role == Client || self.transport == WebTransport {
          raise @wire.WireError(
            @wire.err_invalid_authority, "AUTHORITY not allowed here",
          )
        }
      }
      IntPair(k, v) if k == @wire.setup_opt_max_request_updates => {
        if saw_max_updates {
          raise @wire.WireError(
            @wire.err_malformed_key_value, "duplicate MAX_REQUEST_UPDATES setup option",
          )
        }
        saw_max_updates = true
        self.peer_max_request_updates = v
      }
      IntPair(k, v) if k == @wire.setup_opt_max_auth_token_cache_size => {
        if saw_max_auth_cache {
          raise @wire.WireError(
            @wire.err_malformed_key_value, "duplicate MAX_AUTH_TOKEN_CACHE_SIZE setup option",
          )
        }
        saw_max_auth_cache = true
        self.peer_max_auth_token_cache_size = v
      }
      IntPair(k, v) if k == @wire.setup_opt_max_filter_ranges => {
        if saw_max_filter_ranges {
          raise @wire.WireError(
            @wire.err_malformed_key_value, "duplicate MAX_FILTER_RANGES setup option",
          )
        }
        saw_max_filter_ranges = true
        self.peer_max_filter_ranges = v
      }
      BytesPair(k, b) if k == @wire.setup_opt_max_control_message_size => {
        if saw_max_ctrl {
          raise @wire.WireError(
            @wire.err_malformed_key_value, "duplicate MAX_CONTROL_MESSAGE_SIZE setup option",
          )
        }
        saw_max_ctrl = true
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
  self.process_setup_auth_tokens(opts)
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
  self.act(WriteControl(bytes))
  self.local_goaway = true
  if timeout_ms > 0UL {
    let dl = if timeout_ms > 0xFFFF_FFFF_FFFF_FFFFUL - now_ms {
      0xFFFF_FFFF_FFFF_FFFFUL
    } else {
      now_ms + timeout_ms
    }
    self.goaway_deadline_ms = Some(dl)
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
      subgroup_id=r.effective_subgroup_id(),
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
      match self.take_fetch_target(rid) {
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
  if self.state is Closed(_) {
    return false
  }
  match self.uni_get(sid) {
    Some(_) => {
      self.mark_discard_uni(sid)
      self.act(StopSending(sid, code))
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
    Some(entry) =>
      if entry.track == track {
        entry.refs += 1
        true
      } else {
        false
      }
    None => {
      self.tx_aliases[track_alias] = { track, refs: 1, }
      true
    }
  }
}

///|
fn MoqtSession::release_tx_alias(
  self : MoqtSession,
  track_alias : UInt64,
) -> Unit {
  match self.tx_aliases.get(track_alias) {
    Some(entry) =>
      if entry.refs <= 1 {
        self.tx_aliases.remove(track_alias)
      } else {
        entry.refs -= 1
      }
    None => ()
  }
}

// ---------------------------------------------------------------------------
// Request streams (§6.4.2, §9)
// ---------------------------------------------------------------------------

///|
/// The request and FETCH data streams have no cross-stream delivery order.
/// Keep just the expected group order, never the lane or any payload. Limit
/// outstanding late streams even when a peer acknowledges without sending.
fn MoqtSession::retire_fetch_target(
  self : MoqtSession,
  lane : ReqLane,
  id : UInt64,
) -> Unit {
  guard self.fetch_targets.remove_and_get(id) is Some(desc) else { return }
  guard lane.local_initiated &&
    lane.kind == @wire.msg_fetch &&
    lane.responded &&
    !lane.aborted &&
    !lane.failed &&
    lane.complete &&
    self.max_data_streams > 0 else {
    return
  }
  if self.late_fetch_targets.length() >= self.max_data_streams {
    if self.late_fetch_targets.keys().next() is Some(oldest) {
      self.late_fetch_targets.remove(oldest)
    }
  }
  self.late_fetch_targets[id] = desc
}

///|
fn MoqtSession::take_fetch_target(self : MoqtSession, rid : UInt64) -> Bool? {
  match self.fetch_targets.remove_and_get(rid) {
    Some(order) => Some(order)
    None => self.late_fetch_targets.remove_and_get(rid)
  }
}

///|
/// Abandon the data side of a FETCH by Request ID. Its bidirectional
/// request may already have closed successfully, or a FETCH_HEADER may
/// have arrived without any object bytes. Do not stop unrelated streams.
pub fn MoqtSession::stop_fetch_data(self : MoqtSession, rid : UInt64) -> Bool {
  if self.take_fetch_target(rid) is Some(_) {
    return true
  }
  for slot in self.fast_uni {
    if slot is Some(s) && s.lane is FetchData(r) && r.request_id == rid {
      return self.stop_data_stream(s.sid)
    }
  }
  for sid, s in self.overflow_uni {
    if s.lane is FetchData(r) && r.request_id == rid {
      return self.stop_data_stream(sid)
    }
  }
  false
}
