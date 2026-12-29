///|
/// Inbound Stream Ingestion, MOQT Lifecycle Event Draining & Early Subgroup Hold Queue
/// for `LunaClient` (`wasm_sdk/client_streams.mbt`).

///|
fn LunaClient::ingest_chunk(
  self : LunaClient,
  stream_id : UInt64,
  ch : @wire.ObjectChunk,
  now_local_us : Int64,
) -> Unit {
  // FETCH uses a Request ID. Its synthetic alias zero must never be
  // interpreted as a live track alias or advance a publisher's clock.
  if ch.delivery == @wire.Fetch {
    self.ingest_repair(ch)
    return
  }
  if ch.status != @wire.obj_status_normal {
    return
  }
  guard self.moqt.rx_track_for_alias(ch.track_alias) is Some(tr) else {
    self.drop_rx_partial(stream_id)
    if stream_id != 0UL {
      ignore(self.moqt.stop_data_stream(stream_id, code=@wire.reset_cancelled))
    }
    return
  }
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
    self.drop_rx_partial(stream_id)
    if ch.payload_len > max_client_object_bytes ||
      self.rx_partial_bytes + ch.data.length() >
      max_client_rx_partial_total_bytes {
      return
    }
    // Incremental allocation sized strictly to arrived bytes (never trusting unverified payload_len).
    let b = Buffer(capacity=ch.data.length())
    b.write_bytesview(ch.data)
    self.rx_partial_bytes += ch.data.length()
    self.rx_partial[stream_id] = (
      ch.group_id,
      ch.object_id,
      b,
      ch.payload_len,
      ch.properties.to_owned(),
      ch.track_alias,
    )
  } else if self.rx_partial.get(stream_id)
    is Some((gid, oid, b, total, props_owned, _alias)) &&
    gid == ch.group_id &&
    oid == ch.object_id {
    if self.rx_partial_bytes + ch.data.length() >
      max_client_rx_partial_total_bytes ||
      b.length() + ch.data.length() > total {
      self.drop_rx_partial(stream_id)
      return
    }
    b.write_bytesview(ch.data)
    self.rx_partial_bytes += ch.data.length()
    if b.length() >= total {
      let full_payload = b.to_bytes()
      self.drop_rx_partial(stream_id)
      self.handle_complete_object(
        tr,
        gid,
        ch.subgroup_id,
        oid,
        props_owned[:],
        full_payload,
        now_local_us,
      )
    }
  }
}

///|
fn LunaClient::drain_moqt_events(self : LunaClient) -> Unit {
  guard self.moqt.take_events_if_any() is Some(events) else { return }
  for ev in events {
    match ev {
      @session.SetupComplete(_) => self.pending_events.push(Connected)
      @session.RequestReceived(stream_id~, msg~) =>
        if msg is @wire.ControlMsg::Fetch(request_id~, track~, params~) {
          self.accept_repair(stream_id, request_id, track, params)
        } else {
          ignore(
            self.moqt.respond_error(stream_id, @wire.req_err_not_supported),
          )
        }
      @session.FetchFinished(request_id~, ..) =>
        if self.repair_for_request(request_id) is Some((sid, pending)) {
          pending.finished = true
          self.finish_repair(sid, pending)
        }
      @session.FetchReset(request_id~, ..) =>
        if self.repair_for_request(request_id) is Some((sid, _)) {
          self.abandon_repair(sid)
        }
      @session.RequestUpdateReceived(stream_id~, params~, ..) => {
        // Acknowledge SFU Dynacast/Simulcast `REQUEST_UPDATE` (`PAUSED` / `NEW_GROUP_REQUEST`)
        // and surface it to JS so WebCodecs encoders can seed an immediate IDR keyframe or pause!
        ignore(self.moqt.respond_ok(stream_id))
        if self.pub_lanes.contains(stream_id) {
          let mut paused_opt : Bool? = None
          let mut req_kf = false
          let mut requested_group = 0UL
          for p in params {
            if p.ptype == @wire.param_paused && p.value is @wire.U8(b) {
              paused_opt = Some(b != b'\x00')
            } else if p.ptype == @wire.param_new_group_request &&
              p.value is @wire.VarInt(group) {
              req_kf = true
              requested_group = group
            }
          }
          if paused_opt is Some(_) || req_kf {
            self.pending_events.push(
              PublisherUpdateRequested(
                stream_id~,
                paused=paused_opt,
                request_keyframe=req_kf,
                requested_group~,
              ),
            )
          }
        }
      }
      @session.ResponseReceived(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::RequestOk(..) => {
            if self.auth_state is RegisterInFlight(stream_id=rsid, alias_id~) &&
              rsid == stream_id {
              self.auth_state = Confirmed(alias_id~)
            }
            if self.pub_awaiting_initial_ok.contains(stream_id) {
              self.pub_awaiting_initial_ok.remove(stream_id)
              self.pending_events.push(PublishAccepted(stream_id~))
            }
          }
          @wire.ControlMsg::SubscribeOk(track_alias~, ..) => {
            if self.auth_state is RegisterInFlight(stream_id=rsid, alias_id~) &&
              rsid == stream_id {
              self.auth_state = Confirmed(alias_id~)
            }
            ignore(self.remove_pending_sub_sid(stream_id))
            self.sub_sid_alias[stream_id] = track_alias
            // The same catalog protocol is used for room and ordinary
            // publisher namespaces. Only an accepted request changes state.
            if self.moqt.rx_track_for_alias(track_alias) is Some(track) &&
              track.name == b"catalog" {
              self.catalog_track = Some(track)
              self.current_catalog = None
              self.last_catalog_loc = None
              self.clear_catalog_track_cache()
            }
            self.pending_events.push(
              SubscribeAccepted(stream_id~, track_alias~),
            )
          }
          @wire.ControlMsg::RequestError(error_code~, reason~, ..) => {
            if self.auth_state is RegisterInFlight(stream_id=rsid, alias_id~) &&
              rsid == stream_id {
              if !self.pending_delete_aliases.contains(alias_id) {
                self.pending_delete_aliases.push(alias_id)
              }
              self.auth_state = Unregistered
            }
            ignore(self.remove_pending_sub_sid(stream_id))
            self.abandon_repair(stream_id)
            self.release_repairs(stream_id)
            self.published_tracks.remove(stream_id)
            self.pub_lanes.remove(stream_id)
            self.pub_awaiting_initial_ok.remove(stream_id)
            // A rejected update can precede PUBLISH_DONE and FIN. Keep
            // the alias until RequestClosed releases the session's last
            // reference, even if the messages span separate packets.
            if self.sub_sid_alias.remove_and_get(stream_id) is Some(alias_id) {
              self.closing_sub_alias[stream_id] = alias_id
            }
            self.pending_events.push(
              RequestRejected(stream_id~, code=error_code, reason~),
            )
          }
          _ => ()
        }
      @session.StreamMessage(
        stream_id~,
        msg=@wire.ControlMsg::PublishDone(status_code~, reason~, ..),
      ) =>
        if self.sub_sid_alias.remove_and_get(stream_id) is Some(alias_id) {
          self.release_repairs(stream_id)
          // One entry per open request lane, bounded by max_request_streams.
          self.closing_sub_alias[stream_id] = alias_id
          self.pending_events.push(
            TrackEnded(stream_id~, status_code~, reason~),
          )
        }
      @session.RequestClosed(stream_id~, complete~) => {
        self.repair_tx.remove(stream_id)
        if !complete {
          self.abandon_repair(stream_id)
        } else if self.repair_rx.get(stream_id) is Some(pending) {
          // A successful FETCH close implies REQUEST_OK + peer FIN.
          // Keep a handle for timeout/cancel if a FIN is missing.
          pending.accepted = true
          self.finish_repair(stream_id, pending)
        }
        self.release_repairs(stream_id)
        self.published_tracks.remove(stream_id)
        if self.auth_state is RegisterInFlight(stream_id=rsid, ..) &&
          rsid == stream_id {
          self.auth_state = Unregistered
        }
        let was_pending_sub = self.remove_pending_sub_sid(stream_id)
        let was_pub = self.pub_lanes.contains(stream_id)
        self.pub_lanes.remove(stream_id)
        self.pub_awaiting_initial_ok.remove(stream_id)
        if self.closing_sub_alias.remove_and_get(stream_id) is Some(alias_id) {
          if self.moqt.rx_track_for_alias(alias_id) is None {
            self.reclaim_sub_alias_streams(alias_id)
          }
        } else if self.sub_sid_alias.get(stream_id) is Some(alias_id) {
          self.sub_sid_alias.remove(stream_id)
          if self.moqt.rx_track_for_alias(alias_id) is None {
            self.reclaim_sub_alias_streams(alias_id)
          }
          if complete {
            self.pending_events.push(
              TrackEnded(
                stream_id~,
                status_code=@wire.pub_done_track_ended,
                reason=b"subscription ended",
              ),
            )
          } else {
            self.pending_events.push(
              RequestRejected(
                stream_id~,
                code=0UL,
                reason=b"subscription closed",
              ),
            )
          }
        } else if (was_pending_sub || was_pub) && !complete {
          self.pending_events.push(
            RequestRejected(
              stream_id~,
              code=0UL,
              reason=b"request stream closed",
            ),
          )
        }
      }
      @session.SubgroupReset(track_alias~, group_id~, subgroup_id~, code~, ..) =>
        if self.moqt.rx_track_for_alias(track_alias) is Some(tr) {
          self.pending_events.push(
            SubgroupAborted(track=tr, group_id~, subgroup_id~, code~),
          )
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
        self.drop_rx_partial(esid)
      }
    } else {
      i += 1
    }
  }
  if self.pending_sub_sids.is_empty() && !self.early_uni.is_empty() {
    while !self.early_uni.is_empty() {
      let (esid, _, _, efin, _) = self.early_uni.remove(0)
      if !efin {
        self.pending_actions.push(
          StopSending(stream_id=esid, code=@wire.reset_cancelled),
        )
      }
      self.mark_discarded_early_sid(esid)
    }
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
  if self.discarded_early_sids.contains(stream_id) {
    if fin {
      for i = 0; i < self.discarded_early_sids.length(); i = i + 1 {
        if self.discarded_early_sids[i] == stream_id {
          ignore(self.discarded_early_sids.remove(i))
          break
        }
      }
    }
    return
  }
  // Append to existing early-arrival stream if buffered awaiting `SUBSCRIBE_OK`.
  for i = 0; i < self.early_uni.length(); i = i + 1 {
    let (esid, ealias, ebuf, _efin, _enow) = self.early_uni[i]
    if esid == stream_id {
      if ebuf.length() + data.length() > max_early_uni_stream_bytes {
        ignore(self.early_uni.remove(i))
        self.mark_discarded_early_sid(stream_id)
        if !fin {
          self.pending_actions.push(
            StopSending(stream_id~, code=@wire.reset_excessive_load),
          )
        }
        return
      }
      ebuf.write_bytesview(data)
      self.early_uni[i] = (esid, ealias, ebuf, fin, now_local_us)
      return
    }
  }
  // Hold a newly arrived Subgroup stream whose TrackAlias is not yet bound while SUBSCRIBE is in flight.
  // A partial object's continuation can look like another subgroup header
  // (e.g. a catalog split before "room/"). Its alias is already bound.
  if self.moqt.state() == @session.Established &&
    !self.pending_sub_sids.is_empty() &&
    !self.rx_partial.contains(stream_id) {
    let parsed_opt = @wire.parse_uni_stream_header(data) catch { _ => None }
    if parsed_opt is Some((Subgroup(h), _)) &&
      self.moqt.rx_track_for_alias(h.track_alias) is None {
      if data.length() > max_early_uni_stream_bytes {
        self.mark_discarded_early_sid(stream_id)
        if !fin {
          self.pending_actions.push(
            StopSending(stream_id~, code=@wire.reset_excessive_load),
          )
        }
        return
      }
      if self.early_uni.length() >= max_early_uni_streams {
        let (ev_sid, _, _, ev_fin, _) = self.early_uni.remove(0)
        self.mark_discarded_early_sid(ev_sid)
        if !ev_fin {
          self.pending_actions.push(
            StopSending(stream_id=ev_sid, code=@wire.reset_excessive_load),
          )
        }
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
    self.drop_rx_partial(stream_id)
  }
  self.drain_moqt_events()
  self.drain_moqt_actions()
}

///|
/// Handle peer `RESET_STREAM` on either a unidirectional Subgroup/Fetch stream or bidirectional
/// request stream, reclaiming `MoqtSession` `data_count` slots and `rx_partial` memory!
pub fn LunaClient::on_stream_reset(
  self : LunaClient,
  stream_id : UInt64,
  code~ : UInt64 = 0UL,
) -> Unit {
  ignore(code)
  self.drop_rx_partial(stream_id)
  for i = 0; i < self.early_uni.length(); i = i + 1 {
    if self.early_uni[i].0 == stream_id {
      ignore(self.early_uni.remove(i))
      break
    }
  }
  for i = 0; i < self.discarded_early_sids.length(); i = i + 1 {
    if self.discarded_early_sids[i] == stream_id {
      ignore(self.discarded_early_sids.remove(i))
      break
    }
  }
  if self.auth_state is RegisterInFlight(stream_id=rsid, ..) &&
    rsid == stream_id {
    self.auth_state = Unregistered
  }
  ignore(self.remove_pending_sub_sid(stream_id))
  self.flush_early_uni()
  self.moqt.on_stream_reset(stream_id, code~)
  self.drain_moqt_events()
  self.drain_moqt_actions()
}

///|
/// Handle peer `STOP_SENDING` on a client-initiated stream.
pub fn LunaClient::on_stop_sending(
  self : LunaClient,
  stream_id : UInt64,
  code~ : UInt64 = 0UL,
) -> Unit {
  ignore(code)
  self.moqt.on_stop_sending(stream_id)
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
  if self.last_playhead_key != "" &&
    self.playheads.get(self.last_playhead_key) is Some(ph) {
    ph.clock_offset_us()
  } else {
    self.default_playhead.clock_offset_us()
  }
}

///|
pub fn LunaClient::active_data_streams(self : LunaClient) -> Int32 {
  self.moqt.active_data_streams()
}

///|
pub fn LunaClient::rx_partial_buffered_bytes(self : LunaClient) -> Int32 {
  self.rx_partial_bytes
}

///|
/// Reconstruct the full RFC 6464 audio-level byte (`bit 7 = V`, `bits 0..6 = -dBov`)
/// from `LocFastMeta` when `AUDIO_LEVEL (0x0C)` is present, preserving voice activity for UIs.
fn loc_audio_level_byte(meta : @loc.LocFastMeta) -> Byte? {
  if !meta.has_audio_level() {
    return None
  }
  let dbov = meta.audio_level_dbov().to_int() & 0x7F
  let raw = if meta.voice_activity() { dbov | 0x80 } else { dbov }
  Some(raw.to_byte())
}

///|
fn append_utf8_segment(sb : StringBuilder, part : Bytes) -> Unit {
  let len = part.length()
  let mut j = 0
  while j < len {
    let b0 = part.unsafe_get(j).to_int()
    if b0 == 0 {
      j += 1
      continue
    }
    if b0 < 0x80 {
      sb.write_char(b0.unsafe_to_char())
      j += 1
    } else if (b0 & 0xE0) == 0xC0 && j + 1 < len {
      let b1 = part.unsafe_get(j + 1).to_int()
      if (b1 & 0xC0) == 0x80 {
        let cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F)
        sb.write_char(if cp >= 0x80 { cp.unsafe_to_char() } else { '\uFFFD' })
        j += 2
      } else {
        sb.write_char('\uFFFD')
        j += 1
      }
    } else if (b0 & 0xF0) == 0xE0 && j + 2 < len {
      let b1 = part.unsafe_get(j + 1).to_int()
      let b2 = part.unsafe_get(j + 2).to_int()
      if (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 {
        let cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F)
        let ok = cp >= 0x800 && !(cp >= 0xD800 && cp <= 0xDFFF)
        sb.write_char(if ok { cp.unsafe_to_char() } else { '\uFFFD' })
        j += 3
      } else {
        sb.write_char('\uFFFD')
        j += 1
      }
    } else if (b0 & 0xF8) == 0xF0 && j + 3 < len {
      let b1 = part.unsafe_get(j + 1).to_int()
      let b2 = part.unsafe_get(j + 2).to_int()
      let b3 = part.unsafe_get(j + 3).to_int()
      if (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 {
        let cp = ((b0 & 0x07) << 18) |
          ((b1 & 0x3F) << 12) |
          ((b2 & 0x3F) << 6) |
          (b3 & 0x3F)
        sb.write_char(
          if cp >= 0x10000 && cp <= 0x10FFFF {
            cp.unsafe_to_char()
          } else {
            '\uFFFD'
          },
        )
        j += 4
      } else {
        sb.write_char('\uFFFD')
        j += 1
      }
    } else {
      sb.write_char('\uFFFD')
      j += 1
    }
  }
}

///|
fn format_track_ns_string(ns : @wire.TrackNamespace) -> String {
  let sb = StringBuilder(capacity=48)
  for i = 0; i < ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('/')
    }
    append_utf8_segment(sb, ns.parts[i])
  }
  sb.to_string()
}

///|
fn format_full_track_key(track : @wire.FullTrackName) -> String {
  let sb = StringBuilder(capacity=64)
  for i = 0; i < track.track_ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('/')
    }
    append_utf8_segment(sb, track.track_ns.parts[i])
  }
  sb.write_char('/')
  append_utf8_segment(sb, track.name)
  sb.to_string()
}

///|
fn LunaClient::clear_catalog_track_cache(self : LunaClient) -> Unit {
  self.audio_track_keys.clear()
  self.event_timeline_track_keys.clear()
}

///|
/// Replace both indexes together when a track changes role or leaves the catalog.
fn LunaClient::rebuild_catalog_track_cache(
  self : LunaClient,
  cat : @msf.MsfCatalog,
  catalog_ns : @wire.TrackNamespace,
) -> Unit {
  self.clear_catalog_track_cache()
  for item in cat.tracks() {
    let role_audio = item.get_string("role") is Some("audio")
    let codec_audio = match item.get_string("codec") {
      Some(c) => c.to_lower().contains("opus")
      None => false
    }
    if role_audio || codec_audio {
      if (Some(item.to_wire_track(catalog_ns)) catch { _ => None }) is Some(wtr) {
        self.audio_track_keys[format_full_track_key(wtr)] = true
      }
    }
    if item.get_string("packaging") is Some("eventtimeline") {
      if (Some(item.to_wire_track(catalog_ns)) catch { _ => None }) is Some(wtr) {
        self.event_timeline_track_keys[format_full_track_key(wtr)] = true
      }
    }
  }
}

///|
/// Return `true` when `track` is classified as an audio track in the active MSF Catalog.
fn LunaClient::is_known_audio_track(
  self : LunaClient,
  track : @wire.FullTrackName,
) -> Bool {
  if self.audio_track_keys.is_empty() {
    return false
  }
  self.audio_track_keys.contains(format_full_track_key(track))
}
