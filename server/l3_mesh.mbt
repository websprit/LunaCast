///|
/// Level 3 inter-node mTLS mesh server and outbound QUIC pullers.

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
  @driver.run_server_transport(
    mcfg,
    self.mesh_cert,
    clock=ctx.clock,
    on_ready=maddr => ctx.bound_mesh_addr = Some(maddr),
    should_stop=() => self.stop_flag,
    on_drain=(lookup, _reload, now_us) => {
      let now_ms = (now_us / 1000L).reinterpret_as_uint64()
      let dead : Array[Bytes] = []
      for cid, pc in self.mesh_conns {
        guard !pc.closed && lookup(cid) is Some(s) else {
          dead.push(cid)
          continue
        }
        pc.moqt.on_timer(now_ms)
        if pc.last_keepalive_ms == 0UL ||
          now_ms >= pc.last_keepalive_ms + 10_000UL {
          if s.keepalive(now_us) {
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
          on_sub_ok_ms=dur => self.observe_sub_setup_ms(dur),
        )
        pc.pump_media_out(s, self.relay, now_ms)
      }
      for cid in dead {
        if lookup(cid) is Some(s) && s.is_active() {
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
          if !sess.is_active() {
            return
          }
          guard self.relay.add_peer() is Some(pid) else {
            sess.close(@wire.err_internal_error, b"", now_us, application=true)
            return
          }
          let c = ActivePeerConn::new(pid, ws_peers=self.ws_peers, is_mesh=true)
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
        on_sub_ok_ms=dur => self.observe_sub_setup_ms(dur),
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
fn WorkerRuntime::is_current_mesh_pull(
  self : WorkerRuntime,
  pull : ActiveL3Pull,
) -> Bool {
  self.active_l3_pulls.get(@relay.encode_track_key(pull.track)) is Some(active) &&
  physical_equal(active, pull)
}

///|
/// A late setup error from an old connection cannot retire the new attempt.
fn WorkerRuntime::fail_or_failover_l3_pull(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  pull : ActiveL3Pull,
  code : UInt64,
  reason : Bytes,
) -> Unit {
  guard self.is_current_mesh_pull(pull) else { return }
  let key = @relay.encode_track_key(pull.track)
  let now_ms = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
  self.mark_l3_origin_penalized(pull.origin_node, now_ms)
  if pull.next_cand_idx < pull.candidates.length() {
    let (origin_node, addr, hop) = pull.candidates[pull.next_cand_idx]
    let next = {
      ..pull,
      origin_node,
      next_cand_idx: pull.next_cand_idx + 1,
      saw_frame: false,
    }
    // All candidates share this queue. If full, nobody can start another
    // attempt on this tick, so finish the waiters with an explicit refusal.
    if (self.mesh_commands.try_put(StartPull(next, addr, hop)) catch {
        _ => false
      }) {
      self.active_l3_pulls[key] = next
      return
    }
  }
  self.active_l3_pulls.remove(key)
  self.fail_all_cascade_waits(ctx, pull.track, code, reason)
}

///|
async fn WorkerRuntime::run_l3_mesh_origin_worker(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  origin_node : UInt16,
  mesh_ep : String,
  hop_count : Byte,
  commands : @async.Queue[MeshCommand],
  links : Map[UInt16, @async.Queue[MeshCommand]],
  trusted_mesh_certs : Array[Bytes],
) -> Unit {
  let deliver_dc = fn(dc : @relay.DownstreamControl) {
    self.deliver_dc_any(dc, ctx.clock.now_us())
  }
  defer {
    links.remove(origin_node)
    commands.close()
    while (commands.try_get() catch { _ => None }) is Some(command) {
      if command is StartPull(pull, _, _) {
        self.fail_or_failover_l3_pull(
          ctx, pull, @wire.req_err_internal_error, b"mesh origin worker exited",
        )
      }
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
  let activity = mcli.activity
  let u_opt = Some(@socket.UdpClient(@socket.Addr::parse(mesh_ep[:]))) catch {
    _ => None
  }
  guard u_opt is Some(udp_cli) else { return }
  defer udp_cli.close()
  // A track alias is scoped to its MOQT session. Two origins can both
  // start at alias zero on the same rendezvous worker.
  guard self.relay.add_peer(is_internal=true) is Some(mesh_pub_peer) else {
    return
  }
  // Unwind the pull table below first, then release this connection's peer.
  defer ignore(self.relay.remove_peer(mesh_pub_peer, on_downstream=deliver_dc))
  let pending : Map[Bytes, ActiveL3Pull] = Map([])
  let sent : Map[Bytes, ActiveL3Pull] = Map([])
  let rbuf = FixedArray::make(65536, b'\x00')
  let on_sub_ok = fn(
    tr : @wire.FullTrackName,
    _alias : UInt64,
    _largest : @wire.Location?,
  ) {
    guard sent.get(@relay.encode_track_key(tr)) is Some(pull) &&
      self.is_current_mesh_pull(pull) else {
      return
    }
    let now_us = ctx.clock.now_us()
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    if now_ms >= pull.opened_ms {
      self.observe_upstream_setup_ms(now_ms - pull.opened_ms)
    }
    self.wake_all_rendezvous(ctx, now_us)
  }
  let on_sub_error = fn(tr : @wire.FullTrackName, code : UInt64, msg : String) {
    let key = @relay.encode_track_key(tr)
    if sent.get(key) is Some(pull) {
      sent.remove(key)
      self.fail_or_failover_l3_pull(
        ctx,
        pull,
        code,
        @cluster.string_to_utf8_bytes(msg),
      )
    }
  }
  let on_pub_done = fn(tr : @wire.FullTrackName, _code : UInt64) {
    let key = @relay.encode_track_key(tr)
    if sent.get(key) is Some(pull) {
      sent.remove(key)
      if self.is_current_mesh_pull(pull) {
        self.active_l3_pulls.remove(key)
        self.close_sibling_sinks_for_track(tr)
      }
    }
  }
  defer {
    for _, pull in pending {
      self.fail_or_failover_l3_pull(
        ctx, pull, @wire.req_err_internal_error, b"mesh link closed before setup",
      )
    }
    mcli.fail_all_pulls(
      self.relay,
      mesh_pub_peer,
      on_sub_error~,
      on_pub_done~,
      on_downstream=deliver_dc,
    )
  }
  let on_ingested = fn(tr : @wire.FullTrackName, fobj : @relay.FastObjectRef) {
    let now_us = ctx.clock.now_us()
    self.cascade_bytes_total += fobj.payload.length().to_uint64()
    if fobj.is_first_piece() &&
      sent.get(@relay.encode_track_key(tr)) is Some(pull) &&
      !pull.saw_frame {
      pull.saw_frame = true
      let now_ms = (now_us / 1000L).reinterpret_as_uint64()
      if now_ms >= pull.opened_ms {
        self.first_frame_hist.observe_ms(
          first_frame_bucket_bounds,
          now_ms - pull.opened_ms,
        )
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

  // A new QUIC client starts with last_rx = 0. Reusing worker uptime
  // would immediately expire a first connection opened after one idle window.
  let link_clock = @driver.MonotonicClock::start()
  let step = fn(us : Int64) {
    mcli.step(
      self.relay,
      mesh_pub_peer,
      us,
      relay_now_ms=(ctx.clock.now_us() / 1000L).reinterpret_as_uint64(),
      on_sub_ok~,
      on_sub_error~,
      on_pub_done~,
      on_ingested~,
      on_subgroup_finished=on_sg_fin,
      on_downstream=deliver_dc,
    )
  }
  let subscribe = fn(pull : ActiveL3Pull) {
    guard self.is_current_mesh_pull(pull) else { return }
    if mcli.subscribe_track(origin_node, pull.track) {
      sent[@relay.encode_track_key(pull.track)] = pull
    } else {
      self.fail_or_failover_l3_pull(
        ctx, pull, @wire.req_err_internal_error, b"mesh subscribe rejected",
      )
    }
  }
  while !self.stop_flag && !mcli.is_closed() {
    while (commands.try_get() catch { _ => None }) is Some(command) {
      match command {
        StopPull(pull) => {
          let key = @relay.encode_track_key(pull.track)
          if pending.get(key) is Some(prev) && physical_equal(prev, pull) {
            pending.remove(key)
          } else if sent.get(key) is Some(prev) && physical_equal(prev, pull) {
            sent.remove(key)
            ignore(
              mcli.unsubscribe_track(
                origin_node,
                pull.track,
                self.relay,
                mesh_pub_peer,
                on_downstream=deliver_dc,
              ),
            )
          }
        }
        StartPull(pull, _, _) => {
          guard self.is_current_mesh_pull(pull) else { continue }
          if mcli.is_established() {
            subscribe(pull)
          } else if pending.length() < internal_queue_cap {
            pending[@relay.encode_track_key(pull.track)] = pull
          } else {
            self.fail_or_failover_l3_pull(
              ctx, pull, @wire.req_err_excessive_load, b"mesh setup queue full",
            )
          }
        }
      }
    }
    let us = link_clock.now_us()
    activity.tick(us)
    step(us)
    if mcli.is_established() && !pending.is_empty() {
      for _, pull in pending {
        subscribe(pull)
      }
      pending.clear()
      step(link_clock.now_us())
    }
    for pkt in mcli.quic_cli.poll_out(link_clock.now_us()) {
      udp_cli.send(pkt) catch {
        _ => ()
      }
    }
    let n = recv_mesh_datagram(() => udp_cli.recv(rbuf))
    if n > 0 {
      let p = Bytes::from_array(rbuf[:n])
      activity.recv(p, link_clock.now_us()) catch {
        _ => ()
      }
      step(link_clock.now_us())
    }
  }
}

///|
/// A socket read can yield after filling the buffer. Keep its length even if
/// the 10 ms mesh tick wins the timeout race before the read returns.
async fn recv_mesh_datagram(recv : async () -> Int32) -> Int32 {
  let mut n = 0
  ignore(@async.with_timeout_opt(10, () => n = recv()) catch { _ => None })
  n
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
  let links : Map[UInt16, @async.Queue[MeshCommand]] = Map([])
  while !self.stop_flag {
    guard queue_get_timeout(self.mesh_commands, 40) is Some(command) else {
      continue
    }
    let origin = match command {
      StartPull(pull, _, _) | StopPull(pull) => pull.origin_node
    }
    if links.get(origin) is Some(commands) {
      // The origin drains this FIFO on each datagram or timer tick. Closing
      // it on teardown also wakes a dispatcher waiting for room.
      commands.put(command) catch {
        _ =>
          if command is StartPull(pull, _, _) {
            self.fail_or_failover_l3_pull(
              ctx, pull, @wire.req_err_internal_error, b"mesh origin closed",
            )
          }
      }
    } else if command is StartPull(pull, addr, hop) &&
      self.is_current_mesh_pull(pull) {
      let commands : @async.Queue[MeshCommand] = @async.Queue(
        kind=Blocking(internal_queue_cap),
      )
      commands.put(command)
      links[origin] = commands
      group.spawn_bg(no_wait=true, () => {
        self.run_l3_mesh_origin_worker(
          ctx, origin, addr, hop, commands, links, trusted_mesh_certs,
        )
      })
    }
  }
}
