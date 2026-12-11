///|
/// Level 3 Inter-Node Raw QUIC mTLS Mesh & `ClusterDirectory` Synchronization:
/// - Instantiates the configured `ClusterDirectory` adapter (`standalone` / `etcd` / `redis` / `gossip`)
/// - Synchronizes local namespace publish/withdraw events and node heartbeats with directory & siblings
/// - Runs the dedicated mTLS Mesh QUIC server (`--mesh-listen`) and per-origin outbound pullers

///|
let l3_origin_penalty_ms : UInt64 = 5_000UL

///|
let max_l3_origin_penalties : Int32 = 128

///|
/// Rank multi-origin L3 cascade candidates deterministically using `@cluster.rank_route_candidates`
/// (`non-penalized > penalized`, `Healthy > Draining`, lowest `route_cost`, shortest `hop_path`,
/// highest HRW score).
fn rank_l3_route_origins_with_penalties(
  local_node : UInt16,
  track : @wire.FullTrackName,
  origins : Array[@cluster.RouteOrigin],
  get_node : (UInt16) -> @cluster.NodeRecord?,
  penalties : Map[UInt16, UInt64],
  now_ms : UInt64,
) -> Array[(UInt16, String, Byte)] {
  let ranked = @cluster.rank_route_candidates(
    origins,
    local_node,
    get_node,
    penalties,
    @cluster.hash_track_name(track),
    now_ms,
  )
  let out : Array[(UInt16, String, Byte)] = Array(capacity=ranked.length())
  for orig in ranked {
    if get_node(orig.origin_node) is Some(nd) && !nd.mesh_addr.is_empty() {
      let next_hop = if orig.hop_count.to_int() >= 254 {
        b'\xFF'
      } else {
        (orig.hop_count.to_int() + 1).to_byte()
      }
      out.push((orig.origin_node, nd.mesh_addr, next_hop))
    }
  }
  out
}

///|
/// Rank multi-origin L3 cascade candidates deterministically (`Healthy > Draining`, lowest
/// `route_cost`, shortest `hop_path`/`hop_count`, highest HRW rendezvous score).
pub fn rank_l3_route_origins(
  local_node : UInt16,
  track : @wire.FullTrackName,
  origins : Array[@cluster.RouteOrigin],
  get_node : (UInt16) -> @cluster.NodeRecord?,
) -> Array[(UInt16, String, Byte)] {
  let empty_pen : Map[UInt16, UInt64] = Map([])
  rank_l3_route_origins_with_penalties(
    local_node, track, origins, get_node, empty_pen, 0UL,
  )
}

///|
fn WorkerRuntime::mark_l3_origin_penalized(
  self : WorkerRuntime,
  origin_node : UInt16,
  now_ms : UInt64,
) -> Unit {
  if origin_node == 0 {
    return
  }
  if !self.l3_origin_penalty_until_ms.contains(origin_node) &&
    self.l3_origin_penalty_until_ms.length() >= max_l3_origin_penalties {
    self.l3_origin_penalty_until_ms.clear()
  }
  self.l3_origin_penalty_until_ms[origin_node] = now_ms + l3_origin_penalty_ms
}

///|
/// Build the configured `ClusterDirectory` adapter. Fails closed (raises) on misconfiguration
/// instead of silently downgrading to `StandaloneDirectory`.
async fn build_directory(
  cfg : LunaCastConfig,
) -> (&@cluster.ClusterDirectory, @cluster.StaticGossipDirectory?) {
  match cfg.cluster_kind {
    StandaloneDir =>
      (
        (
          @cluster.StandaloneDirectory::new(local_node=cfg.node_id) :
          &@cluster.ClusterDirectory),
        None,
      )
    EtcdDir => {
      let eps = if cfg.cluster_endpoints.is_empty() {
        ["http://127.0.0.1:2379"]
      } else {
        cfg.cluster_endpoints
      }
      let dir_sec = @cluster.derive_subkey(
        cfg.cluster_secret[:],
        b"lunacast-dir-kv-v1"[:],
      )
      (
        (
          @cluster.EtcdDirectory::new(
            local_node=cfg.node_id,
            endpoints=eps,
            bearer_token=cfg.etcd_token,
            auth_secret=dir_sec,
          ) : &@cluster.ClusterDirectory),
        None,
      )
    }
    RedisDir => {
      let ep = if cfg.cluster_endpoints.is_empty() {
        "127.0.0.1:6379"
      } else {
        cfg.cluster_endpoints[0]
      }
      let dir_sec = @cluster.derive_subkey(
        cfg.cluster_secret[:],
        b"lunacast-dir-kv-v1"[:],
      )
      (
        (
          @cluster.RedisDirectory::new(
            local_node=cfg.node_id,
            endpoint=ep,
            username=cfg.redis_username,
            password=cfg.redis_password,
            auth_secret=dir_sec,
          ) : &@cluster.ClusterDirectory),
        None,
      )
    }
    GossipDir => {
      let bind_addr = if cfg.gossip_listen_udp.is_empty() {
        "127.0.0.1:0"
      } else {
        cfg.gossip_listen_udp
      }
      let g = @cluster.StaticGossipDirectory::bind(
        local_node=cfg.node_id,
        bind_addr~,
        seed_peers=cfg.cluster_endpoints,
        secret=cfg.cluster_secret,
      )
      ((g : &@cluster.ClusterDirectory), Some(g))
    }
  }
}

///|
async fn WorkerRuntime::broadcast_dir_delta_to_siblings(
  self : WorkerRuntime,
  delta : @cluster.ClusterDelta,
) -> Unit {
  match delta {
    NodeChanged(nd) =>
      if nd.node_id != self.cfg.node_id {
        if (Some(@cluster.encode_node_record(nd)) catch { _ => None })
          is Some(raw) {
          self.broadcast_to_siblings(@cascade.loop_op_dir_node_upsert, raw[:])
        }
      }
    NodeExpired(nid) =>
      if nid != self.cfg.node_id {
        self.broadcast_to_siblings(
          @cascade.loop_op_dir_node_remove,
          b""[:],
          track_slot=nid.to_uint(),
        )
      }
    RoutePublished(rt) =>
      if rt.origin_node != self.cfg.node_id {
        if (Some(@cluster.encode_route_origin(rt)) catch { _ => None })
          is Some(raw) {
          self.broadcast_to_siblings(@cascade.loop_op_dir_route_upsert, raw[:])
        }
      }
    RouteWithdrawn(namespace_prefix~, origin_node~) =>
      if origin_node != self.cfg.node_id {
        if encode_ns_body(namespace_prefix) is Some(nb) {
          self.broadcast_to_siblings(
            @cascade.loop_op_dir_route_withdraw,
            nb[:],
            track_slot=origin_node.to_uint(),
          )
        }
      }
    SubjectRevoked(rv) => {
      let ub = @cluster.string_to_utf8_bytes(rv.subject)
      let rb = Buffer(capacity=8 + ub.length())
      let gu = rv.revoke_below_gen.reinterpret_as_uint64()
      for k = 7; k >= 0; k = k - 1 {
        rb.write_byte(((gu >> (k * 8)) & 0xFFUL).to_byte())
      }
      rb.write_bytesview(ub[:])
      self.broadcast_to_siblings(@cascade.loop_op_auth_revoke, rb.to_bytes()[:])
    }
    TrackMuteChanged(mt) =>
      if (Some(@cascade.encode_track_name_body(mt.track)) catch { _ => None })
        is Some(tb) {
        let mb = Buffer(capacity=1 + tb.length())
        mb.write_byte(if mt.muted { b'\x01' } else { b'\x00' })
        mb.write_bytesview(tb[:])
        self.broadcast_to_siblings(
          @cascade.loop_op_track_mute,
          mb.to_bytes()[:],
        )
      }
  }
}

///|
/// Coroutine C: Publish/withdraw announcements to siblings + `ClusterDirectory` sync.
async fn WorkerRuntime::run_directory_sync_loop(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  gossip_opt : @cluster.StaticGossipDirectory?,
) -> Unit {
  let mut last_sync_ms = 0UL
  let mut last_gossip_pull_ms = 0UL
  let mut last_metrics_push_ms = 0UL
  while !self.stop_flag {
    // Replay local published namespaces onto newly registered or restarted L2 siblings!
    while (self.pending_sibling_resync.try_get() catch { _ => None })
          is Some((_sib_slot, sib_addr)) {
      for ns in self.local_published_ns {
        if encode_ns_body(ns) is Some(nb) {
          self.send_l2_ctrl_frame(
            sib_addr,
            @cascade.loop_op_pub_ns,
            self.cfg.worker_slot.to_uint(),
            nb[:],
          )
        }
      }
      for line in self.snapshot_local_room_syncs() {
        self.send_l2_ctrl_frame(
          sib_addr,
          @cascade.loop_op_room_sync,
          self.cfg.worker_slot.to_uint(),
          line[:],
        )
      }
      if self.cfg.worker_slot == b'\x00' {
        // Replay active track mutes & subject revocations so restarted siblings cannot lose policy!
        for muted_tr in self.relay.export_muted_tracks() {
          if (Some(@cascade.encode_track_name_body(muted_tr)) catch {
              _ => None
            })
            is Some(tb) {
            let mb = Buffer(capacity=1 + tb.length())
            mb.write_byte(b'\x01')
            mb.write_bytesview(tb[:])
            self.send_l2_ctrl_frame(
              sib_addr,
              @cascade.loop_op_track_mute,
              0U,
              mb.to_bytes()[:],
            )
          }
        }
        for rev_entry in self.auth.export_subject_revocations() {
          let (uid, min_gen) = rev_entry
          let ub = @cluster.string_to_utf8_bytes(uid)
          let rb = Buffer(capacity=8 + ub.length())
          let gu = min_gen.reinterpret_as_uint64()
          for k = 7; k >= 0; k = k - 1 {
            rb.write_byte(((gu >> (k * 8)) & 0xFFUL).to_byte())
          }
          rb.write_bytesview(ub[:])
          self.send_l2_ctrl_frame(
            sib_addr,
            @cascade.loop_op_auth_revoke,
            0U,
            rb.to_bytes()[:],
          )
        }
      }
    }
    // Drain immediate namespace announcements FIRST so sibling routing tables (`loop_op_pub_ns`)
    // are always populated BEFORE any `loop_op_room_sync` triggers downstream MSF catalog updates!
    while true {
      let ns_opt = queue_get_timeout(ctx.pending_ns_announces, 20)
      guard ns_opt is Some(ns) else { break }
      if encode_ns_body(ns) is Some(nb) {
        self.broadcast_to_siblings(@cascade.loop_op_pub_ns, nb[:])
      }
      let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
      ignore(
        ctx.dir.publish_route(
          {
            namespace_prefix: ns,
            origin_node: self.cfg.node_id,
            hop_count: b'\x00',
            revision: 0UL,
            lease_until_ms: 0UL,
            hop_path: [self.cfg.node_id],
            route_cost: self.cfg.cascade_link_cost,
            origin_epoch: self.node_epoch,
          },
          ttl_ms=@cluster.default_lease_ttl_ms,
          now_ms~,
        ) catch {
          _ => false
        },
      )
    }
    while (self.pending_room_syncs.try_get() catch { _ => None })
          is Some(sync_payload) {
      self.broadcast_to_siblings(@cascade.loop_op_room_sync, sync_payload[:])
    }
    // Drain sibling-proxied external namespace announcements on Worker 0.
    while true {
      let ext_opt = ctx.pending_ext_ns_announces.try_get() catch { _ => None }
      guard ext_opt is Some(ns) else { break }
      let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
      ignore(
        ctx.dir.publish_route(
          {
            namespace_prefix: ns,
            origin_node: self.cfg.node_id,
            hop_count: b'\x00',
            revision: 0UL,
            lease_until_ms: 0UL,
            hop_path: [self.cfg.node_id],
            route_cost: self.cfg.cascade_link_cost,
            origin_epoch: self.node_epoch,
          },
          ttl_ms=@cluster.default_lease_ttl_ms,
          now_ms~,
        ) catch {
          _ => false
        },
      )
    }
    // Drain immediate namespace withdrawals.
    while true {
      let w_opt = ctx.pending_ns_withdraws.try_get() catch { _ => None }
      guard w_opt is Some(ns) else { break }
      if encode_ns_body(ns) is Some(nb) {
        self.broadcast_to_siblings(@cascade.loop_op_unpub_ns, nb[:])
      }
      if !self.has_any_sibling_ns(ns) {
        ctx.dir.withdraw_route(ns, self.cfg.node_id) catch {
          _ => ()
        }
      }
    }
    // Drain sibling-proxied external namespace withdrawals on Worker 0.
    while true {
      let ew_opt = ctx.pending_ext_ns_withdraws.try_get() catch { _ => None }
      guard ew_opt is Some(ns) else { break }
      if !self.has_remaining_local_ns(ns) && !self.has_any_sibling_ns(ns) {
        ctx.dir.withdraw_route(ns, self.cfg.node_id) catch {
          _ => ()
        }
      }
    }
    let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
    if ctx.bound_quic_addr is Some(qaddr) &&
      (last_sync_ms == 0UL || now_ms - last_sync_ms >= 200UL) {
      last_sync_ms = now_ms
      if self.cfg.worker_slot == b'\x00' {
        let pub_uri = if self.cfg.public_uri.is_empty() {
          "moqt://\{qaddr}"
        } else {
          self.cfg.public_uri
        }
        let mesh_str = if !self.cfg.mesh_advertise.is_empty() {
          self.cfg.mesh_advertise
        } else {
          match ctx.bound_mesh_addr {
            Some(ma) => ma.to_string()
            None => ""
          }
        }
        let st : @cluster.NodeStatus = if self.draining {
          Draining
        } else {
          Healthy
        }
        let reg_ok = Some(
          ctx.dir.register_or_renew_node(
            {
              node_id: self.cfg.node_id,
              public_uri: pub_uri,
              mesh_addr: mesh_str,
              worker_count: self.cfg.workers.to_byte(),
              status: st,
              revision: 0UL,
              lease_until_ms: 0UL,
              node_epoch: self.node_epoch,
            },
            ttl_ms=@cluster.default_lease_ttl_ms,
            now_ms~,
          ),
        ) catch {
          _ => None
        }
        if reg_ok is Some(_) {
          self.dir_synced_once = true
        }
        if gossip_opt is Some(g) &&
          (last_gossip_pull_ms == 0UL || now_ms - last_gossip_pull_ms >= 2000UL) {
          last_gossip_pull_ms = now_ms
          g.request_anti_entropy() catch {
            _ => ()
          }
        }
      }
      let deltas = ctx.dir.sync(now_ms~) catch { _ => [] }
      if self.cfg.worker_slot == b'\x00' {
        self.directory_full_resyncs_cached = ctx.dir.full_resync_count()
      } else if last_metrics_push_ms == 0UL ||
        now_ms - last_metrics_push_ms >= 1_000UL {
        if self.lookup_sibling_addr(b'\x00') is Some(w0_addr) {
          last_metrics_push_ms = now_ms
          let snap_wire = encode_worker_metrics_snapshot(
            self.capture_local_metrics_snapshot(now_ms),
          )
          self.send_l2_ctrl_frame(
            w0_addr,
            @cascade.loop_op_metrics_snapshot,
            self.cfg.worker_slot.to_uint(),
            snap_wire[:],
          )
        }
      }
      self.tick_cascade_tree_reannounce(ctx, now_ms)
      let sync_now_us = ctx.clock.now_us()
      for d in deltas {
        match d {
          RoutePublished(rt) =>
            if rt.origin_node != self.cfg.node_id &&
              !self.has_any_sibling_ns(rt.namespace_prefix) {
              self.fanout_external_ns_event(
                ctx,
                rt.namespace_prefix,
                true,
                sync_now_us,
              )
            }
          RouteWithdrawn(namespace_prefix~, origin_node~) =>
            if origin_node != self.cfg.node_id {
              self.fanout_external_ns_event(
                ctx, namespace_prefix, false, sync_now_us,
              )
            }
          SubjectRevoked(rv) => {
            ignore(
              self.enforce_local_subject_revocation(
                rv.subject,
                rv.revoke_below_gen,
                sync_now_us,
              ),
            )
            match parse_room_revocation_key(rv.subject) {
              Some((target_rid, target_uid)) => {
                let r_tr = self.rooms.resolve_participant_tracks(
                  target_rid, target_uid, "",
                )
                if self.rooms.kick_participant(target_rid, target_uid, now_ms)
                  is Ok(k) {
                  self.on_sfu_participant_removed(
                    target_rid, target_uid, r_tr, now_ms,
                  )
                  if k.catalog_update is Some(upd) {
                    self.publish_room_catalog_update(upd, now_ms)
                  }
                }
              }
              None =>
                for rid in self.rooms.room_ids() {
                  let r_tr = self.rooms.resolve_participant_tracks(
                    rid,
                    rv.subject,
                    "",
                  )
                  if self.rooms.kick_participant(rid, rv.subject, now_ms)
                    is Ok(k) {
                    self.on_sfu_participant_removed(
                      rid,
                      rv.subject,
                      r_tr,
                      now_ms,
                    )
                    if k.catalog_update is Some(upd) {
                      self.publish_room_catalog_update(upd, now_ms)
                    }
                  }
                }
            }
          }
          TrackMuteChanged(mt) =>
            self.apply_local_track_or_role_mute(mt.track, mt.muted)
          _ => ()
        }
        if self.cfg.worker_slot == b'\x00' && self.cfg.workers > 1 {
          self.broadcast_dir_delta_to_siblings(d)
        }
      }
    }
  }
}

///|
/// Coroutine D: Level 3 Dedicated Raw QUIC mTLS Mesh Server (`--mesh-listen`).
async fn WorkerRuntime::run_l3_mesh_server(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  cid_secret : @cid.CidSecret,
  trusted_mesh_certs : Array[Bytes],
) -> Unit {
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  let find_pull = fn(tid : @relay.TrackId) {
    self.find_inflight_pull_by_track(tid)
  }
  let mcfg = @cascade.build_mesh_quic_server_config(
    bind_addr=self.cfg.mesh_listen_udp,
    node_id=self.cfg.node_id,
    worker_slot=self.cfg.worker_slot,
    cid_secret~,
    local_cert=self.mesh_cert,
    trusted_peer_certs=trusted_mesh_certs[:],
  )
  @driver.run_quic_udp_server(
    mcfg,
    self.mesh_cert,
    on_ready=maddr => ctx.bound_mesh_addr = Some(maddr),
    should_stop=() => self.stop_flag,
    on_drain=(ep, now_us) => {
      let now_ms = (now_us / 1000L).reinterpret_as_uint64()
      let dead : Array[Bytes] = []
      for cid, pc in self.mesh_conns {
        if !ep.conns.contains(cid) || pc.closed {
          dead.push(cid)
        } else if ep.conns.get(cid) is Some(s) {
          pc.moqt.on_timer(now_ms)
          if pc.last_keepalive_ms == 0UL ||
            now_ms >= pc.last_keepalive_ms + 10_000UL {
            if @driver.maybe_queue_session_keepalive(s, now_us) {
              pc.last_keepalive_ms = now_ms
            }
          }
          pc.flush_moqt(s, now_us)
          pc.tick_rendezvous(
            s,
            self.relay,
            now_us,
            on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
            find_conn_by_peer=find_conn,
            find_inflight_pull_by_track=find_pull,
          )
          pc.pump_media_out(s, self.relay, now_ms)
        }
      }
      for cid in dead {
        if ep.conns.get(cid) is Some(s) && s.phase == @conn.Phase::Active {
          s.close(0UL, b"", now_us, application=true)
        }
        if self.mesh_conns.get(cid) is Some(pc) {
          self.mesh_peer_to_cid.remove(pc.peer_id)
          self.cleanup_dead_peer(ctx, pc, now_us)
        }
        self.mesh_conns.remove(cid)
        self.mesh_sess_refs.remove(cid)
      }
      self.reap_idle_cascade_pulls(now_ms)
    },
    on_session=(sess, now_us) => {
      let pc = match self.mesh_conns.get(sess.cid) {
        Some(c) => c
        None => {
          if sess.phase != @conn.Phase::Active {
            return
          }
          guard self.relay.add_peer() is Some(pid) else {
            sess.close(@wire.err_internal_error, b"", now_us, application=true)
            return
          }
          let c = ActivePeerConn::new(pid, is_mesh=true)
          self.mesh_conns[sess.cid] = c
          self.mesh_peer_to_cid[pid] = sess.cid
          c
        }
      }
      self.mesh_sess_refs[sess.cid] = sess
      pc.on_quic_session_wake(
        sess,
        self.cfg.node_id,
        self.relay,
        now_us,
        on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
        on_object_ingested=(tr, fobj) => self.push_to_sibling_sinks(tr, fobj),
        on_subgroup_finished=(tr_name, gid, sgid, eog) => {
          self.broadcast_subgroup_ctl_to_sinks(
            tr_name, @cascade.loop_op_subgroup_fin, gid, sgid, eog,
          )
        },
        on_subgroup_reset=(tr_name, gid, sgid, code) => {
          self.broadcast_subgroup_ctl_to_sinks(
            tr_name,
            @cascade.loop_op_subgroup_reset,
            gid,
            sgid,
            false,
            reset_code=code,
          )
        },
        find_conn_by_peer=find_conn,
        find_inflight_pull_by_track=find_pull,
        query_external_ns_suffixes=(pfx, ms) => {
          self.query_external_ns_suffixes(ctx, pfx, ms)
        },
        on_ws_dc=dc => self.deliver_dc_any(dc, now_us),
        on_ws_ns=note => self.deliver_ns_any(note, now_us),
        on_ws_pull_ok=(peer, sid, alias_id, ok_p, tprops) => {
          self.deliver_pull_ok_any(peer, sid, alias_id, ok_p, tprops)
        },
        on_ws_pull_err=(peer, sid, code, reason, details) => {
          self.deliver_pull_err_any(peer, sid, code, reason, details)
        },
      )
    },
  )
}

///|

///|
/// Handle an L3 origin pull failure: automatically fail over to the next ranked candidate in
/// `ActiveL3Pull.candidates` if available; only reject waiting downstream subscribers once every
/// origin candidate has been exhausted.
fn WorkerRuntime::fail_or_failover_l3_pull(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  tr : @wire.FullTrackName,
  code : UInt64,
  reason : Bytes,
) -> Unit {
  let tkey = @relay.encode_track_key(tr)
  let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  if self.active_l3_pulls.get(tkey) is Some(l3) {
    self.mark_l3_origin_penalized(l3.origin_node, now_ms)
    while l3.next_cand_idx < l3.candidates.length() {
      let (next_node, next_addr, next_hop) = l3.candidates[l3.next_cand_idx]
      l3.next_cand_idx += 1
      let put_ok = self.pending_mesh_reqs.try_put(
        (next_node, next_addr, next_hop, tr),
      ) catch {
        _ => false
      }
      if put_ok {
        l3.origin_node = next_node
        return
      }
    }
    self.active_l3_pulls.remove(tkey)
  }
  self.fail_all_cascade_waits(ctx, tr, code, reason)
}

///|
async fn WorkerRuntime::run_l3_mesh_origin_worker(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  origin_node : UInt16,
  mesh_ep : String,
  hop_count : Byte,
  nq : @async.Queue[(UInt16, @wire.FullTrackName)],
  unsub_q : @async.Queue[@wire.FullTrackName],
  mesh_node_queues : Map[UInt16, @async.Queue[(UInt16, @wire.FullTrackName)]],
  mesh_unsub_queues : Map[UInt16, @async.Queue[@wire.FullTrackName]],
  trusted_mesh_certs : Array[Bytes],
) -> Unit {
  let deliver_dc = fn(dc : @relay.DownstreamControl) {
    self.deliver_dc_any(dc, ctx.clock.now_us())
  }
  defer {
    mesh_node_queues.remove(origin_node)
    mesh_unsub_queues.remove(origin_node)
    while (nq.try_get() catch { _ => None }) is Some((_, tr)) {
      self.fail_or_failover_l3_pull(
        ctx, tr, @wire.req_err_internal_error, b"mesh origin worker exited",
      )
    }
  }
  let cli_opt = Some(
    @cascade.MeshQuicClient::connect(
      local_node=self.cfg.node_id,
      hop_count~,
      remote_endpoint=mesh_ep,
      local_cert=self.mesh_cert,
      trusted_peer_certs=trusted_mesh_certs[:],
      server_name=self.cfg.mesh_sni,
    ),
  ) catch {
    _ => None
  }
  guard cli_opt is Some(mcli) else { return }
  let u_opt = Some(@socket.UdpClient(@socket.Addr::parse(mesh_ep[:]))) catch {
    _ => None
  }
  guard u_opt is Some(udp_cli) else { return }
  defer udp_cli.close()
  let queued_before_est : Array[(UInt16, @wire.FullTrackName)] = []
  defer {
    while !queued_before_est.is_empty() {
      let (_, tr) = queued_before_est.remove(0)
      self.fail_or_failover_l3_pull(
        ctx, tr, @wire.req_err_internal_error, b"mesh link closed before setup",
      )
    }
    mcli.fail_all_pulls(
      self.relay,
      self.mesh_pub_peer,
      on_sub_error=(tr, code, msg) => {
        self.fail_or_failover_l3_pull(
          ctx,
          tr,
          code,
          @cluster.string_to_utf8_bytes(msg),
        )
      },
      on_pub_done=(tr, _) => {
        self.active_l3_pulls.remove(@relay.encode_track_key(tr))
        self.close_sibling_sinks_for_track(tr)
      },
      on_downstream=deliver_dc,
    )
  }

  let rbuf = FixedArray::make(65536, b'\x00')
  let on_sub_ok = fn(
    tr : @wire.FullTrackName,
    _alias : UInt64,
    _largest : @wire.Location?,
  ) {
    let now_us = ctx.clock.now_us()
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    if self.active_l3_pulls.get(@relay.encode_track_key(tr)) is Some(l3) &&
      now_ms >= l3.opened_ms {
      self.sub_setup_hist.observe_ms(
        sub_setup_bucket_bounds,
        now_ms - l3.opened_ms,
      )
    }
    self.wake_all_rendezvous(ctx, now_us)
  }
  let on_sub_error = fn(tr : @wire.FullTrackName, code : UInt64, msg : String) {
    self.fail_or_failover_l3_pull(
      ctx,
      tr,
      code,
      @cluster.string_to_utf8_bytes(msg),
    )
  }
  let on_pub_done = fn(tr : @wire.FullTrackName, _code : UInt64) {
    self.active_l3_pulls.remove(@relay.encode_track_key(tr))
    self.close_sibling_sinks_for_track(tr)
  }
  let seen_l3_first_frame : Map[Bytes, Bool] = Map([])
  let on_ingested = fn(tr : @wire.FullTrackName, fobj : @relay.FastObjectRef) {
    let now_us = ctx.clock.now_us()
    self.cascade_bytes_total += fobj.payload.length().to_uint64()
    if fobj.is_first_piece() {
      let tk = @relay.encode_track_key(tr)
      if !seen_l3_first_frame.contains(tk) {
        if seen_l3_first_frame.length() >= 4096 {
          seen_l3_first_frame.clear()
        }
        seen_l3_first_frame[tk] = true
        let now_ms = (now_us / 1000L).reinterpret_as_uint64()
        if self.active_l3_pulls.get(tk) is Some(l3) && now_ms >= l3.opened_ms {
          self.first_frame_hist.observe_ms(
            first_frame_bucket_bounds,
            now_ms - l3.opened_ms,
          )
        }
      }
    }
    self.on_sfu_media_ingested(tr, fobj, now_us)
    self.push_to_sibling_sinks(tr, fobj)
  }
  let on_sg_fin = fn(
    tr_name : @wire.FullTrackName,
    gid : UInt64,
    sgid : UInt64,
    eog : Bool,
  ) {
    self.broadcast_subgroup_ctl_to_sinks(
      tr_name, @cascade.loop_op_subgroup_fin, gid, sgid, eog,
    )
  }

  while !self.stop_flag && !mcli.is_closed() {
    while (unsub_q.try_get() catch { _ => None }) is Some(utr) {
      let mut removed_queued = false
      let mut qi = 0
      while qi < queued_before_est.length() {
        if queued_before_est[qi].1 == utr {
          ignore(queued_before_est.remove(qi))
          removed_queued = true
          break
        }
        qi += 1
      }
      if !removed_queued {
        ignore(
          mcli.unsubscribe_track(
            origin_node,
            utr,
            self.relay,
            self.mesh_pub_peer,
            on_downstream=deliver_dc,
          ),
        )
      }
    }
    while (nq.try_get() catch { _ => None }) is Some(item) {
      if mcli.is_established() {
        if !mcli.subscribe_track(item.0, item.1) {
          self.active_l3_pulls.remove(@relay.encode_track_key(item.1))
          self.fail_all_cascade_waits(
            ctx,
            item.1,
            @wire.req_err_internal_error,
            b"mesh subscribe rejected",
          )
        }
      } else if queued_before_est.length() < 256 {
        queued_before_est.push(item)
      }
    }
    let us = ctx.clock.now_us()
    mcli.quic_cli.tick(us)
    mcli.step(
      self.relay,
      self.mesh_pub_peer,
      us,
      on_sub_ok~,
      on_sub_error~,
      on_pub_done~,
      on_ingested~,
      on_subgroup_finished=on_sg_fin,
      on_downstream=deliver_dc,
    )
    if mcli.is_established() && !queued_before_est.is_empty() {
      while !queued_before_est.is_empty() {
        let (onid, tr) = queued_before_est.remove(0)
        if !mcli.subscribe_track(onid, tr) {
          self.active_l3_pulls.remove(@relay.encode_track_key(tr))
          self.fail_all_cascade_waits(
            ctx, tr, @wire.req_err_internal_error, b"mesh subscribe rejected",
          )
        }
      }
      mcli.step(
        self.relay,
        self.mesh_pub_peer,
        ctx.clock.now_us(),
        on_sub_ok~,
        on_sub_error~,
        on_pub_done~,
        on_ingested~,
        on_subgroup_finished=on_sg_fin,
        on_downstream=deliver_dc,
      )
    }
    for pkt in mcli.quic_cli.poll_out(ctx.clock.now_us()) {
      udp_cli.send(pkt) catch {
        _ => ()
      }
    }
    let rx_opt = @async.with_timeout_opt(10, () => udp_cli.recv(rbuf)) catch {
      _ => None
    }
    if rx_opt is Some(n) && n > 0 {
      let p = Bytes::from_array(rbuf[:n])
      mcli.quic_cli.recv(p, ctx.clock.now_us()) catch {
        _ => ()
      }
      mcli.step(
        self.relay,
        self.mesh_pub_peer,
        ctx.clock.now_us(),
        on_sub_ok~,
        on_sub_error~,
        on_pub_done~,
        on_ingested~,
        on_subgroup_finished=on_sg_fin,
        on_downstream=deliver_dc,
      )
    }
  }
}

///|
/// Coroutine E: Level 3 Outbound Raw QUIC mTLS Puller (reuses 1 connection per `origin_node`
/// and deduplicates tracks via `MeshPullTable`, zero premature `SUBSCRIBE_OK`).
async fn WorkerRuntime::run_l3_mesh_puller(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  group : @async.TaskGroup[Unit],
  trusted_mesh_certs : Array[Bytes],
) -> Unit {
  let mesh_node_queues : Map[
    UInt16,
    @async.Queue[(UInt16, @wire.FullTrackName)],
  ] = Map([])
  let mesh_unsub_queues : Map[UInt16, @async.Queue[@wire.FullTrackName]] = Map([])
  while !self.stop_flag {
    while (self.pending_mesh_unsubs.try_get() catch { _ => None })
          is Some((u_origin, u_track)) {
      if mesh_unsub_queues.get(u_origin) is Some(uq) {
        ignore(uq.try_put(u_track) catch { _ => false })
      }
    }
    let mreq_opt = queue_get_timeout(self.pending_mesh_reqs, 40)
    guard mreq_opt is Some((origin_node, mesh_ep, hop_count, track)) else {
      continue
    }
    match mesh_node_queues.get(origin_node) {
      Some(nq) => ignore(nq.try_put((origin_node, track)) catch { _ => false })
      None => {
        let nq : @async.Queue[(UInt16, @wire.FullTrackName)] = @async.Queue(
          kind=Blocking(internal_queue_cap),
        )
        let uq : @async.Queue[@wire.FullTrackName] = @async.Queue(
          kind=Blocking(internal_queue_cap),
        )
        ignore(nq.try_put((origin_node, track)) catch { _ => false })
        mesh_node_queues[origin_node] = nq
        mesh_unsub_queues[origin_node] = uq
        group.spawn_bg(no_wait=true, () => {
          self.run_l3_mesh_origin_worker(
            ctx, origin_node, mesh_ep, hop_count, nq, uq, mesh_node_queues, mesh_unsub_queues,
            trusted_mesh_certs,
          )
        })
      }
    }
  }
}
