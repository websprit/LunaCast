///|
/// Cross-Target LunaCast MOQT `draft-23` + LOC + MSF Client SDK (`wasm_sdk`):
/// - Compiles identically to `wasm-gc` (browser) and `native` (tests / desktop clients)
/// - Reuses the exact server-verified `moqt/wire`, `moqt/session`, `loc`, and `msf` core packages
/// - Handles:
///   * MOQT `SETUP` (with optional JWT `AUTHORIZATION_TOKEN` & compliant §8.8 alias state machine)
///   * Publishing LOC-framed video/audio objects with RFC 9626 Frame Marking + RFC 6464 Audio Level
///   * Subscribing to tracks and auto-decoding MSF snapshots & deltas on `catalog` tracks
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
  audio_config : Bytes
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
struct LunaClient {
  moqt : @session.MoqtSession
  target_buffer_ms : Int64
  default_playhead : SharedSyncPlayhead
  /// Per-publisher (`track_ns`) isolated `SharedSyncPlayhead` map (bounded at 128 publishers)
  /// so independent participant media clocks never cross-contaminate `SlewClock` / `DropLate`.
  playheads : Map[String, SharedSyncPlayhead]
  playhead_order : Array[String]
  mut last_playhead_key : String
  mut next_bidi_sid : UInt64
  mut catalog_track : @wire.FullTrackName?
  mut current_catalog : @msf.MsfCatalog?
  /// Prebuilt set of known audio track keys from the active MSF Catalog so E2EE privacy mode
  /// can omit cleartext LOC Audio Level (`0x0C`) without misclassifying audio as video.
  audio_track_keys : Map[String, Bool]
  /// Prebuilt set of known MSF `eventtimeline` track keys (from explicit subscription or Catalog).
  event_timeline_track_keys : Map[String, Bool]
  /// Monotonic `(group_id, object_id)` high-water mark preventing out-of-order QUIC uni streams
  /// from rolling the room catalog back to an older snapshot/delta.
  mut last_catalog_loc : (UInt64, UInt64)?
  mut auth_state : AuthAliasState
  mut next_auth_alias_id : UInt64
  pending_delete_aliases : Array[UInt64]
  mut auth_jwt : Bytes
  pending_actions : Array[ClientAction]
  pending_events : Array[ClientEvent]
  rx_partial : Map[UInt64, (UInt64, UInt64, Buffer, Int32, Bytes, UInt64)]
  mut rx_partial_bytes : Int32
  pending_sub_sids : Array[UInt64]
  /// Active local `PUBLISH` lanes mapped as `pub_sid -> (track_alias, opened_subgroup_streams)`.
  pub_lanes : Map[UInt64, (UInt64, UInt64)]
  published_tracks : Map[UInt64, @wire.FullTrackName]
  repair_rx : Map[UInt64, PendingRepair]
  repair_tx : Map[UInt64, RepairTarget]
  pub_awaiting_initial_ok : Map[UInt64, Bool]
  mut uses_explicit_publish : Bool
  sub_sid_alias : Map[UInt64, UInt64]
  closing_sub_alias : Map[UInt64, UInt64]
  /// Bounded hold buffer for Subgroup uni streams arriving ahead of `SUBSCRIBE_OK` (QUIC stream race).
  early_uni : Array[(UInt64, UInt64, Buffer, Bool, Int64)]
  discarded_early_sids : Array[UInt64]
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
      implementation=b"lunacast-wasm-sdk/0.2.14",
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
  guard self.moqt.take_actions_if_any() is Some(actions) else { return }
  for act in actions {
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
/// Prepare draft-23 §8.8 authorization parameters without changing alias
/// state. The optional ID is committed only when the request is queued.
/// - Never emits `USE_ALIAS` before `SETUP` completes or before the `REGISTER` response is confirmed
///   on its originating bidirectional stream (preventing cross-stream `UNKNOWN_AUTH_TOKEN_ALIAS`).
/// - Respects `peer_max_auth_token_cache_size`, falling back to `USE_VALUE` when peer cache is 0/small.
/// - Emits `DELETE(old_alias)` ahead of re-registration after `rotate_auth_jwt`.
fn LunaClient::build_auth_params(
  self : LunaClient,
) -> (Array[@wire.MessageParam], UInt64?) {
  if self.auth_jwt.is_empty() {
    return ([], None)
  }
  let out : Array[@wire.MessageParam] = []
  let established = self.moqt.state() == @session.Established
  if established {
    for old_aid in self.pending_delete_aliases {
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
  let mut registration = None
  let tok_raw = match self.auth_state {
    Confirmed(alias_id~) if established =>
      @wire.encode_auth_token(UseAlias(alias_id~))
    Unregistered if can_cache => {
      let aid = self.next_auth_alias_id
      registration = Some(aid)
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
  (out, registration)
}

///|
fn LunaClient::commit_sent_auth(
  self : LunaClient,
  stream_id : UInt64,
  registration : UInt64?,
) -> Unit {
  if !self.auth_jwt.is_empty() && self.moqt.state() == @session.Established {
    self.pending_delete_aliases.clear()
  }
  if registration is Some(alias_id) {
    self.next_auth_alias_id += 1UL
    self.auth_state = RegisterInFlight(stream_id~, alias_id~)
  }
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
  let (params, registration) = self.build_auth_params()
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
  self.drain_moqt_actions()
  if ok {
    self.commit_sent_auth(sid, registration)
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
  let (params, registration) = self.build_auth_params()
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
  self.drain_moqt_actions()
  if ok {
    self.commit_sent_auth(sid, registration)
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
  let (params, registration) = self.build_auth_params()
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
  if ok {
    self.commit_sent_auth(stream_id, registration)
  }
  self.drain_moqt_actions()
  ok
}
