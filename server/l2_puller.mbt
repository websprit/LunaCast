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
