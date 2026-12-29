///|
/// picoquic counts queued bytes and unacknowledged stream ranges. In
/// high-throughput MoonQUIC relays, a fragmented 25 KB object can also
/// stall at 20 KiB until an ACK. Allow its tail to leave the relay queue
/// without raising the per-peer byte cap or changing SFU defaults.
fn LunaCastConfig::public_stream_watermark(self : LunaCastConfig) -> Int32? {
  let bulk_relay = self.quic_engine == MoonQuic &&
    self.high_throughput &&
    self.server_mode == Relay
  if (self.quic_engine == PicoQuic || bulk_relay) && self.quic_cc == Some(Bbr) {
    Some(32 * 1024)
  } else {
    None
  }
}

///|
/// Run this worker's complete event loop (QUIC/WebTransport media server + L2 Loopback TCP server &
/// puller + optional L3 Raw QUIC mTLS mesh server & puller + ClusterDirectory control coroutine +
/// optional authenticated Admin HTTP server + OS `SIGTERM` graceful `GOAWAY` drain).
pub async fn WorkerRuntime::run(
  self : WorkerRuntime,
  on_ready~ : (WorkerReadyInfo) -> Unit = _ => (),
  on_drain_triggered~ : (String) -> Unit = _ => (),
  shared_dir? : &@cluster.ClusterDirectory,
) -> Unit {
  let cid_secret = effective_cid_secret(self.cfg)
  let mut single_ebpf_opt : @driver.EbpfSteering? = None
  if self.cfg.dispatch == Ebpf && self.cfg.ebpf_sock_name.is_empty() {
    match
      @driver.EbpfSteering::try_create(
        node_id=self.cfg.node_id,
        worker_count=1,
        secret=cid_secret,
      ) {
      Ok(st) => single_ebpf_opt = Some(st)
      Err(reason) =>
        if !self.cfg.ebpf_fallback_pure {
          raise Failure::Failure(
            "--dispatch=ebpf requires Linux kernel CAP_BPF SO_ATTACH_REUSEPORT_EBPF (\{reason}); pass --ebpf-fallback=true to use pure dispatcher",
          )
        } else {
          log_event(
            self.cfg.log_format,
            "warn",
            "dispatch",
            "ebpf unavailable, falling back to pure dispatcher",
            fields=[("reason", reason)],
          )
        }
    }
  }
  defer (if single_ebpf_opt is Some(st) { st.close() })

  let trusted_mesh_certs = load_trusted_peer_certs(
    self.cfg,
    self.mesh_cert.cert_der(),
    mesh_ca_cert_der=self.mesh_ca_cert_der,
  )
  let (dir, gossip_opt) : (
    &@cluster.ClusterDirectory,
    @cluster.StaticGossipDirectory?,
  ) = match shared_dir {
    Some(d) => (d, None)
    None => build_directory(self.cfg)
  }
  defer (if gossip_opt is Some(g) { g.close() })
  let clock = @driver.MonotonicClock::start()
  self.restore_security_state(
    dir,
    (clock.now_us() / 1000L).reinterpret_as_uint64(),
  )

  let proxy_auth_key = effective_proxy_auth_key(self.cfg)
  let proxy_ret_opt : @socket.Addr? = if self.cfg.proxy_return_udp.is_empty() {
    None
  } else {
    Some(@socket.Addr::parse(self.cfg.proxy_return_udp[:]))
  }

  let base_qcfg = if self.cfg.high_throughput {
    @driver.QuicServerConfig::high_throughput(
      bind_addr=self.cfg.listen_udp,
      node_id=self.cfg.node_id,
      worker_slot=self.cfg.worker_slot,
      cid_secret~,
    )
  } else {
    @driver.QuicServerConfig::default(
      bind_addr=self.cfg.listen_udp,
      node_id=self.cfg.node_id,
      worker_slot=self.cfg.worker_slot,
      cid_secret~,
    )
  }
  let use_ebpf_reuseport = self.cfg.dispatch == Ebpf &&
    (!self.cfg.ebpf_sock_name.is_empty() || single_ebpf_opt is Some(_))
  let quic_cfg : @driver.QuicServerConfig = {
    ..base_qcfg,
    max_connections: self.cfg.public_connection_limit(),
    alpn: ["moqt-23", "h3"],
    reuse_port_lb: use_ebpf_reuseport,
    initial_max_data_bytes: if base_qcfg.initial_max_data_bytes < 4_194_304UL {
      4_194_304UL
    } else {
      base_qcfg.initial_max_data_bytes
    },
    initial_max_stream_data_bytes: if base_qcfg.initial_max_stream_data_bytes <
      262_144UL {
      262_144UL
    } else {
      base_qcfg.initial_max_stream_data_bytes
    },
    streams_bidi: if base_qcfg.streams_bidi < 64UL {
      64UL
    } else {
      base_qcfg.streams_bidi
    },
    streams_uni: if base_qcfg.streams_uni < 128UL {
      128UL
    } else {
      base_qcfg.streams_uni
    },
    proxy_return_addr: proxy_ret_opt,
    proxy_auth_key: if proxy_ret_opt is Some(_) {
      proxy_auth_key
    } else {
      b""
    },
    custom_tls_server: if self.cfg.quic_engine == MoonQuic {
      Some(self.public_tls_server.tls_server())
    } else {
      None
    },
    drain_grace_ms: self.cfg.drain_grace_ms,
  }

  let loop_srv = @socket.TcpServer(
    @socket.Addr::parse(self.cfg.loop_listen_tcp[:]),
    reuse_addr=true,
  )
  defer loop_srv.close()
  let loop_bound_addr = loop_srv.addr
  self.room_sync_origin = loop_bound_addr.to_string()

  let admin_srv_opt : @http.Server? = if self.cfg.admin_http.is_empty() {
    None
  } else {
    Some(
      @http.Server(@socket.Addr::parse(self.cfg.admin_http[:]), reuse_addr=true),
    )
  }
  defer (if admin_srv_opt is Some(asrv) { asrv.close() })

  let use_ws_tls = !self.cfg.ws_listen_tcp.is_empty() &&
    !self.cfg.tls_cert_file.is_empty() &&
    !self.cfg.tls_key_file.is_empty()
  let ws_srv_opt : @http.Server? = if self.cfg.ws_listen_tcp.is_empty() ||
    use_ws_tls {
    None
  } else {
    Some(
      @http.Server(
        @socket.Addr::parse(self.cfg.ws_listen_tcp[:]),
        reuse_addr=true,
      ),
    )
  }
  defer (if ws_srv_opt is Some(wsrv) { wsrv.close() })
  let ws_tls_srv_opt : @socket.TcpServer? = if use_ws_tls {
    Some(
      @socket.TcpServer(
        @socket.Addr::parse(self.cfg.ws_listen_tcp[:]),
        reuse_addr=true,
      ),
    )
  } else {
    None
  }
  defer (if ws_tls_srv_opt is Some(tsrv) { tsrv.close() })

  let ctx : WorkerRunCtx = {
    dir,
    clock,
    pending_ns_announces: @async.Queue(kind=Blocking(internal_queue_cap)),
    pending_ns_withdraws: @async.Queue(kind=Blocking(internal_queue_cap)),
    bound_quic_addr: None,
    bound_mesh_addr: None,
    kick_quic_tx: () => (),
  }
  let need_mesh = !self.cfg.mesh_listen_udp.is_empty()
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  let find_pull = fn(tid : @relay.TrackId) {
    self.find_inflight_pull_by_track(tid)
  }

  // Graceful OS `SIGTERM` / cancellation handler: mark draining in directory even on cancel!
  defer @async.protect_from_cancel(() => {
    // All transport writers have exited. Retire the L2 aliases whose
    // owners disappeared with the node, without queuing application frames.
    self.release_shutdown_aliases()
    self.close_l2_ctrl_conns()
    let now_us = ctx.clock.now_us()
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    // GOAWAY sets the local flag before this defer. Only worker zero owns
    // the node lease, and the local flag does not confirm a directory write.
    self.draining = true
    if self.cfg.worker_slot == b'\x00' &&
      dir.get_node(self.cfg.node_id, now_ms~) is Some(record) &&
      !(record.status is Draining) {
      ignore(
        dir.mark_node_draining(self.cfg.node_id, now_ms~) catch {
          _ => None
        },
      )
    }
  })

  @async.with_task_group(group => {
    // Coroutine A: Level 2 Intra-Node Loopback TCP Server.
    // All auxiliary listeners (`loop_srv`, `admin_srv_opt`, `ws_srv_opt`, `ws_tls_srv_opt`)
    // are closed via outer `defer` ONLY after `with_task_group` cancels every `no_wait` task,
    // ensuring Windows IOCP `CancelIoEx` always runs on a valid socket handle.
    group.spawn_bg(no_wait=true, () => {
      self.run_l2_loop_server(ctx, loop_srv, on_drain_triggered)
    })

    // Coroutine B: Level 2 Outbound Loopback Puller.
    group.spawn_bg(no_wait=true, () => self.run_l2_loop_puller(ctx, group))

    // Coroutine C: Sibling announcements + `ClusterDirectory` sync.
    group.spawn_bg(no_wait=true, allow_failure=true, () => {
      self.run_directory_sync_loop(ctx, gossip_opt)
    })

    // Coroutine D: Level 3 Dedicated Raw QUIC mTLS Mesh Server (`--mesh-listen`).
    if need_mesh {
      group.spawn_bg(no_wait=true, () => {
        self.run_l3_mesh_server(ctx, cid_secret, trusted_mesh_certs)
      })
    }

    // Coroutine E: Level 3 Outbound Raw QUIC mTLS Puller.
    group.spawn_bg(no_wait=true, () => {
      self.run_l3_mesh_puller(ctx, group, trusted_mesh_certs)
    })

    // Coroutine G: Bounded Asynchronous SFU Webhook Dispatcher (skipped in pure Relay mode).
    if self.cfg.server_mode == Sfu {
      group.spawn_bg(no_wait=true, () => self.run_webhook_dispatcher())
    }

    // Coroutine F: Authenticated Admin / Observability & Graceful Drain HTTP Server (`--admin-http`).
    // Uses 512 slots while `/ws` caps itself at 256 so `/livez` & `/readyz` probes can NEVER starve!
    if admin_srv_opt is Some(asrv) {
      group.spawn_bg(no_wait=true, () => {
        asrv.run_forever(
          (req, body_reader, conn) => {
            handle_admin_request(
              self, ctx, req, body_reader, conn, on_drain_triggered,
            )
          },
          allow_failure=true,
          max_connections=512,
        )
      })
    }

    // Optional dedicated WebSocket `QMUX-v1` + read-only `/certificate.sha256` listener (`--ws-listen`),
    // serving native TLS (`WSS`/`HTTPS`) when `--tls-cert-file` & `--tls-key-file` are configured.
    if ws_tls_srv_opt is Some(tsrv) {
      let cert_p = self.cfg.tls_cert_file
      let key_p = self.cfg.tls_key_file
      group.spawn_bg(no_wait=true, () => {
        tsrv.run_forever(
          (tcp, _peer) => handle_tls_ws_conn(self, ctx, tcp, cert_p, key_p),
          allow_failure=true,
          max_connections=512,
        )
      })
    } else if ws_srv_opt is Some(wsrv) {
      group.spawn_bg(no_wait=true, () => {
        wsrv.run_forever(
          (req, body_reader, conn) => {
            let clean = strip_query_string(req.path)
            if clean == "/certificate.sha256" {
              drain_bounded_body(body_reader)
              let orig = req.headers.get(@http.CaseInsensitiveString("origin"))
              let cors_orig = ws_cors_allow_origin(self.cfg, orig)
              let chdrs : Map[@http.CaseInsensitiveString, String] = Map([
                (
                  @http.CaseInsensitiveString("content-type"),
                  "text/plain; charset=utf-8",
                ),
                (@http.CaseInsensitiveString("cache-control"), "no-store"),
              ])
              if !cors_orig.is_empty() {
                chdrs[@http.CaseInsensitiveString("access-control-allow-origin")] = cors_orig
                chdrs[@http.CaseInsensitiveString(
                  "access-control-allow-methods",
                )] = "GET, HEAD, OPTIONS"
                chdrs[@http.CaseInsensitiveString("vary")] = "Origin"
              }
              if req.meth == Options {
                conn.send_response(204, "No Content", extra_headers=chdrs)
              } else if req.meth == Get || req.meth == Head {
                conn.send_response(200, "OK", extra_headers=chdrs)
                if req.meth == Get {
                  conn.write(self.cert.sha256_hex())
                }
              } else {
                conn.send_response(405, "Method Not Allowed")
              }
              conn.end_response()
            } else if req.path == "/ws" {
              handle_ws_upgrade_checked(self, ctx, req, body_reader, conn)
            } else {
              drain_bounded_body(body_reader)
              conn.send_response(404, "Not Found")
              conn.end_response()
            }
          },
          allow_failure=true,
          max_connections=512,
        )
      })
    }

    // Wait briefly if `--mesh-listen` was requested so `bound_mesh_addr` is populated before `on_ready`.
    if need_mesh {
      for _w = 0; _w < 50 && ctx.bound_mesh_addr is None; _w = _w + 1 {
        @async.sleep(2)
      }
    }

    let sup_ready_q : @async.Queue[@socket.Addr] = @async.Queue(
      kind=Blocking(1),
    )
    if !self.cfg.supervisor_ctrl_tcp.is_empty() {
      group.spawn_bg(no_wait=true, () => {
        let qaddr_opt = Some(sup_ready_q.get()) catch { _ => None }
        if qaddr_opt is Some(qa) {
          self.notify_supervisor_ready(qa, loop_bound_addr)
        }
      })
    }

    // Main QUIC/WebTransport + MOQT `RelayEngine` Server Loop (with `SIGTERM` graceful GOAWAY hook)!
    @driver.run_server_transport(
      quic_cfg,
      self.cert,
      // L2 pull requests and QUIC responses must use the same time origin.
      clock=ctx.clock,
      engine=self.cfg.quic_engine,
      congestion?=self.cfg.quic_cc,
      on_socket_bound=(udp_fd, _baddr) => {
        if !self.cfg.ebpf_sock_name.is_empty() {
          match
            @driver.ebpf_send_worker_fd(
              self.cfg.ebpf_sock_name,
              self.cfg.worker_slot.to_int(),
              udp_fd,
              self.cfg.local_l2_secret,
            ) {
            Ok(_) => ()
            Err(msg) =>
              raise Failure::Failure(
                "worker slot \{self.cfg.worker_slot} failed to register SO_REUSEPORT socket with supervisor eBPF sockmap: \{msg}",
              )
          }
        } else if single_ebpf_opt is Some(st) {
          match st.attach_local_fd(0, udp_fd) {
            Ok(_) => ()
            Err(msg) =>
              if !self.cfg.ebpf_fallback_pure {
                raise Failure::Failure(
                  "--dispatch=ebpf requires Linux kernel CAP_BPF SO_ATTACH_REUSEPORT_EBPF (\{msg}); pass --ebpf-fallback=true to use pure dispatcher",
                )
              } else {
                st.close()
              }
          }
        }
      },
      on_kick_ready=kf => ctx.kick_quic_tx = kf,
      on_ready=qaddr => {
        ctx.bound_quic_addr = Some(qaddr)
        if !self.cfg.supervisor_ctrl_tcp.is_empty() {
          ignore(sup_ready_q.try_put(qaddr) catch { _ => false })
        }
        let a_addr = match admin_srv_opt {
          Some(s) => Some(s.addr)
          None => None
        }
        on_ready({
          node_id: self.cfg.node_id,
          worker_slot: self.cfg.worker_slot,
          quic_addr: qaddr,
          mesh_addr: ctx.bound_mesh_addr,
          loop_addr: loop_bound_addr,
          admin_addr: a_addr,
          cert_sha256_hex: self.cert.sha256_hex(),
          cert_der: self.cert.cert_der(),
          mesh_cert_der: self.mesh_cert.cert_der(),
        })
      },
      should_stop=() => self.stop_flag,
      on_shutdown=now_us => {
        self.stop_flag = true
        if single_ebpf_opt is Some(st) {
          st.set_draining(true)
        }
        let now_ms = (now_us / 1000L).reinterpret_as_uint64()
        let target_uri = if !self.drain_target_uri.is_empty() {
          self.drain_target_uri
        } else {
          dir
          .pick_goaway_uri(
            draining_node=self.cfg.node_id,
            session_seed=now_ms,
            now_ms~,
          )
          .unwrap_or("")
        }
        ignore(self.trigger_local_goaway(target_uri, now_us))
        on_drain_triggered(target_uri)
      },
      on_drain=(lookup, reload, now_us) => {
        let now_ms = (now_us / 1000L).reinterpret_as_uint64()
        let now_ms_i64 = now_us / 1000L
        let dead : Array[Bytes] = []
        for cid, pc in self.conns {
          guard !pc.closed && lookup(cid) is Some(s) else {
            dead.push(cid)
            continue
          }
          if pc.is_wt && pc.wt is Some(wt_srv) {
            if wt_srv.expire_early_streams(now_ms_i64) > 0 {
              pc.flush_wt(s, now_us)
            }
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
          if self.conns.get(cid) is Some(pc) {
            self.admission.release(pc.peer_id)
            self.peer_to_cid.remove(pc.peer_id)
            self.cleanup_dead_peer(ctx, pc, now_us)
          }
          self.conns.remove(cid)
          self.sess_refs.remove(cid)
        }
        if self.cfg.server_mode == Sfu {
          while self.relay.poll_keyframe_recovery(now_ms) is Some(action) {
            dispatch_upstream_action(
              action,
              now_us,
              now_ms,
              find_conn,
              self.relay,
              ws_peers=self.ws_peers,
            )
          }
        }
        self.tick_worker_controllers(ctx, now_us)
        if self.cfg.server_mode == Sfu {
          self.reap_empty_room_catalogs(ctx, now_us)
        }
        self.reap_idle_cascade_pulls(now_ms)
        if self.cert_last_rotate_ms == 0UL ||
          now_ms >= self.cert_last_rotate_ms + 1_000UL {
          self.cert_last_rotate_ms = now_ms
          let cur_bucket = (@async.now() / 1000L / public_cert_bucket_sec).reinterpret_as_uint64()
          if cur_bucket != self.cert_rotation_seq {
            if (Some(derive_public_cert(self.cfg)) catch { _ => None })
              is Some(fresh_cert) &&
              reload(fresh_cert) {
              self.public_tls_server.replace_leaf_cert(fresh_cert)
              self.cert = fresh_cert
              self.cert_rotation_seq = cur_bucket
            }
          }
        }
      },
      on_session=(sess, now_us) => {
        let pc = match self.conns.get(sess.cid) {
          Some(c) => c
          None => {
            if !sess.is_active() {
              return
            }
            if self.draining || self.at_client_limit() {
              sess.close(
                @wire.err_goaway_timeout,
                b"",
                now_us,
                application=true,
              )
              return
            }
            guard self.relay.add_peer(
                stream_write_watermark_bytes?=self.cfg.public_stream_watermark(),
              )
              is Some(pid) else {
              sess.close(
                @wire.err_internal_error,
                b"",
                now_us,
                application=true,
              )
              return
            }
            let c = ActivePeerConn::new(
              pid,
              ws_peers=self.ws_peers,
              is_mesh=false,
              admission=self.admission,
              ingress=IngressBudget::new(self.cfg.public_ingress_bps()),
              auth=self.auth,
              allowed_origins=self.cfg.allowed_origins,
              require_origin=self.cfg.require_origin,
              wt_max_sessions=self.cfg.wt_max_sessions,
            )
            self.conns[sess.cid] = c
            self.peer_to_cid[pid] = sess.cid
            c
          }
        }
        self.sess_refs[sess.cid] = sess
        pc.on_quic_session_wake(
          sess,
          self.cfg.node_id,
          self.relay,
          now_us,
          on_local_track_published=tr => {
            self.note_track_published_for_metrics(tr, now_us)
            self.on_sfu_track_published(pc.peer_id, tr, now_us, ctx=Some(ctx))
            self.notify_local_publish(ctx, tr.track_ns)
          },
          on_local_track_unpublished=(tr, status_code) => {
            self.on_sfu_track_unpublished(
              tr,
              (now_us / 1000L).reinterpret_as_uint64(),
              owner=pc.peer_id,
            )
            self.close_sibling_sinks_for_track(tr, status_code~)
            self.remove_local_ns_if_unused(
              tr.track_ns,
              ctx.pending_ns_withdraws,
            )
          },
          on_local_ns_published=ns => {
            self.notify_local_publish(ctx, ns, owner=pc.peer_id)
          },
          on_local_ns_unpublished=ns => {
            self.remove_local_ns_if_unused(ns, ctx.pending_ns_withdraws)
          },
          on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
          on_sibling_fetch=(query, reply) => {
            self.start_sibling_fetch(ctx, group, pc.peer_id, query, reply)
          },
          on_object_ingested=(tr, fobj) => {
            self.note_first_frame_for_metrics(tr, fobj.is_first_piece(), now_us)
            self.on_sfu_media_ingested(tr, fobj, now_us)
            self.push_to_sibling_sinks(tr, fobj)
          },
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
          track_rate_limiter=if self.track_rate_limiter.max_ops_per_sec > 0 {
            Some(self.track_rate_limiter)
          } else {
            None
          },
          check_publish_admission=(tr, sid) => {
            self.check_publish_admission(tr, sid, pc.stream_grants, now_us)
          },
          on_sub_ok_ms=dur => self.observe_sub_setup_ms(dur),
          on_upstream_ok_ms=dur => {
            self.observe_upstream_setup_ms(dur)
            // Attach waiting viewers before reading media adjacent to the ACK.
            if self.loop_pulls.length() > 0 {
              self.wake_all_rendezvous(ctx, now_us)
            }
          },
        )
      },
    )
  })
}
