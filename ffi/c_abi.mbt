///|
/// Pure Synchronous Sans-I/O C ABI Core (`ffi/c_abi.mbt`, Option 1A):
/// Exposes zero-pointer-hazard integer staging endpoints (`mbt_lc_*`) wrapped by thread-safe C11
/// functions in `ffi/c_bridge.c` (`ffi/include/lunacast.h`). Zero async runtime dependencies;
/// strict opaque `Int32` handle tables bounded at 1,024 slots with explicit `*_free` release.

///|
let max_ffi_handles : Int32 = 1_024

///|
let max_ffi_stage_bytes : Int32 = 16_777_216

///|
priv struct FfiState {
  in1 : Buffer
  in2 : Buffer
  in3 : Buffer
  mut out : Bytes
  mut out_u64_a : UInt64
  mut out_u64_b : UInt64
  mut out_i32_a : Int32
  mut out_i32_b : Int32
  mut out_i32_c : Int32
  mut out_i32_d : Int32
  keyrings : Map[Int32, @sframe.RoomSFrameKeyring]
  encryptors : Map[Int32, @sframe.RoomStreamEncryptor]
  secure_objs : Map[Int32, @sframe.SecureObjectsContext]
  mut next_handle : Int32
}

///|
let ffi_state : FfiState = {
  in1: Buffer(capacity=4096),
  in2: Buffer(capacity=1024),
  in3: Buffer(capacity=256),
  out: b"",
  out_u64_a: 0UL,
  out_u64_b: 0UL,
  out_i32_a: 0,
  out_i32_b: 0,
  out_i32_c: 0,
  out_i32_d: 0,
  keyrings: Map([]),
  encryptors: Map([]),
  secure_objs: Map([]),
  next_handle: 1,
}

///|
fn[T] alloc_ffi_handle(tbl : Map[Int32, T], item : T) -> Int32 {
  if tbl.length() >= max_ffi_handles {
    return -6 // LC_ERR_CAPACITY
  }
  let mut tries = 0
  while tries <= max_ffi_handles {
    let h = ffi_state.next_handle
    ffi_state.next_handle = if h >= 0x3FFF_FFFF { 1 } else { h + 1 }
    if !tbl.contains(h) {
      tbl[h] = item
      return h
    }
    tries += 1
  }
  -6
}

///|
fn push_u32_to_buf(buf : Buffer, word : UInt32, count : Int32) -> Unit {
  if count <= 0 || buf.length() + count > max_ffi_stage_bytes {
    return
  }
  let n = if count > 4 { 4 } else { count }
  for i = 0; i < n; i = i + 1 {
    buf.write_byte(((word >> (i * 8)) & 0xFFU).to_byte())
  }
}

///|
fn take_buf1() -> Bytes {
  let b = ffi_state.in1.to_bytes()
  ffi_state.in1.reset()
  b
}

///|
fn take_buf2() -> Bytes {
  let b = ffi_state.in2.to_bytes()
  ffi_state.in2.reset()
  b
}

///|
fn take_buf3() -> Bytes {
  let b = ffi_state.in3.to_bytes()
  ffi_state.in3.reset()
  b
}

///|
fn utf8_str_to_bytes(s : String) -> Bytes {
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
#export_name("mbt_lc_stage_reset")
pub fn mbt_lc_stage_reset(slot : Int32) -> Unit {
  if slot == 1 {
    ffi_state.in1.reset()
  } else if slot == 2 {
    ffi_state.in2.reset()
  } else if slot == 3 {
    ffi_state.in3.reset()
  } else {
    ffi_state.in1.reset()
    ffi_state.in2.reset()
    ffi_state.in3.reset()
    ffi_state.out = b""
  }
}

///|
#export_name("mbt_lc_stage_push_u32")
pub fn mbt_lc_stage_push_u32(
  slot : Int32,
  word : UInt32,
  count : Int32,
) -> Unit {
  if slot == 1 {
    push_u32_to_buf(ffi_state.in1, word, count)
  } else if slot == 2 {
    push_u32_to_buf(ffi_state.in2, word, count)
  } else if slot == 3 {
    push_u32_to_buf(ffi_state.in3, word, count)
  }
}

///|
#export_name("mbt_lc_out_len")
pub fn mbt_lc_out_len() -> Int32 {
  ffi_state.out.length()
}

///|
#export_name("mbt_lc_out_read_u32")
pub fn mbt_lc_out_read_u32(offset : Int32) -> UInt32 {
  let b = ffi_state.out
  let n = b.length()
  if offset < 0 || offset >= n {
    return 0U
  }
  let mut w = 0U
  let rem = if n - offset < 4 { n - offset } else { 4 }
  for i = 0; i < rem; i = i + 1 {
    w = w | (b.unsafe_get(offset + i).to_uint() << (i * 8))
  }
  w
}

///|
#export_name("mbt_lc_out_u64")
pub fn mbt_lc_out_u64(which : Int32) -> UInt64 {
  if which == 0 {
    ffi_state.out_u64_a
  } else {
    ffi_state.out_u64_b
  }
}

///|
#export_name("mbt_lc_out_i32")
pub fn mbt_lc_out_i32(which : Int32) -> Int32 {
  match which {
    0 => ffi_state.out_i32_a
    1 => ffi_state.out_i32_b
    2 => ffi_state.out_i32_c
    _ => ffi_state.out_i32_d
  }
}

///|
#export_name("mbt_lc_varint_encode")
pub fn mbt_lc_varint_encode(val : UInt64) -> Int32 {
  if val > @wire.max_varint {
    return -1
  }
  let buf = Buffer(capacity=8)
  @wire.write_varint(buf, val)
  ffi_state.out = buf.to_bytes()
  ffi_state.out.length()
}

///|
#export_name("mbt_lc_varint_decode")
pub fn mbt_lc_varint_decode() -> Int32 {
  let raw = take_buf1()
  match @wire.decode_varint(raw[:]) {
    Some((v, used)) => {
      ffi_state.out_u64_a = v
      used
    }
    None => -3
  }
}

///|
#export_name("mbt_lc_loc_encode_properties")
pub fn mbt_lc_loc_encode_properties(
  timescale : UInt64,
  timestamp : UInt64,
  include_marking : Int32,
  is_keyframe : Int32,
  temporal_id : Int32,
  spatial_lid : Int32,
  audio_level_byte : Int32,
) -> Int32 {
  let tid = (temporal_id & 0x07).to_byte()
  let kf = is_keyframe != 0
  let mark_opt : Bytes? = if include_marking != 0 {
    let b0 = @loc.frame_marking_byte0(
      start_of_frame=true,
      end_of_frame=true,
      independent=kf,
      discardable=!kf && tid > b'\x00',
      base_layer_sync=kf,
      temporal_id=tid,
    )
    if spatial_lid >= 0 && spatial_lid <= 255 {
      Some(Bytes::from_array([b0, spatial_lid.to_byte()]))
    } else {
      Some(Bytes::from_array([b0]))
    }
  } else {
    None
  }
  let meta_res : Result[@loc.LocFastMeta, @loc.LocError] = Ok(
    match (mark_opt, audio_level_byte >= 0 && audio_level_byte <= 255) {
      (Some(m), true) =>
        @loc.LocFastMeta::build(
          timescale~,
          timestamp~,
          marking=m[:],
          audio_level=audio_level_byte.to_byte(),
        )
      (Some(m), false) =>
        @loc.LocFastMeta::build(timescale~, timestamp~, marking=m[:])
      (None, true) =>
        @loc.LocFastMeta::build(
          timescale~,
          timestamp~,
          audio_level=audio_level_byte.to_byte(),
        )
      (None, false) => @loc.LocFastMeta::build(timescale~, timestamp~)
    },
  ) catch {
    e => Err(e)
  }
  guard meta_res is Ok(meta) else { return -1 }
  let buf = Buffer(capacity=32)
  @loc.encode_loc_properties(buf, meta) catch {
    _ => return -3
  }
  ffi_state.out = buf.to_bytes()
  ffi_state.out.length()
}

///|
fn store_loc_meta_fields(meta : @loc.LocFastMeta) -> Unit {
  ffi_state.out_u64_a = meta.timescale
  ffi_state.out_u64_b = meta.timestamp
  let mut bits = 0
  if meta.has_timescale() {
    bits = bits | 1
  }
  if meta.has_timestamp() {
    bits = bits | 2
  }
  if meta.has_video_marking() {
    bits = bits | 4
  }
  if meta.is_independent() {
    bits = bits | 8
  }
  if meta.is_discardable() {
    bits = bits | 16
  }
  if meta.base_layer_sync() {
    bits = bits | 32
  }
  if meta.voice_activity() {
    bits = bits | 64
  }
  ffi_state.out_i32_a = bits
  ffi_state.out_i32_b = meta.temporal_id().to_int()
  ffi_state.out_i32_c = match meta.layer_id() {
    Some(l) => l.to_int()
    None => -1
  }
  ffi_state.out_i32_d = if meta.has_audio_level() {
    meta.audio_level_dbov().to_int()
  } else {
    -1
  }
}

///|
#export_name("mbt_lc_loc_decode_properties")
pub fn mbt_lc_loc_decode_properties() -> Int32 {
  let raw = take_buf1()
  let meta = @loc.parse_loc_properties(raw[:]) catch { _ => return -3 }
  store_loc_meta_fields(meta)
  0
}

///|
#export_name("mbt_lc_loc_pack_private_0a")
pub fn mbt_lc_loc_pack_private_0a() -> Int32 {
  let priv_kvps = take_buf1()
  let media = take_buf2()
  ffi_state.out = @loc.encode_private_loc_payload(priv_kvps[:], media[:])
  ffi_state.out.length()
}

///|
#export_name("mbt_lc_loc_unpack_private_0a")
pub fn mbt_lc_loc_unpack_private_0a() -> Int32 {
  let plain = take_buf1()
  let dec = @loc.decode_private_loc_payload(plain[:]) catch { _ => return -3 }
  store_loc_meta_fields(dec.meta)
  ffi_state.out = dec.media_payload.to_owned()
  ffi_state.out.length()
}

///|
#export_name("mbt_lc_msf_validate_catalog")
pub fn mbt_lc_msf_validate_catalog(allow_inline_key : Int32) -> Int32 {
  let raw = take_buf1()
  let doc = @msf.decode_catalog_bytes(raw[:]) catch {
    @msf.MsfError(msg) => {
      ffi_state.out = utf8_str_to_bytes(msg)
      return -3
    }
  }
  let allow = allow_inline_key != 0
  let res = match doc {
    @msf.Independent(cat) =>
      @msf.validate_catalog(cat, allow_inline_track_base_key=allow)
    @msf.Delta(delta) =>
      @msf.validate_delta(delta, allow_inline_track_base_key=allow)
  }
  match res {
    Ok(_) => {
      ffi_state.out = b""
      0
    }
    Err(errs) => {
      let msg = if errs.is_empty() { "invalid MSF catalog" } else { errs[0] }
      ffi_state.out = utf8_str_to_bytes(msg)
      -3
    }
  }
}

///|
#export_name("mbt_lc_msf_count_event_timeline_records")
pub fn mbt_lc_msf_count_event_timeline_records() -> Int32 {
  let raw = take_buf1()
  let recs = @msf.decode_event_timeline_bytes(raw[:]) catch { _ => return -3 }
  recs.length()
}

///|
#export_name("mbt_lc_sframe_keyring_create_passphrase")
pub fn mbt_lc_sframe_keyring_create_passphrase(
  suite_id : Int32,
  epoch : UInt32,
) -> Int32 {
  let room_b = take_buf1()
  let pass_b = take_buf2()
  let room_id = @utf8.decode(room_b[:]) catch { _ => return -1 }
  let passphrase = @utf8.decode(pass_b[:]) catch { _ => return -1 }
  let suite = @sframe.CipherSuite::from_id(suite_id.to_uint16()) catch {
    _ => return -1
  }
  let kr = @sframe.RoomSFrameKeyring::from_passphrase(
    room_id,
    passphrase,
    suite~,
    epoch~,
  ) catch {
    _ => return -4
  }
  alloc_ffi_handle(ffi_state.keyrings, kr)
}

///|
#export_name("mbt_lc_sframe_keyring_create_raw_secret")
pub fn mbt_lc_sframe_keyring_create_raw_secret(
  suite_id : Int32,
  epoch : UInt32,
) -> Int32 {
  let room_b = take_buf1()
  let sec_b = take_buf2()
  let room_id = @utf8.decode(room_b[:]) catch { _ => return -1 }
  let suite = @sframe.CipherSuite::from_id(suite_id.to_uint16()) catch {
    _ => return -1
  }
  let kr = @sframe.RoomSFrameKeyring::from_raw_secret(
    room_id,
    sec_b[:],
    suite~,
    epoch~,
  ) catch {
    _ => return -4
  }
  alloc_ffi_handle(ffi_state.keyrings, kr)
}

///|
#export_name("mbt_lc_sframe_keyring_rotate_ratchet")
pub fn mbt_lc_sframe_keyring_rotate_ratchet(
  handle : Int32,
  steps : UInt32,
  now_ms : UInt64,
  grace_ms : UInt64,
) -> Int32 {
  guard ffi_state.keyrings.get(handle) is Some(kr) else { return -5 }
  let ep = kr.rotate_ratchet(steps~, now_ms~, grace_ms~) catch {
    _ => return -4
  }
  if ep > 0x7FFF_FFFFU {
    return -4
  }
  ep.reinterpret_as_int()
}

///|
#export_name("mbt_lc_sframe_encryptor_create")
pub fn mbt_lc_sframe_encryptor_create(kr_handle : Int32, kid : UInt64) -> Int32 {
  let uid_b = take_buf1()
  let kind_b = take_buf2()
  guard ffi_state.keyrings.get(kr_handle) is Some(kr) else { return -5 }
  let uid = @utf8.decode(uid_b[:]) catch { _ => return -1 }
  let kind = @utf8.decode(kind_b[:]) catch { _ => return -1 }
  let enc = kr.create_stream_encryptor(uid, kind, kid) catch { _ => return -4 }
  alloc_ffi_handle(ffi_state.encryptors, enc)
}

///|
#export_name("mbt_lc_sframe_encryptor_seal")
pub fn mbt_lc_sframe_encryptor_seal(
  enc_handle : Int32,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Int32,
) -> Int32 {
  let plain = take_buf1()
  guard ffi_state.encryptors.get(enc_handle) is Some(enc) else { return -5 }
  let ct = enc.encrypt_frame(plain[:], group_id, object_id, is_keyframe != 0) catch {
    _ => return -4
  }
  ffi_state.out = ct
  ct.length()
}

///|
#export_name("mbt_lc_sframe_keyring_open")
pub fn mbt_lc_sframe_keyring_open(
  kr_handle : Int32,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Int32,
  now_ms : UInt64,
) -> Int32 {
  let uid_b = take_buf1()
  let kind_b = take_buf2()
  let cipher = take_buf3()
  guard ffi_state.keyrings.get(kr_handle) is Some(kr) else { return -5 }
  let uid = @utf8.decode(uid_b[:]) catch { _ => return -1 }
  let kind = @utf8.decode(kind_b[:]) catch { _ => return -1 }
  let pt = kr.decrypt_frame(
    cipher[:],
    uid,
    kind,
    group_id,
    object_id,
    is_keyframe != 0,
    now_ms~,
  ) catch {
    _ => return -4
  }
  ffi_state.out = pt
  pt.length()
}

///|
#export_name("mbt_lc_sframe_encryptor_free")
pub fn mbt_lc_sframe_encryptor_free(handle : Int32) -> Int32 {
  if ffi_state.encryptors.contains(handle) {
    ffi_state.encryptors.remove(handle)
    0
  } else {
    -5
  }
}

///|
#export_name("mbt_lc_sframe_keyring_free")
pub fn mbt_lc_sframe_keyring_free(handle : Int32) -> Int32 {
  if ffi_state.keyrings.contains(handle) {
    ffi_state.keyrings.remove(handle)
    0
  } else {
    -5
  }
}

///|
#export_name("mbt_lc_secure_objects_create")
pub fn mbt_lc_secure_objects_create(suite_id : Int32, kid : UInt64) -> Int32 {
  let key_b = take_buf1()
  let ns_b = take_buf2()
  let name_b = take_buf3()
  let suite = @sframe.CipherSuite::from_id(suite_id.to_uint16()) catch {
    _ => return -1
  }
  let ctx = @sframe.SecureObjectsContext::new(
    suite,
    key_b[:],
    ns_b[:],
    name_b[:],
    kid,
  ) catch {
    _ => return -4
  }
  alloc_ffi_handle(ffi_state.secure_objs, ctx)
}

///|
#export_name("mbt_lc_secure_objects_seal")
pub fn mbt_lc_secure_objects_seal(
  handle : Int32,
  group_id : UInt64,
  object_id : UInt64,
) -> Int32 {
  let imm_b = take_buf1()
  let plain_b = take_buf2()
  guard ffi_state.secure_objs.get(handle) is Some(ctx) else { return -5 }
  let ct = ctx.seal_object(group_id, object_id, imm_b[:], plain_b[:]) catch {
    _ => return -4
  }
  ffi_state.out = ct
  ct.length()
}

///|
#export_name("mbt_lc_secure_objects_open")
pub fn mbt_lc_secure_objects_open(
  handle : Int32,
  group_id : UInt64,
  object_id : UInt64,
) -> Int32 {
  let imm_b = take_buf1()
  let cipher_b = take_buf2()
  guard ffi_state.secure_objs.get(handle) is Some(ctx) else { return -5 }
  let pt = ctx.open_object(group_id, object_id, imm_b[:], cipher_b[:]) catch {
    _ => return -4
  }
  ffi_state.out = pt
  pt.length()
}

///|
#export_name("mbt_lc_secure_objects_free")
pub fn mbt_lc_secure_objects_free(handle : Int32) -> Int32 {
  if ffi_state.secure_objs.contains(handle) {
    ffi_state.secure_objs.remove(handle)
    0
  } else {
    -5
  }
}
