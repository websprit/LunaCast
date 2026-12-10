///|
/// Level 2 Intra-Node 32-Byte Loopback TCP Cascade (`127.0.0.1`):
/// - Broadcasts namespace publish/withdraw and graceful `GOAWAY` drain notices to sibling workers
/// - Serves authenticated sibling `SUB_TRACK` requests with zero-reencode `TrackCache` keyframe replay
/// - Fans out live ingested `FastObjectRef` and subgroup `FIN`/`RESET` frames onto sibling sinks
/// - Pulls tracks from sibling owners or HRW rendezvous workers with single-pull deduplication

///|
fn encode_ns_body(ns : @wire.TrackNamespace) -> Bytes? {
  Some(@cascade.encode_track_name_body({ track_ns: ns, name: b"_", })) catch {
    _ => None
  }
}

///|
fn decode_ns_body(raw : BytesView) -> @wire.TrackNamespace? {
  let opt = Some(@cascade.decode_track_name_body(raw)) catch { _ => None }
  match opt {
    Some(ft) => Some(ft.track_ns)
    None => None
  }
}

///|
async fn WorkerRuntime::connect_l2_ctrl_conn(
  self : WorkerRuntime,
  addr_str : String,
) -> @socket.Tcp? {
  let addr_opt = Some(@socket.Addr::parse(addr_str[:])) catch { _ => None }
  guard addr_opt is Some(addr) else { return None }
  let conn_opt = @async.with_timeout_opt(500, () => @socket.Tcp::connect(addr)) catch {
    _ => None
  }
  guard conn_opt is Some(tcp) else { return None }
  let l2_secret = effective_l2_secret(self.cfg)
  let hs_ok = Some(
    @cascade.perform_loop_client_handshake(
      tcp,
      self.cfg.worker_slot,
      l2_secret[:],
      timeout_ms=500,
    ),
  ) catch {
    _ => None
  }
  if hs_ok is Some(_) {
    Some(tcp)
  } else {
    tcp.close()
    None
  }
}

///|
async fn WorkerRuntime::send_l2_ctrl_frame(
  self : WorkerRuntime,
  addr_str : String,
  op : Byte,
  track_slot : UInt32,
  payload : BytesView,
  keep_alive~ : Bool = true,
) -> Unit {
  if addr_str.is_empty() {
    return
  }
  let hdr : @cascade.LoopHeader = {
    op,
    flags: b'\x00',
    track_slot,
    group_id: 0UL,
    subgroup_id: 0U,
    object_id: 0U,
    priority: b'\x00',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 0,
  }
  guard (Some(@cascade.encode_loop_frame(hdr, b""[:], payload)) catch {
      _ => None
    })
    is Some(frame) else {
    return
  }
  // Serialize writes & connection establishment per sibling address to prevent interleaved L2 frames!
  let sem = match self.l2_ctrl_locks.get(addr_str) {
    Some(s) => s
    None => {
      let s = @async.Semaphore(1)
      self.l2_ctrl_locks[addr_str] = s
      s
    }
  }
  sem.acquire()
  defer sem.release()
  // Fast path: reuse persistent authenticated L2 control connection if available.
  if keep_alive && self.l2_ctrl_conns.get(addr_str) is Some(cached_tcp) {
    let w_ok = Some(cached_tcp.write(frame)) catch { _ => None }
    if w_ok is Some(_) {
      return
    }
    cached_tcp.close()
    self.l2_ctrl_conns.remove(addr_str)
  }
  guard self.connect_l2_ctrl_conn(addr_str) is Some(tcp) else { return }
  let w_ok = Some(tcp.write(frame)) catch { _ => None }
  if keep_alive && w_ok is Some(_) {
    if self.l2_ctrl_conns.get(addr_str) is Some(prev) {
      prev.close()
    }
    self.l2_ctrl_conns[addr_str] = tcp
  } else {
    tcp.close()
  }
}

///|
async fn WorkerRuntime::broadcast_to_siblings(
  self : WorkerRuntime,
  op : Byte,
  payload : BytesView,
  track_slot? : UInt32,
) -> Unit {
  let tslot = match track_slot {
    Some(s) => s
    None => self.cfg.worker_slot.to_uint()
  }
  for entry in self.sibling_loops {
    let (slot, addr_str) = entry
    if slot == self.cfg.worker_slot || addr_str.is_empty() {
      continue
    }
    if slot == b'\xFF' &&
      self.cfg.workers < 256 &&
      op != @cascade.loop_op_drain_goaway {
      continue
    }
    self.send_l2_ctrl_frame(addr_str, op, tslot, payload)
  }
}

///|
async fn WorkerRuntime::notify_supervisor_drain(
  self : WorkerRuntime,
  payload : BytesView,
) -> Unit {
  if !self.cfg.supervisor_ctrl_tcp.is_empty() {
    self.send_l2_ctrl_frame(
      self.cfg.supervisor_ctrl_tcp,
      @cascade.loop_op_drain_goaway,
      self.cfg.worker_slot.to_uint(),
      payload,
      keep_alive=false,
    )
  }
}

///|
async fn WorkerRuntime::notify_supervisor_ready(
  self : WorkerRuntime,
  quic_addr : @socket.Addr,
  loop_addr : @socket.Addr,
) -> Unit {
  if !self.cfg.supervisor_ctrl_tcp.is_empty() {
    let payload = @cluster.string_to_utf8_bytes("\{quic_addr}|\{loop_addr}")
    self.send_l2_ctrl_frame(
      self.cfg.supervisor_ctrl_tcp,
      @cascade.loop_op_worker_ready,
      self.cfg.worker_slot.to_uint(),
      payload[:],
      keep_alive=false,
    )
  }
}

///|
fn enqueue_sink_ctrl_frame(sink : SiblingSubSink, frame : Bytes) -> Unit {
  if (sink.tx_queue.try_put(frame) catch { _ => false }) {
    sink.queued_frames += 1
    return
  }
  // Evict one stale queued data frame so control / EOF sentinel frames are NEVER dropped.
  if (sink.tx_queue.try_get() catch { _ => None }) is Some(_) {
    if sink.queued_frames > 0 {
      sink.queued_frames -= 1
    }
    if (sink.tx_queue.try_put(frame) catch { _ => false }) {
      sink.queued_frames += 1
    }
  }
}

///|
/// Immediately tear down any active L2 sibling sinks serving `tr_name` once its local publisher
/// disappears, eliminating zombie sibling pulls when an origin worker loses its publisher.
fn WorkerRuntime::close_sibling_sinks_for_track(
  self : WorkerRuntime,
  tr_name : @wire.FullTrackName,
) -> Unit {
  if self.relay.find_track(tr_name) is Some(_) {
    return
  }
  let tkey = @relay.encode_track_key(tr_name)
  guard self.sibling_sinks.get(tkey) is Some(bucket) else { return }
  for sink in bucket {
    if sink.active {
      sink.active = false
      enqueue_sink_ctrl_frame(sink, b"")
    }
  }
}

///|
fn WorkerRuntime::push_to_sibling_sinks(
  self : WorkerRuntime,
  tr_name : @wire.FullTrackName,
  fobj : @relay.FastObjectRef,
) -> Unit {
  let tkey = @relay.encode_track_key(tr_name)
  guard self.sibling_sinks.get(tkey) is Some(bucket) else { return }
  let is_vital = fobj.meta.is_independent() || fobj.priority < b'\x60'
  let data_budget = internal_queue_cap - 4
  let mut i = 0
  while i < bucket.length() {
    let sink = bucket[i]
    if !sink.active {
      ignore(bucket.remove(i))
      if self.sibling_sink_count > 0 {
        self.sibling_sink_count -= 1
      }
      continue
    }
    let frames : Array[Bytes] = []
    if (Some(
        @cascade.encode_object_to_loop_frames(sink.track_slot, fobj, frames),
      ) catch {
        _ => None
      })
      is Some(_) {
      // Protect keyframes / high-priority audio on saturated queues by evicting oldest frames.
      if is_vital &&
        frames.length() <= data_budget &&
        sink.queued_frames + frames.length() > data_budget {
        let mut need = sink.queued_frames + frames.length() - data_budget
        while need > 0 {
          if (sink.tx_queue.try_get() catch { _ => None }) is Some(_) {
            if sink.queued_frames > 0 {
              sink.queued_frames -= 1
            }
            need -= 1
          } else {
            break
          }
        }
      }
      // Atomic whole-object check: NEVER enqueue partial slices of a multi-slice object!
      if sink.queued_frames + frames.length() <= data_budget {
        for f in frames {
          if (sink.tx_queue.try_put(f) catch { _ => false }) {
            sink.queued_frames += 1
          }
        }
      } else if fobj.delivery == @wire.Subgroup &&
        fobj.subgroup_id <= 0xFFFF_FFFFUL {
        let rst_hdr : @cascade.LoopHeader = {
          op: @cascade.loop_op_subgroup_reset,
          flags: b'\x00',
          track_slot: sink.track_slot,
          group_id: fobj.group_id,
          subgroup_id: fobj.subgroup_id.to_uint(),
          object_id: @wire.reset_delivery_timeout.to_uint(),
          priority: b'\x00',
          status_byte: b'\x00',
          loc_flags16: 0,
          props_len: 0,
          payload_len: 0,
        }
        if (Some(@cascade.encode_loop_frame(rst_hdr, b""[:], b""[:])) catch {
            _ => None
          })
          is Some(rf) {
          enqueue_sink_ctrl_frame(sink, rf)
        }
      }
    }
    i += 1
  }
  if bucket.is_empty() {
    self.sibling_sinks.remove(tkey)
  }
}

///|
/// Forward subgroup FIN / RESET notifications onto active L2 sibling sinks.
fn WorkerRuntime::broadcast_subgroup_ctl_to_sinks(
  self : WorkerRuntime,
  tr_name : @wire.FullTrackName,
  op : Byte,
  group_id : UInt64,
  subgroup_id : UInt64,
  end_of_group : Bool,
  reset_code~ : UInt64 = @wire.reset_delivery_timeout,
) -> Unit {
  if subgroup_id > 0xFFFF_FFFFUL {
    return
  }
  let tkey = @relay.encode_track_key(tr_name)
  guard self.sibling_sinks.get(tkey) is Some(bucket) else { return }
  let flags = if end_of_group { @cascade.loop_flag_sg_eog } else { b'\x00' }
  let oid_code = (reset_code & 0xFFFF_FFFFUL).to_uint()
  for sink in bucket {
    if sink.active {
      let hdr : @cascade.LoopHeader = {
        op,
        flags,
        track_slot: sink.track_slot,
        group_id,
        subgroup_id: subgroup_id.to_uint(),
        object_id: oid_code,
        priority: b'\x00',
        status_byte: b'\x00',
        loc_flags16: 0,
        props_len: 0,
        payload_len: 0,
      }
      if (Some(@cascade.encode_loop_frame(hdr, b""[:], b""[:])) catch {
          _ => None
        })
        is Some(f) {
        enqueue_sink_ctrl_frame(sink, f)
      }
    }
  }
}

///|
async fn WorkerRuntime::handle_l2_loop_conn(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  conn : @socket.Tcp,
  on_drain_triggered : (String) -> Unit,
) -> Unit {
  defer conn.close()
  let l2_secret = effective_l2_secret(self.cfg)
  let peer_slot_opt = Some(
    @cascade.perform_loop_server_handshake(
      conn,
      self.cfg.worker_slot,
      l2_secret[:],
    ),
  ) catch {
    _ => None
  }
  guard peer_slot_opt is Some(peer_slot) else { return }
  let peer_is_worker = peer_slot.to_int() < self.cfg.workers
  let peer_is_w0 = peer_slot == b'\x00'
  let peer_is_sup = peer_slot == b'\xFF'
  // Loop on persistent authenticated L2 control connections until EOF or stream promotion (`sub_track`).
  while !self.stop_flag {
    let frame_opt = Some(@cascade.read_loop_frame(conn)) catch { _ => None }
    guard frame_opt is Some((hdr, _props, body)) else { return }

    let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
    if hdr.op == @cascade.loop_op_pub_ns {
      if peer_is_worker && decode_ns_body(body[:]) is Some(ns) {
        if ns.parts.is_empty() ||
          (is_system_reserved_namespace(ns) && !peer_is_w0) {
          continue
        }
        let had_before = self.has_any_sibling_ns(ns)
        self.record_sibling_ns(ns, peer_slot)
        if !had_before {
          self.fanout_external_ns_event(ctx, ns, true, ctx.clock.now_us())
        }
        self.wake_all_rendezvous(ctx, ctx.clock.now_us())
        if self.cfg.worker_slot == b'\x00' &&
          self.cfg.workers > 1 &&
          self.cfg.cluster_kind != StandaloneDir {
          ignore(ctx.pending_ext_ns_announces.try_put(ns) catch { _ => false })
        }
      }
    } else if hdr.op == @cascade.loop_op_unpub_ns {
      if peer_is_worker && decode_ns_body(body[:]) is Some(ns) {
        if ns.parts.is_empty() ||
          (is_system_reserved_namespace(ns) && !peer_is_w0) {
          continue
        }
        let had_before = self.has_any_sibling_ns(ns)
        self.remove_sibling_ns(ns, peer_slot)
        if had_before && !self.has_any_sibling_ns(ns) {
          self.fanout_external_ns_event(ctx, ns, false, ctx.clock.now_us())
        }
        if self.cfg.worker_slot == b'\x00' &&
          self.cfg.workers > 1 &&
          self.cfg.cluster_kind != StandaloneDir &&
          !self.has_remaining_local_ns(ns) &&
          !self.has_any_sibling_ns(ns) {
          ignore(ctx.pending_ext_ns_withdraws.try_put(ns) catch { _ => false })
        }
      }
    } else if hdr.op == @cascade.loop_op_dir_node_upsert {
      if peer_is_w0 &&
        self.cfg.worker_slot != b'\x00' &&
        (Some(@cluster.decode_node_record(body[:])) catch { _ => None })
        is Some(nd) {
        ctx.dir.register_or_renew_node(
          nd,
          ttl_ms=@cluster.default_lease_ttl_ms * 2UL,
          now_ms~,
        ) catch {
          _ => ()
        }
      }
    } else if hdr.op == @cascade.loop_op_dir_node_remove {
      if peer_is_w0 && self.cfg.worker_slot != b'\x00' {
        let nid = (hdr.track_slot & 0xFFFFU).to_uint16()
        ctx.dir.remove_node(nid) catch {
          _ => ()
        }
      }
    } else if hdr.op == @cascade.loop_op_dir_route_upsert {
      if peer_is_w0 &&
        self.cfg.worker_slot != b'\x00' &&
        (Some(@cluster.decode_route_origin(body[:])) catch { _ => None })
        is Some(rt) {
        let added = ctx.dir.publish_route(
          rt,
          ttl_ms=@cluster.default_lease_ttl_ms * 2UL,
          now_ms~,
        ) catch {
          _ => false
        }
        if added {
          self.fanout_external_ns_event(
            ctx,
            rt.namespace_prefix,
            true,
            ctx.clock.now_us(),
          )
          self.wake_all_rendezvous(ctx, ctx.clock.now_us())
        }
      }
    } else if hdr.op == @cascade.loop_op_dir_route_withdraw {
      if peer_is_w0 &&
        self.cfg.worker_slot != b'\x00' &&
        decode_ns_body(body[:]) is Some(ns) {
        let orig = (hdr.track_slot & 0xFFFFU).to_uint16()
        ctx.dir.withdraw_route(ns, orig) catch {
          _ => ()
        }
        self.fanout_external_ns_event(ctx, ns, false, ctx.clock.now_us())
      }
    } else if hdr.op == @cascade.loop_op_unsub_track {
      if peer_is_worker {
        for _, bucket in self.sibling_sinks {
          for sink in bucket {
            if sink.peer_slot == peer_slot && sink.track_slot == hdr.track_slot {
              sink.active = false
              enqueue_sink_ctrl_frame(sink, b"")
            }
          }
        }
      }
    } else if hdr.op == @cascade.loop_op_drain_goaway {
      if peer_is_sup || peer_is_w0 {
        let uri = @cluster.decode_utf8_strict(body[:]) catch { _ => "" }
        if is_valid_drain_uri(uri) {
          ignore(self.trigger_local_goaway(uri, ctx.clock.now_us()))
          on_drain_triggered(uri)
        }
      }
    } else if hdr.op == @cascade.loop_op_set_siblings {
      if peer_is_sup &&
        (Some(@cluster.decode_utf8_strict(body[:])) catch { _ => None })
        is Some(sib_str) {
        if parse_sibling_loops(sib_str[:]) is Ok(entries) {
          for entry in entries {
            self.register_sibling_loop(entry.0, entry.1, now_ms~)
          }
        }
      }
    } else if hdr.op == @cascade.loop_op_auth_revoke {
      if peer_is_w0 && body.length() > 8 {
        let mut gen_u = 0UL
        for i = 0; i < 8; i = i + 1 {
          gen_u = (gen_u << 8) | body.unsafe_get(i).to_uint64()
        }
        if (Some(@cluster.decode_utf8_strict(body[8:])) catch { _ => None })
          is Some(uid) {
          ignore(
            self.enforce_local_subject_revocation(
              uid,
              gen_u.reinterpret_as_int64(),
              ctx.clock.now_us(),
            ),
          )
        }
      }
    } else if hdr.op == @cascade.loop_op_track_mute {
      if peer_is_w0 && body.length() > 1 {
        let muted = body.unsafe_get(0) != b'\x00'
        if (Some(@cascade.decode_track_name_body(body[1:])) catch { _ => None })
          is Some(tr) {
          self.apply_local_track_or_role_mute(tr, muted)
        }
      }
    } else if hdr.op == @cascade.loop_op_room_sync {
      if peer_is_worker {
        self.apply_incoming_room_sync(
          ctx,
          peer_slot,
          body[:],
          ctx.clock.now_us(),
        )
      }
    } else if hdr.op == @cascade.loop_op_metrics_snapshot {
      if peer_is_worker {
        self.ingest_sibling_metrics_snapshot(peer_slot, body[:], now_ms)
      }
    } else if hdr.op == @cascade.loop_op_sub_track {
      if !peer_is_worker {
        return
      }
      let tr_opt = Some(@cascade.decode_track_name_body(body[:])) catch {
        _ => None
      }
      guard tr_opt is Some(tr) else { return }
      if self.sibling_sink_count >= max_sibling_sinks {
        return
      }
      let mut local_loop_sub_req : UInt64? = None
      // Support BOTH direct `Publish` tracks AND `PublishNamespace` / L3 rendezvous pulls!
      if self.relay.find_track(tr) is None {
        ignore(self.handle_sub_miss(ctx, tr))
        let lreq = self.alloc_loop_sub_req()
        let mut opened_up = false
        let up_cb = fn(uact : @relay.UpstreamAction) -> Unit {
          if uact
            is @relay.SubscribeUpstream(
              peer=up_peer,
              track_id=tid,
              track=utr,
              filter~,
            ) &&
            self.find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) {
            if up_conn.find_inflight_pull(tid) is Some(_) {
              opened_up = true
            } else if up_conn.open_app_bidi_stream(up_sess) is Some(srv_bsid) {
              let req_id = up_conn.moqt.next_request_id()
              let up_params : Array[@wire.MessageParam] = [
                {
                  ptype: @wire.param_location_filter,
                  value: @wire.LocFilter(filter),
                },
              ]
              if up_conn.moqt.send_request(
                  srv_bsid,
                  @wire.ControlMsg::Subscribe(
                    request_id=req_id,
                    track=utr,
                    params=up_params,
                  ),
                ) {
                let now_us = ctx.clock.now_us()
                up_conn.flush_moqt(up_sess, now_us)
                opened_up = true
              }
            }
          }
        }
        if self.relay.subscribe(self.loop_sub_peer, lreq, tr, on_upstream=up_cb)
          is @relay.Ok(..) {
          local_loop_sub_req = Some(lreq)
          ignore(opened_up)
        } else {
          for _w = 0; _w < 100 && self.relay.find_track(tr) is None; _w = _w + 1 {
            @async.sleep(10)
          }
        }
      }
      defer (if local_loop_sub_req is Some(r) {
        ignore(self.relay.unsubscribe(self.loop_sub_peer, r))
      })

      let has_track = self.relay.find_track(tr) is Some(_)
      let ack_props_bytes = if has_track {
        let tprops = self.relay.track_properties_by_name(tr)
        if tprops.is_empty() {
          b""
        } else {
          let pb = Buffer(capacity=64)
          let ok = Some(@wire.encode_kvps(pb, tprops)) catch { _ => None }
          if ok is Some(_) {
            pb.to_bytes()
          } else {
            b""
          }
        }
      } else {
        b""
      }
      let ack_hdr : @cascade.LoopHeader = {
        op: @cascade.loop_op_sub_track,
        flags: if has_track {
          b'\x01'
        } else {
          b'\x00'
        },
        track_slot: hdr.track_slot,
        group_id: 0UL,
        subgroup_id: 0U,
        object_id: 0U,
        priority: b'\x00',
        status_byte: b'\x00',
        loc_flags16: 0,
        props_len: 0,
        payload_len: 0,
      }
      let ack_wire = match
        (Some(@cascade.encode_loop_frame(ack_hdr, ack_props_bytes[:], b""[:])) catch {
          _ => None
        }) {
        Some(w) => w
        None => return
      }
      if !has_track {
        ignore(Some(conn.write(ack_wire)) catch { _ => None })
        return
      }

      let tx_q : @async.Queue[Bytes] = @async.Queue(
        kind=Blocking(internal_queue_cap),
      )
      let sink : SiblingSubSink = {
        peer_slot,
        track_slot: hdr.track_slot,
        tx_queue: tx_q,
        queued_frames: 0,
        active: true,
      }
      // Zero-copy, zero-temp-peer keyframe replay directly from `TrackCache`!
      ignore(
        self.relay.for_each_cached_keyframe(tr, fobj => {
          let out_frames : Array[Bytes] = []
          if (Some(
              @cascade.encode_object_to_loop_frames(
                hdr.track_slot,
                fobj,
                out_frames,
              ),
            ) catch {
              _ => None
            })
            is Some(_) &&
            sink.queued_frames + out_frames.length() <= internal_queue_cap {
            for f in out_frames {
              if (tx_q.try_put(f) catch { _ => false }) {
                sink.queued_frames += 1
              }
            }
          }
        }),
      )
      let tkey = @relay.encode_track_key(tr)
      let bucket = match self.sibling_sinks.get(tkey) {
        Some(b) => b
        None => {
          let b : Array[SiblingSubSink] = []
          self.sibling_sinks[tkey] = b
          b
        }
      }
      bucket.push(sink)
      self.sibling_sink_count += 1
      self.refresh_l2_track_dynacast(tr, ctx.clock.now_us())
      defer {
        sink.active = false
        if self.sibling_sinks.get(tkey) is Some(b) {
          let mut si = 0
          while si < b.length() {
            if !b[si].active {
              ignore(b.remove(si))
              if self.sibling_sink_count > 0 {
                self.sibling_sink_count -= 1
              }
            } else {
              si += 1
            }
          }
          if b.is_empty() {
            self.sibling_sinks.remove(tkey)
          }
        }
        self.refresh_l2_track_dynacast(tr, ctx.clock.now_us())
      }
      let ack_ok = Some(conn.write(ack_wire)) catch { _ => None }
      if ack_ok is None {
        return
      }
      @async.with_task_group(sg => {
        sg.spawn_bg(no_wait=true, () => {
          while !self.stop_flag && sink.active {
            let ctrl_opt = Some(@cascade.read_loop_frame(conn)) catch {
              _ => None
            }
            match ctrl_opt {
              Some((chdr, _, _)) =>
                if chdr.op == @cascade.loop_op_unsub_track {
                  sink.active = false
                  enqueue_sink_ctrl_frame(sink, b"")
                  break
                }
              None => {
                sink.active = false
                enqueue_sink_ctrl_frame(sink, b"")
                break
              }
            }
          }
        })
        while !self.stop_flag && sink.active {
          let f_opt = queue_get_timeout(tx_q, 250)
          if f_opt is Some(frame_bytes) {
            if frame_bytes.is_empty() {
              break
            }
            if sink.queued_frames > 0 {
              sink.queued_frames -= 1
            }
            let w_ok = Some(conn.write(frame_bytes)) catch { _ => None }
            if w_ok is None {
              sink.active = false
              break
            }
          }
        }
      })
      return
    }
  }
}

///|
/// Coroutine A: Level 2 Intra-Node Loopback TCP Server (32B pass-through + 256-bit HMAC).
async fn WorkerRuntime::run_l2_loop_server(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  loop_srv : @socket.TcpServer,
  on_drain_triggered : (String) -> Unit,
) -> Unit {
  loop_srv.run_forever(
    (conn, _peer) => self.handle_l2_loop_conn(ctx, conn, on_drain_triggered),
    allow_failure=true,
  )
}

///|
async fn WorkerRuntime::pull_track_from_sibling(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  owner_slot : Byte,
  slot_id : UInt32,
  track : @wire.FullTrackName,
  addr_str : String,
) -> Unit {
  let tkey = @relay.encode_track_key(track)
  let mut bound_alias : UInt64? = None
  defer {
    self.active_l2_pulls.remove(tkey)
    ignore(self.loop_pulls.release(track, owner_worker=owner_slot))
    if bound_alias is Some(va) {
      self.relay.unregister_publisher(self.loop_pub_peer, va, on_downstream=dc => {
        self.deliver_dc_any(dc, ctx.clock.now_us())
      })
    }
  }
  let addr_opt = Some(@socket.Addr::parse(addr_str[:])) catch { _ => None }
  guard addr_opt is Some(addr) else {
    self.fail_all_cascade_waits(
      ctx, track, @wire.req_err_internal_error, b"invalid sibling address",
    )
    return
  }
  let conn_opt = @async.with_timeout_opt(2000, () => @socket.Tcp::connect(addr)) catch {
    _ => None
  }
  guard conn_opt is Some(tcp) else {
    self.fail_all_cascade_waits(
      ctx, track, @wire.req_err_internal_error, b"sibling loopback connect failed",
    )
    return
  }
  defer tcp.close()
  let l2_secret = effective_l2_secret(self.cfg)
  let hs_ok = Some(
    @cascade.perform_loop_client_handshake(
      tcp,
      self.cfg.worker_slot,
      l2_secret[:],
    ),
  ) catch {
    _ => None
  }
  guard hs_ok is Some(_) else {
    self.fail_all_cascade_waits(
      ctx, track, @wire.req_err_internal_error, b"sibling loopback handshake failed",
    )
    return
  }
  let pull_start_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  let req_body_opt = Some(@cascade.encode_track_name_body(track)) catch {
    _ => None
  }
  guard req_body_opt is Some(req_body) else { return }
  let req_hdr : @cascade.LoopHeader = {
    op: @cascade.loop_op_sub_track,
    flags: b'\x00',
    track_slot: slot_id,
    group_id: 0UL,
    subgroup_id: 0U,
    object_id: 0U,
    priority: b'\x00',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 0,
  }
  if (Some(@cascade.encode_loop_frame(req_hdr, b""[:], req_body[:])) catch {
      _ => None
    })
    is Some(req_wire) {
    let w_ok = Some(tcp.write(req_wire)) catch { _ => None }
    if w_ok is None {
      self.fail_all_cascade_waits(
        ctx, track, @wire.req_err_internal_error, b"sibling subscribe send failed",
      )
      return
    }
  }

  // Await explicit sibling ACK (`loop_op_sub_track` flags=1) before registering TrackHub (§7.5)!
  let ack_opt = @async.with_timeout_opt(3000, () => {
    @cascade.read_loop_frame(tcp)
  }) catch {
    _ => None
  }
  guard ack_opt is Some((ahdr, aprops, _)) &&
    ahdr.op == @cascade.loop_op_sub_track &&
    ahdr.flags == b'\x01' else {
    self.fail_all_cascade_waits(
      ctx, track, @wire.req_err_does_not_exist, b"sibling track unavailable",
    )
    return
  }
  let ack_tprops : Array[@wire.KeyValuePair] = if aprops.length() > 0 {
    @wire.decode_kvps(aprops[:], @wire.err_malformed_message) catch {
      _ => []
    }
  } else {
    []
  }
  let v_alias = self.alloc_virtual_alias()
  let reg_now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  let (l2_kind, l2_cache) = @relay.classify_track_kind_and_cache(track)
  guard self.relay.register_publisher(
      self.loop_pub_peer,
      track,
      v_alias,
      kind=l2_kind,
      cache_mode?=l2_cache,
      track_properties=ack_tprops,
      now_ms=reg_now_ms,
    )
    is Some(tid) else {
    self.fail_all_cascade_waits(
      ctx, track, @wire.req_err_excessive_load, b"local track table full",
    )
    return
  }
  bound_alias = Some(v_alias)
  let opened_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  if opened_ms >= pull_start_ms {
    self.observe_sub_setup_ms(opened_ms - pull_start_ms)
  }
  let stop_q : @async.Queue[Unit] = @async.Queue(kind=Blocking(1))
  self.active_l2_pulls[tkey] = {
    track,
    stop_q,
    opened_ms,
    unsub_requested: false,
  }
  self.wake_all_rendezvous(ctx, ctx.clock.now_us())

  let rx_tracker = @cascade.LoopRxStreamTracker::new()
  let mut saw_first_l2_frame = false
  @async.with_task_group(pull_grp => {
    pull_grp.spawn_bg(no_wait=true, () => {
      ignore(stop_q.get() catch { _ => () })
      pull_grp.return_immediately(())
    })
    while !self.stop_flag {
      let f_opt = Some(@cascade.read_loop_frame(tcp)) catch { _ => None }
      guard f_opt is Some((fhdr, fprops, fpay)) else { break }
      let now_us = ctx.clock.now_us()
      let now_ms = (now_us / 1000L).reinterpret_as_uint64()
      if fhdr.op == @cascade.loop_op_object_slice {
        self.cascade_bytes_total += fpay.length().to_uint64()
        if !saw_first_l2_frame {
          saw_first_l2_frame = true
          if now_ms >= pull_start_ms {
            self.observe_first_frame_ms(now_ms - pull_start_ms)
          }
        }
        if (Some(
            rx_tracker.decode_to_fast_object(tid, fhdr, fprops, fpay, now_ms),
          ) catch {
            _ => None
          })
          is Some(fobj) {
          self.on_sfu_media_ingested(track, fobj, now_us)
          if self.relay.on_fast_object(fobj, now_ms) > 0 {
            (ctx.kick_quic_tx)()
          }
        }
      } else if fhdr.op == @cascade.loop_op_subgroup_fin {
        rx_tracker.clear_subgroup(
          fhdr.track_slot,
          fhdr.group_id,
          fhdr.subgroup_id,
        )
        let eog = (fhdr.flags.to_int() & @cascade.loop_flag_sg_eog.to_int()) !=
          0
        self.relay.on_subgroup_finished(
          self.loop_pub_peer,
          v_alias,
          fhdr.group_id,
          eog,
          subgroup_id=fhdr.subgroup_id.to_uint64(),
          now_ms~,
        )
      } else if fhdr.op == @cascade.loop_op_subgroup_reset {
        rx_tracker.clear_subgroup(
          fhdr.track_slot,
          fhdr.group_id,
          fhdr.subgroup_id,
        )
        self.relay.on_upstream_stream_reset(
          self.loop_pub_peer,
          v_alias,
          fhdr.group_id,
          fhdr.subgroup_id.to_uint64(),
          code=fhdr.object_id.to_uint64(),
        )
      }
    }
  })
}

///|
/// Coroutine B: Level 2 Outbound Puller (connects to sibling loop_addr on `pending_loop_reqs`).
async fn WorkerRuntime::run_l2_loop_puller(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  group : @async.TaskGroup[Unit],
) -> Unit {
  while !self.stop_flag {
    let req_opt = queue_get_timeout(self.pending_loop_reqs, 100)
    guard req_opt is Some((owner_slot, slot_id, track)) else { continue }
    guard self.lookup_sibling_addr(owner_slot) is Some(addr_str) else {
      ignore(self.loop_pulls.release(track, owner_worker=owner_slot))
      self.fail_all_cascade_waits(
        ctx, track, @wire.req_err_does_not_exist, b"sibling loop address unknown",
      )
      continue
    }
    group.spawn_bg(no_wait=true, () => {
      self.pull_track_from_sibling(ctx, owner_slot, slot_id, track, addr_str)
    })
  }
}
