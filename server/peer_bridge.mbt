///|
/// Per-Connection Dual-Stack Bridge (`ActivePeerConn`):
/// Wires both Raw QUIC (`ALPN = "moqt-23"`) and Browser WebTransport over HTTP/3 (`ALPN = "h3"`)
/// directly to `MoqtSession` + `RelayEngine` with:
/// - Zero intermediate object reassembly (`on_uni_stream_data` / `on_datagram` -> `on_object_chunk`)
/// - Exact `SubgroupHeaderReceived` -> `relay.on_subgroup_header` propagation (preserving `FIRST_OBJECT`/`END_OF_GROUP`)
/// - Real QUIC send-buffer watermark feedback (`sess.buffered(qsid)` -> `on_peer_stream_acked`)
/// - Server-initiated upstream `SUBSCRIBE` on bidi streams (`1, 5, 9...`) with strict waiter deferral (§7.5)
/// - Compliant `FETCH`, `PUBLISH_DONE`, `REQUEST_UPDATE`, `SUBSCRIBE_TRACKS` (`InitiatePublish`),
///   `NAMESPACE`/`NAMESPACE_DONE`, `RENDEZVOUS_TIMEOUT`, and dual MOQT `GOAWAY` + WT `DRAIN`

///|
let max_out_uni_per_conn : Int32 = 256

///|
let max_req_streams_per_conn : Int32 = 256

///|
let max_upstream_pulls_per_conn : Int32 = 128

///|
let max_rendezvous_per_conn : Int32 = 32

///|
let max_published_per_conn : Int32 = 128

///|
/// Discriminated lifecycle tag for every active bidirectional MOQT request stream on a peer.
priv enum SubStreamKind {
  SubSubscribe(UInt64)
  SubTracks(UInt64, @wire.TrackNamespace)
  SubNamespace(UInt64, @wire.TrackNamespace)
  PubTrack(@wire.FullTrackName, UInt64)
  PubNamespace(@wire.TrackNamespace)
  UpstreamSub(@relay.TrackId, @wire.FullTrackName, UInt64)
}

///|
priv struct OutUniTrack {
  pacer_sid : UInt64
  quic_sid : UInt64
  mut unacked_bytes : Int32
  mut fin_written : Bool
  mut recovery : KeyframeRecovery
  mut single_delta : Bool
  mut delta_expiry_ms : UInt64
}

///|
priv struct PendingRendezvous {
  stream_id : UInt64
  request_id : UInt64
  track : @wire.FullTrackName
  params : Array[@wire.MessageParam]
  created_ms : UInt64
  deadline_ms : UInt64
  mut is_cascade_wait : Bool
}

///|
priv struct ActivePeerConn {
  peer_id : @relay.PeerId
  /// Shared with the worker so later QMUX publishers are visible immediately.
  ws_peers : Map[@relay.PeerId, ActiveWsPeer]
  is_mesh : Bool
  auth : AuthVerifier
  stream_grants : Array[StreamAuthGrant]
  mut max_bitrate_bps : Int64
  media_rate : MediaRateLimiter
  admission : RoomAdmission
  ingress : IngressBudget
  mut last_keepalive_ms : UInt64
  mut publication_probe_us : Int64?
  allowed_origins : Array[String]
  require_origin : Bool
  wt_max_sessions : UInt64
  mut is_wt : Bool
  mut transport_bound : Bool
  mut wt_session_id : UInt64?
  mut wt : @webtransport_h3.H3WebTransportServer?
  mut moqt : @session.MoqtSession
  mut ctrl_sid : UInt64?
  bidi_alloc : @driver.ServerBidiAlloc
  out_uni : Array[OutUniTrack]
  policy : MediaPolicy
  mut delivery_revision : UInt64
  mut media_trace : MediaTrace?
  /// Bounded `(stream_id, SubStreamKind)` table tracking every open bidi request stream.
  req_streams : Array[(UInt64, SubStreamKind)]
  /// Active upstream `SUBSCRIBE` pulls initiated by Relay toward a `PublishNamespace` publisher.
  upstream_pulls : Array[UpstreamPull]
  /// Active upstream `FETCH` proxies forwarding objects on local `CacheMiss` (§3.2.3).
  upstream_fetches : Array[UpstreamFetchProxy]
  repair_requests : Array[UInt64]
  repair_replies : Array[UInt64]
  stopped_bidi : Array[UInt64]
  /// Bounded list of downstream `SUBSCRIBE` requests waiting under `RENDEZVOUS_TIMEOUT` (§9.19.6)
  /// or asynchronous L2/L3 cascade pull setup.
  pending_rendezvous : Array[PendingRendezvous]
  published_prefixes : Array[@wire.TrackNamespace]
  published_tracks : Array[@wire.FullTrackName]
  bwe : @sfu.PeerBandwidthAllocator
  switcher : @sfu.SimulcastSwitcher
  /// Reusable hot-path scratch buffers avoiding per-wake / per-object allocations.
  quic_events : Array[@driver.PeerEvent]
  deferred_bidi : Array[(UInt64, Bytes, Bool)]
  wt_deferred_bidi : Array[(UInt64, Bytes, Bool)]
  pending_releases : Array[(UInt64, Int64)]
  mut goaway_sent : Bool
  mut closed : Bool
}

///|
fn ActivePeerConn::new(
  peer_id : @relay.PeerId,
  ws_peers~ : Map[@relay.PeerId, ActiveWsPeer],
  policy~ : MediaPolicy = media_policy,
  is_mesh~ : Bool = false,
  auth~ : AuthVerifier = AuthVerifier::new(),
  admission~ : RoomAdmission = RoomAdmission::new(),
  ingress~ : IngressBudget = IngressBudget::new(0),
  allowed_origins~ : Array[String] = [],
  require_origin~ : Bool = false,
  wt_max_sessions~ : UInt64 = 1UL,
) -> ActivePeerConn {
  {
    peer_id,
    ws_peers,
    is_mesh,
    auth,
    admission,
    ingress,
    stream_grants: [],
    max_bitrate_bps: 0L,
    media_rate: MediaRateLimiter::new(),
    last_keepalive_ms: 0UL,
    publication_probe_us: None,
    allowed_origins,
    require_origin,
    wt_max_sessions: if wt_max_sessions < 1UL {
      1UL
    } else if wt_max_sessions > 16UL {
      16UL
    } else {
      wt_max_sessions
    },
    is_wt: false,
    transport_bound: false,
    wt_session_id: None,
    wt: None,
    moqt: @session.MoqtSession::new(
      Server,
      transport=NativeQuic,
      max_data_streams=64,
      max_request_streams=32,
      implementation=b"lunacast/0.2.5",
    ),
    ctrl_sid: None,
    bidi_alloc: @driver.ServerBidiAlloc::new(initial_max_streams=0UL),
    out_uni: [],
    policy,
    delivery_revision: 0UL,
    media_trace: None,
    req_streams: [],
    upstream_pulls: [],
    upstream_fetches: [],
    repair_requests: [],
    repair_replies: [],
    stopped_bidi: [],
    pending_rendezvous: [],
    published_prefixes: [],
    published_tracks: [],
    bwe: @sfu.PeerBandwidthAllocator::new(),
    switcher: @sfu.SimulcastSwitcher::new(),
    quic_events: [],
    deferred_bidi: [],
    wt_deferred_bidi: [],
    pending_releases: [],
    goaway_sent: false,
    closed: false,
  }
}

///|
/// Return the server-initiated bidi stream ID if this peer currently has an in-flight upstream
/// `SUBSCRIBE` for `track_id` awaiting `SUBSCRIBE_OK`.
fn ActivePeerConn::find_inflight_pull(
  self : ActivePeerConn,
  track_id : @relay.TrackId,
) -> UInt64? {
  for pull in self.upstream_pulls {
    if pull.track_id == track_id {
      return Some(pull.srv_bsid)
    }
  }
  None
}

///|
fn ActivePeerConn::write_app_stream(
  _self : ActivePeerConn,
  sess : @driver.QuicPeer,
  sid : UInt64,
  data : BytesView,
  fin : Bool,
) -> Unit {
  sess.write(sid, data.to_owned(), fin~)
}

///|
/// Open an application unidirectional stream, prepending the WebTransport stream header when
/// running over HTTP/3. Returns `(quic_sid, wt_header_bytes_written)`.
fn ActivePeerConn::open_app_uni_stream(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
) -> (UInt64, Int32) {
  let qsid = sess.open_uni()
  if self.is_wt && self.wt_session_id is Some(wt_sid) {
    if (Some(@webtransport_h3.encode_uni_stream_header(wt_sid)) catch {
        _ => None
      })
      is Some(hdr) {
      let hdr_len = hdr.length()
      sess.write(qsid, hdr, fin=false)
      return (qsid, hdr_len)
    }
  }
  (qsid, 0)
}

///|
fn ActivePeerConn::open_app_bidi_stream(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
) -> UInt64? {
  // Stream credit is cumulative, not a lifetime cap of 64 requests.
  // Only the peer's transport parameters / MAX_STREAMS can raise it.
  self.bidi_alloc.update_max_streams(sess.max_server_bidi())
  if self.is_wt {
    guard self.wt is Some(wt_srv) && self.wt_session_id is Some(wt_sid) else {
      return None
    }
    guard (Some(@webtransport_h3.encode_bidi_stream_header(wt_sid)) catch {
        _ => None
      })
      is Some(hdr) else {
      return None
    }
    guard self.bidi_alloc.try_open_bidi() is Some(qsid) else { return None }
    guard wt_srv.register_server_bidi_stream(wt_sid, qsid) else { return None }
    sess.write(qsid, hdr, fin=false)
    return Some(qsid)
  }
  self.bidi_alloc.try_open_bidi()
}

///|
fn ActivePeerConn::send_server_setup(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  local_node : UInt16,
) -> Unit {
  if self.ctrl_sid is Some(_) {
    return
  }
  let (csid, _) = self.open_app_uni_stream(sess)
  self.ctrl_sid = Some(csid)
  // Private cascade Setup Options (`0x100` / `0x102`) are emitted ONLY on inter-node mTLS mesh
  // ports, never on public client-facing ports (draft-23 §9.4).
  let extra_options = if self.is_mesh {
    @cascade.build_mesh_setup_options(local_node, b'\x00')
  } else {
    []
  }
  if (Some(self.moqt.build_setup(extra_options~)) catch { _ => None })
    is Some(setup_bytes) {
    sess.write(csid, setup_bytes, fin=false)
  }
}

///|
fn ActivePeerConn::flush_wt(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  now_us : Int64,
) -> Unit {
  guard self.wt is Some(wt_srv) else { return }
  guard wt_srv.take_actions_if_any() is Some(actions) else { return }
  for act in actions {
    match act {
      @webtransport_h3.WtAction::WriteStream(sid, data, fin) =>
        sess.write(sid, data, fin~)
      @webtransport_h3.WtAction::StopSending(sid, code) => sess.stop(sid, code)
      @webtransport_h3.WtAction::ResetStream(sid, code) => sess.reset(sid, code)
      @webtransport_h3.WtAction::ReleaseStream(sid) =>
        self.queue_release(sess, sid, now_us)
      @webtransport_h3.WtAction::CloseConnection(code, _reason) => {
        sess.close(code, b"", now_us, application=true)
        self.closed = true
      }
    }
  }
}

///|
fn ActivePeerConn::flush_moqt(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  now_us : Int64,
) -> Unit {
  guard self.moqt.take_actions_if_any() is Some(actions) else { return }
  for act in actions {
    match act {
      @session.WriteControl(bytes) => {
        let csid = match self.ctrl_sid {
          Some(s) => s
          None => {
            let (s, _) = self.open_app_uni_stream(sess)
            self.ctrl_sid = Some(s)
            s
          }
        }
        sess.write(csid, bytes, fin=false)
      }
      @session.WriteStream(sid, bytes, fin) =>
        self.write_app_stream(sess, sid, bytes[:], fin)
      @session.ResetStream(sid, code) => {
        let wire_code = if self.is_wt {
          @webtransport_h3.wt_app_code_to_h3(code.to_uint())
        } else {
          code
        }
        sess.reset(sid, wire_code)
      }
      @session.StopSending(sid, code) => {
        let wire_code = if self.is_wt {
          @webtransport_h3.wt_app_code_to_h3(code.to_uint())
        } else {
          code
        }
        sess.stop(sid, wire_code)
      }
      @session.ReleaseStream(sid) => {
        if (sid & 2UL) == 0UL {
          remove_grant_from_list(self.stream_grants, sid)
          if self.wt is Some(wt_srv) {
            ignore(wt_srv.release_bidi_stream(sid))
          }
        }
        self.queue_release(sess, sid, now_us)
      }
      @session.CloseSession(code, reason) => {
        if self.is_wt &&
          self.wt is Some(wt_srv) &&
          self.wt_session_id is Some(wsid) {
          ignore(wt_srv.close_session(wsid, error_code=code.to_uint(), reason~))
          self.flush_wt(sess, now_us)
        } else {
          sess.close(code, b"", now_us, application=true)
        }
        self.closed = true
      }
    }
  }
}

///|
fn shared_or_owned_bytes(v : BytesView) -> Bytes {
  if v.length() == 0 {
    return b""
  }
  let backing = v.data()
  if v.start_offset() == 0 && v.length() == backing.length() {
    backing
  } else {
    v.to_owned()
  }
}

///|
/// Reconcile `sess.buffered(quic_sid)` against `OutUniTrack.unacked_bytes` and pump ready objects
/// out of `RelayEngine::poll_peer_next` into `sess`!
fn ActivePeerConn::pump_media_out(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  now_ms : UInt64,
) -> Unit {
  if self.closed || self.moqt.state() != @session.Established {
    return
  }
  // 1. Feed back real QUIC send-buffer drain progress to `PeerPacer`!
  let refresh_deadlines = self.policy.expire &&
    !self.out_uni.is_empty() &&
    self.delivery_timeouts_changed(relay)
  let mut refresh_keyframes = false
  let mut idx = 0
  while idx < self.out_uni.length() {
    let slot = self.out_uni[idx]
    let cur_buf = sess.buffered(slot.quic_sid).to_int()
    if cur_buf < slot.unacked_bytes {
      let drained = slot.unacked_bytes - cur_buf
      slot.unacked_bytes = cur_buf
      relay.on_peer_stream_acked(self.peer_id, slot.pacer_sid, drained)
    }
    if slot.single_delta &&
      slot.delta_due(relay, self.peer_id, now_ms, refresh_deadlines) {
      self.retire_delta(sess, relay, slot)
      ignore(self.out_uni.remove(idx))
    } else if slot.fin_written && slot.unacked_bytes == 0 {
      if self.media_trace is Some(trace) {
        trace.finish(slot.quic_sid, false)
      }
      ignore(self.out_uni.remove(idx))
    } else {
      if slot.recovery is (FinSent | Promoted) {
        refresh_keyframes = true
      }
      idx += 1
    }
  }
  // A newer IDR can leave the pacer during this same pump. Decide
  // after draining it, but still before the transport polls again.
  defer (if refresh_keyframes {
    for slot in self.out_uni {
      if slot.recovery is (FinSent | Promoted) {
        self.refresh_keyframe(sess, relay, slot)
      }
    }
  })

  // 2. Enforce optional JWT `rate` token-bucket cap before pumping media onto QUIC.
  self.media_rate.refill(self.max_bitrate_bps, now_ms)
  if !self.media_rate.can_send() {
    let mut r_ops = 0
    while r_ops < 32 {
      match relay.poll_peer_reset_only(self.peer_id, now_ms~) {
        ResetStream(stream_id=psid, code~) => {
          r_ops += 1
          let mut s_i = 0
          while s_i < self.out_uni.length() {
            if self.out_uni[s_i].pacer_sid == psid {
              let slot = self.out_uni.remove(s_i)
              if self.media_trace is Some(trace) {
                trace.finish(slot.quic_sid, true)
              }
              let wire_code = if self.is_wt {
                @webtransport_h3.wt_app_code_to_h3(code.to_uint())
              } else {
                code
              }
              sess.reset(slot.quic_sid, wire_code)
              break
            }
            s_i += 1
          }
        }
        _ => break
      }
    }
    return
  }

  // 3. Pull zero-alloc `PacerOp`s from `RelayEngine` and emit onto QUIC / WebTransport!
  let mut ops = 0
  while ops < 64 {
    if !self.media_rate.can_send() {
      break
    }
    match relay.poll_peer_next(self.peer_id, now_ms) {
      Idle => break
      SendDatagram(dg_view) => {
        ops += 1
        self.media_rate.charge(dg_view.length())
        if self.is_wt {
          if self.wt_session_id is Some(wsid) &&
            (Some(@webtransport_h3.encode_datagram(wsid, dg_view)) catch {
              _ => None
            })
            is Some(wt_dg) {
            ignore(sess.send_datagram(wt_dg))
          }
        } else {
          ignore(sess.send_datagram(shared_or_owned_bytes(dg_view)))
        }
      }
      ResetStream(stream_id=psid, code~) => {
        ops += 1
        let mut s_i = 0
        while s_i < self.out_uni.length() {
          if self.out_uni[s_i].pacer_sid == psid {
            let slot = self.out_uni.remove(s_i)
            if self.media_trace is Some(trace) {
              trace.finish(slot.quic_sid, true)
            }
            let wire_code = if self.is_wt {
              @webtransport_h3.wt_app_code_to_h3(code.to_uint())
            } else {
              code
            }
            sess.reset(slot.quic_sid, wire_code)
            break
          }
          s_i += 1
        }
      }
      SendSubgroupObject(stream_id=psid, prefix~, payload~, fin~) => {
        ops += 1
        let mut slot_idx = -1
        for k = 0; k < self.out_uni.length(); k = k + 1 {
          if self.out_uni[k].pacer_sid == psid {
            slot_idx = k
            break
          }
        }
        let fresh = slot_idx < 0
        if fresh {
          if self.out_uni.length() >= max_out_uni_per_conn {
            let evicted = self.out_uni.remove(0)
            if self.media_trace is Some(trace) {
              trace.finish(evicted.quic_sid, true)
            }
            relay.on_peer_stream_evicted(self.peer_id, evicted.pacer_sid)
            let wire_code = if self.is_wt {
              @webtransport_h3.wt_app_code_to_h3(
                @wire.reset_delivery_timeout.to_uint(),
              )
            } else {
              @wire.reset_delivery_timeout
            }
            sess.reset(evicted.quic_sid, wire_code)
          }
          let (qsid, hdr_bytes) = self.open_app_uni_stream(sess)
          self.out_uni.push({
            pacer_sid: psid,
            quic_sid: qsid,
            unacked_bytes: hdr_bytes,
            fin_written: false,
            recovery: Inactive,
            single_delta: false,
            delta_expiry_ms: 0UL,
          })
          slot_idx = self.out_uni.length() - 1
        }
        let slot = self.out_uni[slot_idx]
        let total_w = prefix.length() + payload.length()
        self.media_rate.charge(total_w)
        // Zero-copy shared payload queueing: `moonquic` `Sender::queue_stream` stores immutable
        // `Bytes` references in `held.parts` and coalesces adjacent parts into full-MTU `STREAM`
        // frames during `materialize`, so all `N` subscribers share the exact same `payload`
        // buffer without `N` per-subscriber payload copies!
        if prefix.length() > 0 {
          sess.write(
            slot.quic_sid,
            prefix.to_owned(),
            fin=fin && payload.length() == 0,
          )
        }
        if payload.length() > 0 || (fin && prefix.length() == 0) {
          sess.write(slot.quic_sid, shared_or_owned_bytes(payload), fin~)
        }
        if (self.policy.rank || self.policy.expire) && prefix.length() > 0 {
          self.classify_media(sess, relay, slot, fresh)
        }
        if self.media_trace is Some(trace) && total_w > 0 {
          trace.egress(relay, self.peer_id, slot, prefix.length() > 0)
        }
        if fin {
          slot.fin_written = true
        }
        let cur_buf = sess.buffered(slot.quic_sid).to_int()
        let prev_unacked = slot.unacked_bytes
        let expected_unacked = prev_unacked + total_w
        if cur_buf < expected_unacked {
          relay.on_peer_stream_acked(
            self.peer_id,
            psid,
            expected_unacked - cur_buf,
          )
          slot.unacked_bytes = cur_buf
        } else {
          slot.unacked_bytes = expected_unacked
        }
        if slot.fin_written && slot.unacked_bytes == 0 {
          if self.media_trace is Some(trace) {
            trace.finish(slot.quic_sid, false)
          }
          ignore(self.out_uni.remove(slot_idx))
        }
      }
    }
  }
}

///|
/// Issue MOQT `GOAWAY(new_session_uri)` AND (if WebTransport) `DRAIN_WEBTRANSPORT_SESSION` Capsule!
fn ActivePeerConn::send_graceful_drain(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  new_uri : String,
  now_us : Int64,
) -> Unit {
  if self.closed || self.goaway_sent {
    return
  }
  self.goaway_sent = true
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let uri_bytes = @cluster.string_to_utf8_bytes(new_uri)
  if self.moqt.state() == @session.Established {
    ignore(
      self.moqt.send_goaway(
        now_ms~,
        new_session_uri=uri_bytes,
        timeout_ms=10_000UL,
      ),
    )
    self.flush_moqt(sess, now_us)
  }
  if self.is_wt && self.wt is Some(wt_srv) && self.wt_session_id is Some(wsid) {
    if wt_srv.drain_session(wsid) {
      self.flush_wt(sess, now_us)
    }
  }
}

///|
fn ActivePeerConn::remove_published_track(
  self : ActivePeerConn,
  track : @wire.FullTrackName,
) -> Unit {
  let mut i = 0
  while i < self.published_tracks.length() {
    if self.published_tracks[i] == track {
      ignore(self.published_tracks.remove(i))
      return
    }
    i += 1
  }
}

///|
fn ActivePeerConn::remove_published_prefix(
  self : ActivePeerConn,
  prefix : @wire.TrackNamespace,
) -> Unit {
  let mut i = 0
  while i < self.published_prefixes.length() {
    if self.published_prefixes[i] == prefix {
      ignore(self.published_prefixes.remove(i))
      return
    }
    i += 1
  }
}

///|
/// Process incoming QUIC stream/datagram events on `sess` and dispatch MOQT control/media into
/// `relay`, invoking callbacks when tracks/namespaces are published/unpublished locally or missed
/// locally (so L2 Loopback TCP and L3 mTLS Mesh hooks can pull seamlessly).
fn ActivePeerConn::on_quic_session_wake(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  local_node : UInt16,
  relay : @relay.RelayEngine,
  now_us : Int64,
  on_local_track_published~ : (@wire.FullTrackName) -> Unit = _ => (),
  on_local_track_unpublished~ : (@wire.FullTrackName, UInt64) -> Unit = (_, _) => {
    ()
  },
  on_local_ns_published~ : (@wire.TrackNamespace) -> Unit = _ => (),
  on_local_ns_unpublished~ : (@wire.TrackNamespace) -> Unit = _ => (),
  on_local_sub_miss~ : (@wire.FullTrackName) -> Bool = _ => false,
  on_sibling_fetch~ : (FetchQuery, (FetchReply, Int64) -> Unit) -> Bool = (_, _) => {
    false
  },
  on_object_ingested~ : (@wire.FullTrackName, @relay.FastObjectRef) -> Unit = (
    _,
    _,
  ) => (),
  on_subgroup_finished~ : (@wire.FullTrackName, UInt64, UInt64, Bool) -> Unit = (
    _,
    _,
    _,
    _,
  ) => (),
  find_conn_by_peer~ : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)? = _ => {
    None
  },
  find_inflight_pull_by_track~ : (@relay.TrackId) -> (ActivePeerConn, UInt64)? = _ => {
    None
  },
  query_external_ns_suffixes~ : (@wire.TrackNamespace, UInt64) -> Array[
    @wire.TrackNamespace,
  ] = (_, _) => [],
  on_subgroup_reset~ : (@wire.FullTrackName, UInt64, UInt64, UInt64) -> Unit = (
    _,
    _,
    _,
    _,
  ) => (),
  on_ws_dc~ : (@relay.DownstreamControl) -> Unit = _ => (),
  on_ws_ns~ : (@relay.NamespaceNotify) -> Unit = _ => (),
  on_ws_pull_ok~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Array[@wire.MessageParam],
    Array[@wire.KeyValuePair],
  ) -> Bool = (_, _, _, _, _) => false,
  on_ws_pull_err~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Bytes,
    Array[@wire.KeyValuePair],
  ) -> Unit = (_, _, _, _, _) => (),
  track_rate_limiter~ : TrackRateLimiter? = None,
  check_publish_admission~ : (@wire.FullTrackName, UInt64) -> (UInt64, Bytes)? = (
    _,
    _,
  ) => None,
  on_sub_ok_ms~ : (UInt64) -> Unit = _ => (),
  on_upstream_ok_ms~ : (UInt64) -> Unit = _ => (),
) -> Unit {
  if self.closed {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let now_ms_i64 = now_us / 1000L
  self.moqt.on_timer(now_ms)

  // 1. Bind transport mode (`"moqt-23"` vs `"h3"`) on first post-handshake wake.
  if !self.transport_bound {
    guard sess.alpn() is Some(alpn_str) else { return }
    self.transport_bound = true
    if alpn_str == "h3" {
      if self.is_mesh {
        // Inter-node mesh ingress strictly requires Raw QUIC `"moqt-23"`.
        sess.close(0x0178UL, b"", now_us)
        self.closed = true
        return
      }
      self.is_wt = true
      if media_trace_enabled {
        self.media_trace = Some(MediaTrace::new())
      }
      let wt_srv = @webtransport_h3.H3WebTransportServer::new(
        max_sessions=self.wt_max_sessions,
        allowed_origins=self.allowed_origins,
        require_origin=self.require_origin,
      )
      for payload in wt_srv.server_init_streams() {
        let hsid = sess.open_uni()
        sess.write(hsid, payload, fin=false)
      }
      self.wt = Some(wt_srv)
      self.moqt = @session.MoqtSession::new(
        Server,
        transport=WebTransport,
        max_data_streams=128,
        max_request_streams=32,
        implementation=b"lunacast/0.2.5",
      )
    } else if alpn_str == "moqt-23" {
      self.is_wt = false
      self.send_server_setup(sess, local_node)
    } else {
      sess.close(0x0178UL, b"", now_us)
      self.closed = true
      return
    }
    self.observe_media(sess)
  }

  let mut input_sid = 0UL
  let ingest_chunk = fn(ch : @wire.ObjectChunk) -> Unit {
    if ch.delivery == @wire.Fetch {
      self.forward_upstream_fetch_chunk(ch, find_conn_by_peer)
    } else {
      if self.media_trace is Some(trace) {
        trace.ingest(self.moqt, ch)
      }
      if track_rate_limiter is Some(limiter) &&
        ch.is_first() &&
        self.moqt.rx_track_for_alias(ch.track_alias) is Some(rtr) &&
        !limiter.allow(@relay.encode_track_key(rtr), now_ms) {
        return
      }
      ignore(
        relay.on_object_chunk(
          self.peer_id,
          ch,
          now_ms,
          stream_id=input_sid,
          on_ingested=on_object_ingested,
        ),
      )
    }
  }

  let on_sg_hdr = fn(hdr : @wire.SubgroupHeader) -> Unit {
    relay.on_subgroup_header(self.peer_id, hdr, stream_id=input_sid)
  }

  // 2. Drain QUIC events -> feed unidirectional streams (`SETUP`!) BEFORE bidirectional streams.
  self.deferred_bidi.clear()
  sess.drain_events_into(self.quic_events)
  for qev in self.quic_events {
    if !self.ingress.allow_event(qev, now_ms) {
      self.quic_events.clear()
      sess.close(
        @wire.err_internal_error,
        b"ingress rate exceeded",
        now_us,
        application=true,
      )
      self.closed = true
      return
    }
    match qev {
      @driver.PeerEvent::Connected => ()
      @driver.PeerEvent::Readable(sid, data, fin) => {
        if data.length() == 0 && !fin {
          continue
        }
        if self.is_wt {
          if self.wt is Some(wt_srv) {
            wt_srv.on_stream_data(sid, data, fin, now_ms=now_ms_i64)
          }
        } else {
          let is_uni = (sid & 0x2UL) != 0UL
          if is_uni {
            input_sid = sid
            self.moqt.on_uni_stream_data(
              sid,
              data[:],
              fin,
              ingest_chunk,
              on_subgroup_header=on_sg_hdr,
            )
          } else {
            self.deferred_bidi.push((sid, data, fin))
          }
        }
      }
      @driver.PeerEvent::Reset(sid, code) =>
        if self.is_wt {
          if self.wt is Some(wt_srv) {
            wt_srv.on_stream_reset(sid, code)
          }
        } else {
          self.moqt.on_stream_reset(sid, code~)
        }
      @driver.PeerEvent::Stopped(sid, code) =>
        self.on_peer_stopped(sess, relay, sid, code, now_us)
      @driver.PeerEvent::Datagram(dg) =>
        if self.is_wt {
          if self.wt is Some(wt_srv) {
            wt_srv.on_datagram(dg)
          }
        } else {
          self.moqt.on_datagram(dg[:], ingest_chunk)
        }
      @driver.PeerEvent::Closed(code) => {
        if media_trace_enabled {
          println(
            "LUNA_QUIC_CLOSE \{@env.now()} \{self.peer_id.index()} \{code}",
          )
        }
        self.closed = true
      }
    }
  }
  self.quic_events.clear()
  for item in self.deferred_bidi {
    let (bsid, bdata, bfin) = item
    self.moqt.on_bidi_stream_data(bsid, bdata[:], bfin)
  }

  // 3. If WebTransport, pump `WtEvent`s into `MoqtSession` (uni streams before bidi streams).
  if self.is_wt && self.wt is Some(wt_srv) {
    self.wt_deferred_bidi.clear()
    if wt_srv.take_events_if_any() is Some(events) {
      for wev in events {
        match wev {
          @webtransport_h3.WtEvent::SessionRequest(req) =>
            match wt_check_protocol_offer(req.headers[:]) {
              Mismatch => {
                ignore(wt_srv.reject_session(req.session_id, status="406"))
                self.flush_wt(sess, now_us)
              }
              offer =>
                if self.wt_session_id is Some(_) {
                  // One ActivePeerConn binds one MOQT session; fail-closed instead of overwriting active session.
                  ignore(wt_srv.reject_session(req.session_id, status="429"))
                  self.flush_wt(sess, now_us)
                } else {
                  // RFC 9651 / draft-17 §3.3: only echo `wt-protocol` when client sent `wt-available-protocols`.
                  let extra : Array[@header.Header] = if offer is Matched {
                    [@header.Header::of("wt-protocol", "\"moqt-23\"")]
                  } else {
                    []
                  }
                  if wt_srv.accept_session(req.session_id, extra_headers=extra) {
                    self.wt_session_id = Some(req.session_id)
                    self.flush_wt(sess, now_us)
                    self.send_server_setup(sess, local_node)
                  }
                }
            }
          @webtransport_h3.WtEvent::ClientUniData(wsid, sid, view, fin) =>
            if self.wt_session_id == Some(wsid) {
              if self.media_trace is Some(trace) {
                trace.input_sid = sid
              }
              input_sid = sid
              self.moqt.on_uni_stream_data(
                sid,
                view,
                fin,
                ingest_chunk,
                on_subgroup_header=on_sg_hdr,
              )
            }
          @webtransport_h3.WtEvent::ClientBidiData(wsid, sid, view, fin) =>
            if self.wt_session_id == Some(wsid) {
              self.wt_deferred_bidi.push((sid, view.to_owned(), fin))
            }
          @webtransport_h3.WtEvent::ServerBidiData(wsid, sid, view, fin) =>
            if self.wt_session_id == Some(wsid) {
              self.wt_deferred_bidi.push((sid, view.to_owned(), fin))
            }
          @webtransport_h3.WtEvent::StreamReset(wsid, sid, h3_code) =>
            if self.wt_session_id == Some(wsid) {
              let app_code = match @webtransport_h3.h3_code_to_wt_app(h3_code) {
                Some(c) => c.to_uint64()
                None => @wire.reset_delivery_timeout
              }
              self.moqt.on_stream_reset(sid, code=app_code)
            }
          @webtransport_h3.WtEvent::Datagram(wsid, view) =>
            if self.wt_session_id == Some(wsid) {
              self.moqt.on_datagram(view, ingest_chunk)
            }
          @webtransport_h3.WtEvent::SessionClosed(wsid, _, _) =>
            if self.wt_session_id == Some(wsid) {
              self.closed = true
            }
          _ => ()
        }
      }
    }
    for item in self.wt_deferred_bidi {
      let (bsid, bdata, bfin) = item
      self.moqt.on_bidi_stream_data(bsid, bdata[:], bfin)
    }
    self.flush_wt(sess, now_us)
    if self.closed && sess.is_active() {
      sess.close(0UL, b"", now_us, application=true)
    }
  }

  self.dispatch_moqt_events(
    sess,
    local_node,
    relay,
    now_us,
    now_ms,
    on_local_track_published,
    on_local_track_unpublished,
    on_local_ns_published,
    on_local_ns_unpublished,
    on_local_sub_miss,
    on_sibling_fetch~,
    on_subgroup_finished,
    find_conn_by_peer,
    find_inflight_pull_by_track,
    query_external_ns_suffixes~,
    on_subgroup_reset~,
    on_ws_dc~,
    on_ws_ns~,
    on_ws_pull_ok~,
    on_ws_pull_err~,
    check_publish_admission~,
    on_sub_ok_ms~,
    on_upstream_ok_ms~,
  )
  if self.closed {
    return
  }

  self.flush_moqt(sess, now_us)
  self.pump_media_out(sess, relay, now_ms)
  self.flush_deferred_releases(sess, now_us)
}
