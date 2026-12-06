///|
/// Optional WebSocket `QMUX-v1` Stream-Multiplexing Fallback Transport (`GET /ws`):
/// - Inspired by `moq` (`qmux`): carries full MOQT `draft-23` bidirectional request streams,
///   unidirectional Subgroup/Fetch data streams, and Datagrams over a single TCP/TLS WebSocket
///   connection when corporate firewalls block UDP 443!
/// - Reuses the exact same `MoqtSession`, `RelayEngine`, and `AuthVerifier` as Native QUIC and
///   WebTransport with zero protocol duplication.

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
/// session backed directly by `rt.relay` and `rt.auth`.
async fn handle_ws_qmux_session(
  rt : WorkerRuntime,
  clock : @driver.MonotonicClock,
  req : @http.Request,
  conn : @http.ServerConnection,
) -> Unit {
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
  defer ignore(rt.relay.remove_peer(peer_id))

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
  let mut closed = false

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
    let mut ops = 0
    while ops < 64 && !closed {
      match rt.relay.poll_peer_next(peer_id, now_ms) {
        Idle => break
        SendDatagram(dg) => {
          ops += 1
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
  ) -> Bool {
    if !rt.auth.is_enabled() {
      return true
    }
    let dec = rt.auth.authorize(
      action,
      target_ns,
      moqt.stream_auth_tokens(stream_id),
      moqt.session_auth_tokens(),
      now_sec=@async.now() / 1000L,
    )
    match auth_decision_error(dec) {
      None => true
      Some((code, reason)) => {
        ignore(moqt.respond_error(stream_id, code, reason~))
        false
      }
    }
  }

  // Emit server SETUP immediately on control stream 3.
  if (Some(moqt.build_setup()) catch { _ => None }) is Some(sb) {
    ignore(send_frame(StreamData(stream_id=ctrl_sid, fin=false, data=sb)))
  }

  while !closed && !rt.stop_flag {
    let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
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
    if msg_opt is Some(ws_msg) {
      let raw_opt = Some(ws_msg.read_all().binary()) catch {
        e => if @async.is_being_cancelled() { raise e } else { None }
      }
      if raw_opt is Some(raw) && decode_qmux_frame(raw[:]) is Some(fr) {
        let cur_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
        let on_chunk = fn(ch : @wire.ObjectChunk) -> Unit {
          ignore(rt.relay.on_object_chunk(peer_id, ch, cur_ms))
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
                  if check_ws_auth(stream_id, PublishTrack, track.track_ns) {
                    if rt.relay.register_publisher(
                        peer_id,
                        track,
                        track_alias,
                        track_properties~,
                        now_ms=cur_ms,
                      )
                      is Some(_) {
                      req_streams.push(
                        (stream_id, PubTrack(track, track_alias)),
                      )
                      ignore(moqt.respond_ok(stream_id))
                    } else {
                      ignore(
                        moqt.respond_error(
                          stream_id, @wire.req_err_excessive_load,
                        ),
                      )
                    }
                  }
                @wire.ControlMsg::Subscribe(request_id~, track~, params~) =>
                  if check_ws_auth(stream_id, SubscribeTrack, track.track_ns) {
                    match
                      rt.relay.subscribe(
                        peer_id,
                        request_id,
                        track,
                        params~,
                        now_ms=cur_ms,
                      ) {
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
                      }
                      @relay.Rejected(code~, reason~) =>
                        ignore(
                          moqt.respond_error(
                            stream_id,
                            code,
                            reason=@cluster.string_to_utf8_bytes(reason),
                          ),
                        )
                      @relay.ProtocolError(code~, ..) => {
                        ignore(
                          send_frame(Close(code~, reason=b"protocol error")),
                        )
                        closed = true
                      }
                    }
                  }
                @wire.ControlMsg::Fetch(request_id~, track~, params~) =>
                  if check_ws_auth(stream_id, FetchTrack, track.track_ns) {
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
                  if check_ws_auth(stream_id, TrackStatus, track.track_ns) {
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
                _ =>
                  ignore(
                    moqt.respond_error(stream_id, @wire.req_err_not_supported),
                  )
              }
            @session.RequestClosed(stream_id~, ..) => {
              let mut i = 0
              while i < req_streams.length() {
                if req_streams[i].0 == stream_id {
                  match req_streams.remove(i).1 {
                    SubSubscribe(rid) =>
                      ignore(rt.relay.unsubscribe(peer_id, rid))
                    PubTrack(_, alias_id) =>
                      rt.relay.unregister_publisher(peer_id, alias_id)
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
            ) =>
              rt.relay.on_subgroup_finished(
                peer_id,
                track_alias,
                group_id,
                end_of_group,
                subgroup_id~,
                now_ms=cur_ms,
              )
            _ => ()
          }
        }
        flush_moqt_ws()
        pump_media_ws(cur_ms)
      }
    }
  }
}
