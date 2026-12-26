///|
/// The first successful authenticated ACK owns the stream. Until then
/// errors are per-candidate, never a negative answer for the entire node.
priv struct SiblingCandidates {
  mut selected : (@socket.Tcp, Bytes)?
  mut error : UInt64
  mut local_ready : Bool
}

///|
fn SiblingCandidates::reject(self : SiblingCandidates, code : UInt64) -> Unit {
  self.error = aggregate_pull_error(self.error, code)
}

///|
/// Each connection carries just one probe. A failed or cancelled handshake
/// closes its own socket, while the selected reader keeps the buffered media.
async fn WorkerRuntime::probe_sibling_track(
  self : WorkerRuntime,
  candidates : SiblingCandidates,
  slot : Byte,
  slot_id : UInt32,
  request : Bytes,
) -> Bool {
  guard self.lookup_sibling_addr(slot) is Some(address) else {
    candidates.reject(@wire.req_err_unavailable)
    return false
  }
  let result = @async.with_timeout_opt(3000, () => {
    let tcp = @socket.Tcp::connect(@socket.Addr::parse(address[:]))
    let mut retained = false
    defer (if !retained { tcp.close() })
    guard @cascade.perform_loop_client_handshake(
        tcp,
        self.cfg.worker_slot,
        effective_l2_secret(self.cfg)[:],
      ) ==
      slot else {
      candidates.reject(@wire.req_err_unavailable)
      return false
    }
    tcp.write(request)
    let (ack, props, _) = @cascade.read_loop_frame(tcp)
    guard ack.op == @cascade.loop_op_sub_track &&
      ack.track_slot == slot_id &&
      self.lookup_sibling_addr(slot) == Some(address) else {
      candidates.reject(@wire.req_err_unavailable)
      return false
    }
    if ack.flags != b'\x01' {
      candidates.reject(
        if ack.flags == b'\x00' && ack.group_id == 0UL {
          @wire.req_err_does_not_exist
        } else {
          sibling_refusal(ack.group_id)
        },
      )
      return false
    }
    if candidates.local_ready || candidates.selected is Some(_) {
      return false
    }
    candidates.selected = Some((tcp, props))
    retained = true
    true
  }) catch {
    _ => {
      candidates.reject(@wire.req_err_unavailable)
      return false
    }
  }
  match result {
    Some(ok) => ok
    None => {
      candidates.reject(@wire.req_err_timeout)
      false
    }
  }
}

///|
fn sibling_request_frame(
  track : @wire.FullTrackName,
  slot_id : UInt32,
) -> Bytes raise {
  let req_body = @cascade.encode_track_name_body(track)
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
  @cascade.encode_loop_frame(req_hdr, b""[:], req_body[:])
}

///|
/// Single-threaded worker dispatch serializes ACK selection. A local pull
/// shares the same upstream waiters as a remote viewer of this worker.
async fn WorkerRuntime::select_sibling_source(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  candidates : SiblingCandidates,
  owner_slot : Byte,
  slot_id : UInt32,
  track : @wire.FullTrackName,
  local_req : UInt64?,
) -> Unit {
  let owners = self.sibling_fetch_owners(track)
  // The HRW worker for an L3 route need not hold a namespace announcement.
  if !owners.contains(owner_slot) {
    owners.push(owner_slot)
  }
  guard (Some(sibling_request_frame(track, slot_id)) catch { _ => None })
    is Some(request) else {
    candidates.reject(@wire.req_err_internal_error)
    return
  }
  @async.with_task_group(group => {
    for slot in owners {
      group.spawn_bg(() => {
        if self.probe_sibling_track(candidates, slot, slot_id, request) {
          group.return_immediately(())
        }
      })
    }
    if local_req is Some(req) {
      group.spawn_bg(() => {
        let outcome = match
          self.subscribe_sibling(track, req, ctx.clock.now_us()) {
          Ok(None) => Ok(())
          Ok(Some(q)) =>
            queue_get_timeout(q, 2700).unwrap_or(Err(@wire.req_err_timeout))
          Err(code) => Err(code)
        }
        match outcome {
          Ok(_) => {
            candidates.local_ready = true
            group.return_immediately(())
          }
          Err(code) => candidates.reject(code)
        }
      })
    }
  })
}
