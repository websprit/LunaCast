///|
/// Upstream subscription actions, rendezvous expiry and downstream notifications.
/// Cache misses and fill streams use the proxy in `peer_fetch_proxy.mbt`.

///|
fn params_include_properties(params : Array[@wire.MessageParam]) -> Bool {
  for p in params {
    if p.ptype == @wire.param_include_properties && p.value is @wire.U8(b'\x00') {
      return false
    }
  }
  true
}

///|
/// Fail a single in-flight `UpstreamPull` and notify all waiting downstream subscribers,
/// forwarding `details` (required when `error_code == REDIRECT` per `draft-23` §9.4.2.1).
fn fail_upstream_pull(
  pull : UpstreamPull,
  error_code : UInt64,
  reason : Bytes,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  ws_peers~ : Map[@relay.PeerId, ActiveWsPeer],
  details~ : Array[@wire.KeyValuePair] = [],
  on_ws_pull_err~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Bytes,
    Array[@wire.KeyValuePair],
  ) -> Unit = (_, _, _, _, _) => (),
) -> Unit {
  pull.cancel_remaining(now_us, find_conn_by_peer, ws_peers)
  let (error_code, reason) = if pull.routes.refusal !=
    @wire.req_err_does_not_exist &&
    error_code == @wire.req_err_does_not_exist {
    (pull.routes.refusal, b"not all upstream candidates could be checked")
  } else {
    (error_code, reason)
  }
  pull.expire_waiters(relay, now_us, find_conn_by_peer, ws_peers)
  for w in pull.waiters {
    let (w_peer, w_sid) = (w.peer, w.stream)
    guard relay.subscription_track(w_peer, w.request) == Some(pull.track) &&
      relay.unsubscribe(w_peer, w.request) else {
      continue
    }
    if w.complete_sibling(Err(error_code)) {
      continue
    }
    let elapsed = (now_us / 1000L).reinterpret_as_uint64()
    if w.retry is Some(state) && state.requeue(error_code, elapsed) {
      continue
    }
    if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
      ignore(w_conn.remove_req_stream(w_sid))
      ignore(w_conn.moqt.respond_error(w_sid, error_code, reason~, details~))
      w_conn.flush_moqt(w_sess, now_us)
    } else {
      on_ws_pull_err(w_peer, w_sid, error_code, reason, details)
    }
  }
}

///|
/// Shared upstream action dispatcher supporting subscribe, cancel, and deduplicated `NEW_GROUP_REQUEST`.
fn dispatch_upstream_action(
  uact : @relay.UpstreamAction,
  now_us : Int64,
  now_ms : UInt64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  relay : @relay.RelayEngine,
  ws_peers~ : Map[@relay.PeerId, ActiveWsPeer],
  on_opened_pull~ : (UpstreamPull) -> Unit = _ => (),
  on_open_failed~ : () -> Unit = () => (),
  shutdown~ : Bool = false,
) -> Unit {
  match uact {
    @relay.SubscribeUpstream(peer=up_peer, track_id=tid, track=utr, filter~) => {
      let mut started = None
      let open = fn(peer : @relay.PeerId) {
        guard pull_endpoint(peer, now_us, find_conn_by_peer, ws_peers)
          is Some(conn) else {
          return false
        }
        for existing in conn.upstream_pulls {
          if existing.track_id == tid && !existing.additional {
            on_opened_pull(existing)
            return true
          }
        }
        let skipped = if peer == up_peer { None } else { Some(up_peer) }
        guard conn.start_pull(tid, utr, filter, now_ms, skipped?) is Some(pull) else {
          return false
        }
        started = Some(pull)
        on_opened_pull(pull)
        true
      }
      // A disconnected owner or exhausted QUIC stream credit cannot
      // host a request to be retried on the next timer tick.
      if !open(up_peer) && !relay.retry_pending_pull(tid, up_peer, [], open) {
        on_open_failed()
      } else if started is Some(pull) {
        pull.ask_publishers(relay, now_us, find_conn_by_peer, ws_peers)
      }
    }
    @relay.UnsubscribeUpstream(peer=up_peer, track_id=tid, ..) =>
      if pull_endpoint(up_peer, now_us, find_conn_by_peer, ws_peers)
        is Some(owner) {
        for i, pull in owner.upstream_pulls {
          if pull.track_id == tid && !pull.additional {
            ignore(owner.upstream_pulls.remove(i))
            pull.cancel_remaining(
              now_us,
              find_conn_by_peer,
              ws_peers,
              shutdown~,
            )
            if !shutdown {
              ignore(owner.moqt.cancel_request(pull.srv_bsid))
              (owner.flush)()
            }
            return
          }
        }
        for entry in owner.req_streams {
          if entry.1 is UpstreamSub(utid, _, rx_alias) && utid == tid {
            ignore(
              retire_request(owner.req_streams, owner.stream_grants, entry.0),
            )
            relay.unregister_publisher(up_peer, rx_alias)
            // The worker's transport is sending GOAWAY during shutdown.
            // Retire local state without racing it with RESET_STREAM.
            if !shutdown {
              ignore(owner.moqt.cancel_request(entry.0))
              (owner.flush)()
            }
            return
          }
        }
      }
    @relay.RequestNewGroupUpstream(
      peer=up_peer,
      track_id=tid,
      track=utr,
      requested_group~,
    ) => {
      let upd_params : Array[@wire.MessageParam] = [
        {
          ptype: @wire.param_new_group_request,
          value: @wire.VarInt(requested_group),
        },
      ]
      let mut delivered = false
      if find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) &&
        !up_conn.closed {
        let mut target_bsid : UInt64? = None
        for entry in up_conn.req_streams {
          match entry.1 {
            UpstreamSub(utid, _, _) if utid == tid => {
              target_bsid = Some(entry.0)
              break
            }
            PubTrack(ptr, _) if ptr == utr => {
              target_bsid = Some(entry.0)
              break
            }
            _ => ()
          }
        }
        if target_bsid is Some(bsid) &&
          up_conn.moqt.send_request_update(bsid, upd_params) is Some(_) {
          delivered = true
          up_conn.flush_moqt(up_sess, now_us)
        }
      } else if ws_peers.get(up_peer) is Some(wp) {
        delivered = (wp.send_track_update_fn)(utr, upd_params)
      }
      if !delivered {
        relay.reject_new_group(uact)
      }
      trace_group_update(utr, requested_group, delivered)
    }
  }
}

///|
fn deliver_ns_notify_to_peer(
  note : @relay.NamespaceNotify,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  on_ws_ns~ : (@relay.NamespaceNotify) -> Unit = _ => (),
) -> Unit {
  let peer = match note {
    Announced(peer~, ..) | Done(peer~, ..) => peer
  }
  if find_conn_by_peer(peer) is Some((pc, sess)) {
    if send_local_namespace_event(pc.moqt, pc.req_streams, note) {
      pc.flush_moqt(sess, now_us)
    }
  } else {
    on_ws_ns(note)
  }
}

///|
/// Public helper routing `RelayEngine::DownstreamControl` (`PublishDone`, `InitiatePublish`
/// & `PublishStateChanged`) to the target peer's `MoqtSession` and flushing QUIC output.
fn deliver_downstream_ctrl_to_peer(
  dc : @relay.DownstreamControl,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  relay : @relay.RelayEngine,
  on_ws_dc~ : (@relay.DownstreamControl) -> Unit = _ => (),
) -> Unit {
  match dc {
    @relay.PublishDone(peer~, req_id~, status_code~, stream_count~, reason~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubSubscribe(rid) && rid == req_id {
            ignore(
              target_conn.moqt.send_publish_done(
                entry.0,
                status_code,
                stream_count,
                reason~,
              ),
            )
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      } else {
        on_ws_dc(dc)
      }
    @relay.InitiatePublish(
      peer~,
      subscribe_tracks_req_id~,
      sub_req_id~,
      track~,
      tx_alias~,
      largest~,
      params=init_params,
      track_properties~,
    ) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        let mut parent = None
        for (sid, kind) in target_conn.req_streams {
          if kind is SubTracks(rid, prefix, children) &&
            rid == subscribe_tracks_req_id {
            parent = Some((sid, prefix, children))
            break
          }
        }
        let rollback = fn() {
          ignore(
            relay.unsubscribe(peer, sub_req_id, on_upstream=action => {
              dispatch_upstream_action(
                action,
                now_us,
                (now_us / 1000L).reinterpret_as_uint64(),
                find_conn_by_peer,
                relay,
                ws_peers=target_conn.ws_peers,
              )
            }),
          )
        }
        guard parent is Some((parent_sid, prefix, children)) else {
          rollback()
          return
        }
        let send_skipped = fn() -> Unit {
          rollback()
          if extract_ns_suffix(prefix, track.track_ns) is Some(suffix) {
            ignore(
              target_conn.moqt.send_namespace_msg(
                parent_sid,
                @wire.ControlMsg::PublishSkipped(suffix~, name=track.name),
              ),
            )
            target_conn.flush_moqt(target_sess, now_us)
          }
        }
        if target_conn.req_streams.length() >= max_req_streams_per_conn {
          send_skipped()
          return
        }
        if target_conn.open_app_bidi_stream(target_sess) is Some(srv_bsid) {
          let params : Array[@wire.MessageParam] = [
            {
              ptype: @wire.param_subscribe_tracks_id,
              value: @wire.VarInt(subscribe_tracks_req_id),
            },
          ]
          for p in init_params {
            if p.ptype != @wire.param_subscribe_tracks_id &&
              p.ptype != @wire.param_largest_object {
              params.push(p)
            }
          }
          if largest is Some((lg, lo)) {
            params.push({
              ptype: @wire.param_largest_object,
              value: @wire.Loc({ group: lg, object: lo, }),
            })
          }
          let wire_rid = target_conn.moqt.next_request_id()
          let pub_msg = @wire.ControlMsg::Publish(
            request_id=wire_rid,
            track~,
            track_alias=tx_alias,
            params~,
            track_properties~,
          )
          if target_conn.moqt.send_request(srv_bsid, pub_msg) {
            children.insert(srv_bsid)
            target_conn.req_streams.push((srv_bsid, SubSubscribe(sub_req_id)))
            target_conn.flush_moqt(target_sess, now_us)
          } else {
            target_sess.reset(srv_bsid, @wire.err_internal_error)
            send_skipped()
          }
        } else {
          send_skipped()
        }
      } else {
        ignore(relay.unsubscribe(peer, sub_req_id))
      }
    @relay.PublishStateChanged(peer~, req_id~, params~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubSubscribe(rid) && rid == req_id {
            ignore(target_conn.moqt.send_publish_state_notify(entry.0, params))
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      } else {
        on_ws_dc(dc)
      }
  }
}

///|
/// Fail all in-flight `UpstreamPull`s and `UpstreamFetchProxy`s hosted on this peer
/// (invoked when the upstream publisher disconnects).
fn ActivePeerConn::fail_all_upstream_pulls(
  self : ActivePeerConn,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  on_ws_pull_err~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Bytes,
    Array[@wire.KeyValuePair],
  ) -> Unit = (_, _, _, _, _) => (),
) -> Unit {
  while !self.upstream_pulls.is_empty() {
    let pull = self.upstream_pulls.remove(0)
    if self.retry_pull(pull, relay, now_us, find_conn_by_peer) {
      continue
    }
    fail_upstream_pull(
      pull,
      ws_peers=self.ws_peers,
      @wire.req_err_internal_error,
      b"upstream publisher disconnected",
      relay,
      now_us,
      find_conn_by_peer,
      on_ws_pull_err~,
    )
  }
  while !self.upstream_fetches.is_empty() {
    let fp = self.upstream_fetches.remove(0)
    fail_upstream_fetch(
      fp, @wire.req_err_internal_error, b"upstream fetch peer disconnected", now_us,
      find_conn_by_peer,
    )
  }
}

///|
/// Expire any in-flight `UpstreamPull` or `UpstreamFetchProxy` past its deadline.
fn ActivePeerConn::tick_upstream_pulls(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
) -> Unit {
  if self.upstream_pulls.is_empty() && self.upstream_fetches.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut i = 0
  let mut closed_any = false
  while i < self.upstream_pulls.length() {
    let pending = self.upstream_pulls[i]
    if pending.routes.primary == self.peer_id {
      pending.expire_waiters(relay, now_us, find_conn_by_peer, self.ws_peers)
      if pending.orphaned(relay) {
        ignore(self.upstream_pulls.remove(i))
        ignore(self.moqt.cancel_request(pending.srv_bsid))
        pending.cancel_remaining(now_us, find_conn_by_peer, self.ws_peers)
        closed_any = true
        continue
      }
    }
    if now_ms >= pending.routes.retry_ms &&
      self.retry_pull(pending, relay, now_us, find_conn_by_peer, silent=true) {
      ignore(self.upstream_pulls.remove(i))
      ignore(self.moqt.cancel_request(pending.srv_bsid))
      closed_any = true
    } else if now_ms >= pending.deadline_ms {
      let pull = self.upstream_pulls.remove(i)
      ignore(self.moqt.cancel_request(pull.srv_bsid))
      closed_any = true
      fail_upstream_pull(
        pull,
        ws_peers=self.ws_peers,
        @wire.req_err_timeout,
        b"upstream subscribe timed out",
        relay,
        now_us,
        find_conn_by_peer,
        on_ws_pull_err=(peer, sid, code, reason, details) => {
          if self.ws_peers.get(peer) is Some(wp) {
            (wp.pull_waiter_err_fn)(sid, code, reason, details)
          }
        },
      )
    } else {
      i += 1
    }
  }
  let mut fi = 0
  while fi < self.upstream_fetches.length() {
    if now_ms >= self.upstream_fetches[fi].deadline_ms {
      let fp = self.upstream_fetches.remove(fi)
      ignore(self.moqt.cancel_request(fp.srv_bsid))
      ignore(self.moqt.stop_fetch_data(fp.up_req_id))
      closed_any = true
      fail_upstream_fetch(
        fp, @wire.req_err_timeout, b"upstream fetch timed out", now_us, find_conn_by_peer,
      )
    } else {
      fi += 1
    }
  }
  if closed_any {
    self.flush_moqt(sess, now_us)
  }
}

///|
/// Check held `RENDEZVOUS_TIMEOUT` / cascade-wait subscriptions (§9.19.6): immediately bind any
/// subscription whose publisher has arrived, or reply `REQUEST_ERROR(TIMEOUT = 0x2)` once
/// `deadline_ms` elapses!
fn ActivePeerConn::tick_rendezvous(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  now_us : Int64,
  on_local_sub_miss~ : (@wire.FullTrackName) -> Bool = _ => false,
  find_conn_by_peer~ : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)? = _ => {
    None
  },
  find_inflight_pull_by_track~ : (@relay.TrackId) -> (ActivePeerConn, UInt64)? = _ => {
    None
  },
  on_sub_ok_ms~ : (UInt64) -> Unit = _ => (),
) -> Unit {
  if self.closed {
    return
  }
  self.tick_upstream_pulls(sess, relay, now_us, find_conn_by_peer)
  if self.pending_rendezvous.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut changed = false
  let mut idx = 0
  while idx < self.pending_rendezvous.length() {
    let rv = self.pending_rendezvous[idx]
    if rv.ready(relay, self.peer_id, now_ms, on_local_sub_miss) {
      ignore(self.pending_rendezvous.remove(idx))
      if self.check_request_auth(
          rv.stream_id,
          SubscribeTrack,
          rv.track.track_ns,
          track_name=rv.track.name,
        ) {
        ignore(
          self.execute_subscribe_once(
            sess,
            relay,
            rv.stream_id,
            rv.request_id,
            rv.track,
            rv.params,
            false,
            now_us,
            on_local_sub_miss,
            find_conn_by_peer,
            find_inflight_pull_by_track,
            started_ms=rv.created_ms,
            on_sub_ok_ms~,
          ),
        )
      }
      changed = true
      if self.closed {
        return
      }
    } else if now_ms >= rv.deadline_ms {
      ignore(self.pending_rendezvous.remove(idx))
      let err_code = rv.timeout_code()
      let reason = if err_code == @wire.req_err_does_not_exist {
        b"upstream cascade track unavailable"
      } else {
        b"rendezvous timeout"
      }
      ignore(self.moqt.respond_error(rv.stream_id, err_code, reason~))
      changed = true
    } else {
      idx += 1
    }
  }
  if changed {
    self.flush_moqt(sess, now_us)
  }
}
