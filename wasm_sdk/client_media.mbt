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
  Some(
    self.schedule_media(
      tr, group_id, subgroup_id, object_id, props, b"", now_local_us,
    ),
  )
}

///|
/// Share clock selection and decoder metadata between the JS fast path
/// and full Wasm object delivery. Only the latter carries the media bytes.
fn LunaClient::schedule_media(
  self : LunaClient,
  tr : @wire.FullTrackName,
  group_id : UInt64,
  subgroup_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  payload : Bytes,
  now_local_us : Int64,
) -> DecodedMediaFrame {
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
  let audio_config = if !props.is_empty() && !meta.has_video_marking() {
    @loc.extract_loc_configs(props).audio_config.to_owned() catch {
      _ => b""
    }
  } else {
    b""
  }
  {
    track: tr,
    group_id,
    subgroup_id,
    object_id,
    is_keyframe,
    timestamp_us: media_ts_us,
    audio_level_dbov: loc_audio_level_byte(meta),
    audio_config,
    schedule,
    payload,
  }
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
        self.rebuild_catalog_track_cache(cat, track.track_ns)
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
            self.rebuild_catalog_track_cache(next_cat, track.track_ns)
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
  self.pending_events.push(
    MediaFrame(
      self.schedule_media(
        track, group_id, subgroup_id, object_id, props, payload, now_local_us,
      ),
    ),
  )
}
