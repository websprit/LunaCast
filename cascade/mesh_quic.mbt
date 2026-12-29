///|
/// Level 3 Inter-Node Cascade over Raw QUIC + Mutual TLS 1.3 (`Ask::Required`, `ChaCha20-Poly1305`
/// prioritized, ALPN `"moqt-23"`):
/// - Enforces strict bidirectional certificate verification (`@driver.build_mtls_server` &
///   `@driver.build_mtls_client`) so unauthorized nodes fail closed during the TLS 1.3 handshake.
/// - Deduplicates cross-node `SUBSCRIBE` pulls per track (`MeshPullTable`: $N$ local viewers or
///   workers share 1 inter-node QUIC stream).
/// - Carries custom MOQT Setup Options (`opt_cascade_node_id = 0x100`, `opt_cascade_hop_count = 0x102`)
///   to enforce `OriginNodeId != local_node` and `HopLimit` loop prevention (§4.1.4).

///|
/// Private even-numbered MOQT Setup Option keys carrying inter-node origin & hop count (`vi64`).
pub let setup_opt_origin_node : UInt64 = 0x100UL

///|
pub let setup_opt_hop_count : UInt64 = 0x102UL

///|
pub fn build_mesh_setup_options(
  node_id : UInt16,
  hop_count : Byte,
) -> Array[@wire.KeyValuePair] {
  [
    @wire.IntPair(setup_opt_origin_node, node_id.to_uint64()),
    @wire.IntPair(setup_opt_hop_count, hop_count.to_uint64()),
  ]
}

///|
pub fn parse_mesh_setup_options(
  opts : ArrayView[@wire.KeyValuePair],
) -> (UInt16, Byte)? {
  let mut node_opt : UInt16? = None
  let mut hop : Byte = b'\x00'
  for i = 0; i < opts.length(); i = i + 1 {
    if opts[i] is @wire.IntPair(k, v) {
      if k == setup_opt_origin_node && v > 0UL && v <= 65_535UL {
        node_opt = Some(v.to_uint16())
      } else if k == setup_opt_hop_count {
        hop = if v > 255UL { b'\xFF' } else { v.to_byte() }
      }
    }
  }
  match node_opt {
    Some(nid) => Some((nid, hop))
    None => None
  }
}

///|
/// Deduplicates inter-node `SUBSCRIBE` requests per `(origin_node, track)` on the rendezvous worker.
struct MeshPullTable {
  entries : Array[(UInt16, @wire.FullTrackName, UInt64, Int32)]
  max_entries : Int32
}

///|
pub fn MeshPullTable::new(max_entries~ : Int32 = 4096) -> MeshPullTable {
  { entries: [], max_entries: if max_entries < 1 { 1 } else { max_entries }, }
}

///|
pub fn MeshPullTable::acquire(
  self : MeshPullTable,
  origin_node : UInt16,
  track : @wire.FullTrackName,
  alloc_req_id : () -> UInt64,
) -> (UInt64, Bool)? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (onid, tr, req_id, refs) = self.entries[i]
    if onid == origin_node && tr == track {
      self.entries[i] = (onid, tr, req_id, refs + 1)
      return Some((req_id, false))
    }
  }
  if self.entries.length() >= self.max_entries {
    return None
  }
  let req_id = alloc_req_id()
  self.entries.push((origin_node, track, req_id, 1))
  Some((req_id, true))
}

///|
pub fn MeshPullTable::release(
  self : MeshPullTable,
  origin_node : UInt16,
  track : @wire.FullTrackName,
) -> UInt64? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (onid, tr, req_id, refs) = self.entries[i]
    if onid == origin_node && tr == track {
      if refs <= 1 {
        ignore(self.entries.remove(i))
        return Some(req_id)
      } else {
        self.entries[i] = (onid, tr, req_id, refs - 1)
        return None
      }
    }
  }
  None
}

///|
/// Unconditionally drop a pull entry (used on upstream `REQUEST_ERROR`, `PUBLISH_DONE`, or close).
pub fn MeshPullTable::force_remove(
  self : MeshPullTable,
  origin_node : UInt16,
  track : @wire.FullTrackName,
) -> UInt64? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (onid, tr, req_id, _) = self.entries[i]
    if onid == origin_node && tr == track {
      ignore(self.entries.remove(i))
      return Some(req_id)
    }
  }
  None
}

///|
pub fn MeshPullTable::length(self : MeshPullTable) -> Int32 {
  self.entries.length()
}

// ---------------------------------------------------------------------------
// Outbound Raw QUIC mTLS Cascade Client (`MeshQuicClient`)
// ---------------------------------------------------------------------------

///|
priv struct ActiveMeshSub {
  stream_id : UInt64
  origin_node : UInt16
  track : @wire.FullTrackName
  track_alias : UInt64
}

///|
pub struct MeshQuicClient {
  priv local_node : UInt16
  priv remote_addr : @socket.Addr
  quic_cli : @conn.Client
  /// Drive receive and timer processing through this shared idle clock.
  activity : @driver.ClientActivity
  priv moqt : @session.MoqtSession
  priv pull_table : MeshPullTable
  /// Maps `(request_stream_id, origin_node, FullTrackName)` while awaiting `SUBSCRIBE_OK`.
  priv pending_subs : Array[(UInt64, UInt16, @wire.FullTrackName)]
  /// Active established upstream subscriptions keyed by `stream_id`.
  priv active_subs : Array[ActiveMeshSub]
  priv mut next_bidi_sid : UInt64
  priv mut ctrl_sid : UInt64?
  priv mut setup_sent : Bool
  priv mut peer_node_id : UInt16
  priv local_hop_count : Byte
  priv mut last_keepalive_ms : UInt64
  priv mut established : Bool
  priv mut closed : Bool
}

///|
pub fn MeshQuicClient::connect(
  local_node~ : UInt16,
  hop_count~ : Byte = b'\x00',
  remote_endpoint~ : String,
  local_cert~ : @driver.ServerCert,
  trusted_peer_certs~ : ArrayView[Bytes],
  server_name~ : String = "localhost",
) -> MeshQuicClient raise {
  let remote_addr = @socket.Addr::parse(remote_endpoint[:])
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    idle_timeout: 60_000_000L,
    max_datagram: 1280L,
    max_frame: 1180UL,
    max_ack_delay: 10_000L,
    initial_max_data: 2_097_152UL,
    initial_max_stream_data: 524_288UL,
    streams_bidi: 128UL,
    streams_uni: 256UL,
    max_datagram_frame_size: 1200UL,
  }
  let scid = @driver.crypto_rand(8)
  let dcid = @driver.crypto_rand(8)
  let params = @conn.Limits::new(
    idle_timeout=60_000UL,
    data=quic_cfg.initial_max_data,
    stream_data_bidi_local=quic_cfg.initial_max_stream_data,
    stream_data_bidi_remote=quic_cfg.initial_max_stream_data,
    stream_data_uni=quic_cfg.initial_max_stream_data,
    streams_bidi=quic_cfg.streams_bidi,
    streams_uni=quic_cfg.streams_uni,
    datagram_frame=quic_cfg.max_datagram_frame_size,
  ).params()
  params.push({ kind: @conn.Kind::InitialScid, value: scid, })
  let tls_cli = @driver.build_mtls_client(local_cert, trusted_peer_certs, alpn=[
    "moqt-23",
  ])
  let quic_cli = @conn.Client::new(
    tls_cli,
    server_name,
    @conn.encode(params[:]),
    @driver.system_rand,
    dcid,
    scid,
    @async.now() / 1000L,
    cfg=quic_cfg,
  )
  let moqt = @session.MoqtSession::new(
    Client,
    transport=NativeQuic,
    max_data_streams=128,
    max_request_streams=64,
    implementation=b"lunacast-mesh/0.2.15",
  )
  let cli : MeshQuicClient = {
    local_node,
    remote_addr,
    quic_cli,
    activity: @driver.ClientActivity::new(quic_cli),
    moqt,
    pull_table: MeshPullTable::new(),
    pending_subs: [],
    active_subs: [],
    next_bidi_sid: 0UL,
    ctrl_sid: None,
    setup_sent: false,
    peer_node_id: 0,
    local_hop_count: hop_count,
    last_keepalive_ms: 0UL,
    established: false,
    closed: false,
  }
  cli
}

///|
pub fn MeshQuicClient::is_established(self : MeshQuicClient) -> Bool {
  self.established && !self.closed
}

///|
pub fn MeshQuicClient::is_closed(self : MeshQuicClient) -> Bool {
  self.closed
}

///|
pub fn MeshQuicClient::peer_node_id(self : MeshQuicClient) -> UInt16 {
  self.peer_node_id
}

///|
pub fn MeshQuicClient::remote_addr(self : MeshQuicClient) -> @socket.Addr {
  self.remote_addr
}

///|
fn MeshQuicClient::flush_moqt_actions(
  self : MeshQuicClient,
  now_us : Int64,
) -> Unit {
  guard self.moqt.take_actions_if_any() is Some(actions) else { return }
  for act in actions {
    match act {
      @session.WriteControl(bytes) => {
        let sid = match self.ctrl_sid {
          Some(s) => s
          None => {
            let s = self.quic_cli.open_uni()
            self.ctrl_sid = Some(s)
            s
          }
        }
        self.quic_cli.write(sid, bytes, fin=false)
      }
      @session.WriteStream(sid, bytes, fin) =>
        self.quic_cli.write(sid, bytes, fin~)
      @session.ResetStream(sid, code) => self.quic_cli.sender.abandon(sid, code)
      @session.StopSending(sid, code) =>
        self.quic_cli.sender.queue_control(StopSending(id=sid, error_code=code))
      @session.ReleaseStream(sid) =>
        @driver.release_client_stream(self.quic_cli, sid)
      @session.CloseSession(code, _reason) => {
        self.quic_cli.close(code, b"", now_us, application=true)
        self.closed = true
      }
    }
  }
}

///|
/// Request a deduplicated upstream `SUBSCRIBE` for `track` over this inter-node mTLS link.
pub fn MeshQuicClient::subscribe_track(
  self : MeshQuicClient,
  origin_node : UInt16,
  track : @wire.FullTrackName,
) -> Bool {
  if !self.established || self.closed {
    return false
  }
  if self.pending_subs.length() >= 4096 {
    return false
  }
  guard self.pull_table.acquire(origin_node, track, () => {
      self.moqt.next_request_id()
    })
    is Some((req_id, is_first)) else {
    return false
  }
  if !is_first {
    return true
  }
  let bidi_sid = self.next_bidi_sid
  if !self.quic_cli.open_stream(bidi_sid) {
    ignore(self.pull_table.release(origin_node, track))
    return false
  }
  self.next_bidi_sid += 4UL
  let msg = @wire.ControlMsg::Subscribe(request_id=req_id, track~, params=[])
  if !self.moqt.send_request(bidi_sid, msg) {
    ignore(self.pull_table.release(origin_node, track))
    self.quic_cli.sender.abandon(bidi_sid, @wire.err_internal_error)
    return false
  }
  self.pending_subs.push((bidi_sid, origin_node, track))
  true
}

///|
/// Release one reference to `(origin_node, track)`; closes the upstream `SUBSCRIBE` request
/// stream (`FIN`) when the last local consumer detaches.
pub fn MeshQuicClient::unsubscribe_track(
  self : MeshQuicClient,
  origin_node : UInt16,
  track : @wire.FullTrackName,
  relay : @relay.RelayEngine,
  mesh_pub_peer : @relay.PeerId,
  on_downstream~ : (@relay.DownstreamControl) -> Unit = _ => (),
) -> Bool {
  if self.pull_table.release(origin_node, track) is None {
    return false
  }
  let mut sid_opt : UInt64? = None
  let mut alias_opt : UInt64? = None
  let mut i = 0
  while i < self.pending_subs.length() {
    let (sid, onid, tr) = self.pending_subs[i]
    if onid == origin_node && tr == track {
      sid_opt = Some(sid)
      ignore(self.pending_subs.remove(i))
      break
    }
    i += 1
  }
  let mut j = 0
  while j < self.active_subs.length() {
    let sub = self.active_subs[j]
    if sub.origin_node == origin_node && sub.track == track {
      sid_opt = Some(sub.stream_id)
      alias_opt = Some(sub.track_alias)
      ignore(self.active_subs.remove(j))
      break
    }
    j += 1
  }
  if alias_opt is Some(a) {
    relay.unregister_publisher(mesh_pub_peer, a, on_downstream~)
  }
  if sid_opt is Some(sid) && !self.closed {
    ignore(self.moqt.cancel_request(sid))
  }
  true
}

///|
/// Extract optional `LARGEST_OBJECT` parameter from a `SUBSCRIBE_OK` message.
fn extract_largest_location(
  params : ArrayView[@wire.MessageParam],
) -> @wire.Location? {
  for p in params {
    if p.ptype == @wire.param_largest_object && p.value is @wire.Loc(loc) {
      return Some(loc)
    }
  }
  None
}

///|
/// Step the client QUIC + MOQT state machine upon receiving packets or timer ticks, injecting
/// received media chunks directly into `relay` under `mesh_pub_peer`. When
/// the link uses its own QUIC clock, pass the node clock for cache timestamps.
pub fn MeshQuicClient::step(
  self : MeshQuicClient,
  relay : @relay.RelayEngine,
  mesh_pub_peer : @relay.PeerId,
  now_us : Int64,
  relay_now_ms? : UInt64,
  on_sub_ok~ : (@wire.FullTrackName, UInt64, @wire.Location?) -> Unit = (
    _,
    _,
    _,
  ) => (),
  on_sub_error~ : (@wire.FullTrackName, UInt64, String) -> Unit = (_, _, _) => {
    ()
  },
  on_pub_done~ : (@wire.FullTrackName, UInt64) -> Unit = (_, _) => (),
  on_ingested~ : (@wire.FullTrackName, @relay.FastObjectRef) -> Unit = (_, _) => {
    ()
  },
  on_subgroup_finished~ : (@wire.FullTrackName, UInt64, UInt64, Bool) -> Unit = (
    _,
    _,
    _,
    _,
  ) => (),
  on_downstream~ : (@relay.DownstreamControl) -> Unit = _ => (),
) -> Unit {
  if self.closed {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let media_ms = relay_now_ms.unwrap_or(now_ms)
  self.moqt.on_timer(now_ms)
  if self.established &&
    (
      self.last_keepalive_ms == 0UL ||
      now_ms >= self.last_keepalive_ms + 10_000UL
    ) {
    if self.activity.maybe_queue_keepalive(now_us) {
      self.last_keepalive_ms = now_ms
    }
  }
  if self.quic_cli.is_connected() && !self.setup_sent {
    if self.quic_cli.alpn().unwrap_or("") != "moqt-23" {
      self.quic_cli.close(0x0178UL, b"", now_us)
      self.closed = true
      return
    }
    self.setup_sent = true
    let opts = build_mesh_setup_options(self.local_node, self.local_hop_count)
    let setup_opt = Some(self.moqt.build_setup(extra_options=opts)) catch {
      _ => None
    }
    if setup_opt is Some(setup_bytes) {
      let csid = self.quic_cli.open_uni()
      self.ctrl_sid = Some(csid)
      self.quic_cli.write(csid, setup_bytes, fin=false)
    }
  }

  for qev in self.quic_cli.take_events() {
    match qev {
      @conn.Event::Connected => ()
      @conn.Event::Readable(sid) => {
        guard self.quic_cli.streams.contains(sid) else { continue }
        let data = self.quic_cli.read(sid)
        let fin = self.quic_cli.finished(sid)
        if data.length() == 0 && !fin {
          continue
        }
        let is_uni = (sid & 0x2UL) != 0UL
        if is_uni {
          self.moqt.on_uni_stream_data(
            sid,
            data[:],
            fin,
            ch => {
              ignore(
                relay.on_object_chunk(
                  mesh_pub_peer,
                  ch,
                  media_ms,
                  stream_id=sid,
                  on_ingested~,
                ),
              )
            },
            on_subgroup_header=hdr => {
              relay.on_subgroup_header(mesh_pub_peer, hdr, stream_id=sid)
            },
          )
        } else {
          self.moqt.on_bidi_stream_data(sid, data[:], fin)
        }
      }
      @conn.Event::Reset(sid, code) => {
        @driver.reset_client_uni_stream(self.quic_cli, sid)
        self.moqt.on_stream_reset(sid, code~)
      }
      @conn.Event::Stopped(sid, _code) => self.moqt.on_stop_sending(sid)
      @conn.Event::Datagram =>
        for dg in self.quic_cli.take_datagrams() {
          self.moqt.on_datagram(dg[:], ch => {
            ignore(
              relay.on_object_chunk(mesh_pub_peer, ch, media_ms, on_ingested~),
            )
          })
        }
      @conn.Event::Closed(_) => self.closed = true
    }
  }

  if self.moqt.take_events_if_any() is Some(events) {
    for mev in events {
      match mev {
        @session.SetupComplete(peer_opts) =>
          // Fail closed if peer omits `setup_opt_origin_node` or violates loop / HopLimit guard!
          match parse_mesh_setup_options(peer_opts[:]) {
            Some((pnid, phop)) => {
              if !@cluster.can_accept_cascade_route(self.local_node, pnid, phop) {
                self.quic_cli.close(
                  @wire.err_protocol_violation,
                  b"",
                  now_us,
                  application=true,
                )
                self.closed = true
                return
              }
              self.peer_node_id = pnid
              self.established = true
            }
            None => {
              self.quic_cli.close(
                @wire.err_protocol_violation,
                b"",
                now_us,
                application=true,
              )
              self.closed = true
              return
            }
          }
        @session.SubgroupHeaderReceived(..) => ()
        @session.ResponseReceived(stream_id~, msg~) =>
          match msg {
            @wire.ControlMsg::SubscribeOk(track_alias~, params~, ..) => {
              let mut found : (UInt16, @wire.FullTrackName)? = None
              let mut i = 0
              while i < self.pending_subs.length() {
                let (sid, onid, tr) = self.pending_subs[i]
                if sid == stream_id {
                  found = Some((onid, tr))
                  ignore(self.pending_subs.remove(i))
                  break
                }
                i += 1
              }
              if found is Some((onid, tr)) {
                let largest_opt = extract_largest_location(params[:])
                let (m_kind, m_cache) = @relay.classify_track_kind_and_cache(tr)
                if relay.register_publisher(
                    mesh_pub_peer,
                    tr,
                    track_alias,
                    kind=m_kind,
                    cache_mode?=m_cache,
                  )
                  is Some(tid) {
                  if largest_opt is Some(loc) {
                    relay.record_upstream_largest(tid, loc.group, loc.object)
                  }
                  self.active_subs.push({
                    stream_id,
                    origin_node: onid,
                    track: tr,
                    track_alias,
                  })
                  on_sub_ok(tr, track_alias, largest_opt)
                } else {
                  ignore(self.pull_table.force_remove(onid, tr))
                  ignore(self.moqt.finish_stream(stream_id))
                  on_sub_error(
                    tr, @wire.req_err_internal_error, "local relay publisher registration full",
                  )
                }
              }
            }
            @wire.ControlMsg::RequestError(error_code~, reason~, ..) => {
              let mut found : (UInt16, @wire.FullTrackName)? = None
              let mut i = 0
              while i < self.pending_subs.length() {
                let (sid, onid, tr) = self.pending_subs[i]
                if sid == stream_id {
                  found = Some((onid, tr))
                  ignore(self.pending_subs.remove(i))
                  break
                }
                i += 1
              }
              if found is Some((onid, tr)) {
                ignore(self.pull_table.force_remove(onid, tr))
                let reason_str = @cluster.decode_utf8_strict(reason[:]) catch {
                  _ => "upstream subscribe rejected"
                }
                on_sub_error(tr, error_code, reason_str)
              }
            }
            _ => ()
          }
        @session.StreamMessage(stream_id~, msg~) =>
          if msg is @wire.ControlMsg::PublishDone(status_code~, reason~, ..) {
            let mut i = 0
            while i < self.active_subs.length() {
              if self.active_subs[i].stream_id == stream_id {
                let sub = self.active_subs.remove(i)
                ignore(self.pull_table.force_remove(sub.origin_node, sub.track))
                relay.unregister_publisher(
                  mesh_pub_peer,
                  sub.track_alias,
                  status_code~,
                  reason~,
                  on_downstream~,
                )
                on_pub_done(sub.track, status_code)
                break
              }
              i += 1
            }
          }
        @session.RequestClosed(stream_id~, ..) => {
          let mut i = 0
          while i < self.pending_subs.length() {
            let (sid, onid, tr) = self.pending_subs[i]
            if sid == stream_id {
              ignore(self.pending_subs.remove(i))
              ignore(self.pull_table.force_remove(onid, tr))
              on_sub_error(
                tr, @wire.req_err_internal_error, "upstream subscribe stream closed",
              )
              break
            }
            i += 1
          }
          let mut j = 0
          while j < self.active_subs.length() {
            if self.active_subs[j].stream_id == stream_id {
              let sub = self.active_subs.remove(j)
              ignore(self.pull_table.force_remove(sub.origin_node, sub.track))
              relay.unregister_publisher(
                mesh_pub_peer,
                sub.track_alias,
                on_downstream~,
              )
              on_pub_done(sub.track, @wire.pub_done_track_ended)
              break
            }
            j += 1
          }
        }
        @session.SubgroupFinished(
          stream_id~,
          track_alias~,
          group_id~,
          subgroup_id~,
          end_of_group~,
          ..
        ) => {
          relay.on_subgroup_finished(
            mesh_pub_peer,
            track_alias,
            group_id,
            end_of_group,
            subgroup_id~,
            stream_id~,
            now_ms=media_ms,
          )
          if self.moqt.rx_track_for_alias(track_alias) is Some(tr_name) {
            on_subgroup_finished(tr_name, group_id, subgroup_id, end_of_group)
          }
        }
        @session.SubgroupReset(
          stream_id~,
          track_alias~,
          group_id~,
          subgroup_id~,
          code~,
        ) =>
          relay.on_upstream_stream_reset(
            mesh_pub_peer,
            track_alias,
            group_id,
            subgroup_id,
            stream_id~,
            code~,
          )
        _ => ()
      }
    }
  }
  self.flush_moqt_actions(now_us)
}

///|
/// Notify callers and release all pending/active pulls when the mesh connection closes.
pub fn MeshQuicClient::fail_all_pulls(
  self : MeshQuicClient,
  relay : @relay.RelayEngine,
  mesh_pub_peer : @relay.PeerId,
  on_sub_error~ : (@wire.FullTrackName, UInt64, String) -> Unit = (_, _, _) => {
    ()
  },
  on_pub_done~ : (@wire.FullTrackName, UInt64) -> Unit = (_, _) => (),
  on_downstream~ : (@relay.DownstreamControl) -> Unit = _ => (),
) -> Unit {
  while !self.pending_subs.is_empty() {
    let (_, onid, tr) = self.pending_subs.remove(0)
    ignore(self.pull_table.force_remove(onid, tr))
    on_sub_error(tr, @wire.req_err_internal_error, "mesh link disconnected")
  }
  while !self.active_subs.is_empty() {
    let sub = self.active_subs.remove(0)
    ignore(self.pull_table.force_remove(sub.origin_node, sub.track))
    relay.unregister_publisher(
      mesh_pub_peer,
      sub.track_alias,
      status_code=@wire.pub_done_going_away,
      reason=b"mesh link disconnected",
      on_downstream~,
    )
    on_pub_done(sub.track, @wire.pub_done_going_away)
  }
}

///|
/// Build a `@driver.QuicServerConfig` pre-wired with mutual TLS (`Ask::Required`) and ALPN
/// `["moqt-23"]` for an inter-node mesh ingress port.
pub fn build_mesh_quic_server_config(
  bind_addr~ : String,
  node_id~ : UInt16,
  worker_slot~ : Byte,
  cid_secret~ : @cid.CidSecret,
  local_cert~ : @driver.ServerCert,
  trusted_peer_certs~ : ArrayView[Bytes],
) -> @driver.QuicServerConfig raise {
  let base = @driver.QuicServerConfig::high_throughput(
    bind_addr~,
    node_id~,
    worker_slot~,
    cid_secret~,
  )
  let mtls_srv = @driver.build_mtls_server(local_cert, trusted_peer_certs, alpn=[
    "moqt-23",
  ])
  { ..base, alpn: ["moqt-23"], custom_tls_server: Some(mtls_srv), }
}
