///|
/// Media Stream Framers (`Len32`, `AnnexB` H.264/H.265, `Line`, `Raw`), LOC-05 Property Builder,
/// and Transparent RFC 9605 SFrame Encryption Adapter (`client/framing.mbt`).

///|
#derive(Eq, Debug)
pub(all) enum FramingMode {
  Len32
  AnnexB
  Line
  Raw
}

///|
#derive(Eq, Debug)
pub(all) enum MediaKind {
  Video
  Audio
  Data
}

///|
pub fn MediaKind::as_str(self : MediaKind) -> String {
  match self {
    Video => "video"
    Audio => "audio"
    Data => "data"
  }
}

///|
pub fn parse_track_namespace(ns_str : String) -> @wire.TrackNamespace? {
  if ns_str.is_empty() {
    return None
  }
  let parts : Array[Bytes] = []
  for seg in ns_str.split("/") {
    if seg.length() == 0 {
      continue
    }
    let b = @utf8.encode(seg)
    parts.push(b)
  }
  if parts.is_empty() || parts.length() > @wire.max_namespace_fields {
    None
  } else {
    Some({ parts, })
  }
}

///|
/// Build compact LOC-05 Object Properties for CLI/SDK publishing.
/// Pass `audio_level` (RFC 6464 byte: bit 7 = voice activity, bits 0..6 = dBov) to emit `0x0C`.
pub fn build_loc_properties(
  kind : MediaKind,
  timestamp_us : UInt64,
  is_keyframe : Bool,
  audio_level? : Byte,
) -> Bytes {
  encode_media_properties(kind, timestamp_us, is_keyframe, audio_level, false)
}

///|
fn encode_media_properties(
  kind : MediaKind,
  timestamp_us : UInt64,
  is_keyframe : Bool,
  audio_level : Byte?,
  late_audio : Bool,
) -> Bytes {
  let buf = Buffer(capacity=24)
  let meta_opt = match kind {
    Video => {
      let b0 = @loc.frame_marking_byte0(
        start_of_frame=true,
        end_of_frame=true,
        independent=is_keyframe,
        discardable=!is_keyframe,
        base_layer_sync=is_keyframe,
        temporal_id=b'\x00',
      )
      let mark = Bytes::from_array([b0])
      Some(
        @loc.LocFastMeta::build(
          timescale=1_000_000UL,
          timestamp=timestamp_us,
          marking=mark[:],
        ),
      ) catch {
        _ => None
      }
    }
    Audio =>
      match audio_level {
        Some(al) =>
          Some(
            @loc.LocFastMeta::build(
              timescale=1_000_000UL,
              timestamp=timestamp_us,
              audio_level=al,
            ),
          ) catch {
            _ => None
          }
        None =>
          Some(
            @loc.LocFastMeta::build(
              timescale=1_000_000UL,
              timestamp=timestamp_us,
            ),
          ) catch {
            _ => None
          }
      }
    Data =>
      Some(
        @loc.LocFastMeta::build(timescale=1_000_000UL, timestamp=timestamp_us),
      ) catch {
        _ => None
      }
  }
  if meta_opt is Some(meta) {
    let extra = if late_audio { [@wire.lunacast_audio_track] } else { [] }
    @loc.encode_loc_properties(buf, meta, extra~) catch {
      _ => return b""
    }
  }
  buf.to_bytes()
}

///|
/// Return `true` when an Annex-B NALU (starting with `00 00 01` or `00 00 00 01`) is an
/// H.264 IDR/SPS/PPS (`nal_type` 5/7/8) or H.265 IRAP/VPS/SPS/PPS (`nal_type` 19/20/32/33/34).
fn annexb_is_keyframe_unit(unit : BytesView) -> Bool {
  let mut i = 0
  let n = unit.length()
  while i + 3 < n {
    let sc_len = if unit.unsafe_get(i) == b'\x00' &&
      unit.unsafe_get(i + 1) == b'\x00' {
      if unit.unsafe_get(i + 2) == b'\x01' {
        3
      } else if i + 4 < n &&
        unit.unsafe_get(i + 2) == b'\x00' &&
        unit.unsafe_get(i + 3) == b'\x01' {
        4
      } else {
        0
      }
    } else {
      0
    }
    if sc_len > 0 && i + sc_len < n {
      let hdr = unit.unsafe_get(i + sc_len).to_int()
      let h264_type = hdr & 0x1F
      if (hdr & 0x80) == 0 &&
        (h264_type == 5 || h264_type == 7 || h264_type == 8) {
        return true
      }
      // H.265 base-layer NALU header (RFC 7798 §1.1.4): forbidden=0, layer_id=0 =>
      // `(b0 & 0x81) == 0`, `(b1 & 0xF8) == 0`, `(b1 & 0x07) >= 1` (never collides with H.264 0x41).
      if (hdr & 0x81) == 0 && i + sc_len + 1 < n {
        let b1 = unit.unsafe_get(i + sc_len + 1).to_int()
        if (b1 & 0xF8) == 0 && (b1 & 0x07) != 0 {
          let h265_type = (hdr >> 1) & 0x3F
          if h265_type == 19 ||
            h265_type == 20 ||
            h265_type == 32 ||
            h265_type == 33 ||
            h265_type == 34 {
            return true
          }
        }
      }
      i += sc_len + 1
    } else {
      i += 1
    }
  }
  false
}

///|
fn find_annexb_start_code(buf : BytesView, from : Int32) -> Int32 {
  let n = buf.length()
  let mut i = from
  while i + 2 < n {
    if buf.unsafe_get(i) == b'\x00' && buf.unsafe_get(i + 1) == b'\x00' {
      if buf.unsafe_get(i + 2) == b'\x01' {
        return i
      }
      if i + 3 < n &&
        buf.unsafe_get(i + 2) == b'\x00' &&
        buf.unsafe_get(i + 3) == b'\x01' {
        return i
      }
    }
    i += 1
  }
  -1
}

///|
let max_splitter_frame_bytes : Int32 = 16_777_216

///|
/// Return `true` when a single Annex-B NALU is a non-VCL prefix header (`SPS`/`PPS`/`VPS`/`AUD`/`SEI`)
/// that should be coalesced onto the immediately following VCL slice access unit.
fn annexb_is_non_vcl_prefix_unit(unit : BytesView) -> Bool {
  let n = unit.length()
  let sc_len = if n > 3 &&
    unit.unsafe_get(0) == b'\x00' &&
    unit.unsafe_get(1) == b'\x00' {
    if unit.unsafe_get(2) == b'\x01' {
      3
    } else if n > 4 &&
      unit.unsafe_get(2) == b'\x00' &&
      unit.unsafe_get(3) == b'\x01' {
      4
    } else {
      0
    }
  } else {
    0
  }
  if sc_len == 0 || sc_len >= n {
    return false
  }
  let hdr = unit.unsafe_get(sc_len).to_int()
  if (hdr & 0x81) == 0 && sc_len + 1 < n {
    let b1 = unit.unsafe_get(sc_len + 1).to_int()
    if (b1 & 0xF8) == 0 && (b1 & 0x07) != 0 {
      let h265_type = (hdr >> 1) & 0x3F
      // Base-layer HEVC IDR headers 0x26/0x28 resemble AVC SEI/PPS when
      // only the first byte is inspected. Emit the slice before the next VCL.
      if h265_type == 19 || h265_type == 20 {
        return false
      }
      if h265_type == 32 ||
        h265_type == 33 ||
        h265_type == 34 ||
        h265_type == 35 ||
        h265_type == 39 ||
        h265_type == 40 {
        return true
      }
    }
  }
  let h264_type = hdr & 0x1F
  (hdr & 0x80) == 0 &&
  (h264_type == 6 || h264_type == 7 || h264_type == 8 || h264_type == 9)
}

///|
/// Incremental byte-stream frame splitter emitting `(payload, is_keyframe)` pairs.
/// In `AnnexB` mode, non-VCL prefix NALUs (`SPS`/`PPS`/`VPS`/`AUD`/`SEI`) are coalesced with their
/// following VCL slice so every keyframe MOQT Object is self-decodable on Late-Join / `FETCH`.
struct FrameSplitter {
  mode : FramingMode
  len32 : Len32Reader?
  mut pending : Bytes
  mut annexb_prefix : Bytes
}

///|
pub fn FrameSplitter::new(mode : FramingMode) -> FrameSplitter {
  {
    mode,
    len32: if mode == Len32 {
      Some(Len32Reader::new())
    } else {
      None
    },
    pending: b"",
    annexb_prefix: b"",
  }
}

///|
/// Check after each feed and after flushing at EOF. A malformed len32
/// frame ends this input. Previously completed frames stay available.
///
/// ```mbt check
/// test {
///   let reader = @client.FrameSplitter::new(Len32)
///   ignore(reader.feed(b"\x00"[:]))
///   ignore(reader.flush())
///   assert_true(reader.input_error() is Some(_))
/// }
/// ```
pub fn FrameSplitter::input_error(self : FrameSplitter) -> String? {
  match self.len32 {
    Some(reader) => reader.error
    None => None
  }
}

///|
fn FrameSplitter::emit_or_hold_annexb_unit(
  self : FrameSplitter,
  unit : Bytes,
  out : Array[(Bytes, Bool)],
) -> Unit {
  if annexb_is_non_vcl_prefix_unit(unit[:]) &&
    self.annexb_prefix.length() + unit.length() <= max_splitter_frame_bytes {
    if self.annexb_prefix.is_empty() {
      self.annexb_prefix = unit
    } else {
      let b = Buffer(capacity=self.annexb_prefix.length() + unit.length())
      b.write_bytesview(self.annexb_prefix[:])
      b.write_bytesview(unit[:])
      self.annexb_prefix = b.to_bytes()
    }
    return
  }
  if self.annexb_prefix.is_empty() {
    out.push((unit, annexb_is_keyframe_unit(unit[:])))
  } else {
    let b = Buffer(capacity=self.annexb_prefix.length() + unit.length())
    b.write_bytesview(self.annexb_prefix[:])
    b.write_bytesview(unit[:])
    let au = b.to_bytes()
    self.annexb_prefix = b""
    out.push((au, annexb_is_keyframe_unit(au[:])))
  }
}

///|
pub fn FrameSplitter::feed(
  self : FrameSplitter,
  chunk : BytesView,
) -> Array[(Bytes, Bool)] {
  let out : Array[(Bytes, Bool)] = []
  if chunk.length() == 0 {
    return out
  }
  if self.len32 is Some(reader) {
    reader.feed(chunk, out)
    return out
  }
  if self.mode == Raw {
    out.push((chunk.to_owned(), true))
    return out
  }
  if self.pending.length() + chunk.length() > max_splitter_frame_bytes * 2 {
    // Hard memory cap against unterminated / malformed > 32 MiB frames.
    self.pending = b""
    self.annexb_prefix = b""
    return out
  }
  let combined = Buffer(capacity=self.pending.length() + chunk.length())
  if !self.pending.is_empty() {
    combined.write_bytesview(self.pending[:])
  }
  combined.write_bytesview(chunk)
  let data = combined.to_bytes()
  match self.mode {
    Len32 => ()
    Line => {
      let mut start = 0
      for i = 0; i < data.length(); i = i + 1 {
        if data.unsafe_get(i) == b'\n' {
          let end = if i > start && data.unsafe_get(i - 1) == b'\r' {
            i - 1
          } else {
            i
          }
          out.push((data[start:end].to_owned(), true))
          start = i + 1
        }
      }
      let rem_len = data.length() - start
      self.pending = if rem_len > 0 && rem_len <= max_splitter_frame_bytes {
        data[start:].to_owned()
      } else {
        b""
      }
    }
    AnnexB => {
      let view = data[:]
      let first = find_annexb_start_code(view, 0)
      if first < 0 {
        self.pending = if data.length() > 3 {
          data[data.length() - 3:].to_owned()
        } else {
          data
        }
        return out
      }
      let mut cur = first
      while true {
        let next = find_annexb_start_code(view, cur + 3)
        if next < 0 {
          break
        }
        let unit = data[cur:next].to_owned()
        self.emit_or_hold_annexb_unit(unit, out)
        cur = next
      }
      let rem_len = data.length() - cur
      self.pending = if rem_len <= max_splitter_frame_bytes {
        data[cur:].to_owned()
      } else {
        b""
      }
    }
    Raw => ()
  }
  out
}

///|
/// Flush any trailing buffered bytes at EOF (for `AnnexB` and `Line` streams).
pub fn FrameSplitter::flush(self : FrameSplitter) -> Array[(Bytes, Bool)] {
  let out : Array[(Bytes, Bool)] = []
  let tail = self.pending
  self.pending = b""
  match self.mode {
    AnnexB =>
      if !tail.is_empty() {
        self.emit_or_hold_annexb_unit(tail, out)
        if !self.annexb_prefix.is_empty() {
          let rem = self.annexb_prefix
          self.annexb_prefix = b""
          out.push((rem, annexb_is_keyframe_unit(rem[:])))
        }
      } else if !self.annexb_prefix.is_empty() {
        let rem = self.annexb_prefix
        self.annexb_prefix = b""
        out.push((rem, annexb_is_keyframe_unit(rem[:])))
      }
    Line => if !tail.is_empty() { out.push((tail, true)) }
    Len32 => if self.len32 is Some(reader) { reader.finish() }
    Raw => ()
  }
  out
}

///|
/// Encode one received media/data payload for subscriber output piping (`Len32`, `Line`, `Raw`/`AnnexB`).
pub fn encode_framed_output(mode : FramingMode, payload : BytesView) -> Bytes {
  match mode {
    Len32 => {
      let n = payload.length().reinterpret_as_uint()
      let buf = Buffer(capacity=4 + payload.length())
      buf.write_byte(((n >> 24) & 0xFFU).to_byte())
      buf.write_byte(((n >> 16) & 0xFFU).to_byte())
      buf.write_byte(((n >> 8) & 0xFFU).to_byte())
      buf.write_byte((n & 0xFFU).to_byte())
      buf.write_bytesview(payload)
      buf.to_bytes()
    }
    Line => {
      let buf = Buffer(capacity=payload.length() + 1)
      buf.write_bytesview(payload)
      buf.write_byte(b'\n')
      buf.to_bytes()
    }
    Raw | AnnexB => payload.to_owned()
  }
}

///|
/// Transparent RFC 9605 SFrame media encryption/decryption adapter for Native MOQT clients & CLI.
struct SFrameMediaAdapter {
  keyring : @sframe.RoomSFrameKeyring
  publisher_uid : String
  media_kind : String
  mut next_kid : UInt64
  mut encryptor : @sframe.RoomStreamEncryptor?
}

///|
pub fn SFrameMediaAdapter::from_passphrase(
  room_id : String,
  passphrase : String,
  publisher_uid : String,
  media_kind : String,
  epoch~ : UInt32 = 0U,
  initial_kid~ : UInt64 = 1UL,
) -> SFrameMediaAdapter raise @sframe.SFrameError {
  let keyring = @sframe.RoomSFrameKeyring::from_passphrase(
    room_id,
    passphrase,
    epoch~,
  )
  {
    keyring,
    publisher_uid,
    media_kind,
    next_kid: if initial_kid == 0UL {
      1UL
    } else {
      initial_kid
    },
    encryptor: None,
  }
}

///|
pub fn SFrameMediaAdapter::current_epoch(self : SFrameMediaAdapter) -> UInt32 {
  self.keyring.current_epoch()
}

///|
pub fn SFrameMediaAdapter::fingerprint_hex(self : SFrameMediaAdapter) -> String {
  self.keyring.fingerprint_hex()
}

///|
pub fn SFrameMediaAdapter::rotate_ratchet(
  self : SFrameMediaAdapter,
  steps~ : UInt32 = 1U,
  now_ms~ : UInt64 = 0UL,
  grace_ms~ : UInt64 = 10_000UL,
) -> UInt32 raise @sframe.SFrameError {
  let ep = self.keyring.rotate_ratchet(steps~, now_ms~, grace_ms~)
  self.encryptor = None
  ep
}

///|
pub fn SFrameMediaAdapter::rotate_passphrase(
  self : SFrameMediaAdapter,
  new_passphrase : String,
  now_ms~ : UInt64 = 0UL,
  grace_ms~ : UInt64 = 10_000UL,
) -> UInt32 raise @sframe.SFrameError {
  let ep = self.keyring.rotate_passphrase(new_passphrase, now_ms~, grace_ms~)
  self.encryptor = None
  ep
}

///|
pub fn SFrameMediaAdapter::encrypt_frame(
  self : SFrameMediaAdapter,
  plaintext : BytesView,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
) -> Bytes raise @sframe.SFrameError {
  let enc = match self.encryptor {
    Some(e) => e
    None => {
      let kid = self.next_kid
      self.next_kid += 1UL
      let created = self.keyring.create_stream_encryptor(
        self.publisher_uid,
        self.media_kind,
        kid,
      )
      self.encryptor = Some(created)
      created
    }
  }
  enc.encrypt_frame(plaintext, group_id, object_id, is_keyframe)
}

///|
pub fn SFrameMediaAdapter::decrypt_frame(
  self : SFrameMediaAdapter,
  wire_bytes : BytesView,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
  now_ms~ : UInt64 = 0UL,
) -> Bytes raise @sframe.SFrameError {
  self.keyring.decrypt_frame(
    wire_bytes,
    self.publisher_uid,
    self.media_kind,
    group_id,
    object_id,
    is_keyframe,
    now_ms~,
  )
}

///|
/// Decrypt an incoming SFrame payload from a specific remote `(publisher_uid, media_kind)` in a
/// multi-participant E2EE room without re-deriving the room keyring.
pub fn SFrameMediaAdapter::decrypt_frame_for(
  self : SFrameMediaAdapter,
  wire_bytes : BytesView,
  publisher_uid : String,
  media_kind : String,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
  now_ms~ : UInt64 = 0UL,
) -> Bytes raise @sframe.SFrameError {
  self.keyring.decrypt_frame(
    wire_bytes,
    publisher_uid,
    media_kind,
    group_id,
    object_id,
    is_keyframe,
    now_ms~,
  )
}
