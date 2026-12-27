///|
/// A fresh announcement has an owner, unlike a periodic route snapshot.
/// Address the reply to the same generational connection, never a reused slot.
let loop_op_announce_owner : Byte = b'\x1B'

///|
let loop_op_announce_match : Byte = b'\x1C'

///|
fn announcement_body(owner : @relay.PeerId, body : Bytes) -> Bytes {
  let buf = Buffer(capacity=body.length() + 8)
  @wire.write_varint(buf, owner.key.gen.to_uint64())
  buf.write_bytesview(body[:])
  buf.to_bytes()
}

///|
fn decode_announcement(
  slot : UInt32,
  body : BytesView,
) -> (@relay.PeerId, BytesView)? {
  guard slot <= 0x7FFF_FFFFU &&
    @wire.decode_varint(body) is Some((gen, n)) &&
    gen <= 0xFFFF_FFFFUL &&
    n < body.length() else {
    return None
  }
  Some(
    (
      { key: { idx: slot.reinterpret_as_int(), gen: gen.to_uint(), }, },
      body[n:],
    ),
  )
}

///|
fn PullEndpoint::request_additional(
  self : PullEndpoint,
  relay : @relay.RelayEngine,
  track : @wire.FullTrackName,
  now_ms : UInt64,
  flush~ : Bool,
) -> Unit {
  guard !is_system_reserved_namespace(track.track_ns) &&
    !relay.is_track_muted(track) &&
    self.additional_tracks.length() < max_upstream_pulls_per_conn &&
    !self.upstream_pulls.any(p => p.track == track) else {
    return
  }
  let mut announced = false
  for entry in self.req_streams {
    match entry.1 {
      PubNamespace(prefix) =>
        if @relay.namespace_has_prefix(track.track_ns, prefix) {
          announced = true
        }
      PubTrack(tr, _) | UpstreamSub(_, tr, _) => if tr == track { return }
      SubSubscribe(req) =>
        if relay.subscription_track(self.peer_id, req) == Some(track) {
          return
        }
      _ => ()
    }
  }
  guard announced else { return }
  let key = @relay.encode_track_key(track)
  if self.additional_tracks.contains(key) {
    return
  }
  let tid = relay.find_track(track).unwrap_or(@relay.TrackId::invalid())
  let filter : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  if self.start_pull(tid, track, filter, now_ms, additional=true, flush~)
    is Some(_) {
    self.additional_tracks.insert(key)
  }
}

///|
/// §7.7 also applies to an announcement that arrives after a successful
/// upstream subscription. Queue the acknowledgement and requests in order.
fn PullEndpoint::match_announcement(
  self : PullEndpoint,
  relay : @relay.RelayEngine,
  prefix : @wire.TrackNamespace,
  now_ms : UInt64,
) -> Unit {
  for track in relay.subscribed_tracks(prefix, max_upstream_pulls_per_conn) {
    self.request_additional(relay, track, now_ms, flush=false)
  }
}

///|
async fn WorkerRuntime::send_announcement_matches(
  self : WorkerRuntime,
  slot : Byte,
  owner : @relay.PeerId,
  prefix : @wire.TrackNamespace,
) -> Unit {
  guard self.lookup_sibling_addr(slot) is Some(addr) else { return }
  let frames = Buffer()
  for track in self.relay.subscribed_tracks(prefix, max_upstream_pulls_per_conn) {
    guard (Some(@cascade.encode_track_name_body(track)) catch { _ => None })
      is Some(tb) else {
      continue
    }
    let payload = announcement_body(owner, tb)
    if encode_l2_ctrl_frame(
        loop_op_announce_match,
        owner.key.idx.reinterpret_as_uint(),
        payload[:],
      )
      is Some(frame) {
      frames.write_bytesview(frame[:])
    }
  }
  if frames.length() > 0 {
    ignore(self.write_l2_ctrl_frames(addr, frames.to_bytes()))
  }
}

///|
fn WorkerRuntime::handle_announcement_match(
  self : WorkerRuntime,
  slot : UInt32,
  body : BytesView,
  now_us : Int64,
) -> Unit {
  guard decode_announcement(slot, body) is Some((id, tb)) &&
    (Some(@cascade.decode_track_name_body(tb)) catch { _ => None })
    is Some(track) &&
    pull_endpoint(id, now_us, p => self.find_conn_by_peer(p), self.ws_peers)
    is Some(endpoint) else {
    return
  }
  endpoint.request_additional(
    self.relay,
    track,
    (now_us / 1000L).reinterpret_as_uint64(),
    flush=true,
  )
}
