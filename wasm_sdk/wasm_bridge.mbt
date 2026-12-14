///|
/// Scalar-Only WebAssembly-GC Foreign Library ABI for Browser Integration (`web/`):
/// - Zero linear-memory layout assumptions and zero host imports required
/// - Exchanges arbitrary binary frames (`SETUP`, `FullTrackName`, LOC payloads, TLV Actions/Events)
///   via packed little-endian `u32` staging calls (`lunacast_in_*` / `lunacast_out_*`)
/// - Multi-instance client table (`handle >= 0`) so a single browser tab can run multiple peers
///   or simultaneous WebTransport + WebSocket QMUX sessions over one `.wasm` instance.

///|
let max_wasm_clients : Int32 = 64

///|
priv struct WasmHostState {
  clients : Array[LunaClient?]
  mut in_buf : Buffer
  mut out_buf : Bytes
}

///|
let wasm_host : WasmHostState = {
  clients: [],
  in_buf: Buffer(capacity=1024),
  out_buf: b"",
}

///|
fn utf8_encode_str(s : String) -> Bytes {
  let buf = Buffer(capacity=s.length())
  for ch in s {
    let cp = ch.to_int()
    if cp < 0x80 {
      buf.write_byte(cp.to_byte())
    } else if cp < 0x800 {
      buf.write_byte((0xC0 | (cp >> 6)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    } else if cp < 0x10000 {
      buf.write_byte((0xE0 | (cp >> 12)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    } else {
      buf.write_byte((0xF0 | (cp >> 18)).to_byte())
      buf.write_byte((0x80 | ((cp >> 12) & 0x3F)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    }
  }
  buf.to_bytes()
}

///|
fn write_u16_le(buf : Buffer, v : Int32) -> Unit {
  buf.write_byte((v & 0xFF).to_byte())
  buf.write_byte(((v >> 8) & 0xFF).to_byte())
}

///|
fn write_u32_le(buf : Buffer, v : Int32) -> Unit {
  buf.write_byte((v & 0xFF).to_byte())
  buf.write_byte(((v >> 8) & 0xFF).to_byte())
  buf.write_byte(((v >> 16) & 0xFF).to_byte())
  buf.write_byte(((v >> 24) & 0xFF).to_byte())
}

///|
fn write_u64_le(buf : Buffer, v : UInt64) -> Unit {
  for i = 0; i < 8; i = i + 1 {
    buf.write_byte(((v >> (i * 8)) & 0xFFUL).to_byte())
  }
}

///|
fn read_u16_le(data : BytesView, off : Int32) -> Int32? {
  if off < 0 || off + 2 > data.length() {
    return None
  }
  let lo = data.unsafe_get(off).to_int()
  let hi = data.unsafe_get(off + 1).to_int()
  Some(lo | (hi << 8))
}

///|
/// Decode binary `FullTrackName`: `[ns_count:u16_le]([len:u16_le][seg])*[name_len:u16_le][name]`.
fn decode_track_name_le(raw : BytesView) -> @wire.FullTrackName? {
  let mut off = 0
  guard read_u16_le(raw, off) is Some(ns_count) else { return None }
  off += 2
  if ns_count > 32 {
    return None
  }
  let parts : Array[Bytes] = Array(capacity=ns_count)
  for _i = 0; _i < ns_count; _i = _i + 1 {
    guard read_u16_le(raw, off) is Some(slen) else { return None }
    off += 2
    if off + slen > raw.length() {
      return None
    }
    parts.push(raw[off:off + slen].to_owned())
    off += slen
  }
  guard read_u16_le(raw, off) is Some(nlen) else { return None }
  off += 2
  if off + nlen != raw.length() {
    return None
  }
  Some({ track_ns: { parts, }, name: raw[off:off + nlen].to_owned(), })
}

///|
fn encode_track_name_le(buf : Buffer, tr : @wire.FullTrackName) -> Unit {
  write_u16_le(buf, tr.track_ns.parts.length())
  for p in tr.track_ns.parts {
    write_u16_le(buf, p.length())
    buf.write_bytesview(p[:])
  }
  write_u16_le(buf, tr.name.length())
  buf.write_bytesview(tr.name[:])
}

///|
fn get_client(handle : Int32) -> LunaClient? {
  if handle < 0 || handle >= wasm_host.clients.length() {
    return None
  }
  wasm_host.clients[handle]
}

///|
fn take_in_bytes() -> Bytes {
  let b = wasm_host.in_buf.to_bytes()
  // Replace backing Buffer so sensitive staged bytes (e.g. JWT tokens) never linger in reused memory.
  wasm_host.in_buf = Buffer(capacity=64)
  b
}

///|
/// Clear the Wasm-GC output and input staging buffers immediately after draining to prevent
/// cross-session retention of SETUP JWTs or media payloads.
#export_name("lunacast_out_clear")
pub fn lunacast_out_clear() -> Unit {
  wasm_host.out_buf = b""
  wasm_host.in_buf = Buffer(capacity=64)
}

///|
/// Reset the Wasm-GC byte staging input buffer.
#export_name("lunacast_in_reset")
pub fn lunacast_in_reset() -> Unit {
  wasm_host.in_buf = Buffer(capacity=64)
}

///|
/// Append 1..4 little-endian bytes packed in `word` into the input staging buffer.
#export_name("lunacast_in_push_u32")
pub fn lunacast_in_push_u32(word : UInt32, nbytes : Int32) -> Unit {
  let n = if nbytes < 0 { 0 } else if nbytes > 4 { 4 } else { nbytes }
  for i = 0; i < n; i = i + 1 {
    wasm_host.in_buf.write_byte(((word >> (i * 8)) & 0xFFU).to_byte())
  }
}

///|
/// Append a single byte (0..255) into the input staging buffer.
#export_name("lunacast_in_push_byte")
pub fn lunacast_in_push_byte(b : Int32) -> Unit {
  wasm_host.in_buf.write_byte((b & 0xFF).to_byte())
}

///|
/// Return the length in bytes of the current output staging buffer.
#export_name("lunacast_out_len")
pub fn lunacast_out_len() -> Int32 {
  wasm_host.out_buf.length()
}

///|
/// Read up to 4 bytes starting at `offset` packed as a little-endian `UInt32`.
#export_name("lunacast_out_read_u32")
pub fn lunacast_out_read_u32(offset : Int32) -> UInt32 {
  let len = wasm_host.out_buf.length()
  if offset < 0 || offset >= len {
    return 0U
  }
  let mut w = 0U
  for i = 0; i < 4; i = i + 1 {
    let idx = offset + i
    if idx < len {
      w = w | (wasm_host.out_buf.unsafe_get(idx).to_uint() << (i * 8))
    }
  }
  w
}

///|
/// Read a single byte at `offset` from the output staging buffer, or `-1` if out of range.
#export_name("lunacast_out_read_byte")
pub fn lunacast_out_read_byte(offset : Int32) -> Int32 {
  if offset < 0 || offset >= wasm_host.out_buf.length() {
    return -1
  }
  wasm_host.out_buf.unsafe_get(offset).to_int()
}

///|
/// Create a new `LunaClient` (`transport_kind`: 0=WebTransport, 1=RawQuic).
/// Any bytes staged in `in_buf` are consumed as the optional UTF-8 JWT token.
/// Returns non-negative client handle or `-1` if client table is full.
#export_name("lunacast_client_new")
pub fn lunacast_client_new(
  transport_kind : Int32,
  target_buffer_ms : Int32,
) -> Int32 {
  let jwt = take_in_bytes()
  let transport : @session.Transport = if transport_kind == 1 {
    NativeQuic
  } else {
    WebTransport
  }
  let buf_ms = if target_buffer_ms < 0 {
    60L
  } else {
    target_buffer_ms.to_int64()
  }
  let cli = LunaClient::new(transport~, auth_jwt=jwt, target_buffer_ms=buf_ms)
  for i = 0; i < wasm_host.clients.length(); i = i + 1 {
    if wasm_host.clients[i] is None {
      wasm_host.clients[i] = Some(cli)
      return i
    }
  }
  if wasm_host.clients.length() >= max_wasm_clients {
    return -1
  }
  let h = wasm_host.clients.length()
  wasm_host.clients.push(Some(cli))
  h
}

///|
/// Release a `LunaClient` handle (`1` on success, `0` if invalid).
#export_name("lunacast_client_free")
pub fn lunacast_client_free(handle : Int32) -> Int32 {
  if handle < 0 || handle >= wasm_host.clients.length() {
    return 0
  }
  if wasm_host.clients[handle] is Some(_) {
    wasm_host.clients[handle] = None
    // Always purge shared staging buffers on client teardown to prevent cross-session residue.
    wasm_host.in_buf = Buffer(capacity=64)
    wasm_host.out_buf = b""
    return 1
  }
  0
}

///|
/// Rotate JWT using bytes currently staged in `in_buf` (`1` on success, `0` on invalid handle).
#export_name("lunacast_client_rotate_jwt")
pub fn lunacast_client_rotate_jwt(handle : Int32) -> Int32 {
  let jwt = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return 0 }
  cli.rotate_auth_jwt(jwt)
  1
}

///|
/// Start MOQT `draft-23` handshake (`SETUP 0x2F00`).
/// Stages the emitted `SETUP` wire bytes into `out_buf` (and queues `OpenControlStream`).
/// Returns `SETUP` byte length, or `-1` on error.
#export_name("lunacast_client_start_handshake")
pub fn lunacast_client_start_handshake(handle : Int32) -> Int32 {
  guard get_client(handle) is Some(cli) else { return -1 }
  let setup_opt = Some(cli.start_handshake()) catch { _ => None }
  guard setup_opt is Some(b) else { return -1 }
  wasm_host.out_buf = b
  b.length()
}

///|
/// Issue `PUBLISH` for a `FullTrackName` staged in `in_buf` (`encode_track_name_le` layout).
/// Returns allocated client bidi `stream_id >= 0`, or `-1L` on error.
#export_name("lunacast_client_publish_track")
pub fn lunacast_client_publish_track(
  handle : Int32,
  track_alias : Int64,
) -> Int64 {
  let raw = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return -1L }
  guard decode_track_name_le(raw[:]) is Some(tr) else { return -1L }
  match cli.publish_track(tr, track_alias.reinterpret_as_uint64()) {
    Some(sid) => sid.reinterpret_as_int64()
    None => -1L
  }
}

///|
/// Issue `SUBSCRIBE` for a `FullTrackName` staged in `in_buf`.
/// Returns allocated client bidi `stream_id >= 0`, or `-1L` on error.
#export_name("lunacast_client_subscribe_track")
pub fn lunacast_client_subscribe_track(
  handle : Int32,
  paused : Int32,
  rendezvous_ms : Int32,
) -> Int64 {
  lunacast_client_subscribe_live(handle, paused, rendezvous_ms, 0)
}

///|
/// Subscribe with an optional object delivery timeout in milliseconds.
/// The separate export keeps the original three-argument ABI intact.
#export_name("lunacast_client_subscribe_live")
pub fn lunacast_client_subscribe_live(
  handle : Int32,
  paused : Int32,
  rendezvous_ms : Int32,
  delivery_ms : Int32,
) -> Int64 {
  let raw = take_in_bytes()
  guard delivery_ms >= 0 else { return -1L }
  guard get_client(handle) is Some(cli) else { return -1L }
  guard decode_track_name_le(raw[:]) is Some(tr) else { return -1L }
  let rto = if rendezvous_ms > 0 { rendezvous_ms.to_uint64() } else { 0UL }
  match
    cli.subscribe_track(
      tr,
      paused=paused != 0,
      rendezvous_timeout_ms=rto,
      delivery_timeout_ms=delivery_ms.to_uint64(),
    ) {
    Some(sid) => sid.reinterpret_as_int64()
    None => -1L
  }
}

///|
/// Subscribe to `lunacast/v1/room/<room_id>/catalog` using `room_id` UTF-8 bytes staged in `in_buf`.
#export_name("lunacast_client_subscribe_room_catalog")
pub fn lunacast_client_subscribe_room_catalog(handle : Int32) -> Int64 {
  let room_id = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return -1L }
  match cli.subscribe_room_catalog(room_id) {
    Some(sid) => sid.reinterpret_as_int64()
    None => -1L
  }
}

///|
/// Send `PUBLISH_DONE` + FIN on a locally published track stream (`1` on success, `0` otherwise).
#export_name("lunacast_client_unpublish_track")
pub fn lunacast_client_unpublish_track(
  handle : Int32,
  stream_id : Int64,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return 0 }
  if cli.unpublish_track(stream_id.reinterpret_as_uint64()) {
    1
  } else {
    0
  }
}

///|
/// Cancel an active remote subscription stream cleanly (`1` on success, `0` otherwise).
#export_name("lunacast_client_unsubscribe_track")
pub fn lunacast_client_unsubscribe_track(
  handle : Int32,
  stream_id : Int64,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return 0 }
  if cli.unsubscribe_track(stream_id.reinterpret_as_uint64()) {
    1
  } else {
    0
  }
}

///|
/// Send `REQUEST_UPDATE` (`PAUSED` + optional `NEW_GROUP_REQUEST`) on an active subscription.
#export_name("lunacast_client_update_pause")
pub fn lunacast_client_update_pause(
  handle : Int32,
  stream_id : Int64,
  paused : Int32,
  request_keyframe : Int32,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return 0 }
  let ok = cli.update_subscription_pause(
    stream_id.reinterpret_as_uint64(),
    paused != 0,
    request_keyframe=request_keyframe != 0,
  )
  if ok {
    1
  } else {
    0
  }
}

///|
/// Encode a LOC-05 + MOQT `draft-23` Subgroup object from media payload staged in `in_buf`.
/// `flags`: bit 0 = `is_keyframe`, bit 1 = `end_of_group`, bit 2 = `has_audio_level`,
///          bit 5 (0x20) = `omit_video_marking` (E2EE privacy mode for audio without `0x0C`).
/// Stages the encoded wire bytes in `out_buf` (and queues `OpenUniDataStream`).
#export_name("lunacast_client_publish_loc_frame")
pub fn lunacast_client_publish_loc_frame(
  handle : Int32,
  track_alias : Int64,
  group_id : Int64,
  object_id : Int64,
  timestamp_us : Int64,
  flags : Int32,
  priority : Int32,
  audio_level_dbov : Int32,
) -> Int32 {
  let payload = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return -1 }
  let is_keyframe = (flags & 1) != 0
  let end_of_group = (flags & 2) != 0
  let has_audio = (flags & 4) != 0
  let omit_video_marking = (flags & 32) != 0
  let prio = (priority & 0xFF).to_byte()
  let wire_opt = if has_audio {
    Some(
      cli.publish_loc_frame(
        track_alias.reinterpret_as_uint64(),
        group_id.reinterpret_as_uint64(),
        object_id.reinterpret_as_uint64(),
        payload[:],
        timestamp_us=timestamp_us.reinterpret_as_uint64(),
        is_keyframe~,
        audio_level_dbov=(audio_level_dbov & 0xFF).to_byte(),
        omit_video_marking~,
        priority=prio,
        end_of_group~,
      ),
    ) catch {
      _ => None
    }
  } else {
    Some(
      cli.publish_loc_frame(
        track_alias.reinterpret_as_uint64(),
        group_id.reinterpret_as_uint64(),
        object_id.reinterpret_as_uint64(),
        payload[:],
        timestamp_us=timestamp_us.reinterpret_as_uint64(),
        is_keyframe~,
        omit_video_marking~,
        priority=prio,
        end_of_group~,
      ),
    ) catch {
      _ => None
    }
  }
  guard wire_opt is Some(w) else { return -1 }
  wasm_host.out_buf = w
  w.length()
}

///|
/// Plan A TX Zero-Copy Header Encoder: encodes ONLY ~22B MOQT Subgroup + LOC-05 header into `out_buf`.
/// `flags`: bit 0 = is_keyframe, bit 1 = end_of_group, bit 2 = has_audio_level,
///          bit 3 = include_subgroup_header, bit 4 = has_prev_object_id,
///          bit 5 = omit_video_marking, bits 6..8 = temporal_id, bit 9 = reference_frame.
#export_name("lunacast_client_encode_loc_header")
pub fn lunacast_client_encode_loc_header(
  handle : Int32,
  track_alias : Int64,
  group_id : Int64,
  object_id : Int64,
  prev_object_id : Int64,
  payload_len : Int32,
  timestamp_us : Int64,
  flags : Int32,
  priority : Int32,
  audio_level_dbov : Int32,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return -1 }
  let is_keyframe = (flags & 1) != 0
  let end_of_group = (flags & 2) != 0
  let has_audio = (flags & 4) != 0
  let include_subgroup_header = (flags & 8) != 0
  let prev_opt : UInt64? = if (flags & 16) != 0 {
    Some(prev_object_id.reinterpret_as_uint64())
  } else {
    None
  }
  let omit_video_marking = (flags & 32) != 0
  let prio = (priority & 0xFF).to_byte()
  let wire_opt = if has_audio {
    Some(
      cli.encode_loc_frame_header(
        track_alias.reinterpret_as_uint64(),
        group_id.reinterpret_as_uint64(),
        object_id.reinterpret_as_uint64(),
        prev_opt,
        payload_len,
        timestamp_us=timestamp_us.reinterpret_as_uint64(),
        is_keyframe~,
        audio_level_dbov=(audio_level_dbov & 0xFF).to_byte(),
        omit_video_marking~,
        priority=prio,
        end_of_group~,
        include_subgroup_header~,
      ),
    ) catch {
      _ => None
    }
  } else {
    Some(
      cli.encode_loc_frame_header(
        track_alias.reinterpret_as_uint64(),
        group_id.reinterpret_as_uint64(),
        object_id.reinterpret_as_uint64(),
        prev_opt,
        payload_len,
        timestamp_us=timestamp_us.reinterpret_as_uint64(),
        is_keyframe~,
        omit_video_marking~,
        priority=prio,
        end_of_group~,
        include_subgroup_header~,
        temporal_id=((flags >> 6) & 7).to_byte(),
        reference_frame=(flags & 512) != 0,
      ),
    ) catch {
      _ => None
    }
  }
  guard wire_opt is Some(w) else { return -1 }
  wasm_host.out_buf = w
  w.length()
}

///|
/// Plan A RX Zero-Copy LOC Metadata Scheduler: reads only ~16B LOC properties from `in_buf`,
/// schedules via `SharedSyncPlayhead` / `SlewClock`, and writes compact metadata into `out_buf`.
/// Returns `1` on media track match (`out_buf` populated), `0` if catalog/unknown alias (fall back).
#export_name("lunacast_client_schedule_loc_meta")
pub fn lunacast_client_schedule_loc_meta(
  handle : Int32,
  track_alias : Int64,
  group_id : Int64,
  subgroup_id : Int64,
  object_id : Int64,
  now_local_us : Int64,
) -> Int32 {
  let props = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return 0 }
  guard cli.schedule_loc_meta(
      track_alias.reinterpret_as_uint64(),
      group_id.reinterpret_as_uint64(),
      subgroup_id.reinterpret_as_uint64(),
      object_id.reinterpret_as_uint64(),
      props[:],
      now_local_us,
    )
    is Some(f) else {
    return 0
  }
  let buf = Buffer(capacity=64)
  let mut flags = 0
  if f.is_keyframe {
    flags = flags | 1
  }
  if f.audio_level_dbov is Some(_) {
    flags = flags | 2
  }
  if !f.audio_config.is_empty() {
    flags = flags | 8
  }
  buf.write_byte(flags.to_byte())
  buf.write_byte(f.audio_level_dbov.unwrap_or(b'\x7F'))
  write_u64_le(buf, f.timestamp_us.reinterpret_as_uint64())
  match f.schedule {
    RenderAt(present_at_us~, delay_us~) => {
      buf.write_byte(b'\x01')
      write_u64_le(buf, present_at_us.reinterpret_as_uint64())
      write_u64_le(buf, delay_us.reinterpret_as_uint64())
    }
    DropLate(late_by_us~) => {
      buf.write_byte(b'\x02')
      write_u64_le(buf, late_by_us.reinterpret_as_uint64())
      write_u64_le(buf, 0UL)
    }
  }
  encode_track_name_le(buf, f.track)
  buf.write_bytesview(f.audio_config[:])
  wasm_host.out_buf = buf.to_bytes()
  1
}

///|
/// Feed bytes received on a bidirectional stream (`stream_id`, `fin != 0`) staged in `in_buf`.
#export_name("lunacast_client_on_bidi_data")
pub fn lunacast_client_on_bidi_data(
  handle : Int32,
  stream_id : Int64,
  fin : Int32,
) -> Int32 {
  let chunk = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return 0 }
  cli.on_bidi_data(stream_id.reinterpret_as_uint64(), chunk[:], fin != 0)
  1
}

///|
/// Feed bytes received on a peer-initiated unidirectional stream (`sid % 4 == 3`) staged in `in_buf`.
#export_name("lunacast_client_on_uni_data")
pub fn lunacast_client_on_uni_data(
  handle : Int32,
  stream_id : Int64,
  fin : Int32,
  now_local_us : Int64,
) -> Int32 {
  let chunk = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return 0 }
  cli.on_uni_data(
    stream_id.reinterpret_as_uint64(),
    chunk[:],
    fin != 0,
    now_local_us~,
  )
  1
}

///|
/// Feed an incoming MOQT Object Datagram staged in `in_buf`.
#export_name("lunacast_client_on_datagram")
pub fn lunacast_client_on_datagram(
  handle : Int32,
  now_local_us : Int64,
) -> Int32 {
  let dg = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return 0 }
  cli.on_datagram(dg[:], now_local_us~)
  1
}

///|
/// Notify Wasm-GC `LunaClient` of a peer `RESET_STREAM` (`code` in MOQT/QUIC space).
#export_name("lunacast_client_on_stream_reset")
pub fn lunacast_client_on_stream_reset(
  handle : Int32,
  stream_id : Int64,
  code : Int64,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return 0 }
  cli.on_stream_reset(
    stream_id.reinterpret_as_uint64(),
    code=code.reinterpret_as_uint64(),
  )
  1
}

///|
/// Notify Wasm-GC `LunaClient` of a peer `STOP_SENDING`.
#export_name("lunacast_client_on_stop_sending")
pub fn lunacast_client_on_stop_sending(
  handle : Int32,
  stream_id : Int64,
  code : Int64,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return 0 }
  cli.on_stop_sending(
    stream_id.reinterpret_as_uint64(),
    code=code.reinterpret_as_uint64(),
  )
  1
}

///|
/// Drain pending `ClientAction` items into `out_buf` as a little-endian binary TLV list.
/// Returns the action count (`-1` on invalid handle).
#export_name("lunacast_client_poll_actions")
pub fn lunacast_client_poll_actions(handle : Int32) -> Int32 {
  guard get_client(handle) is Some(cli) else { return -1 }
  let acts = cli.take_actions()
  if acts.is_empty() {
    wasm_host.out_buf = b""
    return 0
  }
  let buf = Buffer(capacity=128)
  write_u32_le(buf, acts.length())
  for act in acts {
    match act {
      OpenControlStream(data) => {
        buf.write_byte(b'\x01')
        write_u32_le(buf, data.length())
        buf.write_bytesview(data[:])
      }
      WriteStream(stream_id~, data~, fin~) => {
        buf.write_byte(b'\x02')
        write_u64_le(buf, stream_id)
        buf.write_byte(if fin { b'\x01' } else { b'\x00' })
        write_u32_le(buf, data.length())
        buf.write_bytesview(data[:])
      }
      OpenUniDataStream(data~, fin~) => {
        buf.write_byte(b'\x03')
        buf.write_byte(if fin { b'\x01' } else { b'\x00' })
        write_u32_le(buf, data.length())
        buf.write_bytesview(data[:])
      }
      ResetStream(stream_id~, code~) => {
        buf.write_byte(b'\x04')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, code)
      }
      StopSending(stream_id~, code~) => {
        buf.write_byte(b'\x05')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, code)
      }
      CloseSession(code~, reason~) => {
        let rb = utf8_encode_str(reason)
        buf.write_byte(b'\x06')
        write_u64_le(buf, code)
        write_u32_le(buf, rb.length())
        buf.write_bytesview(rb[:])
      }
    }
  }
  wasm_host.out_buf = buf.to_bytes()
  acts.length()
}

///|
/// Drain pending `ClientEvent` items into `out_buf` as a little-endian binary TLV list.
/// Returns the event count (`-1` on invalid handle).
#export_name("lunacast_client_poll_events")
pub fn lunacast_client_poll_events(handle : Int32) -> Int32 {
  guard get_client(handle) is Some(cli) else { return -1 }
  let evs = cli.take_events()
  if evs.is_empty() {
    wasm_host.out_buf = b""
    return 0
  }
  let buf = Buffer(capacity=256)
  write_u32_le(buf, evs.length())
  for ev in evs {
    match ev {
      Connected => buf.write_byte(b'\x01')
      PublishAccepted(stream_id~) => {
        buf.write_byte(b'\x02')
        write_u64_le(buf, stream_id)
      }
      SubscribeAccepted(stream_id~, track_alias~) => {
        buf.write_byte(b'\x03')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, track_alias)
      }
      RequestRejected(stream_id~, code~, reason~) => {
        buf.write_byte(b'\x04')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, code)
        write_u32_le(buf, reason.length())
        buf.write_bytesview(reason[:])
      }
      TrackEnded(stream_id~, status_code~, reason~) => {
        buf.write_byte(b'\x08')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, status_code)
        write_u32_le(buf, reason.length())
        buf.write_bytesview(reason[:])
      }
      PublisherUpdateRequested(
        stream_id~,
        paused~,
        request_keyframe~,
        requested_group~,
      ) => {
        // Preserve tag 9 and its original width for untargeted updates.
        buf.write_byte(if requested_group == 0UL { b'\x09' } else { b'\x0C' })
        write_u64_le(buf, stream_id)
        let p_code : Byte = match paused {
          None => b'\xFF'
          Some(false) => b'\x00'
          Some(true) => b'\x01'
        }
        buf.write_byte(p_code)
        buf.write_byte(if request_keyframe { b'\x01' } else { b'\x00' })
        if requested_group != 0UL {
          write_u64_le(buf, requested_group)
        }
      }
      RepairRequested(stream_id~, track~, group_id~, object_id~) => {
        buf.write_byte(b'\x0D')
        write_u64_le(buf, stream_id)
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, object_id)
      }
      RepairFrame(
        stream_id~,
        track~,
        group_id~,
        object_id~,
        timestamp_us~,
        payload~,
      ) => {
        buf.write_byte(b'\x0E')
        write_u64_le(buf, stream_id)
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, object_id)
        write_u64_le(buf, timestamp_us.reinterpret_as_uint64())
        // Other publishers can deliver audio between a gap and its
        // repair. Sample only this publisher's clock without updating it.
        let key = format_track_ns_string(track.track_ns)
        let playhead = cli.playheads.get(key).unwrap_or(cli.default_playhead)
        write_u64_le(buf, playhead.clock_offset_us().reinterpret_as_uint64())
        write_u32_le(buf, payload.length())
        buf.write_bytesview(payload[:])
      }
      CatalogUpdated(tracks) => {
        let jarr : Array[@json.Json] = Array(capacity=tracks.length())
        for t in tracks {
          jarr.push(@json.Json::object(t.fields()))
        }
        let jb = utf8_encode_str(@json.Json::array(jarr).stringify())
        buf.write_byte(b'\x05')
        write_u32_le(buf, jb.length())
        buf.write_bytesview(jb[:])
      }
      EventTimelineUpdated(track~, group_id~, object_id~, records~) => {
        let jb = utf8_encode_str(@msf.encode_event_timeline(records))
        buf.write_byte(b'\x0A')
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, object_id)
        write_u32_le(buf, jb.length())
        buf.write_bytesview(jb[:])
      }
      SubgroupAborted(track~, group_id~, subgroup_id~, code~) => {
        buf.write_byte(b'\x0B')
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, subgroup_id)
        write_u64_le(buf, code)
      }
      MediaFrame(f) => {
        buf.write_byte(b'\x06')
        encode_track_name_le(buf, f.track)
        write_u64_le(buf, f.group_id)
        write_u64_le(buf, f.subgroup_id)
        write_u64_le(buf, f.object_id)
        let mut fl = 0
        if f.is_keyframe {
          fl = fl | 1
        }
        let dbov = match f.audio_level_dbov {
          Some(d) => {
            fl = fl | 2
            d
          }
          None => b'\x00'
        }
        let (s1, s2) = match f.schedule {
          RenderAt(present_at_us~, delay_us~) =>
            (
              present_at_us.reinterpret_as_uint64(),
              delay_us.reinterpret_as_uint64(),
            )
          DropLate(late_by_us~) => {
            fl = fl | 4
            (late_by_us.reinterpret_as_uint64(), 0UL)
          }
        }
        if !f.audio_config.is_empty() {
          fl = fl | 8
        }
        buf.write_byte(fl.to_byte())
        buf.write_byte(dbov)
        write_u64_le(buf, f.timestamp_us.reinterpret_as_uint64())
        write_u64_le(buf, s1)
        write_u64_le(buf, s2)
        write_u32_le(buf, f.payload.length())
        buf.write_bytesview(f.payload[:])
        if !f.audio_config.is_empty() {
          write_u32_le(buf, f.audio_config.length())
          buf.write_bytesview(f.audio_config[:])
        }
      }
      Goaway(new_session_uri~, timeout_ms~) => {
        buf.write_byte(b'\x07')
        write_u64_le(buf, timeout_ms)
        write_u32_le(buf, new_session_uri.length())
        buf.write_bytesview(new_session_uri[:])
      }
    }
  }
  wasm_host.out_buf = buf.to_bytes()
  evs.length()
}

///|
/// Return the `SlewClock` current offset in microseconds for `handle` (`0L` if invalid).
#export_name("lunacast_client_clock_offset_us")
pub fn lunacast_client_clock_offset_us(handle : Int32) -> Int64 {
  guard get_client(handle) is Some(cli) else { return 0L }
  cli.clock_offset_us()
}

///|
/// Subscribe to an MSF `eventtimeline` track (staged in `in_buf` via `encode_track_name_le`).
#export_name("lunacast_client_subscribe_event_timeline")
pub fn lunacast_client_subscribe_event_timeline(
  handle : Int32,
  paused : Int32,
  rendezvous_ms : Int32,
) -> Int64 {
  let raw = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return -1L }
  guard decode_track_name_le(raw[:]) is Some(tr) else { return -1L }
  let rto = if rendezvous_ms > 0 { rendezvous_ms.to_uint64() } else { 0UL }
  match
    cli.subscribe_event_timeline_track(
      tr,
      paused=paused != 0,
      rendezvous_timeout_ms=rto,
    ) {
    Some(sid) => sid.reinterpret_as_int64()
    None => -1L
  }
}

///|
/// Publish an MSF `eventtimeline` JSON array payload (staged as UTF-8 JSON text in `in_buf`).
/// Returns `1` on success, `0` on parse/handle failure.
#export_name("lunacast_client_publish_event_timeline")
pub fn lunacast_client_publish_event_timeline(
  handle : Int32,
  track_alias : Int64,
  group_id : Int64,
  object_id : Int64,
  gzip : Int32,
) -> Int32 {
  let raw = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return 0 }
  let records = @msf.decode_event_timeline_bytes(raw[:]) catch { _ => return 0 }
  let res : Result[Bytes, Error] = Ok(
    cli.publish_event_timeline(
      track_alias.reinterpret_as_uint64(),
      group_id.reinterpret_as_uint64(),
      object_id.reinterpret_as_uint64(),
      records,
      gzip=gzip != 0,
    ),
  ) catch {
    e => Err(e)
  }
  match res {
    Ok(_) => 1
    Err(_) => 0
  }
}
