///|
/// MSF `eventtimeline` (`draft-ietf-moq-msf-02`) publish, subscribe, and auto-decoding helpers
/// for `LunaClient` (`wasm_sdk`). Enables synchronized captions, chat, active-speaker metadata,
/// and Stage 6 AI Agent structured event/control tracks in browser and Wasm environments.

///|
/// Publish an MSF `eventtimeline` track, automatically attaching the invariant
/// `MSF_EVENT_TIMELINE_HEADER (0x7B)` Track Property when `header_bytes` is provided.
pub fn LunaClient::publish_event_timeline_track(
  self : LunaClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
  header_bytes? : Bytes,
) -> UInt64? {
  let props : Array[@wire.KeyValuePair] = match header_bytes {
    Some(hb) if hb.length() > 0 =>
      [@msf.encode_event_timeline_header_prop(hb[:])]
    _ => []
  }
  self.publish_track(track, track_alias, track_properties=props)
}

///|
/// Subscribe to an MSF `eventtimeline` track and mark it for automatic `EventTimelineUpdated`
/// decoding whenever complete objects arrive on unidirectional streams or datagrams.
pub fn LunaClient::subscribe_event_timeline_track(
  self : LunaClient,
  track : @wire.FullTrackName,
  paused~ : Bool = false,
  rendezvous_timeout_ms~ : UInt64 = 0UL,
) -> UInt64? {
  let sid_opt = self.subscribe_track(track, paused~, rendezvous_timeout_ms~)
  if sid_opt is Some(_) {
    self.event_timeline_track_keys[format_full_track_key(track)] = true
  }
  sid_opt
}

///|
/// Encode and enqueue an MSF `eventtimeline` object (optionally GZIP-compressed with
/// `MSF_COMPRESSION (0x78) = 1`) onto a fresh Subgroup stream for `track_alias`.
pub fn LunaClient::publish_event_timeline(
  self : LunaClient,
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  records : Array[@msf.EventRecord],
  gzip~ : Bool = false,
  priority~ : Byte = b'\x40',
  end_of_group~ : Bool = true,
) -> Bytes raise {
  let payload = @msf.encode_event_timeline_bytes(records, gzip~)
  let props_bytes = if gzip {
    @msf.encode_compression_property(@msf.msf_compression_gzip)
  } else {
    b""
  }
  let hdr : @wire.SubgroupHeader = {
    has_properties: true,
    subgroup_id_mode: @wire.Zero,
    end_of_group,
    default_priority: false,
    first_object: object_id == 0UL,
    track_alias,
    group_id,
    subgroup_id: 0UL,
    priority,
  }
  let out = Buffer(capacity=payload.length() + props_bytes.length() + 24)
  @wire.encode_subgroup_header(out, hdr)
  let sw = @wire.SubgroupWriter::new(hdr)
  sw.write_object(out, object_id, props_bytes[:], payload[:])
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
fn LunaClient::is_known_event_timeline_track(
  self : LunaClient,
  track : @wire.FullTrackName,
) -> Bool {
  if self.event_timeline_track_keys.is_empty() {
    return false
  }
  self.event_timeline_track_keys.contains(format_full_track_key(track))
}

///|
fn LunaClient::try_deliver_event_timeline_object(
  self : LunaClient,
  track : @wire.FullTrackName,
  group_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  payload : Bytes,
) -> Bool {
  if !self.is_known_event_timeline_track(track) {
    return false
  }
  let comp = @msf.compression_from_properties(props) catch {
    _ => @msf.msf_compression_none
  }
  if (Some(@msf.decode_event_timeline_bytes(payload[:], compression=comp)) catch {
      _ => None
    })
    is Some(records) {
    self.pending_events.push(
      EventTimelineUpdated(track~, group_id~, object_id~, records~),
    )
  }
  true
}
