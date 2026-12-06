///|
/// Optional WebSocket `QMUX-v1` Stream-Multiplexing Fallback Transport (`GET /ws`):
/// - Inspired by `moq` (`qmux`): carries full MOQT `draft-23` bidirectional request streams,
///   unidirectional Subgroup/Fetch data streams, and Datagrams over a single TCP/TLS WebSocket
///   connection when corporate firewalls block UDP 443!
/// - Unified with the QUIC/WebTransport control & cascade plane:
///   * Bounded frame reads (`<= 256 KiB` against `read_all` OOM)
///   * Full L2/L3 cascade integration (`notify_local_publish`, `push_to_sibling_sinks`, `handle_sub_miss`)
///   * `RENDEZVOUS_TIMEOUT` hold queue, `REQUEST_UPDATE` re-authorization, `PublishDone`, `PublishNamespace`
///   * Live `/kick` revocation disconnect, `GOAWAY` graceful drain, and JWT `max_bitrate_bps` rate cap

///|
let max_ws_qmux_frame_bytes : Int32 = 262_144

///|
pub let qmux_frame_stream_data : Byte = b'\x01'

///|
pub let qmux_frame_reset_stream : Byte = b'\x02'

///|
pub let qmux_frame_stop_sending : Byte = b'\x03'

///|
pub let qmux_frame_datagram : Byte = b'\x04'

///|
pub let qmux_frame_close : Byte = b'\x05'

///|
#derive(Eq, Debug)
pub(all) enum QmuxFrame {
  StreamData(stream_id~ : UInt64, fin~ : Bool, data~ : Bytes)
  ResetStream(stream_id~ : UInt64, code~ : UInt64)
  StopSending(stream_id~ : UInt64, code~ : UInt64)
  Datagram(data~ : Bytes)
  Close(code~ : UInt64, reason~ : Bytes)
}

///|
pub fn encode_qmux_frame(frame : QmuxFrame) -> Bytes {
  let buf = Buffer(capacity=64)
  match frame {
    StreamData(stream_id~, fin~, data~) => {
      buf.write_byte(qmux_frame_stream_data)
      @wire.write_varint(buf, stream_id)
      buf.write_byte(if fin { b'\x01' } else { b'\x00' })
      buf.write_bytesview(data[:])
    }
    ResetStream(stream_id~, code~) => {
      buf.write_byte(qmux_frame_reset_stream)
      @wire.write_varint(buf, stream_id)
      @wire.write_varint(buf, code)
    }
    StopSending(stream_id~, code~) => {
      buf.write_byte(qmux_frame_stop_sending)
      @wire.write_varint(buf, stream_id)
      @wire.write_varint(buf, code)
    }
    Datagram(data~) => {
      buf.write_byte(qmux_frame_datagram)
      buf.write_bytesview(data[:])
    }
    Close(code~, reason~) => {
      buf.write_byte(qmux_frame_close)
      @wire.write_varint(buf, code)
      buf.write_bytesview(reason[:])
    }
  }
  buf.to_bytes()
}

///|
pub fn decode_qmux_frame(raw : BytesView) -> QmuxFrame? {
  if raw.length() == 0 {
    return None
  }
  let kind = raw.unsafe_get(0)
  let mut off = 1
  if kind == qmux_frame_stream_data {
    guard @wire.decode_varint(raw[off:]) is Some((sid, u1)) else { return None }
    off += u1
    if off >= raw.length() {
      return None
    }
    let fin = (raw.unsafe_get(off).to_int() & 1) != 0
    off += 1
    Some(StreamData(stream_id=sid, fin~, data=raw[off:].to_owned()))
  } else if kind == qmux_frame_reset_stream {
    guard @wire.decode_varint(raw[off:]) is Some((sid, u1)) else { return None }
    off += u1
    guard @wire.decode_varint(raw[off:]) is Some((code, u2)) else {
      return None
    }
    if off + u2 != raw.length() {
      return None
    }
    Some(ResetStream(stream_id=sid, code~))
  } else if kind == qmux_frame_stop_sending {
    guard @wire.decode_varint(raw[off:]) is Some((sid, u1)) else { return None }
    off += u1
    guard @wire.decode_varint(raw[off:]) is Some((code, u2)) else {
      return None
    }
    if off + u2 != raw.length() {
      return None
    }
    Some(StopSending(stream_id=sid, code~))
  } else if kind == qmux_frame_datagram {
    Some(Datagram(data=raw[off:].to_owned()))
  } else if kind == qmux_frame_close {
    guard @wire.decode_varint(raw[off:]) is Some((code, u1)) else {
      return None
    }
    off += u1
    Some(Close(code~, reason=raw[off:].to_owned()))
  } else {
    None
  }
}

///|
/// Upgrade an incoming HTTP `GET /ws` request into a full MOQT `draft-23` over WebSocket `QMUX-v1`
/// session backed by `rt.relay`, `rt.auth`, and the L2/L3 cascade & SFU runtime!
async fn handle_ws_qmux_session(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  req : @http.Request,
  conn : @http.ServerConnection,
) -> Unit {
  let clock = ctx.clock
  if !rt.cfg.allowed_origins.is_empty() {
    let origin_ok = match
      req.headers.get(@http.CaseInsensitiveString("origin")) {
      Some(orig) => {
        let mut hit = false
        for allow in rt.cfg.allowed_origins {
          if allow == "*" || allow == orig {
            hit = true
            break
          }
        }
        hit
      }
      None => !rt.cfg.require_origin
    }
    if !origin_ok {
      let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
        (@http.CaseInsensitiveString("content-type"), "application/json"),
      ])
      conn.send_response(403, "Forbidden", extra_headers=hdrs)
      conn.write(json_err("websocket origin not allowed"))
      conn.end_response()
      return
    }
  }
  let ws_opt = Some(@websocket.Conn::from_http_server(req, conn)) catch {
    e => if @async.is_being_cancelled() { raise e } else { None }
  }
  guard ws_opt is Some(ws) else { return }
  defer ws.close()

  guard rt.relay.add_peer() is Some(peer_id) else {
    ws.send_close(code=InternalError, reason="peer capacity full") catch {
      e => if @async.is_being_cancelled() { raise e } else { () }
    }
    return
  }
  let ws_pub_tracks : Array[@wire.FullTrackName] = []
  let ws_pub_prefixes : Array[@wire.TrackNamespace] = []
  defer {
    rt.ws_peers.remove(peer_id)
    let end_us = clock.now_us()
    let end_ms = (end_us / 1000L).reinterpret_as_uint64()
    let find_conn = fn(pid : @relay.PeerId) { rt.find_conn_by_peer(pid) }
    ignore(
      rt.relay.remove_peer(
        peer_id,
        on_notify=note => deliver_ns_notify_to_peer(note, end_us, find_conn),
        on_downstream=dc => {
          deliver_downstream_ctrl_to_peer(dc, end_us, find_conn)
        },
      ),
    )
    for pfx in ws_pub_prefixes {
      rt.remove_local_ns_if_unused(pfx, ctx.pending_ns_withdraws)
    }
    for tr in ws_pub_tracks {
      rt.on_sfu_track_unpublished(tr, end_ms)
      rt.close_sibling_sinks_for_track(tr)
      rt.remove_local_ns_if_unused(tr.track_ns, ctx.pending_ns_withdraws)
    }
  }

  let moqt = @session.MoqtSession::new(
    Server,
    transport=WebTransport,
    max_data_streams=64,
    max_request_streams=32,
    implementation=b"lunacast-ws-qmux/0.1.0",
  )
  let ctrl_sid = 3UL
  let mut next_srv_uni = 7UL
  let pacer_uni_map : Map[UInt64, UInt64] = Map([])
  let req_streams : Array[(UInt64, SubStreamKind)] = []
  let pending_rv : Array[PendingRendezvous] = []
  let mut max_bitrate_bps = 0L
  let mut rate_tokens_bytes = 0L
  let mut rate_last_ms = 0UL
  let mut goaway_sent = false
  let mut closed = false
  let mut kick_close_code : UInt64? = None

  let send_frame = async fn(fr : QmuxFrame) -> Bool {
    let wire = encode_qmux_frame(fr)
    let ok = Some(ws.send_binary(wire[:])) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    if ok is None {
      closed = true
      false
    } else {
      true
    }
  }

  let flush_moqt_ws = async fn() -> Unit {
    for act in moqt.take_actions() {
      match act {
        @session.WriteControl(b) =>
          ignore(send_frame(StreamData(stream_id=ctrl_sid, fin=false, data=b)))
        @session.WriteStream(sid, b, fin) =>
          ignore(send_frame(StreamData(stream_id=sid, fin~, data=b)))
        @session.ResetStream(sid, code) =>
          ignore(send_frame(ResetStream(stream_id=sid, code~)))
        @session.StopSending(sid, code) =>
          ignore(send_frame(StopSending(stream_id=sid, code~)))
        @session.CloseSession(code, reason) => {
          ignore(
            send_frame(
              Close(code~, reason=@cluster.string_to_utf8_bytes(reason)),
            ),
          )
          closed = true
        }
        @session.ReleaseStream(_) => ()
      }
    }
  }

  let pump_media_ws = async fn(now_ms : UInt64) -> Unit {
    if closed || moqt.state() != Established {
      return
    }
    if max_bitrate_bps > 0L {
      let bytes_per_sec = max_bitrate_bps / 8L
      let burst = if bytes_per_sec / 4L > 4096L {
        bytes_per_sec / 4L
      } else {
        4096L
      }
      if rate_last_ms == 0UL {
        rate_tokens_bytes = burst
        rate_last_ms = now_ms
      } else if now_ms > rate_last_ms {
        let dt = (now_ms - rate_last_ms).reinterpret_as_int64()
        let refill = bytes_per_sec * dt / 1000L
        let next_tok = rate_tokens_bytes + refill
        rate_tokens_bytes = if next_tok > burst { burst } else { next_tok }
        rate_last_ms = now_ms
      }
      if rate_tokens_bytes <= 0L {
        return
      }
    }
    let mut ops = 0
    while ops < 64 && !closed {
      if max_bitrate_bps > 0L && rate_tokens_bytes <= 0L {
        break
      }
      match rt.relay.poll_peer_next(peer_id, now_ms) {
        Idle => break
        SendDatagram(dg) => {
          ops += 1
          if max_bitrate_bps > 0L {
            rate_tokens_bytes -= dg.length().to_int64()
          }
          ignore(send_frame(Datagram(data=dg.to_owned())))
        }
        ResetStream(stream_id=psid, code~) => {
          ops += 1
          if pacer_uni_map.get(psid) is Some(wsid) {
            pacer_uni_map.remove(psid)
            ignore(send_frame(ResetStream(stream_id=wsid, code~)))
          }
        }
        SendSubgroupObject(stream_id=psid, prefix~, payload~, fin~) => {
          ops += 1
          let wsid = match pacer_uni_map.get(psid) {
            Some(id) => id
            None => {
              let id = next_srv_uni
              next_srv_uni += 4UL
              pacer_uni_map[psid] = id
              id
            }
          }
          let total = prefix.length() + payload.length()
          if max_bitrate_bps > 0L {
            rate_tokens_bytes -= total.to_int64()
          }
          let out = Buffer(capacity=total)
          out.write_bytesview(prefix)
          out.write_bytesview(payload)
          ignore(
            send_frame(StreamData(stream_id=wsid, fin~, data=out.to_bytes())),
          )
          rt.relay.on_peer_stream_acked(peer_id, psid, total)
          if fin {
            pacer_uni_map.remove(psid)
          }
        }
      }
    }
  }

  let check_ws_auth = fn(
    stream_id : UInt64,
    action : AuthAction,
    target_ns : @wire.TrackNamespace,
    track_name : Bytes,
  ) -> Bool {
    let dec = rt.auth.authorize(
      action,
      target_ns,
      moqt.stream_auth_tokens(stream_id),
      moqt.session_auth_tokens(),
      now_sec=@async.now() / 1000L,
      track_name~,
    )
    match dec {
      OpenMode => true
      Allowed(claims) => {
        if claims.max_bitrate_bps > 0L {
          max_bitrate_bps = claims.max_bitrate_bps
        }
        rt.ws_peers[peer_id] = (
          claims.subject,
          claims.generation,
          code => kick_close_code = Some(code),
        )
        true
      }
      _ => {
        if auth_decision_error(dec) is Some((code, reason)) {
          ignore(moqt.respond_error(stream_id, code, reason~))
        }
        false
      }
    }
  }

  let try_ws_subscribe = fn(
    stream_id : UInt64,
    request_id : UInt64,
    track : @wire.FullTrackName,
    params : Array[@wire.MessageParam],
    allow_hold : Bool,
    cur_ms : UInt64,
  ) -> Bool {
    let mut triggered_cascade = false
    if rt.relay.find_track(track) is None {
      triggered_cascade = rt.handle_sub_miss(ctx, track)
    }
    match
      rt.relay.subscribe(peer_id, request_id, track, params~, now_ms=cur_ms) {
      @relay.Ok(track_id=tid, tx_alias~, largest~, ..) => {
        req_streams.push((stream_id, SubSubscribe(request_id)))
        let ok_p : Array[@wire.MessageParam] = []
        if largest is Some((lg, lo)) {
          ok_p.push({
            ptype: @wire.param_largest_object,
            value: @wire.Loc({ group: lg, object: lo, }),
          })
        }
        let tprops = if params_include_properties(params) {
          rt.relay.track_properties(tid)
        } else {
          []
        }
        ignore(
          moqt.respond_subscribe_ok(
            stream_id,
            tx_alias,
            params=ok_p,
            track_properties=tprops,
          ),
        )
        true
      }
      @relay.Rejected(code~, reason~) => {
        if code == @wire.req_err_does_not_exist && allow_hold {
          let mut rv_ms = 0UL
          for p in params {
            if p.ptype == @wire.param_rendezvous_timeout &&
              p.value is @wire.VarInt(v) {
              rv_ms = v
            }
          }
          let hold_ms = if rv_ms > 0UL {
            if rv_ms > 30_000UL {
              30_000UL
            } else {
              rv_ms
            }
          } else if triggered_cascade {
            5_000UL
          } else {
            0UL
          }
          if hold_ms > 0UL && pending_rv.length() < max_rendezvous_per_conn {
            pending_rv.push({
              stream_id,
              request_id,
              track,
              params,
              deadline_ms: cur_ms + hold_ms,
              is_cascade_wait: triggered_cascade && rv_ms == 0UL,
            })
            return false
          }
        }
        ignore(
          moqt.respond_error(
            stream_id,
            code,
            reason=@cluster.string_to_utf8_bytes(reason),
          ),
        )
        true
      }
      @relay.ProtocolError(code~, ..) => {
        closed = true
        ignore(code)
        true
      }
    }
  }

  // Emit server SETUP immediately on control stream 3.
  if (Some(moqt.build_setup()) catch { _ => None }) is Some(sb) {
    ignore(send_frame(StreamData(stream_id=ctrl_sid, fin=false, data=sb)))
  }

  while !closed && !rt.stop_flag {
    if kick_close_code is Some(kcode) {
      ignore(
        send_frame(Close(code=kcode, reason=b"participant kicked from room")),
      )
      closed = true
      break
    }
    let now_us = clock.now_us()
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    if rt.draining && !goaway_sent && moqt.state() == Established {
      goaway_sent = true
      let uri_b = @cluster.string_to_utf8_bytes(rt.drain_target_uri)
      if moqt.send_goaway(now_ms~, new_session_uri=uri_b, timeout_ms=10_000UL) {
        flush_moqt_ws()
      }
    }
    if !pending_rv.is_empty() {
      let mut rvi = 0
      let mut rv_changed = false
      while rvi < pending_rv.length() {
        let item = pending_rv[rvi]
        if rt.relay.find_track(item.track) is Some(_) {
          ignore(pending_rv.remove(rvi))
          ignore(
            try_ws_subscribe(
              item.stream_id,
              item.request_id,
              item.track,
              item.params,
              false,
              now_ms,
            ),
          )
          rv_changed = true
        } else if now_ms >= item.deadline_ms {
          ignore(pending_rv.remove(rvi))
          let err_c = if item.is_cascade_wait {
            @wire.req_err_does_not_exist
          } else {
            @wire.req_err_timeout
          }
          ignore(moqt.respond_error(item.stream_id, err_c))
          rv_changed = true
        } else {
          ignore(rt.handle_sub_miss(ctx, item.track))
          rvi += 1
        }
      }
      if rv_changed {
        flush_moqt_ws()
      }
    }
    pump_media_ws(now_ms)
    let msg_opt = @async.with_timeout_opt(10, () => ws.recv()) catch {
      e =>
        if @async.is_being_cancelled() {
          raise e
        } else {
          closed = true
          None
        }
    }
    if kick_close_code is Some(kcode) {
      ignore(
        send_frame(Close(code=kcode, reason=b"participant kicked from room")),
      )
      closed = true
      break
    }
    if msg_opt is Some(ws_msg) {
      let mut read_failed = false
      let raw_opt = read_bounded_body(ws_msg, max_ws_qmux_frame_bytes) catch {
        e =>
          if @async.is_being_cancelled() {
            raise e
          } else {
            read_failed = true
            None
          }
      }
      if read_failed {
        closed = true
        break
      }
      guard raw_opt is Some(raw) else {
        ws.send_close(
          code=MessageTooBig,
          reason="qmux frame exceeds 256 KiB cap",
        ) catch {
          e => if @async.is_being_cancelled() { raise e } else { () }
        }
        closed = true
        break
      }
      if decode_qmux_frame(raw[:]) is Some(fr) {
        let cur_us = clock.now_us()
        let cur_ms = (cur_us / 1000L).reinterpret_as_uint64()
        let find_conn = fn(pid : @relay.PeerId) { rt.find_conn_by_peer(pid) }
        let deliver_dc = fn(dc : @relay.DownstreamControl) {
          deliver_downstream_ctrl_to_peer(dc, cur_us, find_conn)
        }
        let deliver_ns = fn(note : @relay.NamespaceNotify) {
          deliver_ns_notify_to_peer(note, cur_us, find_conn)
        }
        let on_chunk = fn(ch : @wire.ObjectChunk) -> Unit {
          ignore(
            rt.relay.on_object_chunk(peer_id, ch, cur_ms, on_ingested=(tr, fobj) => {
              rt.on_sfu_media_ingested(tr, fobj, cur_us)
              rt.push_to_sibling_sinks(tr, fobj)
            }),
          )
        }
        match fr {
          StreamData(stream_id~, fin~, data~) =>
            if (stream_id & 0x2UL) != 0UL {
              moqt.on_uni_stream_data(stream_id, data[:], fin, on_chunk, on_subgroup_header=hdr => {
                rt.relay.on_subgroup_header(peer_id, hdr)
              })
            } else {
              moqt.on_bidi_stream_data(stream_id, data[:], fin)
            }
          ResetStream(stream_id~, ..) => moqt.on_stream_reset(stream_id)
          StopSending(stream_id~, ..) => moqt.on_stop_sending(stream_id)
          Datagram(data~) => moqt.on_datagram(data[:], on_chunk)
          Close(..) => closed = true
        }
        for ev in moqt.take_events() {
          match ev {
            @session.RequestReceived(stream_id~, msg~) =>
              match msg {
                @wire.ControlMsg::Publish(
                  track~,
                  track_alias~,
                  track_properties~,
                  ..
                ) =>
                  if check_ws_auth(
                      stream_id,
                      PublishTrack,
                      track.track_ns,
                      track.name,
                    ) {
                    if rt.relay.register_publisher(
                        peer_id,
                        track,
                        track_alias,
                        track_properties~,
                        now_ms=cur_ms,
                        on_downstream=deliver_dc,
                      )
                      is Some(_) {
                      ws_pub_tracks.push(track)
                      req_streams.push(
                        (stream_id, PubTrack(track, track_alias)),
                      )
                      ignore(moqt.respond_ok(stream_id))
                      rt.on_sfu_track_published(
                        peer_id,
                        track,
                        cur_us,
                        ctx=Some(ctx),
                      )
                      rt.notify_local_publish(ctx, track.track_ns)
                    } else {
                      ignore(
                        moqt.respond_error(
                          stream_id, @wire.req_err_excessive_load,
                        ),
                      )
                    }
                  }
                @wire.ControlMsg::PublishNamespace(prefix~, ..) =>
                  if check_ws_auth(stream_id, PublishNamespace, prefix, b"") {
                    if rt.relay.publish_namespace(peer_id, prefix, deliver_ns) {
                      ws_pub_prefixes.push(prefix)
                      req_streams.push((stream_id, PubNamespace(prefix)))
                      ignore(moqt.respond_ok(stream_id))
                      rt.notify_local_publish(ctx, prefix)
                    } else {
                      ignore(
                        moqt.respond_error(
                          stream_id, @wire.req_err_does_not_exist,
                        ),
                      )
                    }
                  }
                @wire.ControlMsg::Subscribe(request_id~, track~, params~) =>
                  if check_ws_auth(
                      stream_id,
                      SubscribeTrack,
                      track.track_ns,
                      b"",
                    ) {
                    ignore(
                      try_ws_subscribe(
                        stream_id, request_id, track, params, true, cur_ms,
                      ),
                    )
                  }
                @wire.ControlMsg::Fetch(request_id~, track~, params~) =>
                  if check_ws_auth(stream_id, FetchTrack, track.track_ns, b"") {
                    let (flt, desc, inc_props, bad_flt) = parse_fetch_params(
                      params,
                    )
                    if bad_flt {
                      ignore(
                        moqt.respond_error(
                          stream_id, @wire.req_err_invalid_filter,
                        ),
                      )
                    } else {
                      let fbuf = Buffer(capacity=512)
                      match
                        rt.relay.handle_fetch(
                          peer_id,
                          request_id,
                          track,
                          flt,
                          descending=desc,
                          now_ms=cur_ms,
                          fbuf,
                        ) {
                        @relay.ServedFromCache(track_id=ftid, ..) => {
                          let tprops = if inc_props {
                            rt.relay.track_properties(ftid)
                          } else {
                            []
                          }
                          ignore(
                            moqt.respond_ok(
                              stream_id,
                              track_properties=tprops,
                              fin=true,
                            ),
                          )
                          let fsid = next_srv_uni
                          next_srv_uni += 4UL
                          ignore(
                            send_frame(
                              StreamData(
                                stream_id=fsid,
                                fin=true,
                                data=fbuf.to_bytes(),
                              ),
                            ),
                          )
                        }
                        @relay.CacheMiss(..) =>
                          ignore(
                            moqt.respond_error(
                              stream_id, @wire.req_err_invalid_range,
                            ),
                          )
                        @relay.Error(code~, reason~) =>
                          ignore(
                            moqt.respond_error(
                              stream_id,
                              code,
                              reason=@cluster.string_to_utf8_bytes(reason),
                            ),
                          )
                      }
                    }
                  }
                @wire.ControlMsg::TrackStatus(track~, params=ts_p, ..) =>
                  if check_ws_auth(stream_id, TrackStatus, track.track_ns, b"") {
                    let tprops = if params_include_properties(ts_p) {
                      rt.relay.track_properties_by_name(track)
                    } else {
                      []
                    }
                    match rt.relay.query_track_status(track) {
                      Some(Some((lg, lo))) =>
                        ignore(
                          moqt.respond_ok(
                            stream_id,
                            params=[
                              {
                                ptype: @wire.param_largest_object,
                                value: @wire.Loc({ group: lg, object: lo, }),
                              },
                            ],
                            track_properties=tprops,
                            fin=true,
                          ),
                        )
                      Some(None) =>
                        ignore(
                          moqt.respond_ok(
                            stream_id,
                            track_properties=tprops,
                            fin=true,
                          ),
                        )
                      None =>
                        ignore(
                          moqt.respond_error(
                            stream_id, @wire.req_err_does_not_exist,
                          ),
                        )
                    }
                  }
                @wire.ControlMsg::SubscribeNamespace(request_id~, prefix~, ..) =>
                  if check_ws_auth(stream_id, SubscribeNamespace, prefix, b"") {
                    let init_notes : Array[@relay.NamespaceNotify] = []
                    if rt.relay.subscribe_namespace(
                        peer_id,
                        request_id,
                        prefix,
                        n => init_notes.push(n),
                      ) {
                      req_streams.push(
                        (stream_id, SubNamespace(request_id, prefix)),
                      )
                      ignore(moqt.respond_ok(stream_id))
                      for n in init_notes {
                        if n is @relay.Announced(suffix~, ..) {
                          ignore(
                            moqt.send_namespace_msg(
                              stream_id,
                              @wire.ControlMsg::Namespace(suffix~, params=[]),
                            ),
                          )
                        }
                      }
                      for
                        ext_sfx in rt.query_external_ns_suffixes(
                          ctx, prefix, cur_ms,
                        ) {
                        let mut seen = false
                        for n in init_notes {
                          if n is @relay.Announced(suffix~, ..) &&
                            suffix == ext_sfx {
                            seen = true
                            break
                          }
                        }
                        if !seen {
                          ignore(
                            moqt.send_namespace_msg(
                              stream_id,
                              @wire.ControlMsg::Namespace(suffix=ext_sfx, params=[]),
                            ),
                          )
                        }
                      }
                    } else {
                      ignore(
                        moqt.respond_error(
                          stream_id, @wire.req_err_excessive_load,
                        ),
                      )
                    }
                  }
                _ =>
                  ignore(
                    moqt.respond_error(stream_id, @wire.req_err_not_supported),
                  )
              }
            @session.RequestUpdateReceived(stream_id~, params~, ..) => {
              let mut found_sub : UInt64? = None
              for item in req_streams {
                if item.0 == stream_id && item.1 is SubSubscribe(orig_rid) {
                  found_sub = Some(orig_rid)
                  break
                }
              }
              match found_sub {
                Some(orig_rid) => {
                  let mut auth_ok = true
                  if rt.relay.subscription_track(peer_id, orig_rid)
                    is Some(sub_tr) {
                    auth_ok = check_ws_auth(
                      stream_id,
                      SubscribeTrack,
                      sub_tr.track_ns,
                      sub_tr.name,
                    )
                  }
                  if !auth_ok {
                    ignore(rt.relay.unsubscribe(peer_id, orig_rid))
                    ignore(
                      moqt.send_publish_done(
                        stream_id,
                        @wire.pub_done_update_failed,
                        0UL,
                        reason=b"authorization expired or revoked",
                      ),
                    )
                  } else if rt.relay.update_subscription(
                      peer_id, orig_rid, params,
                    ) {
                    ignore(moqt.respond_ok(stream_id))
                  } else {
                    ignore(
                      moqt.respond_error(
                        stream_id, @wire.req_err_invalid_filter,
                      ),
                    )
                    ignore(rt.relay.unsubscribe(peer_id, orig_rid))
                    ignore(
                      moqt.send_publish_done(
                        stream_id,
                        @wire.pub_done_update_failed,
                        0UL,
                        reason=b"subscription update failed",
                      ),
                    )
                  }
                }
                None =>
                  ignore(
                    moqt.respond_error(stream_id, @wire.req_err_not_supported),
                  )
              }
            }
            @session.StreamMessage(
              stream_id~,
              msg=@wire.ControlMsg::PublishDone(status_code~, reason~, ..),
            ) => {
              let mut i = 0
              while i < req_streams.length() {
                if req_streams[i].0 == stream_id &&
                  req_streams[i].1 is PubTrack(tr, alias_id) {
                  ignore(req_streams.remove(i))
                  rt.relay.unregister_publisher(
                    peer_id,
                    alias_id,
                    status_code~,
                    reason~,
                    on_downstream=deliver_dc,
                  )
                  rt.on_sfu_track_unpublished(tr, cur_ms)
                  rt.close_sibling_sinks_for_track(tr)
                  rt.remove_local_ns_if_unused(
                    tr.track_ns,
                    ctx.pending_ns_withdraws,
                  )
                  break
                }
                i += 1
              }
            }
            @session.RequestClosed(stream_id~, ..) => {
              let mut rvi = 0
              while rvi < pending_rv.length() {
                if pending_rv[rvi].stream_id == stream_id {
                  ignore(pending_rv.remove(rvi))
                  break
                }
                rvi += 1
              }
              let mut i = 0
              while i < req_streams.length() {
                if req_streams[i].0 == stream_id {
                  match req_streams.remove(i).1 {
                    SubSubscribe(rid) =>
                      ignore(rt.relay.unsubscribe(peer_id, rid))
                    SubNamespace(rid, pfx) =>
                      ignore(rt.relay.unsubscribe_namespace(peer_id, rid, pfx))
                    PubTrack(tr, alias_id) => {
                      rt.relay.unregister_publisher(
                        peer_id,
                        alias_id,
                        on_downstream=deliver_dc,
                      )
                      rt.on_sfu_track_unpublished(tr, cur_ms)
                      rt.close_sibling_sinks_for_track(tr)
                      rt.remove_local_ns_if_unused(
                        tr.track_ns,
                        ctx.pending_ns_withdraws,
                      )
                    }
                    PubNamespace(pfx) => {
                      ignore(
                        rt.relay.unpublish_namespace(peer_id, pfx, deliver_ns),
                      )
                      rt.remove_local_ns_if_unused(
                        pfx,
                        ctx.pending_ns_withdraws,
                      )
                    }
                    _ => ()
                  }
                  break
                }
                i += 1
              }
            }
            @session.SubgroupFinished(
              track_alias~,
              group_id~,
              subgroup_id~,
              end_of_group~,
              ..
            ) => {
              rt.relay.on_subgroup_finished(
                peer_id,
                track_alias,
                group_id,
                end_of_group,
                subgroup_id~,
                now_ms=cur_ms,
              )
              if moqt.rx_track_for_alias(track_alias) is Some(tr_name) {
                rt.broadcast_subgroup_ctl_to_sinks(
                  tr_name, @cascade.loop_op_subgroup_fin, group_id, subgroup_id,
                  end_of_group,
                )
              }
            }
            _ => ()
          }
        }
        flush_moqt_ws()
        pump_media_ws(cur_ms)
      }
    }
  }
}
