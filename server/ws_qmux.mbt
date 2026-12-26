///|
/// Optional WebSocket `QMUX-v1` Stream-Multiplexing Fallback Transport (`GET /ws`):
/// - Wire framing lives in `server/ws_qmux_wire.mbt` (`QmuxFrame`).
/// - MOQT control-plane dispatch & `ActiveWsPeer` live in `server/ws_qmux_ctrl.mbt`.
/// - Dedicated reader coroutine drains complete bounded frames (`<= 512 KiB`) into a bounded
///   `rx_q` so timeouts NEVER cancel `ws.recv()` mid-frame and corrupt WebSocket framing state.

///|
let max_ws_pacer_uni_map_entries : Int32 = 256

///|
let max_ws_tx_in_flight_bytes : Int64 = 65_536L

///|
async fn handle_ws_qmux_session(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  req : @http.Request,
  conn : @http.ServerConnection,
) -> Unit {
  if !verify_ws_origin_allowed(rt.cfg, req, conn) {
    return
  }
  let ws_opt = Some(@websocket.Conn::from_http_server(req, conn)) catch {
    _ => None
  }
  guard ws_opt is Some(ws) else { return }
  let adapter : WsTransportAdapter = {
    recv_ev: () => {
      let msg_opt = Some(ws.recv()) catch { _ => None }
      guard msg_opt is Some(ws_msg) else { return WsRxEvent::Closed }
      if !(ws_msg.kind is Binary) {
        ignore(
          read_bounded_body(ws_msg, max_ws_qmux_frame_bytes) catch {
            _ => None
          },
        )
        return WsRxEvent::UnsupportedKind
      }
      let mut read_failed = false
      let raw_opt = read_bounded_body(ws_msg, max_ws_qmux_frame_bytes) catch {
        _ => {
          read_failed = true
          None
        }
      }
      if read_failed {
        WsRxEvent::Closed
      } else {
        match raw_opt {
          Some(raw) => WsRxEvent::Frame(raw)
          None => WsRxEvent::TooBig
        }
      }
    },
    send_binary: data => {
      let ok = @async.with_timeout_opt(3000, () => ws.send_binary(data)) catch {
        _ => None
      }
      ok is Some(_)
    },
    send_close: (code, reason) => {
      ws.send_close(code~, reason~) catch {
        _ => ()
      }
    },
    ping: () => {
      let ok = @async.with_timeout_opt(5000, () => ws.ping()) catch {
        _ => None
      }
      ok is Some(_)
    },
    close: () => ws.close(),
  }
  handle_ws_qmux_session_core(rt, ctx, adapter)
}

///|
async fn handle_ws_qmux_session_core(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  ws : WsTransportAdapter,
) -> Unit {
  let clock = ctx.clock
  defer (ws.close)()

  guard rt.relay.add_peer() is Some(peer_id) else {
    (ws.send_close)(InternalError, "peer capacity full")
    return
  }

  let rx_q : @async.Queue[WsRxEvent] = @async.Queue(kind=Blocking(16))
  let tx_q : @async.Queue[WsTxItem] = @async.Queue(kind=Blocking(128))
  let tx_done : @async.Queue[Unit] = @async.Queue(kind=Blocking(1))

  let moqt = @session.MoqtSession::new(
    Server,
    transport=WebTransport,
    max_data_streams=256,
    max_request_streams=64,
    implementation=b"lunacast-ws-qmux/0.2.5",
  )
  let ctrl_sid = 3UL
  let mut next_srv_uni = 7UL
  let pacer_uni_map : Map[UInt64, UInt64] = Map([])
  let pacer_uni_order : Array[UInt64] = []
  let pending_rv : Array[PendingRendezvous] = []
  let media_rate = MediaRateLimiter::new()
  let ingress = IngressBudget::new(rt.cfg.public_ingress_bps())
  let mut last_rx_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
  let mut goaway_sent = false
  let mut closed = false
  let mut kick_close_code : UInt64? = None

  let req_streams : Array[(UInt64, SubStreamKind)] = []
  let stream_grants : Array[StreamAuthGrant] = []
  let ws_pub_tracks : Array[@wire.FullTrackName] = []
  let ws_pub_prefixes : Array[@wire.TrackNamespace] = []

  let wp : ActiveWsPeer = {
    peer_id,
    stream_grants,
    max_bitrate_bps: 0L,
    est_bitrate_bps: 6_000_000L,
    tx_in_flight_bytes: 0L,
    req_streams,
    pending_rendezvous: pending_rv,
    published_tracks: ws_pub_tracks,
    published_prefixes: ws_pub_prefixes,
    bwe: @sfu.PeerBandwidthAllocator::new(),
    switcher: @sfu.SimulcastSwitcher::new(),
    probe_requested: false,
    wake_rx_fn: () => ignore(rx_q.try_put(WsRxEvent::Wake) catch { _ => false }),
    kick_fn: code => kick_close_code = Some(code),
    cascade_err_fn: (sid, code, reason) => {
      ignore(moqt.respond_error(sid, code, reason~))
    },
    dc_fn: dc => {
      match dc {
        @relay.PublishDone(req_id~, status_code~, stream_count~, reason~, ..) => {
          let mut i = 0
          while i < req_streams.length() {
            if req_streams[i].1 is SubSubscribe(rid) && rid == req_id {
              let sid = req_streams[i].0
              ignore(retire_request(req_streams, stream_grants, sid))
              ignore(
                moqt.send_publish_done(sid, status_code, stream_count, reason~),
              )
              break
            }
            i += 1
          }
        }
        @relay.PublishStateChanged(req_id~, params~, ..) =>
          for entry in req_streams {
            if entry.1 is SubSubscribe(rid) && rid == req_id {
              ignore(moqt.send_publish_state_notify(entry.0, params))
              break
            }
          }
        _ => ()
      }
    },
    ns_fn: note => {
      match note {
        @relay.Announced(request_id~, suffix~, ..) =>
          for entry in req_streams {
            if entry.1 is SubNamespace(rid, _) && rid == request_id {
              ignore(
                moqt.send_namespace_msg(
                  entry.0,
                  @wire.ControlMsg::Namespace(suffix~, params=[]),
                ),
              )
              break
            }
          }
        @relay.Done(request_id~, suffix~, ..) =>
          for entry in req_streams {
            if entry.1 is SubNamespace(rid, _) && rid == request_id {
              ignore(
                moqt.send_namespace_msg(
                  entry.0,
                  @wire.ControlMsg::NamespaceDone(suffix~),
                ),
              )
              break
            }
          }
      }
    },
    ext_ns_fn: (ns, is_announce) => {
      for entry in req_streams {
        if entry.1 is SubNamespace(_, sub_prefix) &&
          extract_ns_suffix(sub_prefix, ns) is Some(sfx) {
          let msg = if is_announce {
            @wire.ControlMsg::Namespace(suffix=sfx, params=[])
          } else {
            @wire.ControlMsg::NamespaceDone(suffix=sfx)
          }
          ignore(moqt.send_namespace_msg(entry.0, msg))
        }
      }
    },
    send_track_update_fn: fn(target_track, params) {
      if closed || kick_close_code is Some(_) {
        return false
      }
      for entry in req_streams {
        if entry.1 is PubTrack(tr, _) && tr == target_track {
          guard moqt.send_request_update(entry.0, params) is Some(_) else {
            return false
          }
          ignore(rx_q.try_put(WsRxEvent::Wake) catch { _ => false })
          return true
        }
      }
      false
    },
    pull_waiter_ok_fn: (sid, alias_id, ok_params, tprops) => {
      moqt.respond_subscribe_ok(
        sid,
        alias_id,
        params=ok_params,
        track_properties=tprops,
      )
    },
    pull_waiter_err_fn: (sid, code, reason, details) => {
      ignore(retire_request(req_streams, stream_grants, sid))
      ignore(moqt.respond_error(sid, code, reason~, details~))
    },
  }
  rt.ws_peers[peer_id] = wp

  defer {
    rt.ws_peers.remove(peer_id)
    rt.admission.release(peer_id)
    let end_us = clock.now_us()
    let end_ms = (end_us / 1000L).reinterpret_as_uint64()
    for sact in wp.switcher.clear(rt.dynacast, end_ms) {
      if sact is @sfu.Dynacast(dact) {
        rt.dispatch_dynacast_action(dact, end_us)
      }
    }
    wp.bwe.clear()
    let find_conn = fn(pid : @relay.PeerId) { rt.find_conn_by_peer(pid) }
    let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
      dispatch_upstream_action(
        uact,
        end_us,
        end_ms,
        find_conn,
        rt.relay,
        ws_peers=rt.ws_peers,
      )
    }
    ignore(
      rt.relay.remove_peer(
        peer_id,
        on_upstream=handle_upstream,
        on_notify=note => rt.deliver_ns_any(note, end_us),
        on_downstream=dc => rt.deliver_dc_any(dc, end_us),
      ),
    )
    for pfx in ws_pub_prefixes {
      rt.remove_local_ns_if_unused(pfx, ctx.pending_ns_withdraws)
    }
    for tr in ws_pub_tracks {
      rt.on_sfu_track_unpublished(tr, end_ms, owner=peer_id)
      rt.close_sibling_sinks_for_track(tr)
      rt.remove_local_ns_if_unused(tr.track_ns, ctx.pending_ns_withdraws)
    }
  }

  let enqueue_tx = fn(
    wire : Bytes,
    ack_psid : UInt64,
    ack_bytes : Int32,
  ) -> Bool {
    if closed {
      return false
    }
    let item : WsTxItem = { wire, ack_psid, ack_bytes, terminal: false, }
    if (tx_q.try_put(item) catch { _ => false }) {
      wp.tx_in_flight_bytes += wire.length().to_int64()
      true
    } else {
      false
    }
  }

  let send_frame = async fn(fr : QmuxFrame) -> Bool {
    if closed {
      return false
    }
    let wire = encode_qmux_frame(fr)
    if fr is Close(..) {
      // The TX coroutine owns the socket. Let it send the terminal frame
      // in order before the task group cancels the reader and writer.
      let queued = @async.with_timeout_opt(2000, () => {
        tx_q.put({ wire, ack_psid: 0UL, ack_bytes: 0, terminal: true, })
      }) catch {
        _ => None
      }
      if queued is Some(_) {
        ignore(queue_get_timeout(tx_done, 3000))
      }
      closed = true
      return queued is Some(_)
    }
    if enqueue_tx(wire, 0UL, 0) {
      true
    } else {
      // Control frame fallback: briefly await queue space so control frames never drop silently.
      let ok = @async.with_timeout_opt(2000, () => {
        tx_q.put({ wire, ack_psid: 0UL, ack_bytes: 0, terminal: false, })
      }) catch {
        _ => None
      }
      if ok is Some(_) {
        wp.tx_in_flight_bytes += wire.length().to_int64()
        true
      } else {
        closed = true
        false
      }
    }
  }

  let send_stream_sliced = async fn(
    wsid : UInt64,
    full_bytes : Bytes,
    fin : Bool,
  ) -> Unit {
    if full_bytes.length() <= ws_qmux_tx_slice_bytes {
      ignore(send_frame(StreamData(stream_id=wsid, fin~, data=full_bytes)))
    } else {
      let mut off = 0
      while off < full_bytes.length() && !closed {
        let end = if off + ws_qmux_tx_slice_bytes < full_bytes.length() {
          off + ws_qmux_tx_slice_bytes
        } else {
          full_bytes.length()
        }
        let slice_fin = fin && end == full_bytes.length()
        ignore(
          send_frame(
            StreamData(
              stream_id=wsid,
              fin=slice_fin,
              data=full_bytes[off:end].to_owned(),
            ),
          ),
        )
        off = end
      }
    }
  }

  let remove_pacer_uni_entry = fn(psid : UInt64) -> UInt64? {
    let wopt = pacer_uni_map.get(psid)
    if wopt is Some(_) {
      pacer_uni_map.remove(psid)
      for i = 0; i < pacer_uni_order.length(); i = i + 1 {
        if pacer_uni_order[i] == psid {
          ignore(pacer_uni_order.remove(i))
          break
        }
      }
    }
    wopt
  }

  let flush_moqt_ws = async fn() -> Unit {
    guard moqt.take_actions_if_any() is Some(actions) else { return }
    for act in actions {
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
        @session.ReleaseStream(sid) =>
          if (sid & 2UL) == 0UL {
            remove_grant_from_list(stream_grants, sid)
          }
      }
    }
  }

  let drain_reset_only_ws = async fn(now_ms : UInt64) -> Unit {
    let mut r_ops = 0
    while r_ops < 32 && !closed {
      match rt.relay.poll_peer_reset_only(peer_id, now_ms~) {
        ResetStream(stream_id=psid, code~) => {
          r_ops += 1
          if remove_pacer_uni_entry(psid) is Some(wsid) {
            ignore(send_frame(ResetStream(stream_id=wsid, code~)))
          }
        }
        _ => break
      }
    }
  }

  let pump_media_ws = async fn(now_ms : UInt64) -> Unit {
    if closed || moqt.state() != Established {
      return
    }
    media_rate.refill(wp.max_bitrate_bps, now_ms)
    if !media_rate.can_send() {
      drain_reset_only_ws(now_ms)
      return
    }
    let mut ops = 0
    while ops < 64 &&
          !closed &&
          wp.tx_in_flight_bytes < max_ws_tx_in_flight_bytes {
      if !media_rate.can_send() {
        drain_reset_only_ws(now_ms)
        break
      }
      match rt.relay.poll_peer_next(peer_id, now_ms) {
        Idle => break
        SendDatagram(dg) => {
          ops += 1
          media_rate.charge(dg.length())
          ignore(send_frame(Datagram(data=shared_or_owned_bytes(dg))))
        }
        ResetStream(stream_id=psid, code~) => {
          ops += 1
          if remove_pacer_uni_entry(psid) is Some(wsid) {
            ignore(send_frame(ResetStream(stream_id=wsid, code~)))
          }
        }
        SendSubgroupObject(stream_id=psid, prefix~, payload~, fin~) => {
          ops += 1
          let wsid = match pacer_uni_map.get(psid) {
            Some(id) => id
            None => {
              if pacer_uni_map.length() >= max_ws_pacer_uni_map_entries &&
                !pacer_uni_order.is_empty() {
                let oldest_psid = pacer_uni_order.remove(0)
                rt.relay.on_peer_stream_evicted(peer_id, oldest_psid)
                if pacer_uni_map.get(oldest_psid) is Some(old_wsid) {
                  pacer_uni_map.remove(oldest_psid)
                  ignore(
                    send_frame(
                      ResetStream(
                        stream_id=old_wsid,
                        code=@wire.reset_delivery_timeout,
                      ),
                    ),
                  )
                }
              }
              let id = next_srv_uni
              next_srv_uni += 4UL
              pacer_uni_map[psid] = id
              pacer_uni_order.push(psid)
              id
            }
          }
          let total = prefix.length() + payload.length()
          media_rate.charge(total)
          if total <= ws_qmux_tx_slice_bytes {
            let wire = encode_qmux_stream_parts(wsid, fin, prefix, payload)
            if !enqueue_tx(wire, psid, total) {
              let ok = @async.with_timeout_opt(2000, () => {
                tx_q.put({
                  wire,
                  ack_psid: psid,
                  ack_bytes: total,
                  terminal: false,
                })
              }) catch {
                _ => None
              }
              if ok is Some(_) {
                wp.tx_in_flight_bytes += wire.length().to_int64()
              } else {
                closed = true
              }
            }
          } else {
            let out = Buffer(capacity=total)
            out.write_bytesview(prefix)
            out.write_bytesview(payload)
            let full = out.to_bytes()
            let mut off = 0
            while off < full.length() && !closed {
              let end = if off + ws_qmux_tx_slice_bytes < full.length() {
                off + ws_qmux_tx_slice_bytes
              } else {
                full.length()
              }
              let slice_fin = fin && end == full.length()
              let chunk_len = end - off
              let wire = encode_qmux_stream_parts(
                wsid,
                slice_fin,
                b""[:],
                full[off:end],
              )
              if !enqueue_tx(wire, psid, chunk_len) {
                let ok = @async.with_timeout_opt(2000, () => {
                  tx_q.put({
                    wire,
                    ack_psid: psid,
                    ack_bytes: chunk_len,
                    terminal: false,
                  })
                }) catch {
                  _ => None
                }
                if ok is Some(_) {
                  wp.tx_in_flight_bytes += wire.length().to_int64()
                } else {
                  closed = true
                  break
                }
              }
              off = end
            }
          }
          if fin {
            ignore(remove_pacer_uni_entry(psid))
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
        if !rt.admission.admit(peer_id, target_ns, moqt, stream_id) {
          return false
        }
        guard bind_request_grant(moqt, wp.stream_grants, stream_id, claims) else {
          return false
        }
        if claims.max_bitrate_bps > 0L &&
          (
            wp.max_bitrate_bps <= 0L ||
            claims.max_bitrate_bps < wp.max_bitrate_bps
          ) {
          wp.max_bitrate_bps = claims.max_bitrate_bps
        }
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

  let alloc_srv_uni = fn() -> UInt64 {
    let id = next_srv_uni
    next_srv_uni += 4UL
    id
  }

  if (Some(moqt.build_setup()) catch { _ => None }) is Some(sb) {
    ignore(send_frame(StreamData(stream_id=ctrl_sid, fin=false, data=sb)))
  }

  @async.with_task_group(ws_grp => {
    // Dedicated non-blocking TX coroutine: decouples socket backpressure from RX/control loop,
    // feeds real socket drain completion into `PeerPacer::on_stream_acked`, and estimates WS BWE!
    ws_grp.spawn_bg(no_wait=true, () => {
      defer ignore(tx_done.try_put(()) catch { _ => false })
      while !closed && !rt.stop_flag && !@async.is_being_cancelled() {
        let item_opt = queue_get_timeout(tx_q, 50)
        guard item_opt is Some(item) else { continue }
        let t0 = clock.now_us()
        let ok = (ws.send_binary)(item.wire[:])
        let dt_us = clock.now_us() - t0
        let wlen = item.wire.length().to_int64()
        if wp.tx_in_flight_bytes >= wlen {
          wp.tx_in_flight_bytes -= wlen
        } else {
          wp.tx_in_flight_bytes = 0L
        }
        if !ok {
          closed = true
          ignore(rx_q.try_put(WsRxEvent::Closed) catch { _ => false })
          break
        }
        if item.terminal {
          break
        }
        if item.ack_bytes > 0 {
          rt.relay.on_peer_stream_acked(peer_id, item.ack_psid, item.ack_bytes)
        }
        // Dynamic EWMA bitrate estimation from real TCP socket backpressure (clamped 250 kbps .. 25 Mbps).
        // Only down-adjust when real kernel send-buffer backpressure occurs (`tx_in_flight_bytes >= 32 KiB`
        // or large >= 16 KiB slice blocked >= 4 ms) so ordinary coroutine scheduling jitter on tiny audio /
        // P-frame writes never falsely collapses `est_bitrate_bps` on healthy LAN/loopback WS sessions!
        if dt_us >= 4000L &&
          (wp.tx_in_flight_bytes >= 32_768L || wlen >= 16_384L) {
          let sample_bps = wlen * 8_000_000L / dt_us
          let clamped = if sample_bps < 250_000L {
            250_000L
          } else if sample_bps > 25_000_000L {
            25_000_000L
          } else {
            sample_bps
          }
          wp.est_bitrate_bps = (wp.est_bitrate_bps * 3L + clamped) / 4L
        } else if wp.tx_in_flight_bytes < 16_384L &&
          dt_us < 4000L &&
          wp.est_bitrate_bps < 12_000_000L {
          wp.est_bitrate_bps = wp.est_bitrate_bps + 250_000L
        }
        if wp.tx_in_flight_bytes < max_ws_tx_in_flight_bytes / 2L {
          ignore(rx_q.try_put(WsRxEvent::Wake) catch { _ => false })
        }
      }
    })
    ws_grp.spawn_bg(no_wait=true, () => {
      while !closed && !rt.stop_flag && !@async.is_being_cancelled() {
        let ev = (ws.recv_ev)()
        match ev {
          WsRxEvent::Frame(_) => {
            last_rx_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
            rx_q.put(ev) catch {
              _ => break
            }
          }
          WsRxEvent::Wake => ()
          _ => {
            rx_q.put(ev) catch {
              _ => ()
            }
            break
          }
        }
      }
    })
    // Dedicated non-blocking keepalive coroutine: `ws.ping()` suspends awaiting `PONG` read by
    // the reader coroutine above, so running it in its own coroutine keeps the main loop below
    // continuously draining `rx_q` with zero deadlock risk even under heavy inbound media bursts!
    ws_grp.spawn_bg(no_wait=true, () => {
      while !closed && !rt.stop_flag && !@async.is_being_cancelled() {
        @async.sleep(5000)
        if closed || rt.stop_flag || @async.is_being_cancelled() {
          break
        }
        let cur_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
        let probe = wp.probe_requested
        wp.probe_requested = false
        if cur_ms >= last_rx_ms + 25_000UL ||
          (probe && cur_ms >= last_rx_ms + 500UL) {
          if !(ws.ping)() {
            closed = true
            ignore(rx_q.try_put(WsRxEvent::Closed) catch { _ => false })
            break
          }
          last_rx_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
        }
      }
    })
    while !closed && !rt.stop_flag && !@async.is_being_cancelled() {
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
      moqt.on_timer(now_ms)
      if !pending_rv.is_empty() {
        let mut rvi = 0
        let mut rv_changed = false
        while rvi < pending_rv.length() {
          let item = pending_rv[rvi]
          if item.ready(rt.relay, wp.peer_id, now_ms, tr => {
              rt.handle_sub_miss(ctx, tr)
            }) {
            ignore(pending_rv.remove(rvi))
            if check_ws_auth(
                item.stream_id,
                SubscribeTrack,
                item.track.track_ns,
                item.track.name,
              ) {
              ignore(
                execute_ws_subscribe_once(
                  rt,
                  ctx,
                  wp,
                  moqt,
                  pending_rv,
                  item.stream_id,
                  item.request_id,
                  item.track,
                  item.params,
                  false,
                  now_us,
                  now_ms,
                  started_ms=item.created_ms,
                ),
              )
            }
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
            rvi += 1
          }
        }
        if rv_changed {
          flush_moqt_ws()
        }
      }
      flush_moqt_ws()
      pump_media_ws(now_ms)
      let rx_ev = queue_get_timeout(rx_q, 10)
      if kick_close_code is Some(kcode) {
        ignore(
          send_frame(Close(code=kcode, reason=b"participant kicked from room")),
        )
        closed = true
        break
      }
      let raw_opt : Bytes? = match rx_ev {
        Some(WsRxEvent::Frame(raw)) => Some(raw)
        Some(WsRxEvent::Wake) => None
        Some(WsRxEvent::TooBig) => {
          (ws.send_close)(MessageTooBig, "qmux frame exceeds 512 KiB cap")
          closed = true
          break
        }
        Some(WsRxEvent::UnsupportedKind) => {
          (ws.send_close)(
            UnsupportedData,
            "qmux-v1 requires binary websocket frames",
          )
          closed = true
          break
        }
        Some(WsRxEvent::Closed) => {
          closed = true
          break
        }
        None => None
      }
      if raw_opt is Some(raw) {
        if !ingress.allow(raw.length(), now_ms) {
          (ws.send_close)(MessageTooBig, "ingress rate exceeded")
          closed = true
          break
        }
        if decode_qmux_frame(raw[:]) is Some(fr) {
          let cur_us = clock.now_us()
          let cur_ms = (cur_us / 1000L).reinterpret_as_uint64()
          let input_sid = match fr {
            StreamData(stream_id~, ..) => stream_id
            _ => 0UL
          }
          let on_chunk = fn(ch : @wire.ObjectChunk) -> Unit {
            if rt.track_rate_limiter.max_ops_per_sec > 0 &&
              ch.is_first() &&
              moqt.rx_track_for_alias(ch.track_alias) is Some(rtr) &&
              !rt.track_rate_limiter.allow(@relay.encode_track_key(rtr), cur_ms) {
              return
            }
            if rt.relay.on_object_chunk(
                peer_id,
                ch,
                cur_ms,
                stream_id=input_sid,
                on_ingested=(tr, fobj) => {
                  rt.note_first_frame_for_metrics(
                    tr,
                    fobj.is_first_piece(),
                    cur_us,
                  )
                  rt.on_sfu_media_ingested(tr, fobj, cur_us)
                  rt.push_to_sibling_sinks(tr, fobj)
                },
              ) >
              0 {
              (ctx.kick_quic_tx)()
            }
          }
          match fr {
            StreamData(stream_id~, fin~, data~) =>
              if (stream_id & 0x2UL) != 0UL {
                if data.length() <= ws_qmux_rx_slice_bytes {
                  moqt.on_uni_stream_data(stream_id, data[:], fin, on_chunk, on_subgroup_header=hdr => {
                    rt.relay.on_subgroup_header(peer_id, hdr, stream_id~)
                  })
                } else {
                  let mut off = 0
                  while off < data.length() {
                    let end = if off + ws_qmux_rx_slice_bytes < data.length() {
                      off + ws_qmux_rx_slice_bytes
                    } else {
                      data.length()
                    }
                    let slice_fin = fin && end == data.length()
                    moqt.on_uni_stream_data(
                      stream_id,
                      data[off:end],
                      slice_fin,
                      on_chunk,
                      on_subgroup_header=hdr => {
                        rt.relay.on_subgroup_header(peer_id, hdr, stream_id~)
                      },
                    )
                    off = end
                  }
                }
              } else {
                moqt.on_bidi_stream_data(stream_id, data[:], fin)
              }
            ResetStream(stream_id~, code~) =>
              moqt.on_stream_reset(stream_id, code~)
            StopSending(stream_id~, ..) => moqt.on_stop_sending(stream_id)
            Datagram(data~) => moqt.on_datagram(data[:], on_chunk)
            Close(..) => closed = true
          }
          let active = dispatch_ws_moqt_events(
            rt, ctx, wp, moqt, pending_rv, cur_us, cur_ms, check_ws_auth, alloc_srv_uni,
            send_stream_sliced,
          )
          flush_moqt_ws()
          if !active {
            closed = true
          }
          pump_media_ws(cur_ms)
        } else {
          (ws.send_close)(ProtocolError, "malformed qmux-v1 frame")
          closed = true
          break
        }
      }
    }
  })
}
