///|
/// Level 2 Intra-Node 32-Byte Loopback TCP Cascade (`127.0.0.1`):
/// - Broadcasts namespace publish/withdraw and graceful `GOAWAY` drain notices to sibling workers
/// - Serves authenticated sibling `SUB_TRACK` requests with zero-reencode `TrackCache` keyframe replay
/// - Fans out live ingested `FastObjectRef` and subgroup `FIN`/`RESET` frames onto sibling sinks
/// - Pulls tracks from sibling owners or HRW rendezvous workers with single-pull deduplication

///|
/// A terminal status belongs to one L2 pull. The receiving relay computes
/// its own per-subscription stream counts when it unregisters the publisher.
let loop_op_publish_done : Byte = b'\x19'

///|
/// A sibling can lose the loopback socket just before this worker receives
/// SIGTERM. Allow either end a bounded, cancellable window to distinguish
/// node shutdown from an ordinary lost pull. Framed endings bypass it.
async fn WorkerRuntime::settle_sibling_disconnect(self : WorkerRuntime) -> Unit {
  if !self.stop_flag && !@async.is_being_cancelled() {
    @async.sleep(20)
  }
}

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
fn SiblingSubSink::finish(self : SiblingSubSink, status : UInt64) -> Unit {
  if self.active {
    self.active = false
    self.final_status = Some(status)
    enqueue_sink_ctrl_frame(self, b"")
  }
}

///|
/// Immediately tear down any active L2 sibling sinks serving `tr_name` once its local publisher
/// disappears, eliminating zombie sibling pulls when an origin worker loses its publisher.
fn WorkerRuntime::close_sibling_sinks_for_track(
  self : WorkerRuntime,
  tr_name : @wire.FullTrackName,
  status_code~ : UInt64 = @wire.pub_done_track_ended,
) -> Unit {
  if self.relay.find_track(tr_name) is Some(_) {
    return
  }
  let tkey = @relay.encode_track_key(tr_name)
  guard self.sibling_sinks.get(tkey) is Some(bucket) else { return }
  for sink in bucket {
    sink.finish(status_code)
  }
}

///|
/// A namespace publisher that accepted our SUBSCRIBE is recorded in
/// req_streams, not published_tracks. A transport close can overtake its
/// PUBLISH_DONE. After remove_peer, end only pulls without a replacement.
fn WorkerRuntime::close_disconnected_pull_sinks(
  self : WorkerRuntime,
  streams : Array[(UInt64, SubStreamKind)],
) -> Unit {
  if self.sibling_sinks.is_empty() {
    return
  }
  for entry in streams {
    if entry.1 is UpstreamSub(_, track, _) {
      self.close_sibling_sinks_for_track(
        track,
        status_code=@wire.pub_done_going_away,
      )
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
    guard frame_opt is Some((hdr, props, body)) else { return }

    let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
    if hdr.op == loop_op_cache_fetch {
      if peer_is_worker &&
        peer_slot != self.cfg.worker_slot &&
        props.is_empty() &&
        body.is_empty() &&
        hdr.group_id == 0UL &&
        hdr.object_id == 0U {
        // One request per connection. A timeout can leave a partial frame.
        ignore(
          @async.with_timeout_opt(sibling_fetch_timeout_ms, () => {
            self.serve_sibling_fetch(ctx.clock, conn, hdr.track_slot)
          }) catch {
            _ => None
          },
        )
      }
      return
    } else if hdr.op == loop_op_announce_match {
      if peer_is_worker && peer_slot != self.cfg.worker_slot {
        self.handle_announcement_match(
          hdr.track_slot,
          body[:],
          ctx.clock.now_us(),
        )
      }
    } else if hdr.op == @cascade.loop_op_pub_ns ||
      hdr.op == loop_op_announce_owner {
      guard peer_is_worker && peer_slot != self.cfg.worker_slot else {
        continue
      }
      let (owner, nb) = if hdr.op == loop_op_announce_owner {
        guard decode_announcement(hdr.track_slot, body[:]) is Some((id, ns)) else {
          continue
        }
        (Some(id), ns)
      } else {
        (None, body[:])
      }
      if decode_ns_body(nb) is Some(ns) {
        if ns.parts.is_empty() ||
          (is_system_reserved_namespace(ns) && !peer_is_w0) {
          continue
        }
        let had_before = self.has_any_sibling_ns(ns)
        self.record_sibling_ns(ns, peer_slot, now_ms~)
        self.new_subscription_source(ns)
        if !had_before {
          self.fanout_external_ns_event(ctx, ns, true, ctx.clock.now_us())
        }
        self.wake_all_rendezvous(ctx, ctx.clock.now_us())
        if owner is Some(peer) {
          self.send_announcement_matches(peer_slot, peer, ns)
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
      }
    } else if hdr.op == loop_op_owner_snapshot {
      if peer_is_worker && peer_slot != self.cfg.worker_slot {
        self.receive_owner_snapshot(
          ctx,
          peer_slot,
          hdr.track_slot,
          body[:],
          now_ms,
        )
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
        // Directory sync fans out actual deltas once per change. A successful
        // renewal also returns true and must not wake subscribers every tick.
        ignore(
          ctx.dir.publish_route(
            rt,
            ttl_ms=@cluster.default_lease_ttl_ms * 2UL,
            now_ms~,
          ) catch {
            _ => false
          },
        )
      }
    } else if hdr.op == @cascade.loop_op_dir_route_withdraw {
      if peer_is_w0 &&
        self.cfg.worker_slot != b'\x00' &&
        decode_ns_body(body[:]) is Some(ns) {
        let orig = (hdr.track_slot & 0xFFFFU).to_uint16()
        ctx.dir.withdraw_route(ns, orig) catch {
          _ => ()
        }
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
      let tx_q : @async.Queue[Bytes] = @async.Queue(
        kind=Blocking(internal_queue_cap),
      )
      let sink : SiblingSubSink = {
        peer_slot,
        track_slot: hdr.track_slot,
        tx_queue: tx_q,
        queued_frames: 0,
        active: true,
        final_status: None,
      }
      // No yield between selecting the prefix and subscribing to live data.
      let snapshot = self.sibling_snapshot(
        tr,
        now_ms,
        hdr.flags == loop_flag_data_history,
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
      let req = if self.needs_sibling_subscription(tr) {
        Some(self.alloc_loop_sub_req())
      } else {
        None
      }
      defer (if req is Some(id) {
        self.release_sibling_subscription(
          id,
          ctx.clock.now_us(),
          cancelled=@async.is_being_cancelled(),
        )
      })
      let has_owner = self.relay.has_namespace_publisher(
        tr.track_ns,
        self.loop_sub_peer,
      )
      let outcome = if req is Some(id) {
        self.establish_sibling_subscription(ctx, tr, id)
      } else {
        Ok(())
      }
      let has_track = outcome is Ok(_) && self.relay.is_publisher_bound(tr)
      let ack_props_bytes = if has_track {
        let tprops = self.relay.track_properties_by_name(tr)
        if tprops.is_empty() {
          b""
        } else {
          let pb = Buffer(capacity=64)
          @wire.encode_kvps(pb, tprops) catch {
            _ => return
          }
          pb.to_bytes()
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
        group_id: match outcome {
          Ok(_) => 0UL
          Err(code) if code == @wire.req_err_does_not_exist && !has_owner => 0UL
          Err(code) => sibling_refusal(code)
        },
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

      self.refresh_l2_track_dynacast(tr, ctx.clock.now_us())
      try {
        conn.write(ack_wire)
        if !snapshot.is_empty() {
          let limit = loop_cache_limit(self.relay.track_properties_by_name(tr))
          write_sibling_snapshot(
            conn,
            ctx.clock,
            hdr.track_slot,
            snapshot,
            limit,
          )
          snapshot.clear()
        }
      } catch {
        _ => {
          if sink.active && req is Some(_) {
            sink.active = false
            self.settle_sibling_disconnect()
          }
          return
        }
      }
      let mut disconnected = false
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
                if sink.active {
                  disconnected = true
                  sink.active = false
                  enqueue_sink_ctrl_frame(sink, b"")
                }
                break
              }
            }
          }
        })
        // Keep draining already queued objects up to the EOF sentinel.
        // A cancelled downstream pull has no terminal status to deliver.
        while !self.stop_flag && (sink.active || sink.final_status is Some(_)) {
          let f_opt = queue_get_timeout(tx_q, 250)
          if f_opt is Some(frame_bytes) {
            if frame_bytes.is_empty() {
              if sink.final_status is Some(code) {
                let buf = Buffer()
                @wire.write_varint(buf, code)
                if encode_l2_ctrl_frame(
                    loop_op_publish_done,
                    sink.track_slot,
                    buf.to_bytes()[:],
                  )
                  is Some(done) {
                  conn.write(done) catch {
                    _ => ()
                  }
                }
              }
              break
            }
            if sink.queued_frames > 0 {
              sink.queued_frames -= 1
            }
            let w_ok = Some(conn.write(frame_bytes)) catch { _ => None }
            if w_ok is None {
              if sink.active {
                disconnected = true
                sink.active = false
              }
              break
            }
          } else if sink.active &&
            !self.stop_flag &&
            self.relay.find_track(tr) is None {
            // Alias reuse can retire the hub without a request-stream event.
            // On the existing idle tick, end only this acknowledged sink.
            // Silence alone or a replacement publisher keeps the hub alive.
            sink.finish(@wire.pub_done_track_ended)
          }
        }
      })
      // The sink is already inactive. Only the upstream reference needs to
      // survive until we know whether to send an unsubscribe to the publisher.
      if disconnected && req is Some(_) {
        self.settle_sibling_disconnect()
      }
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
/// The transport's final flush can outlive the L2 tasks. Cancelling a
/// worker must not announce TRACK_ENDED or reset a live subscriber's streams
/// while its session GOAWAY is still being transported.
fn WorkerRuntime::release_shutdown_aliases(self : WorkerRuntime) -> Unit {
  for va in self.shutdown_l2_aliases {
    self.relay.unregister_publisher(
      self.loop_pub_peer,
      va,
      status_code=@wire.pub_done_going_away,
    )
  }
  self.shutdown_l2_aliases.clear()
}

///|
async fn WorkerRuntime::pull_track_from_sibling(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  owner_slot : Byte,
  slot_id : UInt32,
  track : @wire.FullTrackName,
) -> Unit {
  let tkey = @relay.encode_track_key(track)
  let mut bound_alias : UInt64? = None
  let mut status_code = @wire.pub_done_track_ended
  defer {
    self.active_l2_pulls.remove(tkey)
    ignore(self.loop_pulls.release(track, owner_worker=owner_slot))
    if bound_alias is Some(va) {
      if self.stop_flag || @async.is_being_cancelled() {
        self.shutdown_l2_aliases.push(va)
      } else {
        self.relay.unregister_publisher(self.loop_pub_peer, va, status_code~, on_downstream=dc => {
          self.deliver_dc_any(dc, ctx.clock.now_us())
        })
      }
    }
  }
  let pull_start_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  let candidates : SiblingCandidates = {
    selected: None,
    error: @wire.req_err_does_not_exist,
    local_ready: false,
    authoritative: false,
  }
  defer (if candidates.selected is Some((tcp, _)) { tcp.close() })
  let local_req = self.alloc_loop_sub_req()
  let mut released = false
  defer (if !released {
    self.release_sibling_subscription(local_req, ctx.clock.now_us())
  })
  self.select_sibling_source(
    ctx, candidates, owner_slot, slot_id, track, local_req,
  )
  if self.relay.is_publisher_bound(track) {
    // A local ACK or a direct PUBLISH won, possibly during cancellation.
    self.wake_all_rendezvous(ctx, ctx.clock.now_us())
    // QMUX owns its receive coroutine. Give it a turn to attach its reference.
    @async.pause()
    return
  }
  self.release_sibling_subscription(local_req, ctx.clock.now_us())
  released = true
  guard candidates.selected is Some((tcp, ack_tprops)) else {
    self.fail_all_cascade_waits(
      ctx,
      track,
      candidates.error,
      b"sibling track unavailable",
      l2_refusal=candidates.authoritative,
    )
    return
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
    self.observe_upstream_setup_ms(opened_ms - pull_start_ms)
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
  let limit = loop_cache_limit(ack_tprops)
  let mut replay_origin : UInt64? = None
  let mut replay_ms : UInt64? = None
  @async.with_task_group(pull_grp => {
    pull_grp.spawn_bg(no_wait=true, () => {
      ignore(stop_q.get() catch { _ => () })
      pull_grp.return_immediately(())
    })
    while !self.stop_flag {
      let f_opt = Some(@cascade.read_loop_frame(tcp)) catch { _ => None }
      guard f_opt is Some((fhdr, fprops, fpay)) else {
        status_code = @wire.pub_done_going_away
        self.settle_sibling_disconnect()
        break
      }
      if fhdr.track_slot != slot_id {
        status_code = @wire.pub_done_internal_error
        break
      }
      let now_us = ctx.clock.now_us()
      let now_ms = (now_us / 1000L).reinterpret_as_uint64()
      if fhdr.op == loop_op_replay_origin {
        if replay_origin is Some(_) || limit is None {
          status_code = @wire.pub_done_internal_error
          break
        }
        replay_origin = Some(fhdr.group_id)
        replay_ms = None
        continue
      }
      if fhdr.op == loop_op_publish_done {
        if @wire.decode_varint(fpay[:]) is Some((code, n)) && n == fpay.length() {
          status_code = code
        } else {
          status_code = @wire.pub_done_internal_error
        }
        break
      } else if fhdr.op == @cascade.loop_op_object_slice {
        let mut arrival_ms = now_ms
        if replay_origin is Some(origin) && limit is Some(ttl) {
          if (fhdr.flags.to_int() & @cascade.loop_flag_first_piece.to_int()) !=
            0 {
            replay_ms = replay_arrival(
              origin,
              @async.now().reinterpret_as_uint64(),
              now_ms,
              ttl,
            )
          }
          if (fhdr.flags.to_int() & @cascade.loop_flag_last_piece.to_int()) != 0 {
            replay_origin = None
          }
          guard replay_ms is Some(at) else { continue }
          arrival_ms = at
        }
        self.cascade_bytes_total += fpay.length().to_uint64()
        if (Some(
            rx_tracker.decode_to_fast_object(
              tid, fhdr, fprops, fpay, arrival_ms,
            ),
          ) catch {
            _ => None
          })
          is Some(fobj) {
          if !saw_first_l2_frame {
            saw_first_l2_frame = true
            if now_ms >= pull_start_ms {
              self.observe_first_frame_ms(now_ms - pull_start_ms)
            }
          }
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
    group.spawn_bg(no_wait=true, () => {
      self.pull_track_from_sibling(ctx, owner_slot, slot_id, track)
    })
  }
}
