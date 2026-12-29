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
/// custom track name. Explicit data tracks opt into bounded startup replay.
pub fn MoqtClient::publish_track_with_props(
  self : MoqtClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
  track_properties : Array[@wire.KeyValuePair],
  params~ : Array[@wire.MessageParam] = [],
  media_kind? : MediaKind,
) -> UInt64? {
  let track_properties = publication_properties(media_kind, track_properties)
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
