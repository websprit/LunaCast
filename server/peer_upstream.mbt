///|
/// Upstream Request & Fetch Proxy Coordination (`draft-ietf-moq-transport-23` §3.2.3, §3.4, §7.5):
/// - Shared upstream `SUBSCRIBE` / `UNSUBSCRIBE` / `NEW_GROUP_REQUEST` action dispatcher
/// - Upstream `FETCH` cache-miss proxy (`UpstreamFetchProxy`) streaming objects end-to-end
/// - `FILL_PARAMETERS (0x23)` Fill Fetch Streams (`FETCH_HEADER` unidirectional streams)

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
fn params_include_properties(params : Array[@wire.MessageParam]) -> Bool {
  for p in params {
    if p.ptype == @wire.param_include_properties && p.value is @wire.U8(b'\x00') {
      return false
    }
  }
  true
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
/// Fail a single in-flight `UpstreamPull` and notify all waiting downstream subscribers,
/// forwarding `details` (required when `error_code == REDIRECT` per `draft-23` §9.4.2.1).
fn fail_upstream_pull(
  pull : UpstreamPull,
  error_code : UInt64,
  reason : Bytes,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  details~ : Array[@wire.KeyValuePair] = [],
  on_ws_pull_err~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Bytes,
    Array[@wire.KeyValuePair],
  ) -> Unit = (_, _, _, _, _) => (),
) -> Unit {
  pull.cancel_remaining(now_us, find_conn_by_peer)
  let (error_code, reason) = if pull.routes.refusal !=
    @wire.req_err_does_not_exist &&
    error_code == @wire.req_err_does_not_exist {
    (pull.routes.refusal, b"not all upstream candidates could be checked")
  } else {
    (error_code, reason)
  }
  for w in pull.waiters {
    let (w_peer, w_sid) = (w.peer, w.stream)
    guard relay.subscription_track(w_peer, w.request) == Some(pull.track) &&
      relay.unsubscribe(w_peer, w.request) else {
      continue
    }
    if w.complete_sibling(Err(error_code)) {
      continue
    }
    if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
      ignore(w_conn.remove_req_stream(w_sid))
      ignore(w_conn.moqt.respond_error(w_sid, error_code, reason~, details~))
      w_conn.flush_moqt(w_sess, now_us)
    } else {
      on_ws_pull_err(w_peer, w_sid, error_code, reason, details)
    }
  }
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
/// Shared upstream action dispatcher supporting subscribe, cancel, and deduplicated `NEW_GROUP_REQUEST`.
fn dispatch_upstream_action(
  uact : @relay.UpstreamAction,
  now_us : Int64,
  now_ms : UInt64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  relay : @relay.RelayEngine,
  ws_peers~ : Map[@relay.PeerId, ActiveWsPeer],
  on_opened_pull~ : (ActivePeerConn, UInt64) -> Unit = (_, _) => (),
  on_open_failed~ : () -> Unit = () => (),
) -> Unit {
  match uact {
    @relay.SubscribeUpstream(peer=up_peer, track_id=tid, track=utr, filter~) => {
      let mut started = None
      let open = fn(peer : @relay.PeerId) {
        guard find_conn_by_peer(peer) is Some((conn, sess)) &&
          !conn.closed &&
          sess.is_active() else {
          return false
        }
        if conn.find_inflight_pull(tid) is Some(existing) {
          on_opened_pull(conn, existing)
          return true
        }
        let skipped = if peer == up_peer { None } else { Some(up_peer) }
        guard conn.start_pull(sess, tid, utr, filter, now_us, now_ms, skipped?)
          is Some(pull) else {
          return false
        }
        started = Some(pull)
        on_opened_pull(conn, pull.srv_bsid)
        true
      }
      // A disconnected owner or exhausted QUIC stream credit cannot
      // host a request to be retried on the next timer tick.
      if !open(up_peer) && !relay.retry_pending_pull(tid, up_peer, [], open) {
        on_open_failed()
      } else if started is Some(pull) {
        pull.ask_publishers(relay, now_us, find_conn_by_peer)
      }
    }
    @relay.UnsubscribeUpstream(peer=up_peer, track_id=tid, ..) =>
      if find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) {
        let mut i = 0
        while i < up_conn.upstream_pulls.length() {
          if up_conn.upstream_pulls[i].track_id == tid {
            let pull = up_conn.upstream_pulls.remove(i)
            pull.cancel_remaining(now_us, find_conn_by_peer)
            ignore(up_conn.moqt.cancel_request(pull.srv_bsid))
            up_conn.flush_moqt(up_sess, now_us)
            return
          }
          i += 1
        }
        let mut j = 0
        while j < up_conn.req_streams.length() {
          if up_conn.req_streams[j].1 is UpstreamSub(utid, _, rx_alias) &&
            utid == tid {
            let bsid = up_conn.req_streams[j].0
            ignore(up_conn.remove_req_stream(bsid))
            relay.unregister_publisher(up_peer, rx_alias)
            ignore(up_conn.moqt.cancel_request(bsid))
            up_conn.flush_moqt(up_sess, now_us)
            return
          }
          j += 1
        }
      }
    @relay.RequestNewGroupUpstream(
      peer=up_peer,
      track_id=tid,
      track=utr,
      requested_group~,
    ) => {
      let upd_params : Array[@wire.MessageParam] = [
        {
          ptype: @wire.param_new_group_request,
          value: @wire.VarInt(requested_group),
        },
      ]
      let mut delivered = false
      if find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) &&
        !up_conn.closed {
        let mut target_bsid : UInt64? = None
        for entry in up_conn.req_streams {
          match entry.1 {
            UpstreamSub(utid, _, _) if utid == tid => {
              target_bsid = Some(entry.0)
              break
            }
            PubTrack(ptr, _) if ptr == utr => {
              target_bsid = Some(entry.0)
              break
            }
            _ => ()
          }
        }
        if target_bsid is Some(bsid) &&
          up_conn.moqt.send_request_update(bsid, upd_params) is Some(_) {
          delivered = true
          up_conn.flush_moqt(up_sess, now_us)
        }
      } else if ws_peers.get(up_peer) is Some(wp) {
        delivered = (wp.send_track_update_fn)(utr, upd_params)
      }
      if !delivered {
        relay.reject_new_group(uact)
      }
      trace_group_update(utr, requested_group, delivered)
    }
  }
}

///|
fn deliver_ns_notify_to_peer(
  note : @relay.NamespaceNotify,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  on_ws_ns~ : (@relay.NamespaceNotify) -> Unit = _ => (),
) -> Unit {
  match note {
    @relay.Announced(peer~, request_id~, suffix~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubNamespace(rid, _) && rid == request_id {
            ignore(
              target_conn.moqt.send_namespace_msg(
                entry.0,
                @wire.ControlMsg::Namespace(suffix~, params=[]),
              ),
            )
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      } else {
        on_ws_ns(note)
      }
    @relay.Done(peer~, request_id~, suffix~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubNamespace(rid, _) && rid == request_id {
            ignore(
              target_conn.moqt.send_namespace_msg(
                entry.0,
                @wire.ControlMsg::NamespaceDone(suffix~),
              ),
            )
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      } else {
        on_ws_ns(note)
      }
  }
}

///|
/// Public helper routing `RelayEngine::DownstreamControl` (`PublishDone`, `InitiatePublish`
/// & `PublishStateChanged`) to the target peer's `MoqtSession` and flushing QUIC output.
fn deliver_downstream_ctrl_to_peer(
  dc : @relay.DownstreamControl,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  on_ws_dc~ : (@relay.DownstreamControl) -> Unit = _ => (),
) -> Unit {
  match dc {
    @relay.PublishDone(peer~, req_id~, status_code~, stream_count~, reason~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubSubscribe(rid) && rid == req_id {
            ignore(
              target_conn.moqt.send_publish_done(
                entry.0,
                status_code,
                stream_count,
                reason~,
              ),
            )
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      } else {
        on_ws_dc(dc)
      }
    @relay.InitiatePublish(
      peer~,
      subscribe_tracks_req_id~,
      sub_req_id~,
      track~,
      tx_alias~,
      largest~,
      params=init_params,
      track_properties~,
    ) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        let send_skipped = fn() -> Unit {
          for entry in target_conn.req_streams {
            if entry.1 is SubTracks(rid, pfx) && rid == subscribe_tracks_req_id {
              let pfx_len = pfx.parts.length()
              let sfx_parts : Array[Bytes] = []
              for i = pfx_len; i < track.track_ns.parts.length(); i = i + 1 {
                sfx_parts.push(track.track_ns.parts[i])
              }
              ignore(
                target_conn.moqt.send_namespace_msg(
                  entry.0,
                  @wire.ControlMsg::PublishSkipped(
                    suffix={ parts: sfx_parts, },
                    name=track.name,
                  ),
                ),
              )
              target_conn.flush_moqt(target_sess, now_us)
              break
            }
          }
        }
        if target_conn.req_streams.length() >= max_req_streams_per_conn {
          send_skipped()
          return
        }
        if target_conn.open_app_bidi_stream(target_sess) is Some(srv_bsid) {
          let params : Array[@wire.MessageParam] = [
            {
              ptype: @wire.param_subscribe_tracks_id,
              value: @wire.VarInt(subscribe_tracks_req_id),
            },
          ]
          for p in init_params {
            if p.ptype != @wire.param_subscribe_tracks_id &&
              p.ptype != @wire.param_largest_object {
              params.push(p)
            }
          }
          if largest is Some((lg, lo)) {
            params.push({
              ptype: @wire.param_largest_object,
              value: @wire.Loc({ group: lg, object: lo, }),
            })
          }
          let wire_rid = target_conn.moqt.next_request_id()
          let pub_msg = @wire.ControlMsg::Publish(
            request_id=wire_rid,
            track~,
            track_alias=tx_alias,
            params~,
            track_properties~,
          )
          if target_conn.moqt.send_request(srv_bsid, pub_msg) {
            target_conn.req_streams.push((srv_bsid, SubSubscribe(sub_req_id)))
            target_conn.flush_moqt(target_sess, now_us)
          } else {
            target_sess.reset(srv_bsid, @wire.err_internal_error)
            send_skipped()
          }
        } else {
          send_skipped()
        }
      }
    @relay.PublishStateChanged(peer~, req_id~, params~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubSubscribe(rid) && rid == req_id {
            ignore(target_conn.moqt.send_publish_state_notify(entry.0, params))
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      } else {
        on_ws_dc(dc)
      }
  }
}

///|
/// Fail all in-flight `UpstreamPull`s and `UpstreamFetchProxy`s hosted on this peer
/// (invoked when the upstream publisher disconnects).
fn ActivePeerConn::fail_all_upstream_pulls(
  self : ActivePeerConn,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  on_ws_pull_err~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Bytes,
    Array[@wire.KeyValuePair],
  ) -> Unit = (_, _, _, _, _) => (),
) -> Unit {
  while !self.upstream_pulls.is_empty() {
    let pull = self.upstream_pulls.remove(0)
    if self.retry_pull(pull, relay, now_us, find_conn_by_peer) {
      continue
    }
    fail_upstream_pull(
      pull,
      @wire.req_err_internal_error,
      b"upstream publisher disconnected",
      relay,
      now_us,
      find_conn_by_peer,
      on_ws_pull_err~,
    )
  }
  while !self.upstream_fetches.is_empty() {
    let fp = self.upstream_fetches.remove(0)
    fail_upstream_fetch(
      fp, @wire.req_err_internal_error, b"upstream fetch peer disconnected", now_us,
      find_conn_by_peer,
    )
  }
}

///|
/// Expire any in-flight `UpstreamPull` or `UpstreamFetchProxy` past its deadline.
fn ActivePeerConn::tick_upstream_pulls(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
) -> Unit {
  if self.upstream_pulls.is_empty() && self.upstream_fetches.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut i = 0
  let mut closed_any = false
  while i < self.upstream_pulls.length() {
    let pending = self.upstream_pulls[i]
    if now_ms >= pending.routes.retry_ms &&
      self.retry_pull(pending, relay, now_us, find_conn_by_peer, silent=true) {
      ignore(self.upstream_pulls.remove(i))
      ignore(self.moqt.cancel_request(pending.srv_bsid))
      closed_any = true
    } else if now_ms >= pending.deadline_ms {
      let pull = self.upstream_pulls.remove(i)
      ignore(self.moqt.cancel_request(pull.srv_bsid))
      closed_any = true
      fail_upstream_pull(
        pull,
        @wire.req_err_timeout,
        b"upstream subscribe timed out",
        relay,
        now_us,
        find_conn_by_peer,
        on_ws_pull_err=(peer, sid, code, reason, details) => {
          if self.ws_peers.get(peer) is Some(wp) {
            (wp.pull_waiter_err_fn)(sid, code, reason, details)
          }
        },
      )
    } else {
      i += 1
    }
  }
  let mut fi = 0
  while fi < self.upstream_fetches.length() {
    if now_ms >= self.upstream_fetches[fi].deadline_ms {
      let fp = self.upstream_fetches.remove(fi)
      ignore(self.moqt.cancel_request(fp.srv_bsid))
      ignore(self.moqt.stop_fetch_data(fp.up_req_id))
      closed_any = true
      fail_upstream_fetch(
        fp, @wire.req_err_timeout, b"upstream fetch timed out", now_us, find_conn_by_peer,
      )
    } else {
      fi += 1
    }
  }
  if closed_any {
    self.flush_moqt(sess, now_us)
  }
}

///|
/// Check held `RENDEZVOUS_TIMEOUT` / cascade-wait subscriptions (§9.19.6): immediately bind any
/// subscription whose publisher has arrived, or reply `REQUEST_ERROR(TIMEOUT = 0x2)` once
/// `deadline_ms` elapses!
fn ActivePeerConn::tick_rendezvous(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  now_us : Int64,
  on_local_sub_miss~ : (@wire.FullTrackName) -> Bool = _ => false,
  find_conn_by_peer~ : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)? = _ => {
    None
  },
  find_inflight_pull_by_track~ : (@relay.TrackId) -> (ActivePeerConn, UInt64)? = _ => {
    None
  },
  on_sub_ok_ms~ : (UInt64) -> Unit = _ => (),
) -> Unit {
  if self.closed {
    return
  }
  self.tick_upstream_pulls(sess, relay, now_us, find_conn_by_peer)
  if self.pending_rendezvous.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut changed = false
  let mut idx = 0
  while idx < self.pending_rendezvous.length() {
    let rv = self.pending_rendezvous[idx]
    if rv.ready(relay, self.peer_id, now_ms, on_local_sub_miss) {
      ignore(self.pending_rendezvous.remove(idx))
      if self.check_request_auth(
          rv.stream_id,
          SubscribeTrack,
          rv.track.track_ns,
          track_name=rv.track.name,
        ) {
        ignore(
          self.execute_subscribe_once(
            sess,
            relay,
            rv.stream_id,
            rv.request_id,
            rv.track,
            rv.params,
            false,
            now_us,
            on_local_sub_miss,
            find_conn_by_peer,
            find_inflight_pull_by_track,
            started_ms=rv.created_ms,
            on_sub_ok_ms~,
          ),
        )
      }
      changed = true
      if self.closed {
        return
      }
    } else if now_ms >= rv.deadline_ms {
      ignore(self.pending_rendezvous.remove(idx))
      let err_code = if rv.is_cascade_wait {
        @wire.req_err_does_not_exist
      } else {
        @wire.req_err_timeout
      }
      let reason = if rv.is_cascade_wait {
        b"upstream cascade track unavailable"
      } else {
        b"rendezvous timeout"
      }
      ignore(self.moqt.respond_error(rv.stream_id, err_code, reason~))
      changed = true
    } else {
      idx += 1
    }
  }
  if changed {
    self.flush_moqt(sess, now_us)
  }
}

///|
/// Immediately reject any cascade-wait `PendingRendezvous` for `track` when an L3 upstream node
/// explicitly replies `REQUEST_ERROR`.
fn ActivePeerConn::fail_cascade_wait(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  track : @wire.FullTrackName,
  error_code : UInt64,
  reason : Bytes,
  now_us : Int64,
) -> Unit {
  if self.closed || self.pending_rendezvous.is_empty() {
    return
  }
  let mut changed = false
  let mut i = 0
  while i < self.pending_rendezvous.length() {
    let rv = self.pending_rendezvous[i]
    if rv.track == track && rv.is_cascade_wait {
      ignore(self.pending_rendezvous.remove(i))
      ignore(self.moqt.respond_error(rv.stream_id, error_code, reason~))
      changed = true
    } else {
      i += 1
    }
  }
  if changed {
    self.flush_moqt(sess, now_us)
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
