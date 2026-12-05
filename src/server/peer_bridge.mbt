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
let upstream_pull_timeout_ms : UInt64 = 10_000UL

///|
/// Discriminated lifecycle tag for every active bidirectional MOQT request stream on a peer.
pub(all) enum SubStreamKind {
  SubSubscribe(UInt64)
  SubTracks(UInt64)
  SubNamespace(UInt64, @wire.TrackNamespace)
  PubTrack(@wire.FullTrackName, UInt64)
  PubNamespace(@wire.TrackNamespace)
}

///|
priv struct OutUniTrack {
  pacer_sid : UInt64
  quic_sid : UInt64
  mut unacked_bytes : Int32
  mut fin_written : Bool
}

///|
priv struct PendingRendezvous {
  stream_id : UInt64
  request_id : UInt64
  track : @wire.FullTrackName
  params : Array[@wire.MessageParam]
  deadline_ms : UInt64
  is_cascade_wait : Bool
}

///|
priv struct UpstreamPull {
  srv_bsid : UInt64
  track_id : @relay.TrackId
  track : @wire.FullTrackName
  deadline_ms : UInt64
  waiters : Array[(@relay.PeerId, UInt64, UInt64, UInt64)]
}

///|
pub struct ActivePeerConn {
  peer_id : @relay.PeerId
  is_mesh : Bool
  allowed_origins : Array[String]
  require_origin : Bool
  mut peer_node_id : UInt16
  mut peer_hop_count : Byte
  mut is_wt : Bool
  mut transport_bound : Bool
  mut wt_session_id : UInt64?
  mut wt : @webtransport_h3.H3WebTransportServer?
  mut moqt : @session.MoqtSession
  mut ctrl_sid : UInt64?
  bidi_alloc : @driver.ServerBidiAlloc
  priv out_uni : Array[OutUniTrack]
  /// Bounded `(stream_id, SubStreamKind)` table tracking every open bidi request stream.
  priv req_streams : Array[(UInt64, SubStreamKind)]
  /// Active upstream `SUBSCRIBE` pulls initiated by Relay toward a `PublishNamespace` publisher.
  priv upstream_pulls : Array[UpstreamPull]
  /// Bounded list of downstream `SUBSCRIBE` requests waiting under `RENDEZVOUS_TIMEOUT` (§9.19.6)
  /// or asynchronous L2/L3 cascade pull setup.
  priv pending_rendezvous : Array[PendingRendezvous]
  published_prefixes : Array[@wire.TrackNamespace]
  published_tracks : Array[@wire.FullTrackName]
  /// Reusable hot-path scratch buffers avoiding per-wake / per-object allocations.
  priv deferred_bidi : Array[(UInt64, Bytes, Bool)]
  priv wt_deferred_bidi : Array[(UInt64, Bytes, Bool)]
  priv tx_scratch : Buffer
  mut goaway_sent : Bool
  mut closed : Bool
}

///|
pub fn ActivePeerConn::new(
  peer_id : @relay.PeerId,
  is_mesh~ : Bool = false,
  allowed_origins~ : Array[String] = [],
  require_origin~ : Bool = false,
) -> ActivePeerConn {
  {
    peer_id,
    is_mesh,
    allowed_origins,
    require_origin,
    peer_node_id: 0,
    peer_hop_count: b'\x00',
    is_wt: false,
    transport_bound: false,
    wt_session_id: None,
    wt: None,
    moqt: @session.MoqtSession::new(
      Server,
      transport=NativeQuic,
      max_data_streams=64,
      max_request_streams=32,
      implementation=b"lunacast/0.1.0",
    ),
    ctrl_sid: None,
    bidi_alloc: @driver.ServerBidiAlloc::new(initial_max_streams=64UL),
    out_uni: [],
    req_streams: [],
    upstream_pulls: [],
    pending_rendezvous: [],
    published_prefixes: [],
    published_tracks: [],
    deferred_bidi: [],
    wt_deferred_bidi: [],
    tx_scratch: Buffer(capacity=4096),
    goaway_sent: false,
    closed: false,
  }
}

///|
/// Return the server-initiated bidi stream ID if this peer currently has an in-flight upstream
/// `SUBSCRIBE` for `track_id` awaiting `SUBSCRIBE_OK`.
pub fn ActivePeerConn::find_inflight_pull(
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
  sess : @conn.Session[@socket.Addr],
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
  sess : @conn.Session[@socket.Addr],
) -> (UInt64, Int32) {
  let qsid = sess.open_uni()
  if self.is_wt && self.wt_session_id is Some(wt_sid) {
    let hdr = @webtransport_h3.encode_uni_stream_header(wt_sid)
    let hdr_len = hdr.length()
    sess.write(qsid, hdr, fin=false)
    return (qsid, hdr_len)
  }
  (qsid, 0)
}

///|
fn ActivePeerConn::open_app_bidi_stream(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
) -> UInt64? {
  guard self.bidi_alloc.try_open_bidi() is Some(qsid) else { return None }
  if self.is_wt && self.wt is Some(wt_srv) && self.wt_session_id is Some(wt_sid) {
    ignore(wt_srv.register_server_bidi_stream(wt_sid, qsid))
    let hdr = @webtransport_h3.encode_bidi_stream_header(wt_sid)
    sess.write(qsid, hdr, fin=false)
  }
  Some(qsid)
}

///|
fn ActivePeerConn::send_server_setup(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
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
  sess : @conn.Session[@socket.Addr],
  now_us : Int64,
) -> Unit {
  guard self.wt is Some(wt_srv) else { return }
  for act in wt_srv.take_actions() {
    match act {
      @webtransport_h3.WtAction::WriteStream(sid, data, fin) =>
        sess.write(sid, data, fin~)
      @webtransport_h3.WtAction::StopSending(sid, code) => sess.stop(sid, code)
      @webtransport_h3.WtAction::ResetStream(sid, code) => sess.reset(sid, code)
      @webtransport_h3.WtAction::ReleaseStream(sid) => sess.release(sid)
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
  sess : @conn.Session[@socket.Addr],
  now_us : Int64,
) -> Unit {
  for act in self.moqt.take_actions() {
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
      @session.ReleaseStream(sid) => sess.release(sid)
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
/// Reconcile `sess.buffered(quic_sid)` against `OutUniTrack.unacked_bytes` and pump ready objects
/// out of `RelayEngine::poll_peer_next` into `sess`!
pub fn ActivePeerConn::pump_media_out(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  relay : @relay.RelayEngine,
  now_ms : UInt64,
) -> Unit {
  if self.closed || self.moqt.state() != @session.Established {
    return
  }
  // 1. Feed back real QUIC send-buffer drain progress to `PeerPacer`!
  let mut idx = 0
  while idx < self.out_uni.length() {
    let slot = self.out_uni[idx]
    let cur_buf = sess.buffered(slot.quic_sid).to_int()
    if cur_buf < slot.unacked_bytes {
      let drained = slot.unacked_bytes - cur_buf
      slot.unacked_bytes = cur_buf
      relay.on_peer_stream_acked(self.peer_id, slot.pacer_sid, drained)
    }
    if slot.fin_written && slot.unacked_bytes == 0 {
      ignore(self.out_uni.remove(idx))
    } else {
      idx += 1
    }
  }

  // 2. Pull zero-alloc `PacerOp`s from `RelayEngine` and emit onto QUIC / WebTransport!
  let mut ops = 0
  while ops < 64 {
    match relay.poll_peer_next(self.peer_id, now_ms) {
      Idle => break
      SendDatagram(dg_view) => {
        ops += 1
        if self.is_wt {
          if self.wt_session_id is Some(wsid) {
            ignore(
              sess.send_datagram(
                @webtransport_h3.encode_datagram(wsid, dg_view),
              ),
            )
          }
        } else {
          ignore(sess.send_datagram(dg_view.to_owned()))
        }
      }
      ResetStream(stream_id=psid, code~) => {
        ops += 1
        let mut s_i = 0
        while s_i < self.out_uni.length() {
          if self.out_uni[s_i].pacer_sid == psid {
            let slot = self.out_uni.remove(s_i)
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
        if slot_idx < 0 {
          if self.out_uni.length() >= max_out_uni_per_conn {
            continue
          }
          let (qsid, hdr_bytes) = self.open_app_uni_stream(sess)
          self.out_uni.push({
            pacer_sid: psid,
            quic_sid: qsid,
            unacked_bytes: hdr_bytes,
            fin_written: false,
          })
          slot_idx = self.out_uni.length() - 1
        }
        let slot = self.out_uni[slot_idx]
        let total_w = prefix.length() + payload.length()
        if prefix.length() > 0 && payload.length() > 0 {
          self.tx_scratch.reset()
          self.tx_scratch.write_bytesview(prefix)
          self.tx_scratch.write_bytesview(payload)
          sess.write(slot.quic_sid, self.tx_scratch.to_bytes(), fin~)
        } else if prefix.length() > 0 {
          sess.write(slot.quic_sid, prefix.to_owned(), fin~)
        } else {
          sess.write(slot.quic_sid, payload.to_owned(), fin~)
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
          ignore(self.out_uni.remove(slot_idx))
        }
      }
    }
  }
}

///|
/// Issue MOQT `GOAWAY(new_session_uri)` AND (if WebTransport) `DRAIN_WEBTRANSPORT_SESSION` Capsule!
pub fn ActivePeerConn::send_graceful_drain(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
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
fn bytes_contains(haystack : BytesView, needle : BytesView) -> Bool {
  let n = needle.length()
  if n == 0 {
    return true
  }
  if haystack.length() < n {
    return false
  }
  let limit = haystack.length() - n
  for i = 0; i <= limit; i = i + 1 {
    let mut matched = true
    for j = 0; j < n; j = j + 1 {
      if haystack.unsafe_get(i + j) != needle.unsafe_get(j) {
        matched = false
        break
      }
    }
    if matched {
      return true
    }
  }
  false
}

///|
/// Check whether WebTransport `wt-available-protocols` header (if present) includes `"moqt-23"`.
fn wt_client_offers_moqt23(headers : ArrayView[@header.Header]) -> Bool {
  let mut saw_header = false
  for h in headers {
    if h.name == b"wt-available-protocols" {
      saw_header = true
      if bytes_contains(h.value[:], b"moqt-23"[:]) {
        return true
      }
    }
  }
  // If header omitted (legacy/interop client), accept by default and advertise `"moqt-23"`.
  !saw_header
}

///|
fn ActivePeerConn::remove_req_stream(
  self : ActivePeerConn,
  stream_id : UInt64,
) -> SubStreamKind? {
  let mut i = 0
  while i < self.req_streams.length() {
    let (sid, kind) = self.req_streams[i]
    if sid == stream_id {
      ignore(self.req_streams.remove(i))
      return Some(kind)
    }
    i += 1
  }
  None
}

///|
fn ActivePeerConn::find_req_stream(
  self : ActivePeerConn,
  stream_id : UInt64,
) -> SubStreamKind? {
  for entry in self.req_streams {
    if entry.0 == stream_id {
      return Some(entry.1)
    }
  }
  None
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
fn deliver_ns_notify_to_peer(
  note : @relay.NamespaceNotify,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
) -> Unit {
  match note {
    @relay.Announced(peer~, request_id~, suffix~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubNamespace(rid, _) && rid == request_id {
            ignore(
              target_conn.moqt.send_namespace_msg(
                entry.0,
                @wire.ControlMsg::Namespace(suffix~, params=[]),
              ),
            )
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      }
    @relay.Done(peer~, request_id~, suffix~) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        for entry in target_conn.req_streams {
          if entry.1 is SubNamespace(rid, _) && rid == request_id {
            ignore(
              target_conn.moqt.send_namespace_msg(
                entry.0,
                @wire.ControlMsg::NamespaceDone(suffix~),
              ),
            )
            target_conn.flush_moqt(target_sess, now_us)
            break
          }
        }
      }
  }
}

///|
/// Public helper routing `RelayEngine::DownstreamControl` (`PublishDone` & `InitiatePublish`)
/// to the target peer's `MoqtSession` and flushing QUIC output.
pub fn deliver_downstream_ctrl_to_peer(
  dc : @relay.DownstreamControl,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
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
      }
    @relay.InitiatePublish(
      peer~,
      subscribe_tracks_req_id~,
      sub_req_id~,
      track~,
      tx_alias~,
      largest~,
    ) =>
      if find_conn_by_peer(peer) is Some((target_conn, target_sess)) {
        if target_conn.req_streams.length() >= max_req_streams_per_conn {
          return
        }
        if target_conn.open_app_bidi_stream(target_sess) is Some(srv_bsid) {
          let params : Array[@wire.MessageParam] = [
            {
              ptype: @wire.param_subscribe_tracks_id,
              value: @wire.VarInt(subscribe_tracks_req_id),
            },
          ]
          if largest is Some((lg, lo)) {
            params.push({
              ptype: @wire.param_largest_object,
              value: @wire.Loc({ group: lg, object: lo, }),
            })
          }
          let pub_msg = @wire.ControlMsg::Publish(
            request_id=sub_req_id,
            track~,
            track_alias=tx_alias,
            params~,
            track_properties=[],
          )
          if target_conn.moqt.send_request(srv_bsid, pub_msg) {
            target_conn.req_streams.push((srv_bsid, SubSubscribe(sub_req_id)))
            target_conn.flush_moqt(target_sess, now_us)
          }
        }
      }
  }
}

///|
/// Fail a single in-flight `UpstreamPull` and notify all waiting downstream subscribers.
fn fail_upstream_pull(
  pull : UpstreamPull,
  error_code : UInt64,
  reason : Bytes,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
) -> Unit {
  for w in pull.waiters {
    let (w_peer, w_sid, w_req, _w_alias) = w
    ignore(relay.unsubscribe(w_peer, w_req))
    if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
      ignore(w_conn.remove_req_stream(w_sid))
      ignore(w_conn.moqt.respond_error(w_sid, error_code, reason~))
      w_conn.flush_moqt(w_sess, now_us)
    }
  }
}

///|
/// Fail all in-flight `UpstreamPull`s hosted on this peer (invoked when the upstream publisher disconnects).
pub fn ActivePeerConn::fail_all_upstream_pulls(
  self : ActivePeerConn,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
) -> Unit {
  while !self.upstream_pulls.is_empty() {
    let pull = self.upstream_pulls.remove(0)
    fail_upstream_pull(
      pull, @wire.req_err_internal_error, b"upstream publisher disconnected", relay,
      now_us, find_conn_by_peer,
    )
  }
}

///|
/// Expire any in-flight `UpstreamPull` whose publisher failed to reply within `upstream_pull_timeout_ms`.
pub fn ActivePeerConn::tick_upstream_pulls(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
) -> Unit {
  if self.upstream_pulls.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut i = 0
  let mut closed_any = false
  while i < self.upstream_pulls.length() {
    if now_ms >= self.upstream_pulls[i].deadline_ms {
      let pull = self.upstream_pulls.remove(i)
      ignore(self.moqt.finish_stream(pull.srv_bsid))
      closed_any = true
      fail_upstream_pull(
        pull, @wire.req_err_timeout, b"upstream subscribe timed out", relay, now_us,
        find_conn_by_peer,
      )
    } else {
      i += 1
    }
  }
  if closed_any {
    self.flush_moqt(sess, now_us)
  }
}

///|
/// Shared subscription execution kernel used by both `RequestReceived(Subscribe)` and
/// `tick_rendezvous`, enforcing `draft-23` §7.5 (never send premature `SUBSCRIBE_OK` while
/// an upstream pull is in-flight or failed to open).
fn ActivePeerConn::execute_subscribe_once(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  relay : @relay.RelayEngine,
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  allow_rendezvous_hold : Bool,
  now_us : Int64,
  on_local_sub_miss : (@wire.FullTrackName) -> Bool,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
  find_inflight_pull_by_track : (@relay.TrackId) -> (ActivePeerConn, UInt64)?,
) -> Bool {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut triggered_cascade = false
  if relay.find_track(track) is None {
    triggered_cascade = on_local_sub_miss(track)
  }

  let mut last_opened_pull : (ActivePeerConn, UInt64)? = None
  let mut upstream_open_failed = false
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    match uact {
      @relay.SubscribeUpstream(peer=up_peer, track_id=tid, track=utr, filter~) =>
        match find_conn_by_peer(up_peer) {
          Some((up_conn, up_sess)) => {
            if up_conn.find_inflight_pull(tid) is Some(existing_bsid) {
              last_opened_pull = Some((up_conn, existing_bsid))
              return
            }
            if up_conn.upstream_pulls.length() >= max_upstream_pulls_per_conn {
              upstream_open_failed = true
              return
            }
            match up_conn.open_app_bidi_stream(up_sess) {
              Some(srv_bsid) => {
                let req_id = up_conn.moqt.next_request_id()
                let up_params : Array[@wire.MessageParam] = [
                  {
                    ptype: @wire.param_location_filter,
                    value: @wire.LocFilter(filter),
                  },
                ]
                if up_conn.moqt.send_request(
                    srv_bsid,
                    @wire.ControlMsg::Subscribe(
                      request_id=req_id,
                      track=utr,
                      params=up_params,
                    ),
                  ) {
                  up_conn.upstream_pulls.push({
                    srv_bsid,
                    track_id: tid,
                    track: utr,
                    deadline_ms: now_ms + upstream_pull_timeout_ms,
                    waiters: [],
                  })
                  last_opened_pull = Some((up_conn, srv_bsid))
                  up_conn.flush_moqt(up_sess, now_us)
                } else {
                  upstream_open_failed = true
                }
              }
              None => upstream_open_failed = true
            }
          }
          None => upstream_open_failed = true
        }
      @relay.UnsubscribeUpstream(peer=up_peer, track_id=tid, ..) =>
        if find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) {
          let mut i = 0
          while i < up_conn.upstream_pulls.length() {
            if up_conn.upstream_pulls[i].track_id == tid {
              let pull = up_conn.upstream_pulls.remove(i)
              ignore(up_conn.moqt.finish_stream(pull.srv_bsid))
              up_conn.flush_moqt(up_sess, now_us)
              break
            }
            i += 1
          }
        }
    }
  }

  match
    relay.subscribe(
      self.peer_id,
      request_id,
      track,
      params~,
      now_ms~,
      on_upstream=handle_upstream,
    ) {
    @relay.Ok(track_id=tid, tx_alias~, largest~, ..) => {
      if upstream_open_failed {
        ignore(relay.unsubscribe(self.peer_id, request_id))
        ignore(
          self.moqt.respond_error(
            stream_id,
            @wire.req_err_internal_error,
            reason=b"failed opening upstream subscribe stream",
          ),
        )
        return true
      }
      if self.req_streams.length() >= max_req_streams_per_conn {
        ignore(relay.unsubscribe(self.peer_id, request_id))
        ignore(
          self.moqt.respond_error(
            stream_id,
            @wire.req_err_excessive_load,
            reason=b"request stream limit reached",
          ),
        )
        return true
      }
      self.req_streams.push((stream_id, SubSubscribe(request_id)))

      // Check BOTH newly opened pull AND any existing in-flight pull for `tid` (prevents 2nd..Nth
      // concurrent subscribers from receiving a premature `SUBSCRIBE_OK` before upstream replies!).
      let inflight_opt = match last_opened_pull {
        Some(p) => Some(p)
        None =>
          if !relay.is_publisher_bound(track) {
            find_inflight_pull_by_track(tid)
          } else {
            None
          }
      }
      if inflight_opt is Some((up_conn, srv_bsid)) {
        for pull in up_conn.upstream_pulls {
          if pull.srv_bsid == srv_bsid {
            pull.waiters.push((self.peer_id, stream_id, request_id, tx_alias))
            break
          }
        }
      } else {
        let ok_params : Array[@wire.MessageParam] = []
        if largest is Some((lg, lo)) {
          ok_params.push({
            ptype: @wire.param_largest_object,
            value: @wire.Loc({ group: lg, object: lo, }),
          })
        }
        ignore(
          self.moqt.respond_subscribe_ok(stream_id, tx_alias, params=ok_params),
        )
      }
      true
    }
    @relay.Rejected(code~, reason~) => {
      if code == @wire.req_err_does_not_exist && allow_rendezvous_hold {
        let mut rv_ms = 0UL
        for p in params {
          if p.ptype == @wire.param_rendezvous_timeout &&
            p.value is @wire.VarInt(v) {
            rv_ms = v
          }
        }
        let hold_ms = if rv_ms > 0UL {
          if rv_ms > 30_000UL {
            30_000UL
          } else {
            rv_ms
          }
        } else if triggered_cascade {
          // Wait briefly for asynchronous L2/L3 cascade pull to register upstream publisher
          // instead of fabricating a premature `SUBSCRIBE_OK` before upstream confirmation.
          5_000UL
        } else {
          0UL
        }
        if hold_ms > 0UL {
          if self.pending_rendezvous.length() >= max_rendezvous_per_conn {
            ignore(
              self.moqt.respond_error(
                stream_id,
                @wire.req_err_excessive_load,
                reason=b"rendezvous queue full",
              ),
            )
          } else {
            self.pending_rendezvous.push({
              stream_id,
              request_id,
              track,
              params,
              deadline_ms: now_ms + hold_ms,
              is_cascade_wait: triggered_cascade && rv_ms == 0UL,
            })
          }
          return false
        }
      }
      let rb = @cluster.string_to_utf8_bytes(reason)
      ignore(self.moqt.respond_error(stream_id, code, reason=rb))
      true
    }
    @relay.ProtocolError(code~, ..) => {
      sess.close(code, b"", now_us, application=true)
      self.closed = true
      true
    }
  }
}

///|
/// Process incoming QUIC stream/datagram events on `sess` and dispatch MOQT control/media into
/// `relay`, invoking callbacks when tracks/namespaces are published/unpublished locally or missed
/// locally (so L2 Loopback TCP and L3 mTLS Mesh hooks can pull seamlessly).
pub fn ActivePeerConn::on_quic_session_wake(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  local_node : UInt16,
  relay : @relay.RelayEngine,
  now_us : Int64,
  on_local_track_published~ : (@wire.FullTrackName) -> Unit = _ => (),
  on_local_track_unpublished~ : (@wire.FullTrackName) -> Unit = _ => (),
  on_local_ns_published~ : (@wire.TrackNamespace) -> Unit = _ => (),
  on_local_ns_unpublished~ : (@wire.TrackNamespace) -> Unit = _ => (),
  on_local_sub_miss~ : (@wire.FullTrackName) -> Bool = _ => false,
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
  find_conn_by_peer~ : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )? = _ => None,
  find_inflight_pull_by_track~ : (@relay.TrackId) -> (ActivePeerConn, UInt64)? = _ => {
    None
  },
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
      let wt_srv = @webtransport_h3.H3WebTransportServer::new(
        max_sessions=1UL,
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
        max_data_streams=64,
        max_request_streams=32,
        implementation=b"lunacast/0.1.0",
      )
    } else if alpn_str == "moqt-23" {
      self.is_wt = false
      self.send_server_setup(sess, local_node)
    } else {
      sess.close(0x0178UL, b"", now_us)
      self.closed = true
      return
    }
  }

  let ingest_chunk = fn(ch : @wire.ObjectChunk) -> Unit {
    ignore(
      relay.on_object_chunk(
        self.peer_id,
        ch,
        now_ms,
        on_ingested=on_object_ingested,
      ),
    )
  }

  let on_sg_hdr = fn(hdr : @wire.SubgroupHeader) -> Unit {
    relay.on_subgroup_header(self.peer_id, hdr)
  }

  // 2. Drain QUIC events -> feed unidirectional streams (`SETUP`!) BEFORE bidirectional streams.
  self.deferred_bidi.clear()
  for qev in sess.take_events() {
    match qev {
      @conn.Event::Connected => ()
      @conn.Event::Readable(sid) => {
        let data = sess.read(sid)
        let fin = sess.finished(sid)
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
      @conn.Event::Reset(sid, code) =>
        if self.is_wt {
          if self.wt is Some(wt_srv) {
            wt_srv.on_stream_reset(sid, code)
          }
        } else {
          self.moqt.on_stream_reset(sid)
        }
      @conn.Event::Stopped(sid, _code) =>
        if !self.is_wt {
          self.moqt.on_stop_sending(sid)
        } else if self.wt_session_id is Some(wsid) &&
          sid != wsid &&
          sid != 2UL &&
          sid != 6UL &&
          sid != 10UL {
          self.moqt.on_stop_sending(sid)
        }
      @conn.Event::Datagram =>
        for dg in sess.take_datagrams() {
          if self.is_wt {
            if self.wt is Some(wt_srv) {
              wt_srv.on_datagram(dg)
            }
          } else {
            self.moqt.on_datagram(dg[:], ingest_chunk)
          }
        }
      @conn.Event::Closed(_) => self.closed = true
    }
  }
  for item in self.deferred_bidi {
    let (bsid, bdata, bfin) = item
    self.moqt.on_bidi_stream_data(bsid, bdata[:], bfin)
  }

  // 3. If WebTransport, pump `WtEvent`s into `MoqtSession` (uni streams before bidi streams).
  if self.is_wt && self.wt is Some(wt_srv) {
    self.wt_deferred_bidi.clear()
    for wev in wt_srv.take_events() {
      match wev {
        @webtransport_h3.WtEvent::SessionRequest(req) =>
          if !wt_client_offers_moqt23(req.headers[:]) {
            ignore(wt_srv.reject_session(req.session_id, status="406"))
            self.flush_wt(sess, now_us)
          } else {
            // RFC 8941 String structured header (`draft-ietf-webtrans-http3-17` §3.3).
            let extra : Array[@header.Header] = [
              @header.Header::of("wt-protocol", "\"moqt-23\""),
            ]
            if wt_srv.accept_session(req.session_id, extra_headers=extra) {
              self.wt_session_id = Some(req.session_id)
              self.flush_wt(sess, now_us)
              self.send_server_setup(sess, local_node)
            }
          }
        @webtransport_h3.WtEvent::ClientUniData(_wsid, sid, view, fin) =>
          self.moqt.on_uni_stream_data(
            sid,
            view,
            fin,
            ingest_chunk,
            on_subgroup_header=on_sg_hdr,
          )
        @webtransport_h3.WtEvent::ClientBidiData(_wsid, sid, view, fin) =>
          self.wt_deferred_bidi.push((sid, view.to_owned(), fin))
        @webtransport_h3.WtEvent::ServerBidiData(_wsid, sid, view, fin) =>
          self.wt_deferred_bidi.push((sid, view.to_owned(), fin))
        @webtransport_h3.WtEvent::StreamReset(_wsid, sid, _code) =>
          self.moqt.on_stream_reset(sid)
        @webtransport_h3.WtEvent::Datagram(_wsid, view) =>
          self.moqt.on_datagram(view, ingest_chunk)
        @webtransport_h3.WtEvent::SessionClosed(_, _, _) => self.closed = true
        _ => ()
      }
    }
    for item in self.wt_deferred_bidi {
      let (bsid, bdata, bfin) = item
      self.moqt.on_bidi_stream_data(bsid, bdata[:], bfin)
    }
    self.flush_wt(sess, now_us)
  }

  let deliver_ns_notify = fn(note : @relay.NamespaceNotify) -> Unit {
    deliver_ns_notify_to_peer(note, now_us, find_conn_by_peer)
  }
  let deliver_downstream_ctrl = fn(dc : @relay.DownstreamControl) -> Unit {
    deliver_downstream_ctrl_to_peer(dc, now_us, find_conn_by_peer)
  }
  let handle_unsub_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    if uact is @relay.UnsubscribeUpstream(peer=up_peer, track_id=tid, ..) &&
      find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) {
      let mut i = 0
      while i < up_conn.upstream_pulls.length() {
        if up_conn.upstream_pulls[i].track_id == tid {
          let pull = up_conn.upstream_pulls.remove(i)
          ignore(up_conn.moqt.finish_stream(pull.srv_bsid))
          up_conn.flush_moqt(up_sess, now_us)
          break
        }
        i += 1
      }
    }
  }

  // 4. Process `MoqtSession` control & lifecycle events!
  for mev in self.moqt.take_events() {
    match mev {
      @session.SetupComplete(peer_opts) =>
        if self.is_mesh {
          match @cascade.parse_mesh_setup_options(peer_opts[:]) {
            Some((pnid, phop)) =>
              if @cluster.can_accept_cascade_route(local_node, pnid, phop) {
                self.peer_node_id = pnid
                self.peer_hop_count = phop
              } else {
                sess.close(
                  @wire.err_protocol_violation,
                  b"",
                  now_us,
                  application=true,
                )
                self.closed = true
                return
              }
            None => {
              sess.close(
                @wire.err_protocol_violation,
                b"",
                now_us,
                application=true,
              )
              self.closed = true
              return
            }
          }
        }
      @session.SubgroupHeaderReceived(..) => ()
      @session.RequestReceived(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::Publish(
            request_id=_,
            track~,
            track_alias~,
            params=_,
            ..
          ) =>
            if self.req_streams.length() >= max_req_streams_per_conn ||
              self.published_tracks.length() >= max_published_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"track limit reached",
                ),
              )
            } else {
              match
                relay.register_publisher(
                  self.peer_id,
                  track,
                  track_alias,
                  now_ms~,
                  on_downstream=deliver_downstream_ctrl,
                ) {
                Some(_) => {
                  self.published_tracks.push(track)
                  self.req_streams.push(
                    (stream_id, PubTrack(track, track_alias)),
                  )
                  ignore(self.moqt.respond_ok(stream_id))
                  on_local_track_published(track)
                }
                None =>
                  ignore(
                    self.moqt.respond_error(
                      stream_id,
                      @wire.req_err_excessive_load,
                      reason=b"track limit reached",
                    ),
                  )
              }
            }
          @wire.ControlMsg::PublishNamespace(request_id=_, prefix~, ..) =>
            if self.req_streams.length() >= max_req_streams_per_conn ||
              self.published_prefixes.length() >= max_published_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"namespace limit reached",
                ),
              )
            } else if relay.publish_namespace(
                self.peer_id,
                prefix,
                deliver_ns_notify,
              ) {
              self.published_prefixes.push(prefix)
              self.req_streams.push((stream_id, PubNamespace(prefix)))
              ignore(self.moqt.respond_ok(stream_id))
              on_local_ns_published(prefix)
            } else {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_does_not_exist,
                  reason=b"invalid or full namespace",
                ),
              )
            }
          @wire.ControlMsg::Subscribe(request_id~, track~, params~) => {
            ignore(
              self.execute_subscribe_once(
                sess, relay, stream_id, request_id, track, params, true, now_us,
                on_local_sub_miss, find_conn_by_peer, find_inflight_pull_by_track,
              ),
            )
            if self.closed {
              return
            }
          }
          @wire.ControlMsg::Fetch(request_id~, track~, params~) => {
            let mut filter : @wire.LocationFilter = {
              filter_type: @wire.loc_filter_none,
              start_group: 0UL,
              start_object: 0UL,
              end_group_delta: 0UL,
              end_object: 0UL,
            }
            let mut desc = false
            for p in params {
              if p.ptype == @wire.param_location_filter &&
                p.value is @wire.LocFilter(lf) {
                filter = lf
              } else if p.ptype == @wire.param_group_order &&
                p.value is @wire.U8(b'\x02') {
                desc = true
              }
            }
            let fbuf = Buffer(capacity=1024)
            match
              relay.handle_fetch(
                self.peer_id,
                request_id,
                track,
                filter,
                descending=desc,
                fbuf,
              ) {
              @relay.ServedFromCache(..) => {
                ignore(self.moqt.respond_ok(stream_id, fin=true))
                let (fsid, _) = self.open_app_uni_stream(sess)
                sess.write(fsid, fbuf.to_bytes(), fin=true)
              }
              @relay.CacheMiss(..) =>
                ignore(
                  self.moqt.respond_error(
                    stream_id,
                    @wire.req_err_invalid_range,
                    reason=b"empty cache",
                  ),
                )
              @relay.Error(code~, reason~) => {
                let rb = @cluster.string_to_utf8_bytes(reason)
                ignore(self.moqt.respond_error(stream_id, code, reason=rb))
              }
            }
          }
          @wire.ControlMsg::TrackStatus(track~, ..) =>
            match relay.find_track(track) {
              Some(_) => ignore(self.moqt.respond_ok(stream_id, fin=true))
              None =>
                ignore(
                  self.moqt.respond_error(
                    stream_id,
                    @wire.req_err_does_not_exist,
                    reason=b"track not found",
                  ),
                )
            }
          @wire.ControlMsg::SubscribeNamespace(request_id~, prefix~, ..) =>
            if self.req_streams.length() >= max_req_streams_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"request stream limit reached",
                ),
              )
            } else if relay.subscribe_namespace(
                self.peer_id,
                request_id,
                prefix,
                deliver_ns_notify,
              ) {
              self.req_streams.push(
                (stream_id, SubNamespace(request_id, prefix)),
              )
              ignore(self.moqt.respond_ok(stream_id))
            } else {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_does_not_exist,
                  reason=b"namespace rejected",
                ),
              )
            }
          @wire.ControlMsg::SubscribeTracks(request_id~, prefix~, params~) =>
            if self.req_streams.length() >= max_req_streams_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"request stream limit reached",
                ),
              )
            } else {
              match
                relay.subscribe_tracks(
                  self.peer_id,
                  request_id,
                  prefix,
                  params~,
                  now_ms~,
                  on_downstream=deliver_downstream_ctrl,
                ) {
                @relay.Ok(..) => {
                  self.req_streams.push((stream_id, SubTracks(request_id)))
                  ignore(self.moqt.respond_ok(stream_id))
                }
                @relay.Rejected(code~, ..) =>
                  ignore(self.moqt.respond_error(stream_id, code))
                @relay.ProtocolError(code~, ..) => {
                  sess.close(code, b"", now_us, application=true)
                  self.closed = true
                  return
                }
              }
            }
          _ => ()
        }
      @session.RequestUpdateReceived(stream_id~, params~, ..) =>
        match self.find_req_stream(stream_id) {
          Some(SubSubscribe(orig_req_id)) =>
            if relay.update_subscription(
                self.peer_id,
                orig_req_id,
                params,
                on_upstream=handle_unsub_upstream,
              ) {
              ignore(self.moqt.respond_ok(stream_id))
            } else {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_invalid_filter,
                  reason=b"invalid subscription update",
                ),
              )
            }
          Some(_) =>
            ignore(
              self.moqt.respond_error(
                stream_id,
                @wire.req_err_not_supported,
                reason=b"update not supported for this request type",
              ),
            )
          None =>
            ignore(
              self.moqt.respond_error(
                stream_id,
                @wire.req_err_does_not_exist,
                reason=b"unknown request stream",
              ),
            )
        }
      @session.StreamMessage(stream_id~, msg~) =>
        if msg is @wire.ControlMsg::PublishDone(status_code~, reason~, ..) {
          if self.remove_req_stream(stream_id)
            is Some(PubTrack(track, track_alias)) {
            relay.unregister_publisher(
              self.peer_id,
              track_alias,
              status_code~,
              reason~,
              on_downstream=deliver_downstream_ctrl,
            )
            self.remove_published_track(track)
            on_local_track_unpublished(track)
          }
        }
      @session.ResponseReceived(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::SubscribeOk(
            track_alias~,
            params=up_params,
            track_properties~,
          ) => {
            let mut k = 0
            while k < self.upstream_pulls.length() {
              if self.upstream_pulls[k].srv_bsid == stream_id {
                let pull = self.upstream_pulls.remove(k)
                ignore(
                  relay.register_publisher(
                    self.peer_id,
                    pull.track,
                    track_alias,
                    now_ms~,
                  ),
                )
                let ok_params : Array[@wire.MessageParam] = []
                for p in up_params {
                  if p.ptype == @wire.param_largest_object {
                    if p.value is @wire.Loc(loc) {
                      relay.record_upstream_largest(
                        pull.track_id,
                        loc.group,
                        loc.object,
                      )
                    }
                    ok_params.push(p)
                  } else if p.ptype == @wire.param_expires {
                    ok_params.push(p)
                  }
                }
                for w in pull.waiters {
                  let (w_peer, w_sid, _w_req, w_alias) = w
                  if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
                    ignore(
                      w_conn.moqt.respond_subscribe_ok(
                        w_sid,
                        w_alias,
                        params=ok_params,
                        track_properties~,
                      ),
                    )
                    w_conn.flush_moqt(w_sess, now_us)
                  }
                }
                break
              }
              k += 1
            }
          }
          @wire.ControlMsg::RequestError(error_code~, reason~, ..) => {
            let mut k = 0
            while k < self.upstream_pulls.length() {
              if self.upstream_pulls[k].srv_bsid == stream_id {
                let pull = self.upstream_pulls.remove(k)
                fail_upstream_pull(
                  pull, error_code, reason, relay, now_us, find_conn_by_peer,
                )
                break
              }
              k += 1
            }
          }
          _ => ()
        }
      @session.RequestClosed(stream_id~, ..) => {
        let mut rvi = 0
        while rvi < self.pending_rendezvous.length() {
          if self.pending_rendezvous[rvi].stream_id == stream_id {
            ignore(self.pending_rendezvous.remove(rvi))
            break
          }
          rvi += 1
        }
        // Check if an in-flight upstream pull stream closed unexpectedly.
        let mut ui = 0
        while ui < self.upstream_pulls.length() {
          if self.upstream_pulls[ui].srv_bsid == stream_id {
            let pull = self.upstream_pulls.remove(ui)
            fail_upstream_pull(
              pull, @wire.req_err_internal_error, b"upstream subscribe stream closed",
              relay, now_us, find_conn_by_peer,
            )
            break
          }
          ui += 1
        }
        // Dispatch exact cleanup by `SubStreamKind`!
        match self.remove_req_stream(stream_id) {
          Some(SubSubscribe(orig_req_id)) =>
            ignore(
              relay.unsubscribe(
                self.peer_id,
                orig_req_id,
                on_upstream=handle_unsub_upstream,
              ),
            )
          Some(SubTracks(orig_req_id)) =>
            ignore(relay.unsubscribe_tracks(self.peer_id, orig_req_id))
          Some(SubNamespace(orig_req_id, prefix)) =>
            ignore(
              relay.unsubscribe_namespace(self.peer_id, orig_req_id, prefix),
            )
          Some(PubTrack(track, track_alias)) => {
            relay.unregister_publisher(
              self.peer_id,
              track_alias,
              on_downstream=deliver_downstream_ctrl,
            )
            self.remove_published_track(track)
            on_local_track_unpublished(track)
          }
          Some(PubNamespace(prefix)) => {
            ignore(
              relay.unpublish_namespace(self.peer_id, prefix, deliver_ns_notify),
            )
            self.remove_published_prefix(prefix)
            on_local_ns_unpublished(prefix)
          }
          None => ()
        }
      }
      @session.SubgroupFinished(
        track_alias~,
        group_id~,
        subgroup_id~,
        end_of_group~,
        ..
      ) => {
        relay.on_subgroup_finished(
          self.peer_id,
          track_alias,
          group_id,
          end_of_group,
          subgroup_id~,
          now_ms~,
        )
        if self.moqt.rx_track_for_alias(track_alias) is Some(tr_name) {
          on_subgroup_finished(tr_name, group_id, subgroup_id, end_of_group)
        }
      }
      _ => ()
    }
  }

  self.flush_moqt(sess, now_us)
  self.pump_media_out(sess, relay, now_ms)
}

///|
/// Check held `RENDEZVOUS_TIMEOUT` / cascade-wait subscriptions (§9.19.6): immediately bind any
/// subscription whose publisher has arrived, or reply `REQUEST_ERROR(TIMEOUT = 0x2)` once
/// `deadline_ms` elapses!
pub fn ActivePeerConn::tick_rendezvous(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  relay : @relay.RelayEngine,
  now_us : Int64,
  on_local_sub_miss~ : (@wire.FullTrackName) -> Bool = _ => false,
  find_conn_by_peer~ : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )? = _ => None,
  find_inflight_pull_by_track~ : (@relay.TrackId) -> (ActivePeerConn, UInt64)? = _ => {
    None
  },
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
    if relay.find_track(rv.track) is Some(_) {
      ignore(self.pending_rendezvous.remove(idx))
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
        ),
      )
      changed = true
      if self.closed {
        return
      }
    } else if now_ms >= rv.deadline_ms {
      ignore(self.pending_rendezvous.remove(idx))
      let err_code = if rv.is_cascade_wait {
        @wire.req_err_does_not_exist
      } else {
        @wire.req_err_timeout
      }
      let reason = if rv.is_cascade_wait {
        b"upstream cascade track unavailable"
      } else {
        b"rendezvous timeout"
      }
      ignore(self.moqt.respond_error(rv.stream_id, err_code, reason~))
      changed = true
    } else {
      // If a PublishNamespace publisher appeared locally, retry once.
      ignore(on_local_sub_miss(rv.track))
      if relay.find_track(rv.track) is Some(_) {
        continue
      }
      idx += 1
    }
  }
  if changed {
    self.flush_moqt(sess, now_us)
  }
}

///|
/// Immediately reject any cascade-wait `PendingRendezvous` for `track` when an L3 upstream node
/// explicitly replies `REQUEST_ERROR`.
pub fn ActivePeerConn::fail_cascade_wait(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  track : @wire.FullTrackName,
  error_code : UInt64,
  reason : Bytes,
  now_us : Int64,
) -> Unit {
  if self.closed || self.pending_rendezvous.is_empty() {
    return
  }
  let mut changed = false
  let mut i = 0
  while i < self.pending_rendezvous.length() {
    let rv = self.pending_rendezvous[i]
    if rv.track == track && rv.is_cascade_wait {
      ignore(self.pending_rendezvous.remove(i))
      ignore(self.moqt.respond_error(rv.stream_id, error_code, reason~))
      changed = true
    } else {
      i += 1
    }
  }
  if changed {
    self.flush_moqt(sess, now_us)
  }
}
