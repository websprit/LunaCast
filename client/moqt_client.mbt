///|
/// Production Native Raw QUIC + MOQT `draft-23` Client (`client/moqt_client.mbt`):
/// - Runs real UDP/QUIC (`ALPN="moqt-23"`, `ChaCha20-Poly1305`) via `moonquic` & `moontls`
/// - Strictly verifies TLS certificates against caller-provided CA/leaf certs or Mozilla roots
///   (optional `insecure_dev_cert` strictly confined to loopback endpoints)
/// - Supports MOQT `SETUP` JWT authentication (`AUTHORIZATION_TOKEN`), `PUBLISH`, `SUBSCRIBE`,
///   `FETCH`, `TRACK_STATUS`, `PUBLISH_NAMESPACE`, `SUBSCRIBE_NAMESPACE`, `REQUEST_UPDATE`,
///   `PUBLISH_DONE`, `GOAWAY`, multi-chunk large object reassembly, and live UDP port migration.

///|
/// Complete reassembled MOQT media/data object received over a Subgroup, Fetch, or Datagram.
#derive(Eq, Debug)
pub(all) struct ReceivedObject {
  track : @wire.FullTrackName?
  track_alias : UInt64
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  properties : Bytes
  payload : Bytes
}

///|
fn split_endpoint_host_port(ep : String) -> (String, Int32)? {
  if ep.is_empty() {
    return None
  }
  let (host, port_view) = if ep.has_prefix("[") {
    let mut close_idx = -1
    for i = 1; i < ep.length(); i = i + 1 {
      if ep.code_unit_at(i).to_int() == 93 {
        close_idx = i
        break
      }
    }
    if close_idx <= 1 ||
      close_idx + 2 >= ep.length() ||
      ep.code_unit_at(close_idx + 1).to_int() != 58 {
      return None
    }
    (ep[1:close_idx].to_owned(), ep[close_idx + 2:])
  } else {
    let mut colon = -1
    for i = ep.length() - 1; i >= 0; i = i - 1 {
      if ep.code_unit_at(i).to_int() == 58 {
        colon = i
        break
      }
    }
    if colon <= 0 || colon + 1 >= ep.length() {
      return None
    }
    (ep[0:colon].to_owned(), ep[colon + 1:])
  }
  let mut p = 0
  for ch in port_view {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return None
    }
    p = p * 10 + (c - 48)
    if p > 65_535 {
      return None
    }
  }
  if p < 1 {
    None
  } else {
    Some((host, p))
  }
}

///|
pub fn is_loopback_endpoint(ep : String) -> Bool {
  match split_endpoint_host_port(ep) {
    Some((h, _)) => {
      let low = h.to_lower()
      low == "127.0.0.1" || low == "::1" || low == "localhost"
    }
    None => false
  }
}

///|
/// Parse one or more PEM or raw DER X.509 certificates for TLS verification.
pub fn parse_trusted_certs(raw : BytesView) -> Array[Bytes] raise {
  @driver.parse_trusted_certs(raw)
}

///|
struct MoqtClient {
  server_addr : @socket.Addr
  mut quic : @conn.Client
  mut activity : @driver.ClientActivity
  new_transport : () -> @conn.Client raise
  mut initial_started_us : Int64
  mut initial_restarts : Int32
  mut control_probe : ControlProbe?
  mut pto_events_total : Int64
  moqt : @session.MoqtSession
  mut udp : @socket.UdpClient
  clock : @driver.MonotonicClock
  rx_buf : FixedArray[Byte]
  auth_jwt : Bytes
  partial_rx : Map[UInt64, PartialRxObject]
  mut partial_rx_bytes : Int32
  received_objects : Array[ReceivedObject]
  tx_subgroups : Map[UInt64, OpenTxSubgroup]
  publications : Map[UInt64, PublicationStreams]
  subgroup_resets : Array[ReceivedSubgroupReset]
  mut next_bidi_sid : UInt64
  mut ctrl_sid : UInt64?
  mut first_pending_uni : UInt64
  mut setup_sent : Bool
  mut established : Bool
  mut quic_handshake_us : Int64
  mut moqt_setup_us : Int64
  mut peer_implementation : String
  mut sub_ok_count : Int32
  mut pub_ok_count : Int32
  mut req_ok_count : Int32
  mut last_req_error : UInt64?
  mut last_ok_largest : @wire.Location?
  mut last_track_props : Array[@wire.KeyValuePair]
  mut pub_done_count : Int32
  mut last_pub_status : UInt64?
  mut capture : Capture?
  mut peer_control : UInt64?
  mut fetch_finished_count : Int32
  mut fetch_responder : ((
    @wire.FullTrackName,
    UInt64,
    Array[@wire.MessageParam],
  ) -> Array[FetchObject])?
  ns_announced : Array[@wire.TrackNamespace]
  ns_done : Array[@wire.TrackNamespace]
  mut goaway_uri : String?
  mut closed : Bool
  mut close_code : UInt64?
}

///|
pub async fn MoqtClient::connect(cfg : MoqtClientConfig) -> MoqtClient {
  if cfg.insecure_dev_cert && !is_loopback_endpoint(cfg.endpoint) {
    raise Failure::Failure(
      "insecure_dev_cert is only allowed for loopback endpoints (127.0.0.1 / [::1] / localhost)",
    )
  }
  let server_addr = match
    (Some(@socket.Addr::parse(cfg.endpoint[:])) catch { _ => None }) {
    Some(a) => a
    None =>
      match split_endpoint_host_port(cfg.endpoint) {
        Some((host, port)) =>
          @socket.Addr::resolve(host, port~, protocol=FavorV4)
        None =>
          raise Failure::Failure(
            "invalid MOQT endpoint '\{cfg.endpoint}' (expected host:port)",
          )
      }
  }
  let max_data = if cfg.high_throughput { 16_000_000UL } else { 524_288UL }
  let max_sdata = if cfg.high_throughput { 983_040UL } else { 131_072UL }
  let quic_cfg : @conn.Config = {
    ..@conn.Config::default(),
    max_datagram: 1280L,
    max_frame: 1180UL,
    max_ack_delay: 10_000L,
    initial_max_data: max_data,
    initial_max_stream_data: max_sdata,
    streams_bidi: 64UL,
    streams_uni: 128UL,
    max_datagram_frame_size: 1200UL,
  }
  let tls_cli = @driver.build_tls_client(
    cfg.trusted_cert_ders[:],
    alpn=["moqt-23"],
    insecure_skip_verify=cfg.insecure_dev_cert,
  )
  let sni = if !cfg.server_name.is_empty() {
    cfg.server_name
  } else {
    match split_endpoint_host_port(cfg.endpoint) {
      Some((h, _)) => {
        let low = h.to_lower()
        if low == "127.0.0.1" || low == "::1" || low.is_empty() {
          "localhost"
        } else {
          h
        }
      }
      None => "localhost"
    }
  }
  let clock = @driver.MonotonicClock::start()
  let congestion = cfg.quic_cc.to_moonquic()
  let new_transport = () => {
    let scid = @driver.crypto_rand(8)
    let dcid = @driver.crypto_rand(8)
    let params = @conn.Limits::new(
      idle_timeout=30_000UL,
      data=quic_cfg.initial_max_data,
      stream_data_bidi_local=quic_cfg.initial_max_stream_data,
      stream_data_bidi_remote=quic_cfg.initial_max_stream_data,
      stream_data_uni=quic_cfg.initial_max_stream_data,
      streams_bidi=quic_cfg.streams_bidi,
      streams_uni=quic_cfg.streams_uni,
      datagram_frame=quic_cfg.max_datagram_frame_size,
    ).params()
    params.push({ kind: @conn.Kind::InitialScid, value: scid, })
    @conn.Client::new(
      tls_cli,
      sni,
      @conn.encode(params[:]),
      @driver.system_rand,
      dcid,
      scid,
      @async.now() / 1000L,
      cfg=quic_cfg,
      congestion~,
    )
  }
  let quic = new_transport()
  let udp = @socket.UdpClient(server_addr)
  {
    server_addr,
    quic,
    activity: @driver.ClientActivity::new(quic),
    new_transport,
    initial_started_us: -1L,
    initial_restarts: 0,
    control_probe: None,
    pto_events_total: 0L,
    moqt: @session.MoqtSession::new(
      Client,
      transport=NativeQuic,
      // A backlogged relay may start every stream it has credit for before
      // the first FIN arrives. Rejecting stream 65 would lose a whole object.
      max_data_streams=if cfg.high_throughput {
        quic_cfg.streams_uni.to_int()
      } else {
        default_client_data_streams
      },
      max_request_streams=32,
      implementation=cfg.implementation,
    ),
    udp,
    clock,
    rx_buf: FixedArray::make(65536, b'\x00'),
    auth_jwt: cfg.auth_jwt,
    partial_rx: Map([]),
    partial_rx_bytes: 0,
    received_objects: [],
    tx_subgroups: Map([]),
    publications: Map([]),
    subgroup_resets: [],
    next_bidi_sid: 0UL,
    ctrl_sid: None,
    first_pending_uni: 0UL,
    setup_sent: false,
    established: false,
    quic_handshake_us: 0L,
    moqt_setup_us: 0L,
    peer_implementation: "",
    sub_ok_count: 0,
    pub_ok_count: 0,
    req_ok_count: 0,
    last_req_error: None,
    last_ok_largest: None,
    last_track_props: [],
    pub_done_count: 0,
    last_pub_status: None,
    capture: None,
    peer_control: None,
    fetch_finished_count: 0,
    fetch_responder: None,
    ns_announced: [],
    ns_done: [],
    goaway_uri: None,
    closed: false,
    close_code: None,
  }
}

///|
pub fn MoqtClient::local_port(self : MoqtClient) -> Int32 {
  self.udp.addr.port()
}

///|
pub fn MoqtClient::quic_handshake_ms(self : MoqtClient) -> Double {
  self.quic_handshake_us.to_double() / 1000.0
}

///|
pub fn MoqtClient::moqt_setup_ms(self : MoqtClient) -> Double {
  self.moqt_setup_us.to_double() / 1000.0
}

///|
pub fn MoqtClient::peer_implementation(self : MoqtClient) -> String {
  self.peer_implementation
}

///|
/// Rebind the underlying UDP socket to a fresh ephemeral port and send a MOQT `PADDING DATAGRAM`
/// to trigger RFC 9000 §9 active connection migration.
pub async fn MoqtClient::migrate_udp_socket(self : MoqtClient) -> Int32 {
  self.udp.close()
  self.udp = @socket.UdpClient(self.server_addr)
  let new_port = self.udp.addr.port()
  let pad_buf = Buffer(capacity=8)
  @wire.write_varint(pad_buf, @wire.datagram_type_padding)
  ignore(self.quic.send_datagram(pad_buf.to_bytes()))
  self.pump_once(wait_ms=10)
  self.pump_once(wait_ms=10)
  new_port
}

///|
pub fn MoqtClient::close(self : MoqtClient) -> Unit {
  if !self.closed {
    self.closed = true
    self.quic.close(0UL, b"", self.clock.now_us(), application=true)
  }
  // Peer shutdown closes the protocol before we release the socket.
  self.tx_subgroups.clear()
  self.publications.clear()
  self.clear_partial_rx()
  self.udp.close()
}

///|
/// Gracefully transmit QUIC `CONNECTION_CLOSE` before closing the UDP socket so the server
/// releases session state (e.g., recorder presence / active tracks) immediately instead of
/// awaiting QUIC idle timeout.
pub async fn MoqtClient::close_graceful(self : MoqtClient) -> Unit {
  defer self.close()
  if !self.closed {
    self.closed = true
    self.quic.close(0UL, b"bye", self.clock.now_us(), application=true)
    for pkt in self.quic.poll_out(self.clock.now_us()) {
      self.udp.send(pkt) catch {
        _ => ()
      }
    }
  }
}

///|
pub fn MoqtClient::is_established(self : MoqtClient) -> Bool {
  self.established && !self.closed
}

///|
pub fn MoqtClient::is_closed(self : MoqtClient) -> Bool {
  self.closed
}

///|
/// The connection error reported by QUIC or MOQT, if available.
pub fn MoqtClient::close_code(self : MoqtClient) -> UInt64? {
  self.close_code
}

///|
pub fn MoqtClient::sub_ok_count(self : MoqtClient) -> Int32 {
  self.sub_ok_count
}

///|
pub fn MoqtClient::pub_ok_count(self : MoqtClient) -> Int32 {
  self.pub_ok_count
}

///|
pub fn MoqtClient::req_ok_count(self : MoqtClient) -> Int32 {
  self.req_ok_count
}

///|
pub fn MoqtClient::last_req_error(self : MoqtClient) -> UInt64? {
  self.last_req_error
}

///|
pub fn MoqtClient::goaway_uri(self : MoqtClient) -> String? {
  self.goaway_uri
}

///|
pub fn MoqtClient::last_track_properties(
  self : MoqtClient,
) -> Array[@wire.KeyValuePair] {
  self.last_track_props.copy()
}

///|
pub fn MoqtClient::publish_done_count(self : MoqtClient) -> Int32 {
  self.pub_done_count
}

///|
/// Status code of the last received PUBLISH_DONE, or None before any
/// publication has ended. A single-track reader can check this at EOF.
pub fn MoqtClient::last_publish_done_status(self : MoqtClient) -> UInt64? {
  self.last_pub_status
}

///|
pub fn MoqtClient::fetch_finished_count(self : MoqtClient) -> Int32 {
  self.fetch_finished_count
}

///|
pub fn MoqtClient::last_ok_largest(self : MoqtClient) -> @wire.Location? {
  self.last_ok_largest
}

///|
pub fn MoqtClient::ns_announced(
  self : MoqtClient,
) -> Array[@wire.TrackNamespace] {
  self.ns_announced.copy()
}

///|
pub fn MoqtClient::ns_done(self : MoqtClient) -> Array[@wire.TrackNamespace] {
  self.ns_done.copy()
}

///|
pub fn MoqtClient::set_fetch_responder(
  self : MoqtClient,
  f : (@wire.FullTrackName, UInt64) -> Array[(UInt64, UInt64, Bytes)],
) -> Unit {
  self.set_fetch_object_responder((track, request_id, _) => {
    f(track, request_id).map(o => {
      group_id: o.0,
      subgroup_id: 0UL,
      object_id: o.1,
      properties: b"",
      payload: o.2,
    })
  })
}

///|
pub fn MoqtClient::take_received_objects(
  self : MoqtClient,
) -> Array[ReceivedObject] {
  if self.received_objects.is_empty() {
    return []
  }
  let out = self.received_objects.copy()
  self.received_objects.clear()
  out
}

///|
fn MoqtClient::flush_moqt(self : MoqtClient) -> Unit {
  guard self.moqt.take_actions_if_any() is Some(actions) else { return }
  for act in actions {
    match act {
      @session.WriteControl(bytes) => {
        let csid = match self.ctrl_sid {
          Some(s) => s
          None => {
            let s = self.quic.open_uni()
            self.ctrl_sid = Some(s)
            s
          }
        }
        self.quic.write(csid, bytes, fin=false)
      }
      @session.WriteStream(sid, bytes, fin) => {
        if (sid & 0x3UL) == 0UL {
          ignore(self.quic.open_stream(sid))
        }
        self.quic.write(sid, bytes, fin~)
      }
      @session.ResetStream(sid, code) => self.quic.sender.abandon(sid, code)
      @session.StopSending(sid, code) =>
        self.quic.sender.queue_control(StopSending(id=sid, error_code=code))
      @session.ReleaseStream(sid) =>
        @driver.release_client_stream(self.quic, sid)
      @session.CloseSession(code, _) => {
        self.close_code = Some(code)
        self.clear_partial_rx()
        self.quic.close(code, b"", self.clock.now_us(), application=true)
        self.closed = true
      }
    }
  }
}

///|
fn MoqtClient::alloc_bidi_sid(self : MoqtClient) -> UInt64? {
  if self.capture is Some(_) {
    return None
  }
  let sid = self.next_bidi_sid
  if !self.quic.open_stream(sid) {
    return None
  }
  self.next_bidi_sid += 4UL
  Some(sid)
}

///|
/// When media_kind is Audio, announce zero replay duration even for a
/// custom track name. A declaration also constrains media_object_properties.
pub fn MoqtClient::publish_track_with_props(
  self : MoqtClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
  track_properties : Array[@wire.KeyValuePair],
  params~ : Array[@wire.MessageParam] = [],
  media_kind? : MediaKind,
) -> UInt64? {
  let track_properties = if media_kind == Some(Audio) {
    let props = track_properties.filter(p => {
      p.key() != @wire.prop_max_cache_duration &&
      p.key() != @wire.lunacast_audio_track.key()
    })
    props.push(IntPair(@wire.prop_max_cache_duration, 0UL))
    props.push(@wire.lunacast_audio_track)
    props
  } else {
    track_properties
  }
  guard self.alloc_bidi_sid() is Some(bsid) else { return None }
  let req_id = self.moqt.next_request_id()
  let ok = self.moqt.send_request(
    bsid,
    @wire.ControlMsg::Publish(
      request_id=req_id,
      track~,
      track_alias~,
      params~,
      track_properties~,
    ),
  )
  self.flush_moqt()
  if ok {
    self.last_req_error = None
    self.publications[track_alias] = {
      request_sid: bsid,
      opened: 0UL,
      media_kind,
      declared: media_kind is Some(_),
    }
    self.watch_control(bsid, self.clock.now_us())
    Some(bsid)
  } else {
    None
  }
}

///|
pub fn MoqtClient::publish_track(
  self : MoqtClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
) -> Bool {
  self.publish_track_with_props(track, track_alias, []) is Some(_)
}

///|
pub fn MoqtClient::subscribe_track_with_params(
  self : MoqtClient,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
) -> UInt64? {
  guard self.alloc_bidi_sid() is Some(bsid) else { return None }
  let req_id = self.moqt.next_request_id()
  let ok = self.moqt.send_request(
    bsid,
    @wire.ControlMsg::Subscribe(request_id=req_id, track~, params~),
  )
  self.flush_moqt()
  if ok {
    self.watch_control(bsid, self.clock.now_us())
    Some(bsid)
  } else {
    None
  }
}

///|
pub fn MoqtClient::subscribe_track(
  self : MoqtClient,
  track : @wire.FullTrackName,
  rendezvous_timeout_ms~ : UInt64 = 0UL,
) -> Bool {
  let params : Array[@wire.MessageParam] = []
  if rendezvous_timeout_ms > 0UL {
    params.push({
      ptype: @wire.param_rendezvous_timeout,
      value: @wire.VarInt(rendezvous_timeout_ms),
    })
  }
  self.subscribe_track_with_params(track, params) is Some(_)
}

///|
pub fn MoqtClient::send_fetch(
  self : MoqtClient,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
) -> UInt64? {
  guard self.alloc_bidi_sid() is Some(bsid) else { return None }
  self.last_req_error = None
  let req_id = self.moqt.next_request_id()
  let ok = self.moqt.send_request(
    bsid,
    @wire.ControlMsg::Fetch(request_id=req_id, track~, params~),
    fin=true,
  )
  self.flush_moqt()
  if ok {
    Some(bsid)
  } else {
    None
  }
}

///|
pub fn MoqtClient::send_request_update(
  self : MoqtClient,
  bsid : UInt64,
  params : Array[@wire.MessageParam],
) -> Bool {
  let ok = self.moqt.send_request_update(bsid, params) is Some(_)
  self.flush_moqt()
  ok
}

///|
pub fn MoqtClient::send_publish_done(
  self : MoqtClient,
  bsid : UInt64,
  status_code~ : UInt64 = @wire.pub_done_track_ended,
) -> Bool {
  let ok = self.moqt.send_publish_done(
    bsid,
    status_code,
    self.publication_stream_count(bsid),
  )
  if ok {
    self.forget_publication(bsid)
  }
  self.flush_moqt()
  ok
}

///|
pub fn MoqtClient::publish_namespace(
  self : MoqtClient,
  prefix : @wire.TrackNamespace,
) -> UInt64? {
  guard self.alloc_bidi_sid() is Some(bsid) else { return None }
  let req_id = self.moqt.next_request_id()
  let ok = self.moqt.send_request(
    bsid,
    @wire.ControlMsg::PublishNamespace(request_id=req_id, prefix~, params=[]),
  )
  self.flush_moqt()
  if ok {
    Some(bsid)
  } else {
    None
  }
}

///|
pub fn MoqtClient::subscribe_namespace(
  self : MoqtClient,
  prefix : @wire.TrackNamespace,
) -> UInt64? {
  guard self.alloc_bidi_sid() is Some(bsid) else { return None }
  let req_id = self.moqt.next_request_id()
  let ok = self.moqt.send_request(
    bsid,
    @wire.ControlMsg::SubscribeNamespace(request_id=req_id, prefix~, params=[]),
  )
  self.flush_moqt()
  if ok {
    Some(bsid)
  } else {
    None
  }
}

///|
pub fn MoqtClient::send_track_status(
  self : MoqtClient,
  track : @wire.FullTrackName,
) -> Bool {
  guard self.alloc_bidi_sid() is Some(bsid) else { return false }
  let req_id = self.moqt.next_request_id()
  let ok = self.moqt.send_request(
    bsid,
    @wire.ControlMsg::TrackStatus(request_id=req_id, track~, params=[]),
    fin=true,
  )
  self.flush_moqt()
  ok
}

///|
pub fn MoqtClient::close_request_stream(
  self : MoqtClient,
  bsid : UInt64,
) -> Bool {
  let ok = self.moqt.finish_stream(bsid)
  if ok {
    self.forget_publication(bsid)
  }
  self.flush_moqt()
  ok
}

///|
pub fn MoqtClient::cancel_request_stream(
  self : MoqtClient,
  bsid : UInt64,
) -> Bool {
  let ok = self.moqt.cancel_request(bsid)
  if ok {
    self.forget_publication(bsid)
  }
  self.flush_moqt()
  ok
}

///|
/// Send one complete subgroup per object. Give each stream a distinct
/// subgroup ID in the header so a later frame can arrive before an earlier
/// frame finishes without being mistaken for its continuation.
pub fn MoqtClient::send_subgroup_object(
  self : MoqtClient,
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  payload : BytesView,
  subgroup_id~ : UInt64 = object_id,
) -> Unit {
  let sid = self.open_publication_stream(track_alias)
  let hdr : @wire.SubgroupHeader = {
    has_properties: props.length() > 0,
    subgroup_id_mode: if subgroup_id == 0UL {
      @wire.Zero
    } else {
      @wire.Explicit
    },
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias,
    group_id,
    subgroup_id,
    priority: b'\x80',
  }
  let buf = Buffer(capacity=32 + props.length() + payload.length())
  @wire.encode_subgroup_header(buf, hdr)
  let w = @wire.SubgroupWriter::new(hdr)
  ignore(
    Some(w.write_object(buf, object_id, props, payload)) catch {
      _ => None
    },
  )
  self.quic.write(sid, buf.to_bytes(), fin=true)
}

///|
/// Pump one UDP RX/TX + QUIC + MOQT step (`wait_ms` timeout on incoming datagrams).
pub async fn MoqtClient::pump_once(
  self : MoqtClient,
  wait_ms~ : Int32 = 8,
) -> Unit {
  if self.closed {
    return
  }
  let us0 = self.clock.now_us()
  self.tick_transport(us0)
  if !self.setup_sent {
    self.recover_initial(us0)
  } else if self.control_probe is Some(_) {
    self.probe_control(us0)
  }

  if self.quic.is_connected() && !self.setup_sent {
    self.setup_sent = true
    self.quic_handshake_us = us0
    let extra_opts : Array[@wire.KeyValuePair] = []
    if !self.auth_jwt.is_empty() {
      let tok = @wire.encode_auth_token(
        @wire.AuthToken::UseValue(
          token_type=@wire.auth_token_type_out_of_band,
          token_value=self.auth_jwt,
        ),
      )
      extra_opts.push(
        @wire.KeyValuePair::BytesPair(@wire.setup_opt_authorization_token, tok),
      )
    }
    if (Some(self.moqt.build_setup(extra_options=extra_opts)) catch {
        _ => None
      })
      is Some(sb) {
      let csid = self.quic.open_uni()
      self.ctrl_sid = Some(csid)
      self.quic.write(csid, sb, fin=false)
      self.watch_control(csid, us0)
    }
  }

  for pkt in self.quic.poll_out(self.clock.now_us()) {
    self.udp.send(pkt) catch {
      _ => ()
    }
  }

  let sender = self.quic.sender
  let next_tx = if sender.congestion is Bbr && sender.recovery.can_send(1L) {
    sender.send_wakeup_at(self.clock.now_us())
  } else {
    None
  }
  recv_batch(
    wait_ms,
    next_tx,
    () => self.clock.now_us(),
    () => self.udp.recv(self.rx_buf),
    (n, at) => {
      let pkt = Bytes::from_array(self.rx_buf[:n])
      self.activity.recv(pkt, at) catch {
        _ => ()
      }
    },
  )

  for qev in self.quic.take_events() {
    match qev {
      @conn.Event::Readable(sid) => self.on_readable(sid)
      @conn.Event::Datagram =>
        for dg in self.quic.take_datagrams() {
          self.moqt.on_datagram(dg[:], ch => ignore(self.ingest_chunk(0UL, ch)))
        }
      @conn.Event::Reset(sid, code) => {
        if self.capture is Some(c) {
          // A data stream can reset before its header has been parsed.
          if sid == c.sid || (sid & 3UL) == 3UL {
            c.interrupted = true
          }
          c.early.remove(sid)
        }
        self.finish_control(sid)
        self.release_partial_rx(sid)
        self.moqt.on_stream_reset(sid, code~)
      }
      @conn.Event::Stopped(sid, _) => {
        self.tx_subgroups.remove(sid)
        self.moqt.on_stop_sending(sid)
      }
      @conn.Event::Closed(code) => {
        self.close_code = Some(code)
        self.clear_partial_rx()
        self.closed = true
      }
      _ => ()
    }
  }

  self.consume_session_events()
  self.flush_moqt()
  for pkt in self.quic.poll_out(self.clock.now_us()) {
    self.udp.send(pkt) catch {
      _ => ()
    }
  }
}

///|
fn MoqtClient::consume_session_batch(self : MoqtClient) -> Unit {
  guard self.moqt.take_events_if_any() is Some(events) else { return }
  for mev in events {
    match mev {
      @session.SetupComplete(peer_opts) => {
        self.control_probe = None
        self.established = true
        self.moqt_setup_us = self.clock.now_us()
        for kv in peer_opts {
          if kv is @wire.BytesPair(k, v) &&
            k == @wire.setup_opt_moqt_implementation {
            self.peer_implementation = @utf8.decode(v[:]) catch { _ => "" }
          }
        }
      }
      @session.RequestReceived(stream_id~, msg~) =>
        if msg is @wire.ControlMsg::Fetch(request_id~, track~, params~) {
          self.answer_fetch(stream_id, request_id, track, params)
        }
      @session.ResponseReceived(stream_id~, msg~) => {
        self.finish_control(stream_id)
        match msg {
          @wire.ControlMsg::SubscribeOk(track_alias~, track_properties~, ..) => {
            if self.capture is Some(c) && stream_id == c.sid {
              c.track_alias = Some(track_alias)
            }
            self.sub_ok_count += 1
            self.last_track_props = track_properties
          }
          @wire.ControlMsg::RequestOk(params~, track_properties~) => {
            self.pub_ok_count += 1
            self.req_ok_count += 1
            self.last_track_props = track_properties
            for p in params {
              if p.ptype == @wire.param_largest_object &&
                p.value is @wire.Loc(loc) {
                self.last_ok_largest = Some(loc)
              }
            }
          }
          @wire.ControlMsg::RequestError(error_code~, ..) => {
            self.forget_publication(stream_id)
            self.last_req_error = Some(error_code)
          }
          _ => ()
        }
      }
      @session.StreamMessage(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::Namespace(suffix~, ..) =>
            self.ns_announced.push(suffix)
          @wire.ControlMsg::NamespaceDone(suffix~) => self.ns_done.push(suffix)
          @wire.ControlMsg::PublishDone(stream_count~, status_code~, ..) => {
            self.pub_done_count += 1
            self.last_pub_status = Some(status_code)
            if self.capture is Some(c) && stream_id == c.sid {
              c.expected = Some(stream_count)
            }
          }
          _ => ()
        }
      @session.RequestClosed(stream_id~, complete~) => {
        self.forget_publication(stream_id)
        if !complete && self.capture is Some(c) && c.sid == stream_id {
          c.interrupted = true
        }
      }
      @session.FetchFinished(..) => self.fetch_finished_count += 1
      @session.SubgroupFinished(track_alias~, ..) =>
        if self.capture is Some(c) && c.track_alias == Some(track_alias) {
          c.ended += 1UL
        }
      @session.SubgroupReset(track_alias~, group_id~, subgroup_id~, code~, ..) => {
        if self.capture is Some(c) && c.track_alias == Some(track_alias) {
          c.ended += 1UL
          c.interrupted = true
        }
        if self.subgroup_resets.length() < 4_096 {
          self.subgroup_resets.push({
            track: self.moqt.rx_track_for_alias(track_alias),
            track_alias,
            group_id,
            subgroup_id,
            code,
          })
        }
      }
      @session.GoawayReceived(new_session_uri~, ..) => {
        let uri = @utf8.decode(new_session_uri[:]) catch { _ => "" }
        self.goaway_uri = Some(uri)
      }
      _ => ()
    }
  }
}

///|
/// Bound both pump work and elapsed time. The 1.6 s default accommodates
/// two initial PTOs. A fresh connection never renews this caller's budget.
pub async fn MoqtClient::wait_established(
  self : MoqtClient,
  max_steps~ : Int32 = 200,
) -> Bool {
  let deadline = self.clock.now_us() + max_steps.to_int64() * 8_000L
  for i = 0; i < max_steps && !self.is_established() && !self.closed; i = i + 1 {
    let wait_ms = recv_wait_ms(8, Some(deadline), self.clock.now_us())
    if wait_ms == 0 {
      break
    }
    self.pump_once(wait_ms~)
  }
  self.is_established()
}
