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
        room_catalog=cfg.gossip_room_catalog,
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
/// Bound each queue separately. A continuous producer may enqueue more work
/// during every write, but it cannot keep the directory heartbeat from running.
async fn WorkerRuntime::drain_l2_changes(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
) -> Unit {
  // Publish the namespaces queued before room metadata on this pass.
  for i in 0..<internal_queue_cap {
    let ns_opt = queue_get_timeout(
      ctx.pending_ns_announces,
      if i == 0 {
        20
      } else {
        0
      },
    )
    guard ns_opt is Some((ns, owner)) else { break }
    if self.local_published_ns.contains(lease_key(ns)) &&
      encode_ns_body(ns) is Some(nb) {
      if owner is Some(peer) {
        let data = announcement_body(peer, nb)
        self.broadcast_to_siblings(
          loop_op_announce_owner,
          data[:],
          track_slot=peer.key.idx.reinterpret_as_uint(),
        )
      } else {
        self.broadcast_to_siblings(@cascade.loop_op_pub_ns, nb[:])
      }
    }
  }
  let room_start = ctx.clock.now_us()
  for i in 0..<internal_queue_cap {
    if i > 0 && ctx.clock.now_us() - room_start >= 50_000L {
      break
    }
    guard (self.pending_room_syncs.try_get() catch { _ => None })
      is Some(payload) else {
      break
    }
    self.broadcast_to_siblings(@cascade.loop_op_room_sync, payload[:])
  }
  let withdraw_start = ctx.clock.now_us()
  for i in 0..<internal_queue_cap {
    if i > 0 && ctx.clock.now_us() - withdraw_start >= 50_000L {
      break
    }
    guard (ctx.pending_ns_withdraws.try_get() catch { _ => None }) is Some(ns) else {
      break
    }
    if !self.local_published_ns.contains(lease_key(ns)) &&
      encode_ns_body(ns) is Some(nb) {
      self.broadcast_to_siblings(@cascade.loop_op_unpub_ns, nb[:])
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
  let mut last_owner_ms = 0UL
  let mut last_mirror_ms = 0UL
  let mut last_sync_ms = 0UL
  let mut last_gossip_pull_ms = 0UL
  let mut last_metrics_push_ms = 0UL
  while !self.stop_flag {
    self.resync_one_sibling(ctx)
    self.drain_l2_changes(ctx)
    let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
    if self.cfg.worker_slot == b'\x00' {
      self.sync_route_leases(ctx, now_ms)
    }
    if ctx.bound_quic_addr is Some(qaddr) &&
      (last_sync_ms == 0UL || now_ms - last_sync_ms >= 200UL) {
      last_sync_ms = now_ms
      let mut sync_ok = true
      self.expire_sibling_owners(ctx, now_ms)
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
        sync_ok = reg_ok is Some(_)
        if gossip_opt is Some(g) &&
          (last_gossip_pull_ms == 0UL || now_ms - last_gossip_pull_ms >= 2000UL) {
          last_gossip_pull_ms = now_ms
          g.request_anti_entropy() catch {
            _ => ()
          }
        }
      }
      let deltas = ctx.dir.sync(now_ms~) catch {
        _ => {
          sync_ok = false
          []
        }
      }
      if self.cfg.cluster_kind is (EtcdDir | RedisDir) &&
        !ctx.dir.policy_snapshot_complete() {
        sync_ok = false
      }
      if !sync_ok {
        self.set_directory_ready(false)
      }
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
      if self.cfg.worker_slot == b'\x00' {
        self.tick_cascade_tree_reannounce(ctx, now_ms)
      }
      if self.cfg.workers > 1 &&
        (last_owner_ms == 0UL || now_ms - last_owner_ms >= 3000UL) {
        last_owner_ms = now_ms
        self.send_owner_snapshot()
        for ids in self.snapshot_live_room_ids() {
          self.broadcast_to_siblings(@cascade.loop_op_room_sync, ids[:])
        }
      }
      let sync_now_us = ctx.clock.now_us()
      let mut wake = false
      for d in deltas {
        match d {
          RoutePublished(rt) =>
            if rt.origin_node != self.cfg.node_id &&
              !self.has_any_sibling_ns(rt.namespace_prefix) {
              wake = true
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
            self.remember_remote_revocation(rv)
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
      self.flush_pending_revocations() catch {
        _ => sync_ok = false
      }
      self.set_directory_ready(sync_ok)
      if self.cfg.gossip_room_catalog && gossip_opt is Some(g) {
        self.merge_gossip_rooms(ctx, g, sync_now_us)
        self.send_gossip_rooms(g, now_ms)
      }
      if sync_ok {
        self.reconcile_namespace_watches(ctx, ctx.clock.now_us())
      }
      if wake {
        self.wake_all_rendezvous(ctx, sync_now_us)
      }
      if self.cfg.worker_slot == b'\x00' &&
        self.cfg.workers > 1 &&
        (last_mirror_ms == 0UL || now_ms - last_mirror_ms >= 5000UL) {
        last_mirror_ms = now_ms
        self.refresh_route_mirror(ctx, now_ms)
      }
    }
  }
}
