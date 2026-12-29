///|
fn WorkerRuntime::has_cascade_consumers(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Bool {
  // Any live local subscriber (even if temporarily paused by SFU BWE congestion or client PAUSED=1)
  // MUST retain the upstream cascade pull; reaping tears down the TrackHub and emits PUBLISH_DONE!
  if self.relay.find_track(track) is Some(tid) &&
    self.relay.track_subscriber_count(tid) > 0 {
    return true
  }
  let tkey = @relay.encode_track_key(track)
  if self.sibling_sinks.get(tkey) is Some(arr) {
    for s in arr {
      if s.active {
        return true
      }
    }
  }
  for _, pc in self.conns {
    if !pc.closed {
      if pc.switcher.has_pending_track(track) {
        return true
      }
      for rv in pc.pending_rendezvous {
        if rv.track == track {
          return true
        }
      }
    }
  }
  for _, pc in self.mesh_conns {
    if !pc.closed {
      for rv in pc.pending_rendezvous {
        if rv.track == track {
          return true
        }
      }
    }
  }
  for _, wp in self.ws_peers {
    if wp.switcher.has_pending_track(track) {
      return true
    }
    for rv in wp.pending_rendezvous {
      if rv.track == track {
        return true
      }
    }
  }
  false
}

///|
/// Reclaim idle L2 Loopback and L3 Mesh upstream pulls once all local and sibling consumers detach.
fn WorkerRuntime::reap_idle_cascade_pulls(
  self : WorkerRuntime,
  now_ms : UInt64,
) -> Unit {
  if self.active_l2_pulls.is_empty() && self.active_l3_pulls.is_empty() {
    return
  }
  if now_ms < self.last_cascade_reap_ms ||
    now_ms - self.last_cascade_reap_ms < 50UL {
    return
  }
  self.last_cascade_reap_ms = now_ms
  for _, l2 in self.active_l2_pulls {
    if !l2.unsub_requested &&
      now_ms >= l2.opened_ms &&
      now_ms - l2.opened_ms >= 80UL &&
      !self.has_cascade_consumers(l2.track) {
      l2.unsub_requested = true
      ignore(l2.stop_q.try_put(()) catch { _ => false })
    }
  }
  let idle_l3 : Array[Bytes] = []
  for tkey, l3 in self.active_l3_pulls {
    if now_ms >= l3.opened_ms &&
      now_ms - l3.opened_ms >= 80UL &&
      !self.has_cascade_consumers(l3.track) {
      // Keep ownership until cancellation is queued. A saturated queue is
      // retried at the next sweep if demand has not returned by then.
      if (self.mesh_commands.try_put(StopPull(l3)) catch { _ => false }) {
        idle_l3.push(tkey)
      }
    }
  }
  for tkey in idle_l3 {
    self.active_l3_pulls.remove(tkey)
  }
}

///|
/// Deduplicated L2/L3 subscription miss handler: NEVER registers a premature empty TrackHub
/// before the upstream sibling or remote node confirms the track exists (§7.5)!
fn WorkerRuntime::handle_sub_miss(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  track : @wire.FullTrackName,
  from_sibling~ : Bool = false,
) -> Bool {
  let tkey = @relay.encode_track_key(track)
  // Fast idempotence guard: if an L2 or L3 pull is already active or in-flight for `track`,
  // NEVER re-acquire `loop_pulls` or push duplicate requests on `tick_rendezvous` retries!
  if self.relay.is_publisher_bound(track) || self.active_l3_pulls.contains(tkey) {
    return true
  }
  if self.loop_pulls.has_track(track) || self.active_l2_pulls.contains(tkey) {
    // Two workers with stale announcements may ask one another. An inbound
    // sibling probe must never wait on this worker's own outgoing L2 probe.
    return !from_sibling
  }

  // 1. Check intra-node sibling workers first (Level 2: 32B Loopback TCP, 0 crypto).
  let target_sibling = if from_sibling {
    None
  } else {
    self.find_sibling_owner(track.track_ns)
  }
  if target_sibling is Some(owner_slot) && owner_slot != self.cfg.worker_slot {
    if self.loop_pulls.acquire(track, owner_slot) is Some((slot_id, is_first)) {
      if is_first {
        let put_ok = self.pending_loop_reqs.try_put(
          (owner_slot, slot_id, track),
        ) catch {
          _ => false
        }
        if !put_ok {
          ignore(self.loop_pulls.release(track, owner_worker=owner_slot))
          return false
        }
        self.cascade_upstream_pulls_total += 1UL
      }
      return true
    }
  }

  // Local publishers can serve this track without an inter-node detour.
  // A federated SFU assembles the room catalog locally, including when a
  // viewer arrives before the first publisher snapshot. Pull only the media.
  if self.cfg.gossip_room_catalog &&
    track.name == b"catalog" &&
    track.track_ns.parts is [b"lunacast", b"v1", b"room", _] {
    return false
  }
  if self.relay.has_namespace_publisher(track.track_ns, self.loop_sub_peer) {
    return false
  }

  // 2. Check inter-node `ClusterDirectory` origins (Level 3: Raw QUIC mTLS single-pull),
  //    ranked by (non-Draining > lowest hop_count > HRW score) with automatic failover to origins[1..]!
  let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  let origins = ctx.dir.lookup_route_origins(
    track.track_ns,
    exclude_node=self.cfg.node_id,
    now_ms~,
  )
  let ranked = rank_l3_route_origins_with_penalties(
    self.cfg.node_id,
    track,
    origins,
    nid => ctx.dir.get_node(nid, now_ms~),
    self.l3_origin_penalty_until_ms,
    now_ms,
  )
  if !ranked.is_empty() {
    // HRW Rendezvous Worker election: when running multi-worker (`workers > 1`), only the
    // designated rendezvous worker pulls cross-node; siblings pull from it over L2 Loopback!
    if self.cfg.workers > 1 {
      let rw = @cluster.select_rendezvous_worker(
        track,
        self.cfg.workers.to_byte(),
      )
      if from_sibling && rw != self.cfg.worker_slot {
        return false
      }
      if rw != self.cfg.worker_slot && self.lookup_sibling_addr(rw) is Some(_) {
        if self.loop_pulls.acquire(track, rw) is Some((slot_id, is_first)) {
          if is_first {
            let put_ok = self.pending_loop_reqs.try_put((rw, slot_id, track)) catch {
              _ => false
            }
            if !put_ok {
              ignore(self.loop_pulls.release(track, owner_worker=rw))
              return false
            }
            self.cascade_upstream_pulls_total += 1UL
          }
          return true
        }
      }
    }
    let (first_node, first_addr, first_hop) = ranked[0]
    let pull : ActiveL3Pull = {
      track,
      origin_node: first_node,
      opened_ms: now_ms,
      candidates: ranked,
      next_cand_idx: 1,
      saw_frame: false,
    }
    let put_ok = self.mesh_commands.try_put(
      StartPull(pull, first_addr, first_hop),
    ) catch {
      _ => false
    }
    if put_ok {
      self.cascade_upstream_pulls_total += 1UL
      self.active_l3_pulls[tkey] = pull
      return true
    }
  }
  false
}
