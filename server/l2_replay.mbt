///|
/// Private flags on authenticated SUB_TRACK and a timing record for cached
/// objects only. Live object frames and publisher-supplied properties are
/// unchanged. A receiver never treats an absent cache limit as a zero TTL.
let loop_flag_data_history : Byte = b'\x02'

///|
let loop_op_replay_origin : Byte = b'\x1A'

///|
fn PendingRendezvous::has_start(
  self : PendingRendezvous,
  track : @wire.FullTrackName,
) -> Bool {
  self.track == track &&
  self.params.any(p => {
    p.ptype == @wire.param_location_filter &&
    p.value is LocFilter(filter) &&
    filter.filter_type == @wire.loc_filter_absolute_start
  })
}

///|
/// A live-only viewer must not implicitly enable a file capture.
fn WorkerRuntime::needs_initial_range(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Bool {
  for _, pc in self.conns {
    if !pc.closed && pc.pending_rendezvous.any(rv => rv.has_start(track)) {
      return true
    }
  }
  for _, wp in self.ws_peers {
    if wp.pending_rendezvous.any(rv => rv.has_start(track)) {
      return true
    }
  }
  false
}

///|
fn loop_cache_limit(props : Array[@wire.KeyValuePair]) -> UInt64? {
  for p in props {
    if p is IntPair(key, ms) && key == @wire.prop_max_cache_duration {
      return Some(ms)
    }
  }
  None
}

///|
/// Keep the cache snapshot separate from the bounded live queue. Take it in
/// the same non-yielding turn as sink registration, before the ACK. References
/// share existing immutable bytes. Never stage a partial multi-slice object.
fn WorkerRuntime::sibling_snapshot(
  self : WorkerRuntime,
  tr : @wire.FullTrackName,
  now_ms : UInt64,
  history : Bool,
) -> Array[@relay.FastObjectRef] {
  let snapshot = []
  if !self.relay.is_publisher_bound(tr) {
    return snapshot
  }
  let mut left = internal_queue_cap
  ignore(
    self.relay.for_each_cached_keyframe(tr, now_ms~, data_history=history, obj => {
      let frames = 1 + Int32::max(0, obj.payload_len - 1) / 32768
      if frames <= left {
        left -= frames
        snapshot.push(obj)
      } else {
        left = 0
      }
    }),
  )
  snapshot
}

///|
/// The two workers use process-relative monotonic clocks. Convert only at
/// the loopback boundary and reject a backwards jump, an impossible local
/// timestamp or a TTL exhausted in transit. Do not grant a fresh TTL.
fn replay_arrival(
  origin : UInt64,
  wall : UInt64,
  now_ms : UInt64,
  ttl : UInt64,
) -> UInt64? {
  if origin > wall || wall - origin >= ttl || wall - origin > now_ms {
    return None
  }
  Some(now_ms - (wall - origin))
}

///|
async fn write_sibling_snapshot(
  conn : @socket.Tcp,
  clock : @driver.MonotonicClock,
  slot : UInt32,
  snapshot : Array[@relay.FastObjectRef],
  limit : UInt64?,
) -> Unit {
  for i, obj in snapshot {
    let frames : Array[Bytes] = []
    @cascade.encode_object_to_loop_frames(slot, obj, frames)
    let header : @cascade.LoopHeader = {
      op: loop_op_replay_origin,
      flags: b'\x00',
      track_slot: slot,
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id.to_uint(),
      object_id: 0U,
      priority: b'\x00',
      status_byte: b'\x00',
      loc_flags16: 0,
      props_len: 0,
      payload_len: 0,
    }
    if limit is Some(ttl) {
      let now = (clock.now_us() / 1000L).reinterpret_as_uint64()
      let wall = @async.now().reinterpret_as_uint64()
      if now < obj.arrival_ms ||
        now - obj.arrival_ms >= ttl ||
        now - obj.arrival_ms > wall {
        continue
      }
      let origin = wall - (now - obj.arrival_ms)
      let preamble = @cascade.encode_loop_frame(
        { ..header, group_id: origin, },
        b""[:],
        b""[:],
      )
      conn.write(preamble)
    }
    for frame in frames {
      conn.write(frame)
    }
    if obj.delivery == @wire.Subgroup &&
      obj.subgroup_end_of_group &&
      (
        i + 1 == snapshot.length() ||
        snapshot[i + 1].group_id != obj.group_id ||
        snapshot[i + 1].subgroup_id != obj.subgroup_id
      ) {
      conn.write(
        @cascade.encode_loop_frame(
          {
            ..header,
            op: @cascade.loop_op_subgroup_fin,
            flags: @cascade.loop_flag_sg_eog,
          },
          b""[:],
          b""[:],
        ),
      )
    }
  }
}
