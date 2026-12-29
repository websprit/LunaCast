///|
/// Reclaim virtual `lunacast/v1/room/<id>/catalog` tracks, aliases, speaker observers, and L2/L3
/// route entries 3 seconds after a room becomes empty and has zero remaining consumers.
fn WorkerRuntime::reap_empty_room_catalogs(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_us : Int64,
) -> Unit {
  if self.room_catalog_aliases.is_empty() && self.room_speakers.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let stale_speakers : Array[String] = []
  for rid, _ in self.room_speakers {
    if !self.rooms.has_room(rid) && !self.room_catalog_aliases.contains(rid) {
      let has_local_cat = match
        (Some(@msf.room_catalog_track(@cluster.string_to_utf8_bytes(rid))) catch {
          _ => None
        }) {
        Some(cat_tr) => self.relay.find_track(cat_tr) is Some(_)
        None => false
      }
      if !has_local_cat {
        stale_speakers.push(rid)
      }
    }
  }
  for rid in stale_speakers {
    self.room_speakers.remove(rid)
    self.parsed_room_catalogs.remove(rid)
    self.audio_speaker_tid_cache.clear()
  }

  let to_reap : Array[(String, UInt64)] = []
  for rid, alias_id in self.room_catalog_aliases {
    if self.rooms.has_room(rid) {
      self.room_catalog_empty_since.remove(rid)
      continue
    }
    let since_ms = match self.room_catalog_empty_since.get(rid) {
      Some(t) => t
      None => {
        self.room_catalog_empty_since[rid] = now_ms
        now_ms
      }
    }
    if now_ms >= since_ms && now_ms - since_ms >= 3_000UL {
      let rid_bytes = @cluster.string_to_utf8_bytes(rid)
      if (Some(@msf.room_catalog_track(rid_bytes)) catch { _ => None })
        is Some(cat_tr) {
        if !self.has_cascade_consumers(cat_tr) {
          to_reap.push((rid, alias_id))
        }
      } else {
        to_reap.push((rid, alias_id))
      }
    }
  }
  for item in to_reap {
    let (rid, alias_id) = item
    self.room_catalog_aliases.remove(rid)
    self.room_catalog_empty_since.remove(rid)
    self.room_speakers.remove(rid)
    self.parsed_room_catalogs.remove(rid)
    self.relay.unregister_publisher(self.sfu_pub_peer, alias_id, on_downstream=dc => {
      self.deliver_dc_any(dc, now_us)
    })
    let rid_bytes = @cluster.string_to_utf8_bytes(rid)
    if (Some(@msf.room_catalog_track(rid_bytes)) catch { _ => None })
      is Some(cat_tr) {
      self.close_sibling_sinks_for_track(cat_tr)
      self.remove_local_ns_if_unused(cat_tr.track_ns, ctx.pending_ns_withdraws)
    }
  }
}

///|
/// QUIC and QMUX share the relay's last-subscriber and last-publisher
/// callbacks. During node shutdown, retire the routing state without racing
/// the final GOAWAY with a reset, PUBLISH_DONE, or namespace withdrawal.
/// An administrative drain alone leaves existing sessions usable.
fn WorkerRuntime::remove_transport_peer(
  self : WorkerRuntime,
  peer : @relay.PeerId,
  now_us : Int64,
) -> Unit {
  let shutdown = self.stop_flag
  ignore(
    self.relay.remove_peer(
      peer,
      on_upstream=action => {
        dispatch_upstream_action(
          action,
          now_us,
          (now_us / 1000L).reinterpret_as_uint64(),
          pid => self.find_conn_by_peer(pid),
          self.relay,
          ws_peers=self.ws_peers,
          shutdown~,
        )
      },
      on_notify=note => if !shutdown { self.deliver_ns_any(note, now_us) },
      on_downstream=dc => if !shutdown { self.deliver_dc_any(dc, now_us) },
    ),
  )
}

///|
fn WorkerRuntime::cleanup_dead_peer(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  pc : ActivePeerConn,
  now_us : Int64,
) -> Unit {
  if pc.media_trace is Some(trace) {
    for slot in pc.out_uni {
      trace.finish(slot.quic_sid, true)
    }
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  for sact in pc.switcher.clear(self.dynacast, now_ms) {
    if sact is @sfu.Dynacast(dact) {
      self.dispatch_dynacast_action(dact, now_us)
    }
  }
  self.clear_peer_switcher_watches(pc.peer_id)
  pc.bwe.clear()
  pc.fail_all_upstream_pulls(self.relay, now_us, find_conn, on_ws_pull_err=(
    peer,
    sid,
    code,
    reason,
    details,
  ) => self.deliver_pull_err_any(peer, sid, code, reason, details))
  self.remove_transport_peer(pc.peer_id, now_us)
  self.close_disconnected_pull_sinks(pc.req_streams)
  for pfx in pc.published_prefixes {
    self.remove_local_ns_if_unused(pfx, ctx.pending_ns_withdraws)
  }
  for tr in pc.published_tracks {
    self.on_sfu_track_unpublished(tr, now_ms, owner=pc.peer_id)
    self.close_sibling_sinks_for_track(tr)
    self.remove_local_ns_if_unused(tr.track_ns, ctx.pending_ns_withdraws)
  }
}

///|
fn WorkerRuntime::close_l2_ctrl_conns(self : WorkerRuntime) -> Unit {
  let keys : Array[String] = []
  for k, tcp in self.l2_ctrl_conns {
    tcp.close()
    keys.push(k)
  }
  for k in keys {
    self.l2_ctrl_conns.remove(k)
  }
}
