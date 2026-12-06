///|
/// Reusable Native QUIC MOQT `draft-23` Publisher / Subscriber Network Client (`MoqtNetClient`)
/// supporting:
/// - Real UDP socket I/O over `moonquic` (`ALPN = "moqt-23"`, `ChaCha20-Poly1305`)
/// - Live client source-port NAT migration (`migrate_udp_socket()`) binding a brand-new OS ephemeral
///   UDP port mid-session without touching the QUIC state machine
/// - Publishing tracks (`publish_track` + `send_subgroup_object`) and subscribing (`subscribe_track`)
/// - Observing `GOAWAY(new_session_uri)` for zero-drop Make-Before-Break hot migration

///|
let max_client_received_objects : Int32 = 65_536

///|
pub struct MoqtNetClient {
  priv server_addr : @socket.Addr
  priv quic : @conn.Client
  priv moqt : @session.MoqtSession
  priv mut udp : @socket.UdpClient
  priv clock : @driver.MonotonicClock
  priv rx_buf : FixedArray[Byte]
  priv received_objects : Array[(UInt64, UInt64, Bytes)]
  priv mut next_bidi_sid : UInt64
  priv mut ctrl_sid : UInt64?
  priv mut setup_sent : Bool
  priv mut established : Bool
  priv mut sub_ok_count : Int32
  priv mut pub_ok_count : Int32
  priv mut req_ok_count : Int32
  priv mut last_req_error : UInt64?
  priv mut last_ok_largest : @wire.Location?
  priv mut last_track_props : Array[@wire.KeyValuePair]
  priv mut pub_done_count : Int32
  priv mut fetch_finished_count : Int32
  priv mut fetch_responder : ((@wire.FullTrackName, UInt64) -> Array[
    (UInt64, UInt64, Bytes),
  ])?
  priv ns_announced : Array[@wire.TrackNamespace]
  priv ns_done : Array[@wire.TrackNamespace]
  priv mut goaway_uri : String?
  priv mut closed : Bool
}

///|
pub async fn MoqtNetClient::connect(
  server_endpoint : String,
  trusted_cert_der : Bytes,
  high_throughput~ : Bool = false,
) -> MoqtNetClient {
  let server_addr = @socket.Addr::parse(server_endpoint[:])
  let max_data = if high_throughput { 16_000_000UL } else { 524_288UL }
  let max_sdata = if high_throughput { 983_040UL } else { 131_072UL }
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
  let tls_cli = @driver.build_tls_client([trusted_cert_der][:], alpn=["moqt-23"])
  let quic = @conn.Client::new(
    tls_cli,
    "localhost",
    @conn.encode(params[:]),
    @driver.system_rand,
    dcid,
    scid,
    @async.now() / 1000L,
    cfg=quic_cfg,
  )
  let udp = @socket.UdpClient(server_addr)
  {
    server_addr,
    quic,
    moqt: @session.MoqtSession::new(
      Client,
      transport=NativeQuic,
      max_data_streams=64,
      max_request_streams=32,
      implementation=b"lunacast-net-client/0.1.0",
    ),
    udp,
    clock: @driver.MonotonicClock::start(),
    rx_buf: FixedArray::make(65536, b'\x00'),
    received_objects: [],
    next_bidi_sid: 0UL,
    ctrl_sid: None,
    setup_sent: false,
    established: false,
    sub_ok_count: 0,
    pub_ok_count: 0,
    req_ok_count: 0,
    last_req_error: None,
    last_ok_largest: None,
    last_track_props: [],
    pub_done_count: 0,
    fetch_finished_count: 0,
    fetch_responder: None,
    ns_announced: [],
    ns_done: [],
    goaway_uri: None,
    closed: false,
  }
}

///|
pub fn MoqtNetClient::local_port(self : MoqtNetClient) -> Int32 {
  self.udp.addr.port()
}

///|
/// Simulate a live Wi-Fi -> 5G / NAT rebinding event by closing the current UDP socket, opening a
/// fresh OS UDP socket with a different ephemeral local port, and sending a `draft-23` §11.5.2
/// `PADDING DATAGRAM (0x132B3E29)` non-probing packet so the server completes RFC 9000 §9 path
/// validation (`PATH_CHALLENGE` / `PATH_RESPONSE`) onto the new client address!
pub async fn MoqtNetClient::migrate_udp_socket(self : MoqtNetClient) -> Int32 {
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
pub fn MoqtNetClient::close(self : MoqtNetClient) -> Unit {
  if !self.closed {
    self.closed = true
    self.quic.close(0UL, b"", self.clock.now_us(), application=true)
    self.udp.close()
  }
}

///|
pub fn MoqtNetClient::is_established(self : MoqtNetClient) -> Bool {
  self.established && !self.closed
}

///|
pub fn MoqtNetClient::sub_ok_count(self : MoqtNetClient) -> Int32 {
  self.sub_ok_count
}

///|
pub fn MoqtNetClient::pub_ok_count(self : MoqtNetClient) -> Int32 {
  self.pub_ok_count
}

///|
pub fn MoqtNetClient::req_ok_count(self : MoqtNetClient) -> Int32 {
  self.req_ok_count
}

///|
pub fn MoqtNetClient::last_req_error(self : MoqtNetClient) -> UInt64? {
  self.last_req_error
}

///|
pub fn MoqtNetClient::goaway_uri(self : MoqtNetClient) -> String? {
  self.goaway_uri
}

///|
pub fn MoqtNetClient::take_received_objects(
  self : MoqtNetClient,
) -> Array[(UInt64, UInt64, Bytes)] {
  if self.received_objects.is_empty() {
    return []
  }
  let out : Array[(UInt64, UInt64, Bytes)] = Array(
    capacity=self.received_objects.length(),
  )
  for item in self.received_objects {
    out.push(item)
  }
  self.received_objects.clear()
  out
}

///|
fn MoqtNetClient::flush_moqt(self : MoqtNetClient) -> Unit {
  for act in self.moqt.take_actions() {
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
      @session.ReleaseStream(sid) => self.quic.streams.release(sid)
      @session.CloseSession(code, _) => {
        self.quic.close(code, b"", self.clock.now_us(), application=true)
        self.closed = true
      }
    }
  }
}

///|
fn MoqtNetClient::alloc_bidi_sid(self : MoqtNetClient) -> UInt64? {
  let sid = self.next_bidi_sid
  if !self.quic.open_stream(sid) {
    return None
  }
  self.next_bidi_sid += 4UL
  Some(sid)
}

///|
pub fn MoqtNetClient::publish_track_with_props(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
  track_properties : Array[@wire.KeyValuePair],
  params~ : Array[@wire.MessageParam] = [],
) -> UInt64? {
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
    Some(bsid)
  } else {
    None
  }
}

///|
pub fn MoqtNetClient::publish_track(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
) -> Bool {
  self.publish_track_with_props(track, track_alias, []) is Some(_)
}

///|
pub fn MoqtNetClient::send_fetch(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
) -> UInt64? {
  guard self.alloc_bidi_sid() is Some(bsid) else { return None }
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
pub fn MoqtNetClient::set_fetch_responder(
  self : MoqtNetClient,
  f : (@wire.FullTrackName, UInt64) -> Array[(UInt64, UInt64, Bytes)],
) -> Unit {
  self.fetch_responder = Some(f)
}

///|
pub fn MoqtNetClient::last_track_properties(
  self : MoqtNetClient,
) -> Array[@wire.KeyValuePair] {
  self.last_track_props.copy()
}

///|
pub fn MoqtNetClient::publish_done_count(self : MoqtNetClient) -> Int32 {
  self.pub_done_count
}

///|
pub fn MoqtNetClient::fetch_finished_count(self : MoqtNetClient) -> Int32 {
  self.fetch_finished_count
}

///|
pub fn MoqtNetClient::send_publish_done(
  self : MoqtNetClient,
  bsid : UInt64,
  status_code~ : UInt64 = @wire.pub_done_track_ended,
) -> Bool {
  let ok = self.moqt.send_publish_done(bsid, status_code, 0UL)
  self.flush_moqt()
  ok
}

///|
pub fn MoqtNetClient::publish_namespace(
  self : MoqtNetClient,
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
pub fn MoqtNetClient::subscribe_namespace(
  self : MoqtNetClient,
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
pub fn MoqtNetClient::send_track_status(
  self : MoqtNetClient,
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
pub fn MoqtNetClient::last_ok_largest(self : MoqtNetClient) -> @wire.Location? {
  self.last_ok_largest
}

///|
pub fn MoqtNetClient::ns_announced(
  self : MoqtNetClient,
) -> Array[@wire.TrackNamespace] {
  self.ns_announced.copy()
}

///|
pub fn MoqtNetClient::ns_done(
  self : MoqtNetClient,
) -> Array[@wire.TrackNamespace] {
  self.ns_done.copy()
}

///|
pub fn MoqtNetClient::close_request_stream(
  self : MoqtNetClient,
  bsid : UInt64,
) -> Bool {
  let ok = self.moqt.finish_stream(bsid)
  self.flush_moqt()
  ok
}

///|
/// Cancel an active request stream (`RESET_STREAM` + `STOP_SENDING`, `draft-23` §6.4.2.3).
pub fn MoqtNetClient::cancel_request_stream(
  self : MoqtNetClient,
  bsid : UInt64,
) -> Bool {
  let ok = self.moqt.cancel_request(bsid)
  self.flush_moqt()
  ok
}

///|
pub fn MoqtNetClient::subscribe_track_with_params(
  self : MoqtNetClient,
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
    Some(bsid)
  } else {
    None
  }
}

///|
pub fn MoqtNetClient::send_request_update(
  self : MoqtNetClient,
  bsid : UInt64,
  params : Array[@wire.MessageParam],
) -> Bool {
  let ok = self.moqt.send_request_update(bsid, params) is Some(_)
  self.flush_moqt()
  ok
}

///|
pub fn MoqtNetClient::subscribe_track(
  self : MoqtNetClient,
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
pub fn MoqtNetClient::send_subgroup_object(
  self : MoqtNetClient,
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  payload : BytesView,
) -> Unit {
  let sid = self.quic.open_uni()
  let hdr : @wire.SubgroupHeader = {
    has_properties: props.length() > 0,
    subgroup_id_mode: @wire.Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias,
    group_id,
    subgroup_id: 0UL,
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
pub async fn MoqtNetClient::pump_once(
  self : MoqtNetClient,
  wait_ms~ : Int32 = 8,
) -> Unit {
  if self.closed {
    return
  }
  let us0 = self.clock.now_us()
  self.quic.tick(us0)

  if self.quic.is_connected() && !self.setup_sent {
    self.setup_sent = true
    if (Some(self.moqt.build_setup()) catch { _ => None }) is Some(sb) {
      let csid = self.quic.open_uni()
      self.ctrl_sid = Some(csid)
      self.quic.write(csid, sb, fin=false)
    }
  }

  for pkt in self.quic.poll_out(self.clock.now_us()) {
    self.udp.send(pkt) catch {
      _ => ()
    }
  }

  let mut rx_loops = 0
  while rx_loops < 16 {
    let t_ms = if rx_loops == 0 { wait_ms } else { 1 }
    let rx_opt = @async.with_timeout_opt(t_ms, () => self.udp.recv(self.rx_buf)) catch {
      _ => None
    }
    guard rx_opt is Some(n) && n > 0 else { break }
    rx_loops += 1
    let pkt = Bytes::from_array(self.rx_buf[:n])
    self.quic.recv(pkt, self.clock.now_us()) catch {
      _ => ()
    }
  }

  for qev in self.quic.take_events() {
    match qev {
      @conn.Event::Readable(sid) => {
        let d = self.quic.read(sid)
        let fin = self.quic.finished(sid)
        if d.length() > 0 || fin {
          if (sid & 0x2UL) != 0UL {
            self.moqt.on_uni_stream_data(sid, d[:], fin, ch => {
              if ch.status == @wire.obj_status_normal &&
                self.received_objects.length() < max_client_received_objects {
                self.received_objects.push(
                  (ch.group_id, ch.object_id, ch.data.to_owned()),
                )
              }
            })
          } else {
            self.moqt.on_bidi_stream_data(sid, d[:], fin)
          }
        }
      }
      @conn.Event::Datagram =>
        for dg in self.quic.take_datagrams() {
          self.moqt.on_datagram(dg[:], ch => {
            if ch.status == @wire.obj_status_normal &&
              self.received_objects.length() < max_client_received_objects {
              self.received_objects.push(
                (ch.group_id, ch.object_id, ch.data.to_owned()),
              )
            }
          })
        }
      @conn.Event::Closed(_) => self.closed = true
      _ => ()
    }
  }

  for mev in self.moqt.take_events() {
    match mev {
      @session.SetupComplete(_) => self.established = true
      @session.RequestReceived(stream_id~, msg~) =>
        if msg is @wire.ControlMsg::Fetch(request_id~, track~, ..) &&
          self.fetch_responder is Some(resp_fn) {
          let objs = resp_fn(track, request_id)
          if objs.is_empty() {
            ignore(
              self.moqt.respond_error(
                stream_id,
                @wire.req_err_invalid_range,
                reason=b"no upstream objects",
              ),
            )
          } else {
            ignore(self.moqt.respond_ok(stream_id, fin=true))
            let usid = self.quic.open_uni()
            let fbuf = Buffer(capacity=256)
            @wire.encode_fetch_header(fbuf, request_id)
            let fw = @wire.FetchWriter::new()
            for item in objs {
              let (g, o, pay) = item
              ignore(
                Some(
                  fw.write_object(
                    fbuf,
                    g,
                    Some(0UL),
                    o,
                    b'\x80',
                    b""[:],
                    pay[:],
                  ),
                ) catch {
                  _ => None
                },
              )
            }
            self.quic.write(usid, fbuf.to_bytes(), fin=true)
          }
        }
      @session.ResponseReceived(msg~, ..) =>
        match msg {
          @wire.ControlMsg::SubscribeOk(track_properties~, ..) => {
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
          @wire.ControlMsg::RequestError(error_code~, ..) =>
            self.last_req_error = Some(error_code)
          _ => ()
        }
      @session.StreamMessage(msg~, ..) =>
        match msg {
          @wire.ControlMsg::Namespace(suffix~, ..) =>
            self.ns_announced.push(suffix)
          @wire.ControlMsg::NamespaceDone(suffix~) => self.ns_done.push(suffix)
          @wire.ControlMsg::PublishDone(..) => self.pub_done_count += 1
          _ => ()
        }
      @session.FetchFinished(..) => self.fetch_finished_count += 1
      @session.GoawayReceived(new_session_uri~, ..) => {
        let uri = @cluster.decode_utf8_strict(new_session_uri[:]) catch {
          _ => ""
        }
        self.goaway_uri = Some(uri)
      }
      _ => ()
    }
  }

  self.flush_moqt()
  for pkt in self.quic.poll_out(self.clock.now_us()) {
    self.udp.send(pkt) catch {
      _ => ()
    }
  }
}

///|
pub async fn MoqtNetClient::wait_established(
  self : MoqtNetClient,
  max_steps~ : Int32 = 80,
) -> Bool {
  for i = 0; i < max_steps && !self.is_established(); i = i + 1 {
    self.pump_once(wait_ms=8)
  }
  self.is_established()
}
