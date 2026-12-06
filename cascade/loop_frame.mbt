///|
/// Level 2 Intra-Node Cascade (`127.0.0.1` Loopback TCP + Fixed 32-Byte Pass-Through Frames):
/// - Fixed 32-byte binary header (`loop_header_bytes = 32`) + raw `raw_props` + `payload` slices
///   (zero encryption, zero varint re-encoding, identical on Linux / macOS / Windows).
/// - Mutual 256-bit `HMAC-SHA256` challenge-response startup handshake preventing local spoofing.
/// - Automatic slicing for `> 64 KiB` keyframes (`flag_large_total_len = 0x40`) with zero payload
///   reassembly inside the cascade bridge.
/// - Single-pull subscription deduplication across sibling workers (`1..N` viewers -> `1` `SubTrack`).

///|
pub let loop_header_bytes : Int32 = 32

///|
let loop_magic_0 : Byte = b'\x4C' // 'L'

///|
let loop_magic_1 : Byte = b'\x43' // 'C'

///|
pub let loop_op_auth_challenge : Byte = b'\x01'

///|
pub let loop_op_auth_response : Byte = b'\x02'

///|
pub let loop_op_auth_accept : Byte = b'\x03'

///|
pub let loop_op_sub_track : Byte = b'\x04'

///|
pub let loop_op_unsub_track : Byte = b'\x05'

///|
pub let loop_op_pub_ns : Byte = b'\x06'

///|
pub let loop_op_unpub_ns : Byte = b'\x07'

///|
pub let loop_op_object_slice : Byte = b'\x08'

///|
pub let loop_op_subgroup_fin : Byte = b'\x09'

///|
pub let loop_op_subgroup_reset : Byte = b'\x0A'

///|
pub let loop_op_drain_goaway : Byte = b'\x0B'

///|
pub let loop_op_ping : Byte = b'\x0C'

///|
pub let loop_flag_first_piece : Byte = b'\x01'

///|
pub let loop_flag_last_piece : Byte = b'\x02'

///|
pub let loop_flag_datagram : Byte = b'\x04'

///|
pub let loop_flag_sg_first_obj : Byte = b'\x08'

///|
pub let loop_flag_sg_eog : Byte = b'\x10'

///|
pub let loop_flag_default_prio : Byte = b'\x20'

///|
pub let loop_flag_large_total : Byte = b'\x40'

///|
let loop_max_slice_bytes : Int32 = 32_768

///|
#derive(Eq, Debug)
pub(all) suberror CascadeError {
  InvalidHeader(String)
  HandshakeFailed(String)
  IoClosed(String)
  ProtocolError(String)
}

///|
/// Fixed 32-byte pass-through frame header (§4.1.3):
/// `[Magic 2B][Op 1B][Flags 1B][TrackSlot 4B][GroupId 8B][SubgroupId 4B][ObjectId 4B]`
/// `[Priority 1B][StatusByte 1B][LocFlags16 2B][PropsLen 2B][PayloadLen 2B] == 32 bytes`.
#valtype
#derive(Eq, Debug)
pub(all) struct LoopHeader {
  op : Byte
  flags : Byte
  track_slot : UInt32
  group_id : UInt64
  subgroup_id : UInt32
  object_id : UInt32
  priority : Byte
  status_byte : Byte
  loc_flags16 : UInt16
  props_len : UInt16
  payload_len : UInt16
}

///|
/// Pack compact `LocFastMeta` scheduling hints into the 16-bit header field `loc_flags16`.
pub fn pack_loc_flags16(meta : @loc.LocFastMeta) -> UInt16 {
  let mut bits = 0
  if meta.has_video_marking() {
    bits = bits | 0x0001
    if meta.is_independent() {
      bits = bits | 0x0002
    }
    if meta.is_discardable() {
      bits = bits | 0x0004
    }
    if meta.base_layer_sync() {
      bits = bits | 0x0008
    }
    bits = bits | ((meta.temporal_id().to_int() & 0x07) << 4)
  }
  if meta.has_audio_level() {
    bits = bits | 0x0080
    bits = bits | ((meta.audio_level_dbov().to_int() & 0x7F) << 8)
    if meta.voice_activity() {
      bits = bits | 0x8000
    }
  }
  bits.to_uint16()
}

///|
/// Recover compact `LocFastMeta` scheduling flags from `loc_flags16` when raw properties are omitted.
pub fn unpack_loc_flags16(bits : UInt16) -> @loc.LocFastMeta {
  let u = bits.to_int()
  let has_marking = (u & 0x0001) != 0
  let has_audio_level = (u & 0x0080) != 0
  if !has_marking && !has_audio_level {
    return @loc.LocFastMeta::empty()
  }
  let mark_bytes : Bytes = if has_marking {
    let b0 = @loc.frame_marking_byte0(
      independent=(u & 0x0002) != 0,
      discardable=(u & 0x0004) != 0,
      base_layer_sync=(u & 0x0008) != 0,
      temporal_id=((u >> 4) & 0x07).to_byte(),
    )
    Bytes::from_array([b0])
  } else {
    b""
  }
  let audio_b : Byte? = if has_audio_level {
    let v = if (u & 0x8000) != 0 { 0x80 } else { 0 }
    Some((v | ((u >> 8) & 0x7F)).to_byte())
  } else {
    None
  }
  if has_marking {
    @loc.LocFastMeta::build(marking=mark_bytes[:], audio_level?=audio_b) catch {
      _ => @loc.LocFastMeta::empty()
    }
  } else {
    @loc.LocFastMeta::build(audio_level?=audio_b) catch {
      _ => @loc.LocFastMeta::empty()
    }
  }
}

///|
fn put_u16_be(arr : FixedArray[Byte], off : Int32, v : UInt16) -> Unit {
  let u = v.to_int()
  arr[off] = ((u >> 8) & 0xFF).to_byte()
  arr[off + 1] = (u & 0xFF).to_byte()
}

///|
fn put_u32_be(arr : FixedArray[Byte], off : Int32, v : UInt32) -> Unit {
  arr[off] = ((v >> 24) & 0xFFU).to_byte()
  arr[off + 1] = ((v >> 16) & 0xFFU).to_byte()
  arr[off + 2] = ((v >> 8) & 0xFFU).to_byte()
  arr[off + 3] = (v & 0xFFU).to_byte()
}

///|
fn put_u64_be(arr : FixedArray[Byte], off : Int32, v : UInt64) -> Unit {
  for i = 0; i < 8; i = i + 1 {
    let shift = 56 - i * 8
    arr[off + i] = ((v >> shift) & 0xFFUL).to_byte()
  }
}

///|
fn get_u16_be(v : BytesView, off : Int32) -> UInt16 {
  (((v.unsafe_get(off).to_uint() << 8) | v.unsafe_get(off + 1).to_uint()) &
  0xFFFFU).to_uint16()
}

///|
fn get_u32_be(v : BytesView, off : Int32) -> UInt32 {
  (v.unsafe_get(off).to_uint() << 24) |
  (v.unsafe_get(off + 1).to_uint() << 16) |
  (v.unsafe_get(off + 2).to_uint() << 8) |
  v.unsafe_get(off + 3).to_uint()
}

///|
fn get_u64_be(v : BytesView, off : Int32) -> UInt64 {
  let mut acc = 0UL
  for i = 0; i < 8; i = i + 1 {
    acc = (acc << 8) | v.unsafe_get(off + i).to_uint64()
  }
  acc
}

///|
/// Encode a `LoopHeader` into an exact 32-byte `Bytes` block (or in-place into `dst[0..32)`).
pub fn encode_loop_header_into(dst : FixedArray[Byte], h : LoopHeader) -> Unit {
  dst[0] = loop_magic_0
  dst[1] = loop_magic_1
  dst[2] = h.op
  dst[3] = h.flags
  put_u32_be(dst, 4, h.track_slot)
  put_u64_be(dst, 8, h.group_id)
  put_u32_be(dst, 16, h.subgroup_id)
  put_u32_be(dst, 20, h.object_id)
  dst[24] = h.priority
  dst[25] = h.status_byte
  put_u16_be(dst, 26, h.loc_flags16)
  put_u16_be(dst, 28, h.props_len)
  put_u16_be(dst, 30, h.payload_len)
}

///|
pub fn encode_loop_frame(
  h : LoopHeader,
  props : BytesView,
  payload : BytesView,
) -> Bytes raise CascadeError {
  if props.length() > 65_535 || payload.length() > 65_535 {
    raise InvalidHeader("LoopFrame props or slice payload exceeds 65535 bytes")
  }
  let hdr : LoopHeader = {
    ..h,
    props_len: props.length().to_uint16(),
    payload_len: payload.length().to_uint16(),
  }
  let total = 32 + props.length() + payload.length()
  let arr = FixedArray::make(total, b'\x00')
  encode_loop_header_into(arr, hdr)
  for i = 0; i < props.length(); i = i + 1 {
    arr[32 + i] = props.unsafe_get(i)
  }
  let pay_off = 32 + props.length()
  for i = 0; i < payload.length(); i = i + 1 {
    arr[pay_off + i] = payload.unsafe_get(i)
  }
  arr.unsafe_reinterpret_as_bytes()
}

///|
pub fn decode_loop_header(raw32 : BytesView) -> LoopHeader raise CascadeError {
  if raw32.length() != 32 {
    raise InvalidHeader("LoopHeader must be exactly 32 bytes")
  }
  if raw32.unsafe_get(0) != loop_magic_0 || raw32.unsafe_get(1) != loop_magic_1 {
    raise InvalidHeader("LoopHeader magic mismatch")
  }
  {
    op: raw32.unsafe_get(2),
    flags: raw32.unsafe_get(3),
    track_slot: get_u32_be(raw32, 4),
    group_id: get_u64_be(raw32, 8),
    subgroup_id: get_u32_be(raw32, 16),
    object_id: get_u32_be(raw32, 20),
    priority: raw32.unsafe_get(24),
    status_byte: raw32.unsafe_get(25),
    loc_flags16: get_u16_be(raw32, 26),
    props_len: get_u16_be(raw32, 28),
    payload_len: get_u16_be(raw32, 30),
  }
}

///|
pub async fn read_loop_frame(tcp : @socket.Tcp) -> (LoopHeader, Bytes, Bytes) {
  let raw_hdr = tcp.read_exactly(32) catch {
    e =>
      if @async.is_being_cancelled() {
        raise e
      } else {
        raise IoClosed("EOF reading 32B LoopHeader")
      }
  }
  let hdr = decode_loop_header(raw_hdr[:])
  let plen = hdr.props_len.to_int()
  let dlen = hdr.payload_len.to_int()
  let props = if plen > 0 {
    tcp.read_exactly(plen) catch {
      e =>
        if @async.is_being_cancelled() {
          raise e
        } else {
          raise IoClosed("EOF reading LoopFrame props")
        }
    }
  } else {
    b""
  }
  let payload = if dlen > 0 {
    tcp.read_exactly(dlen) catch {
      e =>
        if @async.is_being_cancelled() {
          raise e
        } else {
          raise IoClosed("EOF reading LoopFrame payload")
        }
    }
  } else {
    b""
  }
  (hdr, props, payload)
}

///|
/// Encode a `FullTrackName` into compact length-prefixed payload for `SubTrack` / `UnsubTrack`.
pub fn encode_track_name_body(
  track : @wire.FullTrackName,
) -> Bytes raise CascadeError {
  if track.track_ns.parts.length() > 32 {
    raise InvalidHeader("FullTrackName exceeds 32 namespace parts")
  }
  if track.name.is_empty() || track.name.length() > 65_535 {
    raise InvalidHeader("FullTrackName track name length out of range")
  }
  let buf = Buffer(capacity=64)
  buf.write_byte(track.track_ns.parts.length().to_byte())
  for i = 0; i < track.track_ns.parts.length(); i = i + 1 {
    let p = track.track_ns.parts[i]
    let plen = p.length()
    if plen <= 0 || plen > 65_535 {
      raise InvalidHeader("FullTrackName namespace tuple length out of range")
    }
    buf.write_byte(((plen >> 8) & 0xFF).to_byte())
    buf.write_byte((plen & 0xFF).to_byte())
    buf.write_bytesview(p[:])
  }
  let nlen = track.name.length()
  buf.write_byte(((nlen >> 8) & 0xFF).to_byte())
  buf.write_byte((nlen & 0xFF).to_byte())
  buf.write_bytesview(track.name[:])
  buf.to_bytes()
}

///|
pub fn decode_track_name_body(
  raw : BytesView,
) -> @wire.FullTrackName raise CascadeError {
  if raw.length() < 3 {
    raise InvalidHeader("truncated FullTrackName body")
  }
  let nparts = raw.unsafe_get(0).to_int()
  if nparts > 32 {
    raise InvalidHeader("FullTrackName exceeds 32 namespace parts")
  }
  let parts : Array[Bytes] = Array(capacity=nparts)
  let mut off = 1
  for i = 0; i < nparts; i = i + 1 {
    if off + 2 > raw.length() {
      raise InvalidHeader("truncated namespace tuple length")
    }
    let plen = (raw.unsafe_get(off).to_int() << 8) |
      raw.unsafe_get(off + 1).to_int()
    off += 2
    if plen <= 0 || off + plen > raw.length() {
      raise InvalidHeader("invalid namespace tuple span")
    }
    parts.push(raw[off:off + plen].to_owned())
    off += plen
  }
  if off + 2 > raw.length() {
    raise InvalidHeader("truncated track name length")
  }
  let nlen = (raw.unsafe_get(off).to_int() << 8) |
    raw.unsafe_get(off + 1).to_int()
  off += 2
  if nlen <= 0 || off + nlen != raw.length() {
    raise InvalidHeader("invalid track name span")
  }
  { track_ns: { parts, }, name: raw[off:off + nlen].to_owned(), }
}

// ---------------------------------------------------------------------------
// Mutual 256-bit HMAC-SHA256 Handshake over Loopback TCP
// ---------------------------------------------------------------------------

///|
fn build_hmac_input(
  domain : BytesView,
  nonce32 : BytesView,
  slot : Byte,
) -> Bytes {
  let buf = Buffer(capacity=domain.length() + 33)
  buf.write_bytesview(domain)
  buf.write_bytesview(nonce32)
  buf.write_byte(slot)
  buf.to_bytes()
}

///|
/// Server-side mutual 256-bit HMAC handshake returning the authenticated peer `worker_slot`.
pub async fn perform_loop_server_handshake(
  tcp : @socket.Tcp,
  server_slot : Byte,
  secret : BytesView,
  timeout_ms~ : Int32 = 2000,
) -> Byte {
  if secret.length() < 16 {
    raise HandshakeFailed("loopback secret must be >= 16 bytes")
  }
  let loop_key = @cluster.derive_subkey(secret, b"lunacast-loop-v1"[:])
  let srv_nonce = @driver.crypto_rand(32) catch {
    _ => raise HandshakeFailed("CSPRNG failure generating challenge")
  }
  let chal_hdr : LoopHeader = {
    op: loop_op_auth_challenge,
    flags: b'\x00',
    track_slot: server_slot.to_uint(),
    group_id: 0UL,
    subgroup_id: 0U,
    object_id: 0U,
    priority: b'\x00',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 32,
  }
  let chal_wire = encode_loop_frame(chal_hdr, b""[:], srv_nonce[:])
  tcp.write(chal_wire) catch {
    e =>
      if @async.is_being_cancelled() {
        raise e
      } else {
        raise IoClosed("failed sending AuthChallenge")
      }
  }

  let resp_opt = @async.with_timeout_opt(timeout_ms, () => read_loop_frame(tcp)) catch {
    e => if @async.is_being_cancelled() { raise e } else { None }
  }
  guard resp_opt is Some((rhdr, _, rpay)) else {
    raise HandshakeFailed("timed out or failed reading AuthResponse")
  }
  if rhdr.op != loop_op_auth_response || rpay.length() != 64 {
    raise HandshakeFailed("unexpected AuthResponse frame")
  }
  let cli_slot = (rhdr.track_slot & 0xFFU).to_byte()
  let cli_nonce = rpay[0:32]
  let cli_tag = rpay[32:64]
  let expected_c2s = @cluster.hmac_sha256(
    loop_key[:],
    build_hmac_input(b"LC-C2S"[:], srv_nonce[:], cli_slot)[:],
  )
  if !@cluster.ct_bytes_eq(cli_tag, expected_c2s[:]) {
    raise HandshakeFailed("client HMAC verification failed")
  }

  let s2c_tag = @cluster.hmac_sha256(
    loop_key[:],
    build_hmac_input(b"LC-S2C"[:], cli_nonce, server_slot)[:],
  )
  let acc_hdr : LoopHeader = {
    ..chal_hdr,
    op: loop_op_auth_accept,
    track_slot: server_slot.to_uint(),
  }
  let acc_wire = encode_loop_frame(acc_hdr, b""[:], s2c_tag[:])
  tcp.write(acc_wire) catch {
    e =>
      if @async.is_being_cancelled() {
        raise e
      } else {
        raise IoClosed("failed sending AuthAccept")
      }
  }
  cli_slot
}

///|
/// Client-side mutual 256-bit HMAC handshake returning the authenticated server `worker_slot`.
pub async fn perform_loop_client_handshake(
  tcp : @socket.Tcp,
  client_slot : Byte,
  secret : BytesView,
  timeout_ms~ : Int32 = 2000,
) -> Byte {
  if secret.length() < 16 {
    raise HandshakeFailed("loopback secret must be >= 16 bytes")
  }
  let loop_key = @cluster.derive_subkey(secret, b"lunacast-loop-v1"[:])
  let chal_opt = @async.with_timeout_opt(timeout_ms, () => read_loop_frame(tcp)) catch {
    e => if @async.is_being_cancelled() { raise e } else { None }
  }
  guard chal_opt is Some((chdr, _, srv_nonce)) else {
    raise HandshakeFailed("timed out reading AuthChallenge")
  }
  if chdr.op != loop_op_auth_challenge || srv_nonce.length() != 32 {
    raise HandshakeFailed("malformed AuthChallenge")
  }
  let cli_nonce = @driver.crypto_rand(32) catch {
    _ => raise HandshakeFailed("CSPRNG failure generating client nonce")
  }
  let c2s_tag = @cluster.hmac_sha256(
    loop_key[:],
    build_hmac_input(b"LC-C2S"[:], srv_nonce[:], client_slot)[:],
  )
  let body = Buffer(capacity=64)
  body.write_bytesview(cli_nonce[:])
  body.write_bytesview(c2s_tag[:])
  let resp_hdr : LoopHeader = {
    op: loop_op_auth_response,
    flags: b'\x00',
    track_slot: client_slot.to_uint(),
    group_id: 0UL,
    subgroup_id: 0U,
    object_id: 0U,
    priority: b'\x00',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 64,
  }
  tcp.write(encode_loop_frame(resp_hdr, b""[:], body.to_bytes()[:])) catch {
    e =>
      if @async.is_being_cancelled() {
        raise e
      } else {
        raise IoClosed("failed sending AuthResponse")
      }
  }

  let acc_opt = @async.with_timeout_opt(timeout_ms, () => read_loop_frame(tcp)) catch {
    e => if @async.is_being_cancelled() { raise e } else { None }
  }
  guard acc_opt is Some((ahdr, _, s2c_tag)) else {
    raise HandshakeFailed("timed out reading AuthAccept")
  }
  if ahdr.op != loop_op_auth_accept || s2c_tag.length() != 32 {
    raise HandshakeFailed("malformed AuthAccept")
  }
  let srv_slot = (ahdr.track_slot & 0xFFU).to_byte()
  let expected_s2c = @cluster.hmac_sha256(
    loop_key[:],
    build_hmac_input(b"LC-S2C"[:], cli_nonce[:], srv_slot)[:],
  )
  if !@cluster.ct_bytes_eq(s2c_tag[:], expected_s2c[:]) {
    raise HandshakeFailed("server HMAC verification failed")
  }
  srv_slot
}

// ---------------------------------------------------------------------------
// Streaming Object <-> Fixed 32B LoopFrame Bridge (0 payload reassembly)
// ---------------------------------------------------------------------------

///|
/// Serialize a `FastObjectRef` (or streaming slice) into one or more 32-byte headed `LoopFrame`s.
/// Normal `<= 32 KiB` chunks produce a single exact `32B + props + payload` frame.
pub fn encode_object_to_loop_frames(
  track_slot : UInt32,
  obj : @relay.FastObjectRef,
  out : Array[Bytes],
) -> Unit raise CascadeError {
  if obj.subgroup_id > 0xFFFF_FFFFUL ||
    obj.object_id > 0xFFFF_FFFFUL ||
    obj.status > 0xFFUL {
    raise ProtocolError(
      "object subgroup_id/object_id/status exceeds LoopHeader 32B wire bounds",
    )
  }
  let loc_flags16 = pack_loc_flags16(obj.meta)
  let base_flags = (if obj.delivery == @wire.Datagram {
      loop_flag_datagram.to_int()
    } else {
      0
    }) |
    (if obj.subgroup_first_object {
      loop_flag_sg_first_obj.to_int()
    } else {
      0
    }) |
    (if obj.subgroup_end_of_group { loop_flag_sg_eog.to_int() } else { 0 }) |
    (if obj.default_priority { loop_flag_default_prio.to_int() } else { 0 })

  let total = obj.payload_len
  let slice_len = obj.payload.length()
  let is_single_small = obj.is_first_piece() &&
    obj.is_last_piece() &&
    total <= 65_535 &&
    slice_len <= loop_max_slice_bytes

  if is_single_small {
    let flags = (base_flags |
    loop_flag_first_piece.to_int() |
    loop_flag_last_piece.to_int()).to_byte()
    let hdr : LoopHeader = {
      op: loop_op_object_slice,
      flags,
      track_slot,
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id.to_uint(),
      object_id: obj.object_id.to_uint(),
      priority: obj.priority,
      status_byte: obj.status.to_byte(),
      loc_flags16,
      props_len: 0,
      payload_len: 0,
    }
    out.push(encode_loop_frame(hdr, obj.raw_props, obj.payload))
    return
  }

  // Multi-slice or `> 65,535` total object: slice `obj.payload` into `<= 32 KiB` frames.
  let mut pos = 0
  let mut first_iter = true
  while pos < slice_len || (slice_len == 0 && first_iter) {
    let rem = slice_len - pos
    let take = if rem <= loop_max_slice_bytes {
      rem
    } else {
      loop_max_slice_bytes
    }
    let piece_first = obj.is_first_piece() && first_iter
    let piece_last = obj.offset + pos + take >= total
    let mut f = base_flags
    if piece_first {
      f = f | loop_flag_first_piece.to_int()
    }
    if piece_last {
      f = f | loop_flag_last_piece.to_int()
    }
    let props_wire : BytesView = if piece_first {
      if total > 65_535 || !piece_last {
        f = f | loop_flag_large_total.to_int()
        let pb = Buffer(capacity=4 + obj.raw_props.length())
        pb.write_byte(((total >> 24) & 0xFF).to_byte())
        pb.write_byte(((total >> 16) & 0xFF).to_byte())
        pb.write_byte(((total >> 8) & 0xFF).to_byte())
        pb.write_byte((total & 0xFF).to_byte())
        pb.write_bytesview(obj.raw_props)
        pb.to_bytes()[:]
      } else {
        obj.raw_props
      }
    } else {
      b""[:]
    }
    let hdr : LoopHeader = {
      op: loop_op_object_slice,
      flags: f.to_byte(),
      track_slot,
      group_id: obj.group_id,
      subgroup_id: obj.subgroup_id.to_uint(),
      object_id: obj.object_id.to_uint(),
      priority: obj.priority,
      status_byte: obj.status.to_byte(),
      loc_flags16,
      props_len: 0,
      payload_len: 0,
    }
    out.push(encode_loop_frame(hdr, props_wire, obj.payload[pos:pos + take]))
    pos += take
    first_iter = false
    if slice_len == 0 {
      break
    }
  }
}

///|
priv struct InflightSlice {
  track_slot : UInt32
  group_id : UInt64
  subgroup_id : UInt32
  object_id : UInt32
  total_len : Int32
  offset : Int32
  meta : @loc.LocFastMeta
}

///|
/// Stateful streaming receiver tracking only current multi-slice offsets per
/// `(track_slot, group_id, subgroup_id)` without buffering or reassembling payload bytes.
pub struct LoopRxStreamTracker {
  priv inflight : Array[InflightSlice]
}

///|
pub fn LoopRxStreamTracker::new() -> LoopRxStreamTracker {
  { inflight: [], }
}

///|
/// Clear any unfinished multi-slice state for `(track_slot, group_id, subgroup_id)` on FIN/RESET.
pub fn LoopRxStreamTracker::clear_subgroup(
  self : LoopRxStreamTracker,
  track_slot : UInt32,
  group_id : UInt64,
  subgroup_id : UInt32,
) -> Unit {
  let mut i = 0
  while i < self.inflight.length() {
    let e = self.inflight[i]
    if e.track_slot == track_slot &&
      e.group_id == group_id &&
      e.subgroup_id == subgroup_id {
      ignore(self.inflight.remove(i))
    } else {
      i += 1
    }
  }
}

///|
/// Clear all unfinished multi-slice state for `track_slot` on `UnsubTrack` or disconnect.
pub fn LoopRxStreamTracker::clear_track(
  self : LoopRxStreamTracker,
  track_slot : UInt32,
) -> Unit {
  let mut i = 0
  while i < self.inflight.length() {
    if self.inflight[i].track_slot == track_slot {
      ignore(self.inflight.remove(i))
    } else {
      i += 1
    }
  }
}

///|
pub fn LoopRxStreamTracker::decode_to_fast_object(
  self : LoopRxStreamTracker,
  tid : @relay.TrackId,
  hdr : LoopHeader,
  props : Bytes,
  payload : Bytes,
  now_ms : UInt64,
) -> @relay.FastObjectRef raise CascadeError {
  let fl = hdr.flags.to_int()
  let is_first = (fl & loop_flag_first_piece.to_int()) != 0
  let is_last = (fl & loop_flag_last_piece.to_int()) != 0
  let is_dg = (fl & loop_flag_datagram.to_int()) != 0
  let sg_first = (fl & loop_flag_sg_first_obj.to_int()) != 0
  let sg_eog = (fl & loop_flag_sg_eog.to_int()) != 0
  let def_prio = (fl & loop_flag_default_prio.to_int()) != 0
  let has_large_total = (fl & loop_flag_large_total.to_int()) != 0

  let mut real_props : BytesView = props[:]
  let mut total_len = payload.length()
  let mut offset = 0
  let mut meta = unpack_loc_flags16(hdr.loc_flags16)

  if is_first {
    if has_large_total {
      if props.length() < 4 {
        raise InvalidHeader("missing 4B total_payload_len on large LoopFrame")
      }
      let raw_u32 = get_u32_be(props[0:4], 0)
      if raw_u32 > 0x7FFF_FFFFU {
        raise InvalidHeader("LoopFrame total_payload_len exceeds Int32 range")
      }
      total_len = raw_u32.reinterpret_as_int()
      if total_len < payload.length() {
        raise InvalidHeader("LoopFrame total_payload_len smaller than slice")
      }
      real_props = props[4:]
    }
    if real_props.length() > 0 {
      meta = @loc.parse_loc_properties(real_props) catch {
        _ => unpack_loc_flags16(hdr.loc_flags16)
      }
    }
    if is_last && payload.length() != total_len {
      raise ProtocolError(
        "single-piece LoopFrame payload length mismatches total_len",
      )
    }
    if !is_last {
      let next_rec : InflightSlice = {
        track_slot: hdr.track_slot,
        group_id: hdr.group_id,
        subgroup_id: hdr.subgroup_id,
        object_id: hdr.object_id,
        total_len,
        offset: payload.length(),
        meta,
      }
      let mut updated = false
      for i = 0; i < self.inflight.length(); i = i + 1 {
        let e = self.inflight[i]
        if e.track_slot == hdr.track_slot &&
          e.group_id == hdr.group_id &&
          e.subgroup_id == hdr.subgroup_id {
          self.inflight[i] = next_rec
          updated = true
          break
        }
      }
      if !updated {
        if self.inflight.length() >= 1024 {
          ignore(self.inflight.remove(0))
        }
        self.inflight.push(next_rec)
      }
    }
  } else {
    let mut found_idx = -1
    for i = 0; i < self.inflight.length(); i = i + 1 {
      let e = self.inflight[i]
      if e.track_slot == hdr.track_slot &&
        e.group_id == hdr.group_id &&
        e.subgroup_id == hdr.subgroup_id &&
        e.object_id == hdr.object_id {
        found_idx = i
        total_len = e.total_len
        offset = e.offset
        meta = e.meta
        break
      }
    }
    if found_idx < 0 {
      raise ProtocolError("orphan continuation LoopFrame slice")
    }
    let slice_len = payload.length()
    if offset < 0 || slice_len > total_len - offset {
      ignore(self.inflight.remove(found_idx))
      raise ProtocolError("LoopFrame continuation slice overflows total_len")
    }
    let next_off = offset + slice_len
    if is_last {
      ignore(self.inflight.remove(found_idx))
      if next_off != total_len {
        raise ProtocolError(
          "LoopFrame final continuation slice does not reach total_len",
        )
      }
    } else {
      let prev = self.inflight[found_idx]
      self.inflight[found_idx] = { ..prev, offset: next_off, }
    }
    real_props = b""[:]
  }

  {
    track_id: tid,
    delivery: if is_dg {
      @wire.Datagram
    } else {
      @wire.Subgroup
    },
    group_id: hdr.group_id,
    subgroup_id: hdr.subgroup_id.to_uint64(),
    object_id: hdr.object_id.to_uint64(),
    priority: hdr.priority,
    default_priority: def_prio,
    status: hdr.status_byte.to_uint64(),
    subgroup_first_object: is_first && sg_first,
    subgroup_end_of_group: sg_eog,
    meta,
    raw_props: real_props,
    payload_len: total_len,
    offset,
    payload: payload[:],
    arrival_ms: now_ms,
  }
}

///|
/// Deduplicates intra-node `SubTrack` pulls so $N \ge 1$ local viewers on Worker $A$ send
/// exactly **1** `SubTrack` frame to sibling Worker $B$, and only send `UnsubTrack` when $N \to 0$.
pub struct LoopPullTable {
  entries : Array[(@wire.FullTrackName, Byte, UInt32, Int32)]
  max_entries : Int32
  mut next_slot : UInt32
}

///|
pub fn LoopPullTable::new(max_entries~ : Int32 = 4096) -> LoopPullTable {
  {
    entries: [],
    max_entries: if max_entries < 1 {
      1
    } else {
      max_entries
    },
    next_slot: 1U,
  }
}

///|
/// Acquire a pull reference for `(track, owner_worker)`. Returns `Some((slot, is_first))` where
/// `is_first == true` ONLY on the `0 -> 1` transition, or `None` when `max_entries` is reached.
pub fn LoopPullTable::acquire(
  self : LoopPullTable,
  track : @wire.FullTrackName,
  owner_worker : Byte,
) -> (UInt32, Bool)? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (tr, ow, slot, refs) = self.entries[i]
    if ow == owner_worker && tr == track {
      self.entries[i] = (tr, ow, slot, refs + 1)
      return Some((slot, false))
    }
  }
  if self.entries.length() >= self.max_entries {
    return None
  }
  let mut slot = self.next_slot
  if slot == 0U {
    slot = 1U
  }
  self.next_slot = slot + 1U
  self.entries.push((track, owner_worker, slot, 1))
  Some((slot, true))
}

///|
/// Release one pull reference. When `owner_worker` is provided, verifies ownership before releasing.
/// Returns `Some((owner_worker, slot))` ONLY on the `1 -> 0` transition!
pub fn LoopPullTable::release(
  self : LoopPullTable,
  track : @wire.FullTrackName,
  owner_worker? : Byte,
) -> (Byte, UInt32)? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (tr, ow, slot, refs) = self.entries[i]
    if tr == track && (owner_worker is None || owner_worker == Some(ow)) {
      if refs <= 1 {
        ignore(self.entries.remove(i))
        return Some((ow, slot))
      } else {
        self.entries[i] = (tr, ow, slot, refs - 1)
        return None
      }
    }
  }
  None
}

///|
/// Evict all active pulls targeting a disconnected sibling `owner_worker`, returning freed slots.
pub fn LoopPullTable::clear_worker(
  self : LoopPullTable,
  owner_worker : Byte,
) -> Array[UInt32] {
  let freed : Array[UInt32] = []
  let mut i = 0
  while i < self.entries.length() {
    let (_, ow, slot, _) = self.entries[i]
    if ow == owner_worker {
      freed.push(slot)
      ignore(self.entries.remove(i))
    } else {
      i += 1
    }
  }
  freed
}

///|
pub fn LoopPullTable::find_track_by_slot(
  self : LoopPullTable,
  slot : UInt32,
) -> @wire.FullTrackName? {
  for i = 0; i < self.entries.length(); i = i + 1 {
    let (tr, _, s, _) = self.entries[i]
    if s == slot {
      return Some(tr)
    }
  }
  None
}
