///|
/// Cross-Target LunaCast MOQT `draft-23` + LOC + MSF Client SDK (`wasm_sdk`):
/// - Compiles identically to `wasm-gc` (browser) and `native` (tests / desktop clients)
/// - Reuses the exact server-verified `moqt/wire`, `moqt/session`, `loc`, and `msf` core packages
/// - Handles:
///   * MOQT `SETUP` (with optional JWT `AUTHORIZATION_TOKEN` registration)
///   * Publishing LOC-framed video/audio objects with RFC 9626 Frame Marking + RFC 6464 Audio Level
///   * Subscribing to tracks and auto-decoding `lunacast/v1/room/<id>/catalog` MSF snapshots & deltas
///   * `SlewClock` (500 ppm) + `SharedSyncPlayhead` AV scheduling on every decoded media frame

///|
#derive(Eq, Debug)
pub(all) enum ClientAction {
  OpenControlStream(Bytes)
  WriteStream(stream_id~ : UInt64, data~ : Bytes, fin~ : Bool)
  OpenUniDataStream(data~ : Bytes, fin~ : Bool)
  ResetStream(stream_id~ : UInt64, code~ : UInt64)
  StopSending(stream_id~ : UInt64, code~ : UInt64)
  CloseSession(code~ : UInt64, reason~ : String)
}

///|
#derive(Eq, Debug)
pub(all) struct DecodedMediaFrame {
  track : @wire.FullTrackName
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  is_keyframe : Bool
  timestamp_us : Int64
  audio_level_dbov : Byte?
  schedule : RenderSchedule
  payload : Bytes
}

///|
#derive(Eq, Debug)
pub(all) enum ClientEvent {
  Connected
  PublishAccepted(stream_id~ : UInt64)
  SubscribeAccepted(stream_id~ : UInt64, track_alias~ : UInt64)
  RequestRejected(stream_id~ : UInt64, code~ : UInt64, reason~ : Bytes)
  CatalogUpdated(Array[@msf.MsfTrack])
  MediaFrame(DecodedMediaFrame)
  Goaway(new_session_uri~ : Bytes, timeout_ms~ : UInt64)
}

///|
pub struct LunaClient {
  priv moqt : @session.MoqtSession
  priv playhead : SharedSyncPlayhead
  priv mut next_bidi_sid : UInt64
  priv mut catalog_track : @wire.FullTrackName?
  priv mut current_catalog : @msf.MsfCatalog?
  priv mut auth_alias_registered : Bool
  priv mut auth_alias_id : UInt64
  priv mut auth_jwt : Bytes
  priv pending_actions : Array[ClientAction]
  priv pending_events : Array[ClientEvent]
  priv rx_partial : Map[UInt64, (UInt64, UInt64, Buffer, Int32, Bytes)]
  priv mut pending_sub_count : Int32
  /// Bounded hold buffer for Subgroup uni streams arriving ahead of `SUBSCRIBE_OK` (QUIC stream race).
  priv early_uni : Array[(UInt64, UInt64, Buffer, Bool, Int64)]
}

///|
pub fn LunaClient::new(
  transport~ : @session.Transport = WebTransport,
  auth_jwt~ : Bytes = b"",
  target_buffer_ms~ : Int64 = 60L,
) -> LunaClient {
  {
    moqt: @session.MoqtSession::new(
      Client,
      transport~,
      max_data_streams=64,
      max_request_streams=64,
      implementation=b"lunacast-wasm-sdk/0.1.0",
    ),
    playhead: SharedSyncPlayhead::new(target_buffer_ms~),
    next_bidi_sid: 0UL,
    catalog_track: None,
    current_catalog: None,
    auth_alias_registered: false,
    auth_alias_id: 1UL,
    auth_jwt,
    pending_actions: [],
    pending_events: [],
    rx_partial: Map([]),
    pending_sub_count: 0,
    early_uni: [],
  }
}

///|
fn LunaClient::alloc_bidi(self : LunaClient) -> UInt64 {
  let sid = self.next_bidi_sid
  self.next_bidi_sid += 4UL
  sid
}

///|
fn LunaClient::drain_moqt_actions(self : LunaClient) -> Unit {
  for act in self.moqt.take_actions() {
    match act {
      @session.WriteControl(b) =>
        self.pending_actions.push(OpenControlStream(b))
      @session.WriteStream(sid, b, fin) =>
        self.pending_actions.push(WriteStream(stream_id=sid, data=b, fin~))
      @session.ResetStream(sid, code) =>
        self.pending_actions.push(ResetStream(stream_id=sid, code~))
      @session.StopSending(sid, code) =>
        self.pending_actions.push(StopSending(stream_id=sid, code~))
      @session.CloseSession(code, reason) =>
        self.pending_actions.push(CloseSession(code~, reason~))
      @session.ReleaseStream(_) => ()
    }
  }
}

///|
fn LunaClient::build_auth_param(self : LunaClient) -> Array[@wire.MessageParam] {
  if self.auth_jwt.is_empty() {
    return []
  }
  let raw = if !self.auth_alias_registered {
    self.auth_alias_registered = true
    @wire.encode_auth_token(
      Register(
        alias_id=self.auth_alias_id,
        token_type=@wire.auth_token_type_out_of_band,
        token_value=self.auth_jwt,
      ),
    )
  } else {
    @wire.encode_auth_token(UseAlias(alias_id=self.auth_alias_id))
  }
  [{ ptype: @wire.param_authorization_token, value: @wire.LenBytes(raw), }]
}

///|
/// Rotate the client's JWT token (allocating a fresh alias on the next MOQT request).
pub fn LunaClient::rotate_auth_jwt(self : LunaClient, new_jwt : Bytes) -> Unit {
  self.auth_jwt = new_jwt
  self.auth_alias_registered = false
  self.auth_alias_id += 1UL
}

///|
/// Emit the initial client `SETUP` control stream bytes (embedding `AUTHORIZATION_TOKEN` if set).
pub fn LunaClient::start_handshake(
  self : LunaClient,
) -> Bytes raise @wire.WireError {
  let extra : Array[@wire.KeyValuePair] = []
  if !self.auth_jwt.is_empty() {
    let tok_bytes = @wire.encode_auth_token(
      UseValue(
        token_type=@wire.auth_token_type_out_of_band,
        token_value=self.auth_jwt,
      ),
    )
    extra.push(BytesPair(@wire.setup_opt_authorization_token, tok_bytes))
  }
  let setup_bytes = self.moqt.build_setup(extra_options=extra)
  self.pending_actions.push(OpenControlStream(setup_bytes))
  setup_bytes
}

///|
/// Send `PUBLISH` for a local media track and return its client bidirectional stream ID.
pub fn LunaClient::publish_track(
  self : LunaClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
  track_properties~ : Array[@wire.KeyValuePair] = [],
) -> UInt64? {
  let sid = self.alloc_bidi()
  let rid = self.moqt.next_request_id()
  let params = self.build_auth_param()
  let ok = self.moqt.send_request(
    sid,
    @wire.ControlMsg::Publish(
      request_id=rid,
      track~,
      track_alias~,
      params~,
      track_properties~,
    ),
  )
  self.drain_moqt_actions()
  if ok {
    self.pending_sub_count += 1
    Some(sid)
  } else {
    None
  }
}

///|
/// Send `SUBSCRIBE` for a remote track (optionally starting `PAUSED=1` for Dynacast warm standby).
pub fn LunaClient::subscribe_track(
  self : LunaClient,
  track : @wire.FullTrackName,
  paused~ : Bool = false,
  rendezvous_timeout_ms~ : UInt64 = 0UL,
) -> UInt64? {
  let sid = self.alloc_bidi()
  let rid = self.moqt.next_request_id()
  let params = self.build_auth_param()
  if paused {
    params.push({ ptype: @wire.param_paused, value: @wire.U8(b'\x01'), })
  }
  if rendezvous_timeout_ms > 0UL {
    params.push({
      ptype: @wire.param_rendezvous_timeout,
      value: @wire.VarInt(rendezvous_timeout_ms),
    })
  }
  let ok = self.moqt.send_request(
    sid,
    @wire.ControlMsg::Subscribe(request_id=rid, track~, params~),
  )
  self.drain_moqt_actions()
  if ok {
    self.pending_sub_count += 1
    Some(sid)
  } else {
    None
  }
}

///|
/// Subscribe to a LunaCast room's auto-synthesized MSF Catalog track `lunacast/v1/room/<id>/catalog`.
pub fn LunaClient::subscribe_room_catalog(
  self : LunaClient,
  room_id : Bytes,
) -> UInt64? {
  let ctr = @msf.room_catalog_track(room_id) catch { _ => return None }
  self.catalog_track = Some(ctr)
  self.subscribe_track(ctr, rendezvous_timeout_ms=5_000UL)
}

///|
/// Dynamically pause/resume a subscription or request a fresh keyframe (`REQUEST_UPDATE`).
pub fn LunaClient::update_subscription_pause(
  self : LunaClient,
  stream_id : UInt64,
  paused : Bool,
  request_keyframe~ : Bool = false,
) -> Bool {
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_paused,
      value: @wire.U8(if paused { b'\x01' } else { b'\x00' }),
    },
  ]
  if !paused && request_keyframe {
    params.push({
      ptype: @wire.param_new_group_request,
      value: @wire.VarInt(0UL),
    })
  }
  let ok = self.moqt.send_request_update(stream_id, params) is Some(_)
  self.drain_moqt_actions()
  ok
}

///|
/// Encode one video/audio media frame with LOC Object Properties into a single Subgroup stream
/// (`OpenUniDataStream` action ready for `WebTransport.createUnidirectionalStream()` or QMUX).
pub fn LunaClient::publish_loc_frame(
  self : LunaClient,
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  payload : BytesView,
  timestamp_us~ : UInt64 = 0UL,
  is_keyframe~ : Bool = false,
  audio_level_dbov? : Byte,
  priority~ : Byte = b'\x80',
  end_of_group~ : Bool = false,
) -> Bytes raise {
  let pbuf = Buffer(capacity=32)
  let meta = match audio_level_dbov {
    Some(dbov) =>
      @loc.LocFastMeta::build(
        timescale=1_000_000UL,
        timestamp=timestamp_us,
        audio_level=dbov,
      )
    None => {
      let b0 = @loc.frame_marking_byte0(
        start_of_frame=true,
        end_of_frame=true,
        independent=is_keyframe,
        discardable=!is_keyframe,
        base_layer_sync=is_keyframe,
        temporal_id=b'\x00',
      )
      let mark = Bytes::from_array([b0])
      @loc.LocFastMeta::build(
        timescale=1_000_000UL,
        timestamp=timestamp_us,
        marking=mark[:],
      )
    }
  }
  @loc.encode_loc_properties(pbuf, meta)
  let props_bytes = pbuf.to_bytes()
  let hdr : @wire.SubgroupHeader = {
    has_properties: props_bytes.length() > 0,
    subgroup_id_mode: @wire.Zero,
    end_of_group,
    default_priority: false,
    first_object: object_id == 0UL,
    track_alias,
    group_id,
    subgroup_id: 0UL,
    priority,
  }
  let out = Buffer(capacity=48 + props_bytes.length() + payload.length())
  @wire.encode_subgroup_header(out, hdr)
  let sw = @wire.SubgroupWriter::new(hdr)
  sw.write_object(out, object_id, props_bytes[:], payload)
  let wire = out.to_bytes()
  self.pending_actions.push(OpenUniDataStream(data=wire, fin=true))
  wire
}

///|
fn LunaClient::handle_complete_object(
  self : LunaClient,
  track : @wire.FullTrackName,
  group_id : UInt64,
  subgroup_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  payload : Bytes,
  now_local_us : Int64,
) -> Unit {
  if self.catalog_track == Some(track) {
    let comp = @msf.compression_from_properties(props) catch {
      _ => @msf.msf_compression_none
    }
    let doc_opt = Some(@msf.decode_catalog_bytes(payload[:], compression=comp)) catch {
      _ => None
    }
    match doc_opt {
      Some(@msf.Independent(cat)) => {
        self.current_catalog = Some(cat)
        self.pending_events.push(CatalogUpdated(cat.tracks()))
      }
      Some(@msf.Delta(delta)) =>
        if self.current_catalog is Some(cur) {
          if (Some(@msf.apply_delta(cur, delta)) catch { _ => None })
            is Some(next_cat) {
            self.current_catalog = Some(next_cat)
            self.pending_events.push(CatalogUpdated(next_cat.tracks()))
          }
        }
      None => ()
    }
    return
  }
  let meta = @loc.parse_loc_properties(props) catch {
    _ => @loc.LocFastMeta::empty()
  }
  let is_audio = meta.has_audio_level()
  let ts_us = match meta.timestamp_us() {
    Some(t) => t.reinterpret_as_int64()
    None => now_local_us
  }
  let is_kf = meta.is_independent() || (group_id > 0UL && object_id == 0UL)
  let sched = self.playhead.schedule_frame(
    ts_us,
    now_local_us,
    is_audio~,
    is_keyframe=is_kf,
  )
  let dbov_opt = if is_audio { Some(meta.audio_level_dbov()) } else { None }
  self.pending_events.push(
    MediaFrame({
      track,
      group_id,
      subgroup_id,
      object_id,
      is_keyframe: is_kf,
      timestamp_us: ts_us,
      audio_level_dbov: dbov_opt,
      schedule: sched,
      payload,
    }),
  )
}

///|
fn LunaClient::ingest_chunk(
  self : LunaClient,
  stream_id : UInt64,
  ch : @wire.ObjectChunk,
  now_local_us : Int64,
) -> Unit {
  if ch.status != @wire.obj_status_normal {
    return
  }
  guard self.moqt.rx_track_for_alias(ch.track_alias) is Some(tr) else { return }
  if ch.offset == 0 && ch.data.length() == ch.payload_len {
    self.handle_complete_object(
      tr,
      ch.group_id,
      ch.subgroup_id,
      ch.object_id,
      ch.properties,
      ch.data.to_owned(),
      now_local_us,
    )
    return
  }
  if ch.offset == 0 {
    if ch.payload_len > 4_194_304 {
      return
    }
    let b = Buffer(capacity=ch.payload_len)
    b.write_bytesview(ch.data)
    self.rx_partial[stream_id] = (
      ch.group_id,
      ch.object_id,
      b,
      ch.payload_len,
      ch.properties.to_owned(),
    )
  } else if self.rx_partial.get(stream_id)
    is Some((gid, oid, b, total, props_owned)) &&
    gid == ch.group_id &&
    oid == ch.object_id {
    b.write_bytesview(ch.data)
    if b.length() >= total {
      self.rx_partial.remove(stream_id)
      self.handle_complete_object(
        tr,
        gid,
        ch.subgroup_id,
        oid,
        props_owned[:],
        b.to_bytes(),
        now_local_us,
      )
    }
  }
}

///|
fn LunaClient::drain_moqt_events(self : LunaClient) -> Unit {
  for ev in self.moqt.take_events() {
    match ev {
      @session.SetupComplete(_) => self.pending_events.push(Connected)
      @session.ResponseReceived(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::RequestOk(..) =>
            self.pending_events.push(PublishAccepted(stream_id~))
          @wire.ControlMsg::SubscribeOk(track_alias~, ..) => {
            if self.pending_sub_count > 0 {
              self.pending_sub_count -= 1
            }
            self.pending_events.push(
              SubscribeAccepted(stream_id~, track_alias~),
            )
          }
          @wire.ControlMsg::RequestError(error_code~, reason~, ..) => {
            if self.pending_sub_count > 0 {
              self.pending_sub_count -= 1
            }
            self.pending_events.push(
              RequestRejected(stream_id~, code=error_code, reason~),
            )
          }
          _ => ()
        }
      @session.GoawayReceived(new_session_uri~, timeout_ms~) =>
        self.pending_events.push(Goaway(new_session_uri~, timeout_ms~))
      _ => ()
    }
  }
}

///|
fn LunaClient::flush_early_uni(self : LunaClient) -> Unit {
  if self.early_uni.is_empty() {
    return
  }
  let mut i = 0
  while i < self.early_uni.length() {
    let (esid, ealias, ebuf, efin, enow) = self.early_uni[i]
    if self.moqt.rx_track_for_alias(ealias) is Some(_) {
      ignore(self.early_uni.remove(i))
      let wire = ebuf.to_bytes()
      self.moqt.on_uni_stream_data(esid, wire[:], efin, ch => {
        self.ingest_chunk(esid, ch, enow)
      })
      if efin {
        self.rx_partial.remove(esid)
      }
    } else {
      i += 1
    }
  }
  if self.pending_sub_count <= 0 {
    self.early_uni.clear()
  }
}

///|
pub fn LunaClient::on_bidi_data(
  self : LunaClient,
  stream_id : UInt64,
  data : BytesView,
  fin : Bool,
) -> Unit {
  self.moqt.on_bidi_stream_data(stream_id, data, fin)
  self.drain_moqt_events()
  self.flush_early_uni()
  self.drain_moqt_events()
  self.drain_moqt_actions()
}

///|
pub fn LunaClient::on_uni_data(
  self : LunaClient,
  stream_id : UInt64,
  data : BytesView,
  fin : Bool,
  now_local_us~ : Int64 = 0L,
) -> Unit {
  // Append to existing early-arrival stream if buffered awaiting `SUBSCRIBE_OK`.
  for i = 0; i < self.early_uni.length(); i = i + 1 {
    let (esid, ealias, ebuf, _efin, _enow) = self.early_uni[i]
    if esid == stream_id {
      if ebuf.length() + data.length() <= 131_072 {
        ebuf.write_bytesview(data)
      }
      self.early_uni[i] = (esid, ealias, ebuf, fin, now_local_us)
      return
    }
  }
  // Hold a newly arrived Subgroup stream whose TrackAlias is not yet bound while SUBSCRIBE is in flight.
  if self.moqt.state() == @session.Established && self.pending_sub_count > 0 {
    let parsed_opt = @wire.parse_uni_stream_header(data) catch { _ => None }
    if parsed_opt is Some((Subgroup(h), _)) &&
      self.moqt.rx_track_for_alias(h.track_alias) is None {
      if self.early_uni.length() >= 16 {
        ignore(self.early_uni.remove(0))
      }
      let buf = Buffer(capacity=data.length())
      buf.write_bytesview(data)
      self.early_uni.push((stream_id, h.track_alias, buf, fin, now_local_us))
      return
    }
  }
  self.moqt.on_uni_stream_data(stream_id, data, fin, ch => {
    self.ingest_chunk(stream_id, ch, now_local_us)
  })
  if fin {
    self.rx_partial.remove(stream_id)
  }
  self.drain_moqt_events()
  self.drain_moqt_actions()
}

///|
pub fn LunaClient::on_datagram(
  self : LunaClient,
  data : BytesView,
  now_local_us~ : Int64 = 0L,
) -> Unit {
  self.moqt.on_datagram(data, ch => self.ingest_chunk(0UL, ch, now_local_us))
  self.drain_moqt_events()
  self.drain_moqt_actions()
}

///|
pub fn LunaClient::take_actions(self : LunaClient) -> Array[ClientAction] {
  let out = self.pending_actions.copy()
  self.pending_actions.clear()
  out
}

///|
pub fn LunaClient::take_events(self : LunaClient) -> Array[ClientEvent] {
  let out = self.pending_events.copy()
  self.pending_events.clear()
  out
}

///|
pub fn LunaClient::catalog_tracks(self : LunaClient) -> Array[@msf.MsfTrack] {
  match self.current_catalog {
    Some(c) => c.tracks()
    None => []
  }
}

///|
pub fn LunaClient::clock_offset_us(self : LunaClient) -> Int64 {
  self.playhead.clock_offset_us()
}
