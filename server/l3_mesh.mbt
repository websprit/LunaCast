///|
/// Level 3 Inter-Node Raw QUIC mTLS Mesh & `ClusterDirectory` Synchronization:
/// - Instantiates the configured `ClusterDirectory` adapter (`standalone` / `etcd` / `redis` / `gossip`)
/// - Synchronizes local namespace publish/withdraw events and node heartbeats with directory & siblings
/// - Runs the dedicated mTLS Mesh QUIC server (`--mesh-listen`) and per-origin outbound pullers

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
      (
        (
          @cluster.EtcdDirectory::new(local_node=cfg.node_id, endpoints=eps) :
          &@cluster.ClusterDirectory),
        None,
      )
    }
    RedisDir => {
      let ep = if cfg.cluster_endpoints.is_empty() {
        "127.0.0.1:6379"
      } else {
        cfg.cluster_endpoints[0]
      }
      (
        (
          @cluster.RedisDirectory::new(
            local_node=cfg.node_id,
            endpoint=ep,
            username=cfg.redis_username,
            password=cfg.redis_password,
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
/// Coroutine C: Publish/withdraw announcements to siblings + `ClusterDirectory` sync.
async fn WorkerRuntime::run_directory_sync_loop(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  gossip_opt : @cluster.StaticGossipDirectory?,
) -> Unit {
  let mut last_sync_ms = 0UL
  let mut last_gossip_pull_ms = 0UL
  while !self.stop_flag {
    // Drain immediate namespace announcements.
    while true {
      let ns_opt = @async.with_timeout_opt(20, () => {
        ctx.pending_ns_announces.get()
      }) catch {
        e => if @async.is_being_cancelled() { raise e } else { None }
      }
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
          },
          ttl_ms=@cluster.default_lease_ttl_ms,
          now_ms~,
        ) catch {
          e => if @async.is_being_cancelled() { raise e } else { false }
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
      ctx.dir.withdraw_route(ns, self.cfg.node_id) catch {
        e => if @async.is_being_cancelled() { raise e } else { () }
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
        let mesh_str = match ctx.bound_mesh_addr {
          Some(ma) => ma.to_string()
          None => ""
        }
        let st : @cluster.NodeStatus = if self.draining {
          Draining
        } else {
          Healthy
        }
        ctx.dir.register_or_renew_node(
          {
            node_id: self.cfg.node_id,
            public_uri: pub_uri,
            mesh_addr: mesh_str,
            worker_count: self.cfg.workers.to_byte(),
            status: st,
            revision: 0UL,
            lease_until_ms: 0UL,
          },
          ttl_ms=@cluster.default_lease_ttl_ms,
          now_ms~,
        ) catch {
          e => if @async.is_being_cancelled() { raise e } else { () }
        }
        if gossip_opt is Some(g) &&
          (last_gossip_pull_ms == 0UL || now_ms - last_gossip_pull_ms >= 2000UL) {
          last_gossip_pull_ms = now_ms
          g.request_anti_entropy() catch {
            e => if @async.is_being_cancelled() { raise e } else { () }
          }
        }
      }
      ignore(
        ctx.dir.sync(now_ms~) catch {
          e => if @async.is_being_cancelled() { raise e } else { [] }
        },
      )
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
        if self.mesh_conns.get(cid) is Some(pc) {
          self.cleanup_dead_peer(ctx, pc, now_us)
        }
        self.mesh_conns.remove(cid)
        self.mesh_sess_refs.remove(cid)
      }
    },
    on_session=(sess, now_us) => {
      let pc = match self.mesh_conns.get(sess.cid) {
        Some(c) => c
        None => {
          guard self.relay.add_peer() is Some(pid) else {
            sess.close(@wire.err_internal_error, b"", now_us, application=true)
            return
          }
          let c = ActivePeerConn::new(pid, is_mesh=true)
          self.mesh_conns[sess.cid] = c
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
        find_conn_by_peer=find_conn,
        find_inflight_pull_by_track=find_pull,
      )
    },
  )
}

///|
async fn WorkerRuntime::run_l3_mesh_origin_worker(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  origin_node : UInt16,
  mesh_ep : String,
  hop_count : Byte,
  nq : @async.Queue[(UInt16, @wire.FullTrackName)],
  mesh_node_queues : Map[UInt16, @async.Queue[(UInt16, @wire.FullTrackName)]],
  trusted_mesh_certs : Array[Bytes],
) -> Unit {
  defer mesh_node_queues.remove(origin_node)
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
  guard cli_opt is Some(mcli) else {
    while (nq.try_get() catch { _ => None }) is Some((_, tr)) {
      self.fail_all_cascade_waits(
        ctx, tr, @wire.req_err_internal_error, b"mesh client connect failed",
      )
    }
    return
  }
  let u_opt = Some(@socket.UdpClient(@socket.Addr::parse(mesh_ep[:]))) catch {
    _ => None
  }
  guard u_opt is Some(udp_cli) else {
    while (nq.try_get() catch { _ => None }) is Some((_, tr)) {
      self.fail_all_cascade_waits(
        ctx, tr, @wire.req_err_internal_error, b"mesh UDP dial failed",
      )
    }
    return
  }
  defer udp_cli.close()
  defer mcli.fail_all_pulls(self.relay, self.mesh_pub_peer, on_sub_error=(
    tr,
    code,
    msg,
  ) => {
    self.fail_all_cascade_waits(
      ctx,
      tr,
      code,
      @cluster.string_to_utf8_bytes(msg),
    )
  })

  let queued_before_est : Array[(UInt16, @wire.FullTrackName)] = []
  let rbuf = FixedArray::make(65536, b'\x00')
  let on_sub_ok = fn(
    _tr : @wire.FullTrackName,
    _alias : UInt64,
    _largest : @wire.Location?,
  ) {
    self.wake_all_rendezvous(ctx, ctx.clock.now_us())
  }
  let on_sub_error = fn(tr : @wire.FullTrackName, code : UInt64, msg : String) {
    self.fail_all_cascade_waits(
      ctx,
      tr,
      code,
      @cluster.string_to_utf8_bytes(msg),
    )
  }
  let on_ingested = fn(tr : @wire.FullTrackName, fobj : @relay.FastObjectRef) {
    self.push_to_sibling_sinks(tr, fobj)
  }

  while !self.stop_flag && !mcli.is_closed() {
    while (nq.try_get() catch { _ => None }) is Some(item) {
      if mcli.is_established() {
        if !mcli.subscribe_track(item.0, item.1) {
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
      on_ingested~,
    )
    if mcli.is_established() && !queued_before_est.is_empty() {
      while !queued_before_est.is_empty() {
        let (onid, tr) = queued_before_est.remove(0)
        if !mcli.subscribe_track(onid, tr) {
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
        on_ingested~,
      )
    }
    for pkt in mcli.quic_cli.poll_out(ctx.clock.now_us()) {
      udp_cli.send(pkt) catch {
        e => if @async.is_being_cancelled() { raise e } else { () }
      }
    }
    let rx_opt = @async.with_timeout_opt(10, () => udp_cli.recv(rbuf)) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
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
        on_ingested~,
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
  while !self.stop_flag {
    let mreq_opt = @async.with_timeout_opt(100, () => {
      self.pending_mesh_reqs.get()
    }) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    guard mreq_opt is Some((origin_node, mesh_ep, hop_count, track)) else {
      continue
    }
    match mesh_node_queues.get(origin_node) {
      Some(nq) => ignore(nq.try_put((origin_node, track)) catch { _ => false })
      None => {
        let nq : @async.Queue[(UInt16, @wire.FullTrackName)] = @async.Queue(
          kind=Blocking(internal_queue_cap),
        )
        ignore(nq.try_put((origin_node, track)) catch { _ => false })
        mesh_node_queues[origin_node] = nq
        group.spawn_bg(no_wait=true, () => {
          self.run_l3_mesh_origin_worker(
            ctx, origin_node, mesh_ep, hop_count, nq, mesh_node_queues, trusted_mesh_certs,
          )
        })
      }
    }
  }
}
