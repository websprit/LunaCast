///|
/// Cross-Target LunaCast MOQT `draft-23` + LOC + MSF Client SDK (`wasm_sdk`):
/// - Compiles identically to `wasm-gc` (browser) and `native` (tests / desktop clients)
/// - Reuses the exact server-verified `moqt/wire`, `moqt/session`, `loc`, and `msf` core packages
/// - Handles:
///   * MOQT `SETUP` (with optional JWT `AUTHORIZATION_TOKEN` & compliant §8.8 alias state machine)
///   * Publishing LOC-framed video/audio objects with RFC 9626 Frame Marking + RFC 6464 Audio Level
///   * Subscribing to tracks and auto-decoding `lunacast/v1/room/<id>/catalog` MSF snapshots & deltas
///   * `SlewClock` (500 ppm) + `SharedSyncPlayhead` AV scheduling on every decoded media frame
///   * Bounded `rx_partial` + `early_uni` stream reset / stop-sending lifecycle management

///|
let max_client_object_bytes : Int32 = 4_194_304

///|
let max_client_rx_partial_total_bytes : Int32 = 8_388_608

///|
let max_early_uni_stream_bytes : Int32 = 525_312

///|
let max_early_uni_streams : Int32 = 16

///|
priv enum AuthAliasState {
  Unregistered
  RegisterInFlight(stream_id~ : UInt64, alias_id~ : UInt64)
  Confirmed(alias_id~ : UInt64)
}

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
  TrackEnded(stream_id~ : UInt64, status_code~ : UInt64, reason~ : Bytes)
  PublisherUpdateRequested(
    stream_id~ : UInt64,
    paused~ : Bool?,
    request_keyframe~ : Bool,
    requested_group~ : UInt64,
  )
  RepairRequested(
    stream_id~ : UInt64,
    track~ : @wire.FullTrackName,
    group_id~ : UInt64,
    object_id~ : UInt64,
  )
  RepairFrame(
    stream_id~ : UInt64,
    track~ : @wire.FullTrackName,
    group_id~ : UInt64,
    object_id~ : UInt64,
    timestamp_us~ : Int64,
    payload~ : Bytes,
  )
  CatalogUpdated(Array[@msf.MsfTrack])
  EventTimelineUpdated(
    track~ : @wire.FullTrackName,
    group_id~ : UInt64,
    object_id~ : UInt64,
    records~ : Array[@msf.EventRecord],
  )
  SubgroupAborted(
    track~ : @wire.FullTrackName,
    group_id~ : UInt64,
    subgroup_id~ : UInt64,
    code~ : UInt64,
  )
  MediaFrame(DecodedMediaFrame)
  Goaway(new_session_uri~ : Bytes, timeout_ms~ : UInt64)
}

///|
pub struct LunaClient {
  priv moqt : @session.MoqtSession
  priv target_buffer_ms : Int64
  priv default_playhead : SharedSyncPlayhead
  /// Per-publisher (`track_ns`) isolated `SharedSyncPlayhead` map (bounded at 128 publishers)
  /// so independent participant media clocks never cross-contaminate `SlewClock` / `DropLate`.
  priv playheads : Map[String, SharedSyncPlayhead]
  priv playhead_order : Array[String]
  priv mut last_playhead_key : String
  priv mut next_bidi_sid : UInt64
  priv mut catalog_track : @wire.FullTrackName?
  priv mut current_catalog : @msf.MsfCatalog?
  /// Prebuilt set of known audio track keys from the active MSF Catalog so E2EE privacy mode
  /// can omit cleartext LOC Audio Level (`0x0C`) without misclassifying audio as video.
  priv audio_track_keys : Map[String, Bool]
  /// Prebuilt set of known MSF `eventtimeline` track keys (from explicit subscription or Catalog).
  priv event_timeline_track_keys : Map[String, Bool]
  /// Monotonic `(group_id, object_id)` high-water mark preventing out-of-order QUIC uni streams
  /// from rolling the room catalog back to an older snapshot/delta.
  priv mut last_catalog_loc : (UInt64, UInt64)?
  priv mut auth_state : AuthAliasState
  priv mut next_auth_alias_id : UInt64
  priv pending_delete_aliases : Array[UInt64]
  priv mut auth_jwt : Bytes
  priv pending_actions : Array[ClientAction]
  priv pending_events : Array[ClientEvent]
  priv rx_partial : Map[UInt64, (UInt64, UInt64, Buffer, Int32, Bytes, UInt64)]
  priv mut rx_partial_bytes : Int32
  priv pending_sub_sids : Array[UInt64]
  /// Active local `PUBLISH` lanes mapped as `pub_sid -> (track_alias, opened_subgroup_streams)`.
  priv pub_lanes : Map[UInt64, (UInt64, UInt64)]
  priv published_tracks : Map[UInt64, @wire.FullTrackName]
  priv repair_rx : Map[UInt64, PendingRepair]
  priv repair_tx : Map[UInt64, RepairTarget]
  priv pub_awaiting_initial_ok : Map[UInt64, Bool]
  priv mut uses_explicit_publish : Bool
  priv sub_sid_alias : Map[UInt64, UInt64]
  priv closing_sub_alias : Map[UInt64, UInt64]
  /// Bounded hold buffer for Subgroup uni streams arriving ahead of `SUBSCRIBE_OK` (QUIC stream race).
  priv early_uni : Array[(UInt64, UInt64, Buffer, Bool, Int64)]
  priv discarded_early_sids : Array[UInt64]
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
      max_data_streams=256,
      max_request_streams=64,
      implementation=b"lunacast-wasm-sdk/0.2.0",
    ),
    target_buffer_ms,
    default_playhead: SharedSyncPlayhead::new(target_buffer_ms~),
    playheads: Map([]),
    playhead_order: [],
    last_playhead_key: "",
    next_bidi_sid: 0UL,
    catalog_track: None,
    current_catalog: None,
    audio_track_keys: Map([]),
    event_timeline_track_keys: Map([]),
    last_catalog_loc: None,
    auth_state: Unregistered,
    next_auth_alias_id: 1UL,
    pending_delete_aliases: [],
    auth_jwt,
    pending_actions: [],
    pending_events: [],
    rx_partial: Map([]),
    rx_partial_bytes: 0,
    pending_sub_sids: [],
    pub_lanes: Map([]),
    published_tracks: Map([]),
    repair_rx: Map([]),
    repair_tx: Map([]),
    pub_awaiting_initial_ok: Map([]),
    uses_explicit_publish: false,
    sub_sid_alias: Map([]),
    closing_sub_alias: Map([]),
    early_uni: [],
    discarded_early_sids: [],
  }
}

///|
fn LunaClient::alloc_bidi(self : LunaClient) -> UInt64 {
  let sid = self.next_bidi_sid
  self.next_bidi_sid += 4UL
  sid
}

///|
fn LunaClient::remove_pending_sub_sid(self : LunaClient, sid : UInt64) -> Bool {
  for i = 0; i < self.pending_sub_sids.length(); i = i + 1 {
    if self.pending_sub_sids[i] == sid {
      ignore(self.pending_sub_sids.remove(i))
      return true
    }
  }
  false
}

///|
fn LunaClient::reclaim_sub_alias_streams(
  self : LunaClient,
  alias_id : UInt64,
) -> Unit {
  let stale_sids : Array[UInt64] = []
  for usid, entry in self.rx_partial {
    if entry.5 == alias_id {
      stale_sids.push(usid)
    }
  }
  for usid in stale_sids {
    self.drop_rx_partial(usid)
    ignore(self.moqt.stop_data_stream(usid, code=@wire.reset_cancelled))
  }
  let mut i = 0
  while i < self.early_uni.length() {
    let (esid, ealias, _, efin, _) = self.early_uni[i]
    if ealias == alias_id {
      ignore(self.early_uni.remove(i))
      if !efin {
        self.pending_actions.push(
          StopSending(stream_id=esid, code=@wire.reset_cancelled),
        )
      }
      self.mark_discarded_early_sid(esid)
    } else {
      i += 1
    }
  }
}

///|
fn LunaClient::mark_discarded_early_sid(
  self : LunaClient,
  sid : UInt64,
) -> Unit {
  if self.discarded_early_sids.contains(sid) {
    return
  }
  if self.discarded_early_sids.length() >= 32 {
    ignore(self.discarded_early_sids.remove(0))
  }
  self.discarded_early_sids.push(sid)
}

///|
fn LunaClient::drop_rx_partial(self : LunaClient, sid : UInt64) -> Unit {
  if self.rx_partial.get(sid) is Some((_, _, b, _, _, _)) {
    self.rx_partial_bytes -= b.length()
    if self.rx_partial_bytes < 0 {
      self.rx_partial_bytes = 0
    }
    self.rx_partial.remove(sid)
  }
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
      @session.ReleaseStream(sid) => self.drop_rx_partial(sid)
    }
  }
}

///|
/// Build compliant `draft-23` §8.8 `AUTHORIZATION_TOKEN` parameters for `stream_id`:
/// - Never emits `USE_ALIAS` before `SETUP` completes or before the `REGISTER` response is confirmed
///   on its originating bidirectional stream (preventing cross-stream `UNKNOWN_AUTH_TOKEN_ALIAS`).
/// - Respects `peer_max_auth_token_cache_size`, falling back to `USE_VALUE` when peer cache is 0/small.
/// - Emits `DELETE(old_alias)` ahead of re-registration after `rotate_auth_jwt`.
fn LunaClient::build_auth_params(
  self : LunaClient,
  stream_id : UInt64,
) -> Array[@wire.MessageParam] {
  if self.auth_jwt.is_empty() {
    return []
  }
  let out : Array[@wire.MessageParam] = []
  let established = self.moqt.state() == @session.Established
  if established {
    while !self.pending_delete_aliases.is_empty() {
      let old_aid = self.pending_delete_aliases.remove(0)
      let del_raw = @wire.encode_auth_token(Delete(alias_id=old_aid))
      out.push({
        ptype: @wire.param_authorization_token,
        value: @wire.LenBytes(del_raw),
      })
    }
  }
  let entry_cost = @wire.auth_token_cache_entry_size(self.auth_jwt.length())
  let can_cache = established &&
    entry_cost <= self.moqt.peer_max_auth_token_cache_size()
  let tok_raw = match self.auth_state {
    Confirmed(alias_id~) if established =>
      @wire.encode_auth_token(UseAlias(alias_id~))
    Unregistered if can_cache => {
      let aid = self.next_auth_alias_id
      self.next_auth_alias_id += 1UL
      self.auth_state = RegisterInFlight(stream_id~, alias_id=aid)
      @wire.encode_auth_token(
        Register(
          alias_id=aid,
          token_type=@wire.auth_token_type_out_of_band,
          token_value=self.auth_jwt,
        ),
      )
    }
    _ =>
      @wire.encode_auth_token(
        UseValue(
          token_type=@wire.auth_token_type_out_of_band,
          token_value=self.auth_jwt,
        ),
      )
  }
  out.push({
    ptype: @wire.param_authorization_token,
    value: @wire.LenBytes(tok_raw),
  })
  out
}

///|
/// Rotate the client's JWT token, queueing `DELETE` for any active alias on the next MOQT request.
pub fn LunaClient::rotate_auth_jwt(self : LunaClient, new_jwt : Bytes) -> Unit {
  match self.auth_state {
    Confirmed(alias_id~) | RegisterInFlight(alias_id~, ..) =>
      if !self.pending_delete_aliases.contains(alias_id) {
        self.pending_delete_aliases.push(alias_id)
      }
    Unregistered => ()
  }
  self.auth_jwt = new_jwt
  self.auth_state = Unregistered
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
  let params = self.build_auth_params(sid)
  let eff_props = track_properties.copy()
  let mut has_dyn_groups = false
  for kv in eff_props {
    if kv.key() == @wire.prop_dynamic_groups {
      has_dyn_groups = true
      break
    }
  }
  if !has_dyn_groups {
    eff_props.push(IntPair(@wire.prop_dynamic_groups, 1UL))
  }
  let ok = self.moqt.send_request(
    sid,
    @wire.ControlMsg::Publish(
      request_id=rid,
      track~,
      track_alias~,
      params~,
      track_properties=eff_props,
    ),
  )
  if !ok {
    if self.auth_state is RegisterInFlight(stream_id=rsid, ..) && rsid == sid {
      self.auth_state = Unregistered
    }
  }
  self.drain_moqt_actions()
  if ok {
    self.uses_explicit_publish = true
    self.pub_lanes[sid] = (track_alias, 0UL)
    self.published_tracks[sid] = track
    self.pub_awaiting_initial_ok[sid] = true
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
  delivery_timeout_ms~ : UInt64 = 0UL,
) -> UInt64? {
  let sid = self.alloc_bidi()
  let rid = self.moqt.next_request_id()
  let params = self.build_auth_params(sid)
  if paused {
    params.push({ ptype: @wire.param_paused, value: @wire.U8(b'\x01'), })
  }
  if rendezvous_timeout_ms > 0UL {
    params.push({
      ptype: @wire.param_rendezvous_timeout,
      value: @wire.VarInt(rendezvous_timeout_ms),
    })
  }
  if delivery_timeout_ms > 0UL {
    params.push({
      ptype: @wire.param_object_delivery_timeout,
      value: @wire.VarInt(delivery_timeout_ms),
    })
  }
  let ok = self.moqt.send_request(
    sid,
    @wire.ControlMsg::Subscribe(request_id=rid, track~, params~),
  )
  if !ok {
    if self.auth_state is RegisterInFlight(stream_id=rsid, ..) && rsid == sid {
      self.auth_state = Unregistered
    }
  }
  self.drain_moqt_actions()
  if ok {
    self.pending_sub_sids.push(sid)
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
  self.current_catalog = None
  self.last_catalog_loc = None
  self.subscribe_track(ctr, rendezvous_timeout_ms=30_000UL)
}

///|
/// Gracefully terminate a locally published track (`PUBLISH_DONE` + FIN) with the exact number of
/// opened Subgroup streams (`draft-23` §9.9), or fall back to `cancel_request` if `REQUEST_OK` has
/// not yet arrived from the server (preventing zombie catalog tracks on 1-RTT stop).
pub fn LunaClient::unpublish_track(
  self : LunaClient,
  stream_id : UInt64,
  status_code~ : UInt64 = @wire.pub_done_track_ended,
  stream_count? : UInt64,
  reason~ : Bytes = b"track ended",
) -> Bool {
  let tracked_count = match self.pub_lanes.get(stream_id) {
    Some((_alias_id, cnt)) => {
      self.release_repairs(stream_id)
      self.published_tracks.remove(stream_id)
      self.pub_lanes.remove(stream_id)
      self.pub_awaiting_initial_ok.remove(stream_id)
      cnt
    }
    None => 0UL
  }
  let final_count = stream_count.unwrap_or(tracked_count)
  let mut ok = self.moqt.send_publish_done(
    stream_id,
    status_code,
    final_count,
    reason~,
  )
  if !ok {
    ok = self.moqt.cancel_request(stream_id)
  }
  self.drain_moqt_actions()
  ok
}

///|
/// Cancel an active remote track subscription (`RESET_STREAM` + `STOP_SENDING`), reclaiming any
/// in-flight partial Subgroup buffers, `MoqtSession` `data_count` slots, and `early_uni` entries.
pub fn LunaClient::unsubscribe_track(
  self : LunaClient,
  stream_id : UInt64,
) -> Bool {
  self.release_repairs(stream_id)
  ignore(self.remove_pending_sub_sid(stream_id))
  let alias_opt = match self.sub_sid_alias.get(stream_id) {
    Some(a) => Some(a)
    None => self.closing_sub_alias.get(stream_id)
  }
  self.sub_sid_alias.remove(stream_id)
  self.closing_sub_alias.remove(stream_id)
  let ok = self.moqt.cancel_request(stream_id)
  if alias_opt is Some(alias_id) &&
    self.moqt.rx_track_for_alias(alias_id) is None {
    self.reclaim_sub_alias_streams(alias_id)
  }
  self.flush_early_uni()
  self.drain_moqt_actions()
  ok
}

///|
/// Dynamically pause/resume a subscription or request a fresh keyframe (`REQUEST_UPDATE`).
pub fn LunaClient::update_subscription_pause(
  self : LunaClient,
  stream_id : UInt64,
  paused : Bool,
  request_keyframe~ : Bool = false,
  requested_group~ : UInt64 = 0UL,
) -> Bool {
  let params = self.build_auth_params(stream_id)
  params.push({
    ptype: @wire.param_paused,
    value: @wire.U8(if paused { b'\x01' } else { b'\x00' }),
  })
  if !paused && request_keyframe {
    params.push({
      ptype: @wire.param_new_group_request,
      value: @wire.VarInt(requested_group),
    })
  }
  let ok = self.moqt.send_request_update(stream_id, params) is Some(_)
  self.drain_moqt_actions()
  ok
}

///|
/// The browser opens one independent stream per frame. Reusing subgroup
/// zero for later objects tells the relay to replace the still-in-flight
/// keyframe stream. Give each new stream its own subgroup within the GOP
/// and mark its first object, including nonzero IDs (draft-23 §2.2).
fn frame_subgroup_header(
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  has_properties : Bool,
  priority : Byte,
  end_of_group : Bool,
) -> @wire.SubgroupHeader {
  {
    has_properties,
    subgroup_id_mode: if object_id == 0UL {
      Zero
    } else {
      Explicit
    },
    end_of_group,
    default_priority: false,
    first_object: true,
    track_alias,
    group_id,
    subgroup_id: object_id,
    priority,
  }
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
  omit_video_marking~ : Bool = false,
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
    None if omit_video_marking =>
      @loc.LocFastMeta::build(timescale=1_000_000UL, timestamp=timestamp_us)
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
  let hdr = frame_subgroup_header(
    track_alias,
    group_id,
    object_id,
    props_bytes.length() > 0,
    priority,
    end_of_group,
  )
  let out = Buffer(capacity=48 + props_bytes.length() + payload.length())
  @wire.encode_subgroup_header(out, hdr)
  let sw = @wire.SubgroupWriter::new(hdr)
  sw.write_object(out, object_id, props_bytes[:], payload)
  let wire = out.to_bytes()
  let mut best_sid : UInt64? = None
  for sid, entry in self.pub_lanes {
    if entry.0 == track_alias {
      match best_sid {
        None => best_sid = Some(sid)
        Some(prev) if sid > prev => best_sid = Some(sid)
        _ => ()
      }
    }
  }
  if self.uses_explicit_publish && best_sid is None {
    return wire
  }
  if best_sid is Some(sid) && self.pub_lanes.get(sid) is Some((al, cnt)) {
    self.pub_lanes[sid] = (al, cnt + 1UL)
  }
  self.pending_actions.push(OpenUniDataStream(data=wire, fin=true))
  wire
}

///|
/// Plan A (Control/Data Split) TX Header Encoder: encodes ONLY the MOQT `SUBGROUP_HEADER` (when
/// `include_subgroup_header == true`) + `object_id_delta` + LOC-05 properties + `payload_len`
/// (~20..30 bytes total) without ever crossing the Wasm boundary with media payload bytes!
pub fn LunaClient::encode_loc_frame_header(
  self : LunaClient,
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  prev_object_id_opt : UInt64?,
  payload_len : Int32,
  timestamp_us~ : UInt64,
  is_keyframe~ : Bool = false,
  audio_level_dbov? : Byte,
  omit_video_marking~ : Bool = false,
  priority~ : Byte = b'\x80',
  end_of_group~ : Bool = false,
  include_subgroup_header~ : Bool = true,
  temporal_id~ : Byte = b'\x00',
  reference_frame~ : Bool = false,
) -> Bytes raise {
  let pbuf = Buffer(capacity=24)
  let meta = match audio_level_dbov {
    Some(dbov) =>
      @loc.LocFastMeta::build(
        timescale=1_000_000UL,
        timestamp=timestamp_us,
        audio_level=dbov,
      )
    None if omit_video_marking =>
      @loc.LocFastMeta::build(timescale=1_000_000UL, timestamp=timestamp_us)
    None => {
      let b0 = @loc.frame_marking_byte0(
        start_of_frame=true,
        end_of_frame=true,
        independent=is_keyframe,
        discardable=!is_keyframe && !reference_frame,
        base_layer_sync=is_keyframe,
        temporal_id~,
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
  let out = Buffer(capacity=48 + props_bytes.length())
  if include_subgroup_header {
    let hdr = frame_subgroup_header(
      track_alias,
      group_id,
      object_id,
      props_bytes.length() > 0,
      priority,
      end_of_group,
    )
    @wire.encode_subgroup_header(out, hdr)
    let mut best_sid : UInt64? = None
    for sid, entry in self.pub_lanes {
      if entry.0 == track_alias {
        match best_sid {
          None => best_sid = Some(sid)
          Some(prev) if sid > prev => best_sid = Some(sid)
          _ => ()
        }
      }
    }
    if best_sid is Some(sid) && self.pub_lanes.get(sid) is Some((al, cnt)) {
      self.pub_lanes[sid] = (al, cnt + 1UL)
    }
  }
  let delta = match prev_object_id_opt {
    Some(prev) if !include_subgroup_header =>
      if object_id > prev {
        object_id - prev - 1UL
      } else {
        0UL
      }
    _ => object_id
  }
  @wire.write_varint(out, delta)
  @wire.write_varint(out, props_bytes.length().to_uint64())
  if props_bytes.length() > 0 {
    out.write_bytesview(props_bytes[:])
  }
  @wire.write_varint(out, payload_len.to_uint64())
  out.to_bytes()
}

///|
/// Plan A (Control/Data Split) RX Metadata Scheduler: parses only the ~16B LOC-05 properties and
/// runs `SharedSyncPlayhead` / `SlewClock` in Wasm while media payload stays zero-copy in JS!
pub fn LunaClient::schedule_loc_meta(
  self : LunaClient,
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  now_local_us : Int64,
) -> DecodedMediaFrame? {
  guard self.moqt.rx_track_for_alias(track_alias) is Some(tr) else {
    return None
  }
  if self.catalog_track is Some(cat_tr) && cat_tr == tr {
    return None
  }
  let meta = @loc.parse_loc_properties(props) catch {
    _ => @loc.LocFastMeta::empty()
  }
  let is_audio = meta.has_audio_level() ||
    (!meta.has_video_marking() && self.is_known_audio_track(tr))
  let is_keyframe = if meta.has_video_marking() {
    meta.is_independent()
  } else {
    group_id > 0UL && object_id == 0UL
  }
  let media_ts_us = match meta.timestamp_us() {
    Some(t) =>
      if t > 0x7FFF_FFFF_FFFF_FFFFUL {
        0x7FFF_FFFF_FFFF_FFFFL
      } else {
        t.reinterpret_as_int64()
      }
    None => now_local_us
  }
  let ns_key = format_track_ns_string(tr.track_ns)
  let playhead = if ns_key == "" {
    self.default_playhead
  } else {
    self.last_playhead_key = ns_key
    match self.playheads.get(ns_key) {
      Some(existing) => existing
      None => {
        if self.playhead_order.length() >= 128 {
          let old_key = self.playhead_order.remove(0)
          self.playheads.remove(old_key)
        }
        let created = SharedSyncPlayhead::new(
          target_buffer_ms=self.target_buffer_ms,
        )
        self.playheads[ns_key] = created
        self.playhead_order.push(ns_key)
        created
      }
    }
  }
  let schedule = playhead.schedule_frame(
    media_ts_us,
    now_local_us,
    is_audio~,
    is_keyframe~,
  )
  Some({
    track: tr,
    group_id,
    subgroup_id,
    object_id,
    is_keyframe,
    timestamp_us: media_ts_us,
    audio_level_dbov: loc_audio_level_byte(meta),
    schedule,
    payload: b"",
  })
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
        if self.last_catalog_loc is Some((prev_g, prev_o)) &&
          (group_id < prev_g || (group_id == prev_g && object_id <= prev_o)) {
          return
        }
        self.current_catalog = Some(cat)
        self.rebuild_audio_track_cache(cat, track.track_ns)
        self.last_catalog_loc = Some((group_id, object_id))
        self.pending_events.push(CatalogUpdated(cat.tracks()))
      }
      Some(@msf.Delta(delta)) =>
        // MSF deltas are stateful and MUST arrive strictly contiguously (`object_id == prev_o + 1`
        // within the same group); out-of-order/gapped deltas are ignored until the next snapshot.
        if self.current_catalog is Some(cur) &&
          self.last_catalog_loc is Some((prev_g, prev_o)) &&
          group_id == prev_g &&
          object_id == prev_o + 1UL {
          let cat_ns = format_track_ns_string(track.track_ns)
          if (Some(@msf.apply_delta(cur, delta, catalog_ns=cat_ns)) catch {
              _ => None
            })
            is Some(next_cat) {
            self.current_catalog = Some(next_cat)
            self.rebuild_audio_track_cache(next_cat, track.track_ns)
            self.last_catalog_loc = Some((group_id, object_id))
            self.pending_events.push(CatalogUpdated(next_cat.tracks()))
          }
        }
      None => ()
    }
    return
  }
  if self.try_deliver_event_timeline_object(
      track, group_id, object_id, props, payload,
    ) {
    return
  }
  let meta = @loc.parse_loc_properties(props) catch {
    _ => @loc.LocFastMeta::empty()
  }
  let is_audio = meta.has_audio_level() ||
    (!meta.has_video_marking() && self.is_known_audio_track(track))
  let ts_us = match meta.timestamp_us() {
    Some(t) =>
      if t > 0x7FFF_FFFF_FFFF_FFFFUL {
        0x7FFF_FFFF_FFFF_FFFFL
      } else {
        t.reinterpret_as_int64()
      }
    None => now_local_us
  }
  let is_kf = if meta.has_video_marking() {
    meta.is_independent()
  } else {
    group_id > 0UL && object_id == 0UL
  }
  let ns_key = format_track_ns_string(track.track_ns)
  let ph = if ns_key == "" {
    self.default_playhead
  } else {
    self.last_playhead_key = ns_key
    match self.playheads.get(ns_key) {
      Some(existing) => existing
      None => {
        if self.playhead_order.length() >= 128 {
          let old_key = self.playhead_order.remove(0)
          self.playheads.remove(old_key)
        }
        let created = SharedSyncPlayhead::new(
          target_buffer_ms=self.target_buffer_ms,
        )
        self.playheads[ns_key] = created
        self.playhead_order.push(ns_key)
        created
      }
    }
  }
  let sched = ph.schedule_frame(
    ts_us,
    now_local_us,
    is_audio~,
    is_keyframe=is_kf,
  )
  let dbov_opt = loc_audio_level_byte(meta)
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
