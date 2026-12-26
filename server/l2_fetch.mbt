///|
/// One FETCH per mutually authenticated loopback connection. The control
/// frame gives the length of the following MOQT control message (track_slot)
/// and, on success, the byte and object counts of its FETCH stream (group_id
/// and object_id). The stream is opaque, including encrypted objects.
let loop_op_cache_fetch : Byte = b'\x18'

///|
let sibling_fetch_timeout_ms : Int32 = 2000

///|
/// Default per-track caches are at most 1 MiB. Allow for framing and limit
/// aggregate outstanding reads and writes independently of live L2 pulls.
let max_sibling_fetch_bytes : Int32 = 2 * 1024 * 1024

///|
let max_sibling_fetches : Int32 = 16

///|
priv struct SiblingFetchLimits {
  mut inbound : Int32
  mut outbound : Int32
  per_peer : Map[@relay.PeerId, Int32]
}

///|
fn SiblingFetchLimits::new() -> SiblingFetchLimits {
  { inbound: 0, outbound: 0, per_peer: Map([]), }
}

///|
fn SiblingFetchLimits::acquire(
  self : SiblingFetchLimits,
  peer : @relay.PeerId,
) -> Bool {
  let n = self.per_peer.get(peer).unwrap_or(0)
  if n >= 4 || self.outbound >= max_sibling_fetches {
    return false
  }
  self.per_peer[peer] = n + 1
  self.outbound += 1
  true
}

///|
fn SiblingFetchLimits::release(
  self : SiblingFetchLimits,
  peer : @relay.PeerId,
) -> Unit {
  guard self.per_peer.get(peer) is Some(n) else { return }
  if n == 1 {
    self.per_peer.remove(peer)
  } else {
    self.per_peer[peer] = n - 1
  }
  self.outbound -= 1
}

///|
fn WorkerRuntime::owns_fetch_track(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Bool {
  self.relay.is_publisher_bound(track) &&
  !self.active_l2_pulls.contains(@relay.encode_track_key(track))
}

///|
/// A namespace can have several publishers on distinct workers. Try exact
/// matches first, then ancestor announcements. Never broadcast unknown names.
fn WorkerRuntime::sibling_fetch_owners(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Array[Byte] {
  let owners : Array[Byte] = []
  if self.cfg.workers <= 1 ||
    self.sibling_ns_owners.is_empty() ||
    self.owns_fetch_track(track) ||
    self.relay.is_track_muted(track) {
    return owners
  }
  let parts = track.track_ns.parts.copy()
  while !parts.is_empty() {
    if self.sibling_ns_owners.get(lease_key({ parts, })) is Some((_, slots)) {
      for slot in slots {
        if slot != self.cfg.worker_slot && !owners.contains(slot) {
          owners.push(slot)
        }
      }
    }
    ignore(parts.pop())
  }
  owners
}

///|
fn FetchQuery::sibling_request(self : FetchQuery) -> Bytes raise {
  // Tokens and token aliases belong to the client session only.
  let params = self.params.filter(p => {
    p.ptype != @wire.param_authorization_token
  })
  let control = @wire.encode_control_msg(
    Fetch(request_id=self.request_id, track=self.track, params~),
  )
  guard encode_l2_ctrl_frame(
      loop_op_cache_fetch,
      control.length().reinterpret_as_uint(),
      b""[:],
    )
    is Some(frame) else {
    fail("invalid sibling FETCH request")
  }
  frame + control
}

///|
async fn read_sibling_fetch_control(
  tcp : @socket.Tcp,
  length : UInt32,
) -> @wire.ControlMsg {
  // A control body is preceded by at most two eight-byte varints.
  guard length > 0U &&
    length <=
    (@wire.default_max_control_message_bytes + 16).reinterpret_as_uint() else {
    fail("invalid sibling FETCH control size")
  }
  let bytes = tcp.read_exactly(length.reinterpret_as_int())
  guard @wire.decode_control_msg(bytes[:]) is Some((msg, used)) &&
    used == bytes.length() else {
    fail("incomplete or trailing sibling FETCH control bytes")
  }
  msg
}

///|
fn WorkerRuntime::answer_sibling_fetch(
  self : WorkerRuntime,
  msg : @wire.ControlMsg,
  now_ms : UInt64,
) -> FetchReply {
  guard msg is @wire.Fetch(request_id~, track~, params~) &&
    !params.any(p => p.ptype == @wire.param_authorization_token) else {
    return Refused(@wire.req_err_unauthorized, b"invalid sibling FETCH")
  }
  if self.relay.is_track_muted(track) {
    return Refused(@wire.req_err_unauthorized, b"track is muted")
  }
  guard self.owns_fetch_track(track) else {
    return Refused(@wire.req_err_does_not_exist, b"unknown track for FETCH")
  }
  let query : FetchQuery = { request_id, track, params, }
  match query.read_cache(self.relay, self.loop_sub_peer, now_ms) {
    Proxy(_) =>
      Refused(@wire.req_err_not_supported, b"no cached range on owner")
    Cached(stream~, ..) if stream.length() > max_sibling_fetch_bytes =>
      Refused(@wire.req_err_excessive_load, b"cached range too large")
    answer => answer
  }
}

///|
async fn WorkerRuntime::serve_sibling_fetch(
  self : WorkerRuntime,
  clock : @driver.MonotonicClock,
  tcp : @socket.Tcp,
  length : UInt32,
) -> Unit {
  let limits = self.sibling_fetches
  guard limits.inbound < max_sibling_fetches else {
    write_sibling_fetch_reply(
      tcp,
      Refused(@wire.req_err_excessive_load, b"busy owner"),
    )
    return
  }
  limits.inbound += 1
  defer {
    limits.inbound -= 1
  }
  let msg = read_sibling_fetch_control(tcp, length)
  let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
  write_sibling_fetch_reply(tcp, self.answer_sibling_fetch(msg, now_ms))
}

///|
async fn write_sibling_fetch_reply(
  tcp : @socket.Tcp,
  answer : FetchReply,
) -> Unit {
  let (control, data, count) = match answer {
    Cached(params~, track_properties~, stream~, objects~) =>
      (
        @wire.encode_control_msg(RequestOk(params~, track_properties~)),
        stream,
        objects,
      )
    Refused(code, reason) =>
      (
        @wire.encode_control_msg(
          RequestError(error_code=code, retry_interval_ms=0UL, reason~, details=[]),
        ),
        b"",
        0,
      )
    Proxy(_) => fail("nested FETCH proxy")
  }
  let hdr : @cascade.LoopHeader = {
    op: loop_op_cache_fetch,
    flags: b'\x00',
    track_slot: control.length().reinterpret_as_uint(),
    group_id: data.length().to_uint64(),
    subgroup_id: 0U,
    object_id: count.reinterpret_as_uint(),
    priority: b'\x00',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 0,
  }
  tcp.write(@cascade.encode_loop_frame(hdr, b""[:], b""[:]) + control)
  if !data.is_empty() {
    tcp.write(data)
  }
}

///|
async fn read_sibling_fetch_reply(
  tcp : @socket.Tcp,
  request_id : UInt64,
) -> FetchReply {
  let (hdr, props, body) = @cascade.read_loop_frame(tcp)
  guard hdr.op == loop_op_cache_fetch &&
    props.is_empty() &&
    body.is_empty() &&
    hdr.group_id <= max_sibling_fetch_bytes.to_uint64() &&
    hdr.object_id.to_uint64() <= hdr.group_id else {
    fail("invalid sibling FETCH result size")
  }
  match read_sibling_fetch_control(tcp, hdr.track_slot) {
    @wire.RequestError(error_code~, reason~, ..) if hdr.group_id == 0UL =>
      Refused(error_code, reason)
    @wire.RequestOk(params~, track_properties~) if hdr.group_id > 0UL => {
      let stream = tcp.read_exactly(hdr.group_id.to_int())
      let expected = Buffer()
      @wire.encode_fetch_header(expected, request_id)
      guard stream.has_prefix(expected.to_bytes()) else {
        fail("sibling FETCH stream does not match request")
      }
      Cached(
        params~,
        track_properties~,
        stream~,
        objects=hdr.object_id.reinterpret_as_int(),
      )
    }
    _ => fail("inconsistent sibling FETCH reply")
  }
}

///|
async fn WorkerRuntime::read_owner_cache(
  self : WorkerRuntime,
  owner : Byte,
  addr : String,
  request : Bytes,
  request_id : UInt64,
) -> FetchReply {
  let tcp = @socket.Tcp::connect(@socket.Addr::parse(addr[:]))
  defer tcp.close()
  let slot = @cascade.perform_loop_client_handshake(
    tcp,
    self.cfg.worker_slot,
    effective_l2_secret(self.cfg)[:],
  )
  guard slot == owner else { fail("unexpected FETCH owner") }
  tcp.write(request)
  read_sibling_fetch_reply(tcp, request_id)
}

///|
async fn WorkerRuntime::fetch_from_siblings(
  self : WorkerRuntime,
  peer : @relay.PeerId,
  query : FetchQuery,
  owners : Array[Byte],
) -> FetchReply {
  guard self.sibling_fetches.acquire(peer) else {
    return Refused(
      @wire.req_err_excessive_load, b"too many pending FETCH requests",
    )
  }
  defer self.sibling_fetches.release(peer)
  self.read_sibling_caches(query, owners)
}

///|
async fn WorkerRuntime::read_sibling_caches(
  self : WorkerRuntime,
  query : FetchQuery,
  owners : Array[Byte],
) -> FetchReply {
  let reply = @async.with_timeout_opt(sibling_fetch_timeout_ms, () => {
    let request = query.sibling_request()
    let mut unavailable = false
    for owner in owners {
      guard self.lookup_sibling_addr(owner) is Some(addr) else {
        unavailable = true
        continue
      }
      let response = self.read_owner_cache(
        owner,
        addr,
        request,
        query.request_id,
      ) catch {
        _ => {
          unavailable = true
          continue
        }
      }
      if response is Refused(code, _) && code == @wire.req_err_does_not_exist {
        continue
      }
      return response
    }
    if unavailable {
      Refused(@wire.req_err_unavailable, b"FETCH owner unavailable")
    } else {
      Refused(@wire.req_err_does_not_exist, b"unknown track for FETCH")
    }
  }) catch {
    _ => Some(Refused(@wire.req_err_internal_error, b"invalid sibling FETCH"))
  }
  reply.unwrap_or(Refused(@wire.req_err_timeout, b"FETCH owner timed out"))
}

///|
fn WorkerRuntime::start_sibling_fetch(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  group : @async.TaskGroup[Unit],
  peer : @relay.PeerId,
  query : FetchQuery,
  reply : (FetchReply, Int64) -> Unit,
) -> Bool {
  let owners = self.sibling_fetch_owners(query.track)
  guard !owners.is_empty() else { return false }
  // Charge the request before spawning to bound even a single large
  // batch of concurrently dispatched control events.
  guard self.sibling_fetches.acquire(peer) else {
    reply(
      Refused(@wire.req_err_excessive_load, b"too many pending FETCH requests"),
      ctx.clock.now_us(),
    )
    return true
  }
  group.spawn_bg(no_wait=true, () => {
    defer self.sibling_fetches.release(peer)
    let answer = self.read_sibling_caches(query, owners)
    guard !self.stop_flag && self.peer_to_cid.contains(peer) else { return }
    reply(answer, ctx.clock.now_us())
    (ctx.kick_quic_tx)()
  })
  true
}
