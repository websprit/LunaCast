///|
/// The first successful authenticated ACK owns the stream. Until then
/// errors are per-candidate, never a negative answer for the entire node.
priv struct SiblingCandidates {
  mut selected : (@socket.Tcp, Array[@wire.KeyValuePair])?
  mut error : UInt64
  mut local_ready : Bool
  mut authoritative : Bool
}

///|
fn SiblingCandidates::reject(self : SiblingCandidates, code : UInt64) -> Unit {
  self.error = aggregate_pull_error(self.error, code)
}

///|
/// Treat a malformed grant as a failure of this candidate. Falling back to
/// an empty property list would silently reset MAX_CACHE_DURATION.
fn decode_sibling_properties(raw : Bytes) -> Array[@wire.KeyValuePair]? {
  let props = @wire.decode_kvps(raw[:], @wire.err_malformed_message) catch {
    _ => return None
  }
  let mut seen_limit = false
  for prop in props {
    if prop.key() == @wire.prop_max_cache_duration {
      if seen_limit {
        return None
      }
      seen_limit = true
    }
  }
  Some(props)
}

///|
/// Each connection carries just one probe. A failed or cancelled handshake
/// closes its own socket, while the selected reader keeps the buffered media.
async fn WorkerRuntime::probe_sibling_track(
  self : WorkerRuntime,
  candidates : SiblingCandidates,
  slot : Byte,
  address : String,
  slot_id : UInt32,
  request : Bytes,
) -> Bool {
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
    let (ack, props, body) = @cascade.read_loop_frame(tcp)
    guard ack.op == @cascade.loop_op_sub_track &&
      ack.track_slot == slot_id &&
      self.lookup_sibling_addr(slot) == Some(address) else {
      candidates.reject(@wire.req_err_unavailable)
      return false
    }
    // A grant can carry track properties. A refusal can carry a reason
    // code. Neither carries media or borrows the request's history flag.
    guard body.is_empty() &&
      ack.object_id == 0U &&
      ack.subgroup_id == 0U &&
      ack.status_byte == b'\x00' &&
      ack.priority == b'\x00' &&
      ack.loc_flags16 == 0 &&
      (
        (ack.flags == b'\x00' && props.is_empty()) ||
        (ack.flags == b'\x01' && ack.group_id == 0UL)
      ) else {
      candidates.reject(@wire.req_err_internal_error)
      return false
    }
    if ack.flags == b'\x00' {
      if ack.group_id == @wire.req_err_does_not_exist {
        candidates.authoritative = true
      }
      candidates.reject(
        if ack.group_id == 0UL {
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
    guard decode_sibling_properties(props) is Some(properties) else {
      candidates.reject(@wire.req_err_internal_error)
      return false
    }
    candidates.selected = Some((tcp, properties))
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
  history : Bool,
) -> Bytes raise {
  let req_body = @cascade.encode_track_name_body(track)
  let req_hdr : @cascade.LoopHeader = {
    op: @cascade.loop_op_sub_track,
    flags: if history {
      loop_flag_data_history
    } else {
      b'\x00'
    },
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
  local_req : UInt64,
) -> Unit {
  let owners = self.sibling_fetch_owners(track)
  // The HRW worker for an L3 route need not hold a namespace announcement.
  if !owners.contains(owner_slot) {
    owners.push(owner_slot)
  }
  guard (Some(
      sibling_request_frame(track, slot_id, self.needs_initial_range(track)),
    ) catch {
      _ => None
    })
    is Some(request) else {
    candidates.reject(@wire.req_err_internal_error)
    return
  }
  let key = @relay.encode_track_key(track)
  let changed : @async.Queue[Unit] = @async.Queue(kind=Blocking(1))
  self.selecting_sources[key] = (track, changed)
  defer self.selecting_sources.remove(key)
  @async.with_task_group(group => {
    // A supervisor can replace a worker without changing its slot. Only
    // suppress repeated announcements for the same endpoint. Cancel the old
    // probe cooperatively so its reader still owns and closes its socket.
    let probes : Map[Byte, (String, @async.Task[Unit])] = Map([])
    let mut local_queried = false
    let launch = fn(slots : Array[Byte]) {
      for slot in slots {
        guard self.lookup_sibling_addr(slot) is Some(address) else {
          candidates.reject(@wire.req_err_unavailable)
          continue
        }
        if probes.get(slot) is Some((old, task)) {
          if old == address {
            continue
          }
          task.cancel()
        }
        let task = group.spawn(() => {
          if self.probe_sibling_track(
              candidates, slot, address, slot_id, request,
            ) {
            group.return_immediately(())
          }
        })
        probes[slot] = (address, task)
      }
      if !local_queried &&
        self.relay.has_namespace_publisher(track.track_ns, self.loop_sub_peer) {
        local_queried = true
        group.spawn_bg(() => {
          match self.wait_for_sibling_owner(ctx, track, local_req) {
            Ok(_) => {
              candidates.local_ready = true
              group.return_immediately(())
            }
            Err(code) => {
              if code == @wire.req_err_does_not_exist {
                candidates.authoritative = true
              }
              candidates.reject(code)
            }
          }
        })
      }
    }
    launch(owners)
    // A silent old owner must not hide a later announcement on another
    // worker. The listener is cancelled when all probes have completed.
    group.spawn_bg(no_wait=true, () => {
      while !self.stop_flag {
        changed.get()
        if self.relay.is_publisher_bound(track) {
          group.return_immediately(())
        }
        launch(self.sibling_fetch_owners(track))
      }
    })
  })
}
