///|
/// Short, exact FETCH ranges for delayed delta frames. The reliable live
/// copy remains in flight. Never depend on a FETCH for session progress.
let max_repairs : Int32 = 8

///|
let max_repair_bytes : Int32 = 16 * 1024

///|
priv struct RepairTarget {
  owner : UInt64
  request_id : UInt64
  track : @wire.FullTrackName
  group_id : UInt64
  object_id : UInt64
}

///|
priv struct PendingRepair {
  target : RepairTarget
  data : Buffer
  mut timestamp_us : Int64
  mut length : Int32
  mut accepted : Bool
  mut finished : Bool
}

///|
/// Fetch one nonzero object on an active subscription. Returns the local
/// request stream ID to cancel when the original arrives or its deadline
/// expires. The caller must authenticate RepairFrame payloads as usual.
pub fn LunaClient::request_repair(
  self : LunaClient,
  track : @wire.FullTrackName,
  group_id : UInt64,
  object_id : UInt64,
) -> UInt64? {
  guard self.repair_rx.length() < max_repairs &&
    object_id != 0UL &&
    self.moqt.state() == @session.Established else {
    return None
  }
  let mut sub = None
  for sid, alias_id in self.sub_sid_alias {
    if self.moqt.rx_track_for_alias(alias_id) == Some(track) {
      sub = Some(sid)
      break
    }
  }
  guard sub is Some(owner) else { return None }
  for _, p in self.repair_rx {
    if p.target.track == track &&
      p.target.group_id == group_id &&
      p.target.object_id == object_id {
      return None
    }
  }
  let sid = self.alloc_bidi()
  let request_id = self.moqt.next_request_id()
  let params = self.build_auth_params(sid)
  params.push({
    ptype: @wire.param_location_filter,
    value: @wire.LocFilter({
      filter_type: @wire.loc_filter_absolute_range,
      start_group: group_id,
      start_object: object_id,
      end_group_delta: 0UL,
      end_object: object_id,
    }),
  })
  // INCLUDE_PROPERTIES controls track properties on REQUEST_OK. Retain
  // per-object LOC properties in the independent FETCH stream.
  params.push({
    ptype: @wire.param_include_properties,
    value: @wire.U8(b'\x00'),
  })
  params.push({ ptype: @wire.param_fill_timeout, value: @wire.VarInt(500UL), })
  let sent = self.moqt.send_request(
    sid,
    @wire.ControlMsg::Fetch(request_id~, track~, params~),
    fin=true,
  )
  self.drain_moqt_actions()
  guard sent else {
    if self.auth_state is RegisterInFlight(stream_id=rsid, ..) && rsid == sid {
      self.auth_state = Unregistered
    }
    return None
  }
  self.repair_rx[sid] = {
    target: { owner, request_id, track, group_id, object_id, },
    data: Buffer(capacity=0),
    length: 0,
    timestamp_us: 0L,
    accepted: false,
    finished: false,
  }
  Some(sid)
}

///|
fn LunaClient::repair_for_request(
  self : LunaClient,
  request_id : UInt64,
) -> (UInt64, PendingRepair)? {
  for sid, p in self.repair_rx {
    if p.target.request_id == request_id {
      return Some((sid, p))
    }
  }
  None
}

///|
fn LunaClient::abandon_repair(self : LunaClient, sid : UInt64) -> Unit {
  guard self.repair_rx.remove_and_get(sid) is Some(p) else { return }
  ignore(self.moqt.cancel_request(sid))
  if !p.finished {
    ignore(self.moqt.stop_fetch_data(p.target.request_id))
  }
}

///|
/// Cancel both halves of a local repair, even when REQUEST_OK already
/// closed the bidirectional stream. A subscription ID is never cancelled.
pub fn LunaClient::cancel_repair(self : LunaClient, sid : UInt64) -> Bool {
  guard self.repair_rx.contains(sid) else { return false }
  self.abandon_repair(sid)
  self.drain_moqt_events()
  self.drain_moqt_actions()
  true
}

///|
/// Bind work to the original publication or subscription so a rejoin with
/// the same track name cannot answer requests for a different generation.
fn LunaClient::release_repairs(self : LunaClient, owner : UInt64) -> Unit {
  for sid, p in self.repair_rx {
    if p.target.owner == owner {
      self.abandon_repair(sid)
    }
  }
  for sid, target in self.repair_tx {
    if target.owner == owner {
      self.repair_tx.remove(sid)
      ignore(self.moqt.respond_error(sid, @wire.req_err_does_not_exist))
    }
  }
}

///|
/// Do not feed repair metadata into the live playhead. The fetched
/// timestamp describes an earlier frame, usually behind several deltas.
fn LunaClient::ingest_repair(self : LunaClient, ch : @wire.ObjectChunk) -> Unit {
  guard self.repair_for_request(ch.request_id) is Some((sid, p)) else { return }
  if ch.status == @wire.fetch_end_of_group ||
    ch.status == @wire.fetch_end_of_track {
    return
  }
  guard ch.status == @wire.obj_status_normal &&
    ch.group_id == p.target.group_id &&
    ch.object_id == p.target.object_id &&
    ch.payload_len > 0 &&
    ch.payload_len <= max_repair_bytes &&
    ch.offset == p.data.length() &&
    ch.data.length() <= ch.payload_len - ch.offset else {
    self.abandon_repair(sid)
    return
  }
  if ch.offset == 0 {
    let meta = @loc.parse_loc_properties(ch.properties) catch {
      _ => @loc.LocFastMeta::empty()
    }
    guard meta.has_video_marking() &&
      !meta.is_independent() &&
      !meta.has_audio_level() &&
      meta.timestamp_us() is Some(ts) &&
      ts <= 9_007_199_254_740_991UL else {
      self.abandon_repair(sid)
      return
    }
    p.timestamp_us = ts.reinterpret_as_int64()
    p.length = ch.payload_len
  }
  p.data.write_bytesview(ch.data)
}

///|
/// Either QUIC stream can finish first. A rejected, empty, invalid or
/// partial response never releases bytes into the live media path.
fn LunaClient::finish_repair(
  self : LunaClient,
  sid : UInt64,
  p : PendingRepair,
) -> Unit {
  guard p.accepted && p.finished else { return }
  self.repair_rx.remove(sid)
  if p.length > 0 && p.data.length() == p.length {
    self.pending_events.push(
      RepairFrame(
        stream_id=sid,
        track=p.target.track,
        group_id=p.target.group_id,
        object_id=p.target.object_id,
        timestamp_us=p.timestamp_us,
        payload=p.data.to_bytes(),
      ),
    )
  }
}

///|
fn repair_location(params : Array[@wire.MessageParam]) -> (UInt64, UInt64)? {
  let mut result = None
  for p in params {
    if p.ptype == @wire.param_location_filter && p.value is @wire.LocFilter(f) {
      guard f.filter_type == @wire.loc_filter_absolute_range &&
        f.end_group_delta == 0UL &&
        f.start_object > 0UL &&
        f.end_object == f.start_object else {
        return None
      }
      result = Some((f.start_group, f.start_object))
    } else if p.ptype != @wire.param_authorization_token &&
      p.ptype != @wire.param_include_properties &&
      p.ptype != @wire.param_subscriber_priority &&
      p.ptype != @wire.param_fill_timeout &&
      p.ptype != @wire.param_group_order {
      // Do not answer broader range filters that this responder cannot apply.
      return None
    }
  }
  result
}

///|
fn LunaClient::accept_repair(
  self : LunaClient,
  sid : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
) -> Unit {
  guard self.repair_tx.length() < max_repairs else {
    ignore(self.moqt.respond_error(sid, @wire.req_err_excessive_load))
    return
  }
  guard repair_location(params) is Some((group_id, object_id)) else {
    ignore(self.moqt.respond_error(sid, @wire.req_err_invalid_range))
    return
  }
  for owner, published in self.published_tracks {
    if published == track && !self.pub_awaiting_initial_ok.contains(owner) {
      self.repair_tx[sid] = { owner, request_id, track, group_id, object_id, }
      self.pending_events.push(
        RepairRequested(stream_id=sid, track~, group_id~, object_id~),
      )
      return
    }
  }
  ignore(self.moqt.respond_error(sid, @wire.req_err_does_not_exist))
}

///|
fn encode_repair(
  target : RepairTarget,
  timestamp_us : UInt64,
  payload : BytesView,
) -> Bytes raise {
  let props = Buffer(capacity=24)
  let mark = Bytes::from_array([
    @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=false,
      discardable=true,
    ),
  ])
  let meta = @loc.LocFastMeta::build(
    timescale=1_000_000UL,
    timestamp=timestamp_us,
    marking=mark[:],
  )
  @loc.encode_loc_properties(props, meta)
  let buf = Buffer(capacity=payload.length() + 48)
  @wire.encode_fetch_header(buf, target.request_id)
  @wire.FetchWriter::new().write_object(
    buf,
    target.group_id,
    Some(target.object_id),
    target.object_id,
    b'\x80',
    props.to_bytes()[:],
    payload,
  )
  buf.to_bytes()
}

///|
/// Serve an exact peer request from an existing local publication. Supply
/// the original frame ciphertext, or an empty payload to refuse the request.
pub fn LunaClient::respond_repair(
  self : LunaClient,
  sid : UInt64,
  timestamp_us : UInt64,
  payload : BytesView,
) -> Bool {
  guard self.repair_tx.remove_and_get(sid) is Some(target) else { return false }
  let wire = if payload.length() > 0 &&
    payload.length() <= max_repair_bytes &&
    timestamp_us <= 9_007_199_254_740_991UL {
    Some(encode_repair(target, timestamp_us, payload)) catch {
      _ => None
    }
  } else {
    None
  }
  let ok = match wire {
    None => self.moqt.respond_error(sid, @wire.req_err_invalid_range)
    Some(_) => self.moqt.respond_ok(sid, fin=true)
  }
  self.drain_moqt_events()
  self.drain_moqt_actions()
  if ok && wire is Some(data) {
    self.pending_actions.push(OpenUniDataStream(data~, fin=true))
  }
  ok
}
