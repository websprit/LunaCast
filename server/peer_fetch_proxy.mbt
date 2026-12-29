///|
let max_upstream_fetches_per_conn : Int32 = 64

///|
let default_fill_timeout_ms : UInt64 = 5_000UL

///|
/// In-flight upstream `FETCH` proxy forwarding objects from an upstream publisher directly
/// onto the requesting downstream subscriber's unidirectional `FETCH_HEADER` stream (§3.2.3).
priv struct UpstreamFetchProxy {
  srv_bsid : UInt64
  up_req_id : UInt64
  down_peer : @relay.PeerId
  down_stream_id : UInt64
  down_req_id : UInt64
  inc_props : Bool
  deadline_ms : UInt64
  mut responded : Bool
  mut down_uni_sid : UInt64?
  mut fetch_eof : Bool
  repair : RepairBatch?
  pending_wire : Buffer
  writer : @wire.FetchWriter
  /// Partial object reassembly buffer when an upstream Fetch object spans multiple QUIC chunks.
  mut cur_oid : UInt64
  mut cur_gid : UInt64
  mut cur_sg : UInt64?
  mut cur_prio : Byte
  mut cur_props : Bytes
  mut cur_buf : Buffer?
  mut cur_total : Int32
}

///|
fn extract_fill_parameters(
  params : Array[@wire.MessageParam],
) -> Array[@wire.MessageParam]? {
  for p in params {
    if p.ptype == @wire.param_fill_parameters && p.value is @wire.Nested(inner) {
      return Some(inner)
    }
  }
  None
}

///|
/// Fail an in-flight `UpstreamFetchProxy`: sends `REQUEST_ERROR` if not yet accepted, otherwise
/// resets the downstream unidirectional Fetch stream cleanly (§3.2.4).
fn fail_upstream_fetch(
  fp : UpstreamFetchProxy,
  error_code : UInt64,
  reason : Bytes,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  details~ : Array[@wire.KeyValuePair] = [],
) -> Unit {
  if fp.repair is Some(batch) {
    // Publisher details are private. A REDIRECT without its mandatory
    // detail would be malformed and tear down every subscriber session.
    let code = if error_code == @wire.req_err_redirect {
      @wire.req_err_internal_error
    } else {
      error_code
    }
    for w in batch.waiters {
      if find_conn_by_peer(w.peer) is Some((down, sess)) && !down.closed {
        ignore(down.moqt.respond_error(w.sid, code))
        down.flush_moqt(sess, now_us)
      }
    }
    return
  }
  if find_conn_by_peer(fp.down_peer) is Some((d_conn, d_sess)) {
    if !fp.responded {
      ignore(
        d_conn.moqt.respond_error(
          fp.down_stream_id,
          error_code,
          reason~,
          details~,
        ),
      )
      d_conn.flush_moqt(d_sess, now_us)
    } else if fp.down_uni_sid is Some(usid) {
      d_sess.reset(usid, @wire.reset_internal_error)
    }
  }
}

///|
/// Open an upstream `FETCH` proxy on `up_conn` when local `TrackCache` reports `CacheMiss` (§3.2.3).
fn open_upstream_fetch_proxy(
  down_peer : @relay.PeerId,
  down_stream_id : UInt64,
  down_req_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  descending : Bool,
  inc_props : Bool,
  up_conn : ActivePeerConn,
  up_sess : @driver.QuicPeer,
  now_us : Int64,
  now_ms : UInt64,
  repair : VideoRepair?,
) -> Bool {
  guard !up_conn.closed else { return false }
  let batch = if repair is Some(target) {
    guard target.publisher == up_conn.peer_id else { return false }
    let waiter = target.waiter(down_peer, down_stream_id, down_req_id)
    for fp in up_conn.upstream_fetches {
      if fp.repair is Some(prev) &&
        prev.join(target, waiter, fp.deadline_ms, now_ms) {
        target.trace("join", down_req_id, 0)
        return true
      }
    }
    Some(RepairBatch::new(target, waiter))
  } else {
    None
  }
  if up_conn.upstream_fetches.length() >= max_upstream_fetches_per_conn {
    return false
  }
  let mut fill_timeout = default_fill_timeout_ms
  let fwd_params : Array[@wire.MessageParam] = []
  for p in params {
    if p.ptype == @wire.param_fill_timeout && p.value is @wire.VarInt(ms) {
      fill_timeout = if ms > 30_000UL { 30_000UL } else { ms }
    }
    if p.ptype != @wire.param_authorization_token {
      fwd_params.push(p)
    }
  }
  if fill_timeout == 0UL {
    // §9.19.4: FILL_TIMEOUT = 0 forbids waiting on upstream delivery.
    return false
  }
  guard up_conn.open_app_bidi_stream(up_sess) is Some(srv_bsid) else {
    return false
  }
  let up_req_id = up_conn.moqt.next_request_id()
  let msg = @wire.ControlMsg::Fetch(
    request_id=up_req_id,
    track~,
    params=fwd_params,
  )
  if !up_conn.moqt.send_request(srv_bsid, msg, fin=true) {
    up_sess.reset(srv_bsid, @wire.err_internal_error)
    up_sess.stop(srv_bsid, @wire.reset_cancelled)
    if up_conn.wt is Some(wt) {
      ignore(wt.release_bidi_stream(srv_bsid))
    }
    up_conn.queue_release(up_sess, srv_bsid, now_us)
    return false
  }
  up_conn.upstream_fetches.push({
    srv_bsid,
    up_req_id,
    down_peer,
    down_stream_id,
    down_req_id,
    inc_props,
    deadline_ms: now_ms + fill_timeout,
    responded: false,
    down_uni_sid: None,
    fetch_eof: false,
    repair: batch,
    pending_wire: Buffer(capacity=256),
    writer: @wire.FetchWriter::new(descending~),
    cur_oid: 0UL,
    cur_gid: 0UL,
    cur_sg: None,
    cur_prio: b'\x80',
    cur_props: b"",
    cur_buf: None,
    cur_total: 0,
  })
  if repair is Some(target) {
    target.trace("upstream", down_req_id, 0)
  }
  up_conn.flush_moqt(up_sess, now_us)
  true
}

///|
fn UpstreamFetchProxy::emit_wire(
  self : UpstreamFetchProxy,
  chunk : Bytes,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
) -> Unit {
  if chunk.is_empty() {
    return
  }
  match self.down_uni_sid {
    Some(usid) =>
      if find_conn_by_peer(self.down_peer) is Some((_, d_sess)) {
        d_sess.write(usid, chunk, fin=false)
      }
    None =>
      // Unidirectional FETCH_HEADER stream arrived before bidirectional REQUEST_OK:
      // buffer up to 4 MiB and flush atomically when REQUEST_OK opens `down_uni_sid`!
      if self.pending_wire.length() + chunk.length() <= 4_194_304 {
        self.pending_wire.write_bytesview(chunk[:])
      }
  }
}

///|
/// Forward one object chunk decoded from an upstream `FETCH` stream onto the waiting downstream
/// subscriber's unidirectional `FETCH_HEADER` stream.
fn ActivePeerConn::forward_upstream_fetch_chunk(
  self : ActivePeerConn,
  ch : @wire.ObjectChunk,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
) -> Unit {
  for fp in self.upstream_fetches {
    if fp.up_req_id != ch.request_id {
      continue
    }
    if fp.repair is Some(batch) && !batch.accept_chunk(ch) {
      return
    }
    let out = Buffer(capacity=ch.data.length() + 48)
    let sg_opt : UInt64? = Some(ch.subgroup_id)
    if ch.status != @wire.obj_status_normal {
      let wrote = try {
        if ch.status == @wire.obj_status_end_of_group {
          fp.writer.write_end(out, false)
        } else if ch.status == @wire.obj_status_end_of_track {
          fp.writer.write_end(out, true)
        } else if ch.status == @wire.fetch_end_of_nonexistent_range ||
          ch.status == @wire.fetch_end_of_unknown_range ||
          ch.status == @wire.fetch_end_of_gone_range ||
          ch.status == @wire.fetch_end_of_timed_out_range {
          fp.writer.write_end_of_range(
            out,
            ch.status,
            ch.group_id,
            ch.object_id,
          )
        }
        true
      } catch {
        _ => false
      }
      if wrote && out.length() > 0 {
        fp.emit_wire(out.to_bytes(), find_conn_by_peer)
      }
      return
    }
    // Single-chunk complete object fast path.
    if ch.offset == 0 && ch.data.length() == ch.payload_len {
      let wrote = try {
        fp.writer.write_object(
          out,
          ch.group_id,
          sg_opt,
          ch.object_id,
          ch.priority,
          ch.properties,
          ch.data,
        )
        true
      } catch {
        _ => false
      }
      if wrote && out.length() > 0 {
        fp.emit_wire(out.to_bytes(), find_conn_by_peer)
      }
      return
    }
    // Multi-chunk object bounded reassembly (cap 2 MiB per fetched object).
    if ch.offset == 0 {
      if ch.payload_len > 2_097_152 {
        fp.cur_buf = None
        return
      }
      let b = Buffer(capacity=ch.payload_len)
      b.write_bytesview(ch.data)
      fp.cur_gid = ch.group_id
      fp.cur_oid = ch.object_id
      fp.cur_sg = sg_opt
      fp.cur_prio = ch.priority
      fp.cur_props = ch.properties.to_owned()
      fp.cur_buf = Some(b)
      fp.cur_total = ch.payload_len
    } else if fp.cur_buf is Some(b) &&
      fp.cur_gid == ch.group_id &&
      fp.cur_oid == ch.object_id {
      b.write_bytesview(ch.data)
      if b.length() >= fp.cur_total {
        let full_pay = b.to_bytes()
        fp.cur_buf = None
        let wrote = try {
          fp.writer.write_object(
            out,
            fp.cur_gid,
            fp.cur_sg,
            fp.cur_oid,
            fp.cur_prio,
            fp.cur_props[:],
            full_pay[:],
          )
          true
        } catch {
          _ => false
        }
        if wrote && out.length() > 0 {
          fp.emit_wire(out.to_bytes(), find_conn_by_peer)
        }
      }
    }
    return
  }
}

///|
/// Emit a `draft-23` §3.4 Fill Fetch Stream (`FETCH_HEADER(fill_req_id)`) when an unpaused
/// `SUBSCRIBE` or `REQUEST_UPDATE` carries `FILL_PARAMETERS (0x23)`.
fn ActivePeerConn::emit_fill_fetch_stream(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  sub_req_id : UInt64,
  fill_req_id : UInt64,
  track : @wire.FullTrackName,
  sub_params : Array[@wire.MessageParam],
  fill_params : Array[@wire.MessageParam],
  now_ms : UInt64,
) -> Unit {
  // Check whether subscription itself is paused (§3.4.1: paused subscriptions open NO fill stream).
  for p in sub_params {
    if p.ptype == @wire.param_paused && p.value is @wire.U8(b'\x01') {
      return
    }
  }
  guard relay.query_track_status(track) is Some(Some((lg, lo))) else { return }
  let mut desc = false
  let mut fill_flt : @wire.LocationFilter? = None
  for p in sub_params {
    if p.ptype == @wire.param_group_order && p.value is @wire.U8(b'\x02') {
      desc = true
    } else if p.ptype == @wire.param_location_filter &&
      p.value is @wire.LocFilter(lf) {
      fill_flt = Some(lf)
    }
  }
  for p in fill_params {
    if p.ptype == @wire.param_group_order && p.value is @wire.U8(b'\x02') {
      desc = true
    } else if p.ptype == @wire.param_group_order && p.value is @wire.U8(b'\x01') {
      desc = false
    } else if p.ptype == @wire.param_location_filter &&
      p.value is @wire.LocFilter(lf) {
      fill_flt = Some(lf)
    }
  }
  // Convert relative / None fill filters into an absolute range capped at `Largest Object` (§3.4).
  let abs_flt : @wire.LocationFilter = match fill_flt {
    None =>
      {
        filter_type: @wire.loc_filter_absolute_range,
        start_group: 0UL,
        start_object: 0UL,
        end_group_delta: lg,
        end_object: lo,
      }
    Some(lf) =>
      if lf.filter_type == @wire.loc_filter_none {
        {
          filter_type: @wire.loc_filter_absolute_range,
          start_group: 0UL,
          start_object: 0UL,
          end_group_delta: lg,
          end_object: lo,
        }
      } else if lf.filter_type == @wire.loc_filter_relative_start {
        // `start_group` in RelativeStart is groups back from Largest Group (1 => current group).
        let back = if lf.start_group > 0UL { lf.start_group - 1UL } else { 0UL }
        let sg = if lg >= back { lg - back } else { 0UL }
        {
          filter_type: @wire.loc_filter_absolute_range,
          start_group: sg,
          start_object: 0UL,
          end_group_delta: lg - sg,
          end_object: lo,
        }
      } else if lf.filter_type == @wire.loc_filter_next_object {
        return
      } else {
        lf
      }
  }
  let fbuf = Buffer(capacity=1024)
  if relay.handle_fetch(
      self.peer_id,
      fill_req_id,
      track,
      abs_flt,
      descending=desc,
      now_ms~,
      params=fill_params,
      inherit_sub_req_id=Some(sub_req_id),
      fbuf,
    )
    is @relay.ServedFromCache(objects_written~, ..) &&
    objects_written > 0 {
    let (fsid, _) = self.open_app_uni_stream(sess)
    sess.write(fsid, fbuf.to_bytes(), fin=true)
  }
}

///|
/// Parse standard `FETCH` request parameters (`LOCATION_FILTER`, `GROUP_ORDER`,
/// `INCLUDE_PROPERTIES`, and rejection of disabled Range Filters `0x25..0x29`).
fn parse_fetch_params(
  params : Array[@wire.MessageParam],
) -> (@wire.LocationFilter, Bool, Bool, Bool) {
  let mut filter : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  let mut desc = false
  let mut inc_props = true
  let mut bad_filter = false
  for p in params {
    if p.ptype == @wire.param_location_filter && p.value is @wire.LocFilter(lf) {
      filter = lf
    } else if p.ptype == @wire.param_group_order && p.value is @wire.U8(b'\x02') {
      desc = true
    } else if p.ptype == @wire.param_include_properties &&
      p.value is @wire.U8(b'\x00') {
      inc_props = false
    } else if p.ptype == @wire.param_track_property_filter {
      bad_filter = true
    }
  }
  (filter, desc, inc_props, bad_filter)
}
