///|
/// Native MOQ Archive (`.moqa` v1) Lossless Recorder & Incremental MSF `mediatimeline` Index
/// (`archive/moqa_format.mbt`):
/// - Stores every MOQT Object verbatim (`track_key`, `group_id`, `subgroup_id`, `object_id`,
///   `arrival_ms`, `properties`, `payload`), preserving SFrame / `moq-secure-objects` ciphertext
///   for zero-knowledge encrypted archiving.
/// - Streams MSF `mediatimeline` entries incrementally to disk (`<base>.timeline.ndjson`, `0600`)
///   so 4h+ meetings never hold unbounded timeline history in memory.

///|
pub let moqa_magic : Bytes = b"MOQA\x01\x00\x00\x00"

///|
let max_moqa_record_bytes : Int32 = 33_554_432

///|
#derive(Eq, Debug)
pub(all) suberror ArchiveError {
  ArchiveError(String)
}

///|
#derive(Eq, Debug)
pub(all) struct MoqaRecord {
  track_key : String
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  arrival_ms : UInt64
  properties : Bytes
  payload : Bytes
}

///|
fn put_u16_be(buf : Buffer, v : Int32) -> Unit {
  buf.write_byte(((v >> 8) & 0xFF).to_byte())
  buf.write_byte((v & 0xFF).to_byte())
}

///|
fn put_u32_be(buf : Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte(((u >> 24) & 0xFFU).to_byte())
  buf.write_byte(((u >> 16) & 0xFFU).to_byte())
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte((u & 0xFFU).to_byte())
}

///|
fn put_u64_be(buf : Buffer, v : UInt64) -> Unit {
  for i = 7; i >= 0; i = i - 1 {
    buf.write_byte(((v >> (i * 8)) & 0xFFUL).to_byte())
  }
}

///|
fn get_u16_be(b : BytesView, off : Int32) -> Int32 {
  (b[off].to_int() << 8) | b[off + 1].to_int()
}

///|
fn get_u32_be(b : BytesView, off : Int32) -> Int32 {
  ((b[off].to_uint() << 24) |
  (b[off + 1].to_uint() << 16) |
  (b[off + 2].to_uint() << 8) |
  b[off + 3].to_uint()).reinterpret_as_int()
}

///|
fn get_u64_be(b : BytesView, off : Int32) -> UInt64 {
  let mut acc = 0UL
  for i = 0; i < 8; i = i + 1 {
    acc = (acc << 8) | b[off + i].to_uint64()
  }
  acc
}

///|
/// Encode one `MoqaRecord` with a leading 4-byte total record body length prefix.
pub fn encode_moqa_record(rec : MoqaRecord) -> Bytes raise ArchiveError {
  let tk_bytes = @utf8.encode(rec.track_key[:])
  if tk_bytes.length() > 65_535 {
    raise ArchiveError("track_key exceeds 65535 bytes")
  }
  if rec.properties.length() > max_moqa_record_bytes ||
    rec.payload.length() > max_moqa_record_bytes {
    raise ArchiveError("MOQA record component exceeds 32 MiB cap")
  }
  let body_len = 2 +
    tk_bytes.length() +
    32 +
    4 +
    rec.properties.length() +
    4 +
    rec.payload.length()
  if body_len < 42 || body_len > max_moqa_record_bytes {
    raise ArchiveError("MOQA record exceeds 32 MiB cap")
  }
  let buf = Buffer(capacity=4 + body_len)
  put_u32_be(buf, body_len)
  put_u16_be(buf, tk_bytes.length())
  buf.write_bytesview(tk_bytes[:])
  put_u64_be(buf, rec.group_id)
  put_u64_be(buf, rec.subgroup_id)
  put_u64_be(buf, rec.object_id)
  put_u64_be(buf, rec.arrival_ms)
  put_u32_be(buf, rec.properties.length())
  buf.write_bytesview(rec.properties[:])
  put_u32_be(buf, rec.payload.length())
  buf.write_bytesview(rec.payload[:])
  buf.to_bytes()
}

///|
/// Decode all `MoqaRecord`s from a `.moqa` binary buffer (verifying the 8-byte `MOQA` magic header).
pub fn decode_moqa_bytes(
  raw : BytesView,
) -> Array[MoqaRecord] raise ArchiveError {
  if raw.length() < 8 {
    raise ArchiveError("truncated MOQA header")
  }
  for i = 0; i < 8; i = i + 1 {
    if raw[i] != moqa_magic[i] {
      raise ArchiveError("invalid MOQA magic header")
    }
  }
  let out : Array[MoqaRecord] = []
  let mut off = 8
  while off < raw.length() {
    if raw.length() - off < 4 {
      raise ArchiveError("truncated MOQA record length")
    }
    let body_len = get_u32_be(raw, off)
    off += 4
    if body_len < 42 ||
      body_len > max_moqa_record_bytes ||
      raw.length() - off < body_len {
      raise ArchiveError("invalid or truncated MOQA record body")
    }
    let rec_end = off + body_len
    let tk_len = get_u16_be(raw, off)
    off += 2
    if off + tk_len + 40 > rec_end {
      raise ArchiveError("MOQA track_key overflows record")
    }
    let track_key = @utf8.decode(raw[off:off + tk_len]) catch {
      _ => raise ArchiveError("invalid UTF-8 track_key in MOQA record")
    }
    off += tk_len
    let group_id = get_u64_be(raw, off)
    let subgroup_id = get_u64_be(raw, off + 8)
    let object_id = get_u64_be(raw, off + 16)
    let arrival_ms = get_u64_be(raw, off + 24)
    off += 32
    let props_len = get_u32_be(raw, off)
    off += 4
    if props_len < 0 || off + props_len + 4 > rec_end {
      raise ArchiveError("MOQA properties length overflows record")
    }
    let properties = raw[off:off + props_len].to_owned()
    off += props_len
    let pay_len = get_u32_be(raw, off)
    off += 4
    if pay_len < 0 || off + pay_len != rec_end {
      raise ArchiveError("MOQA payload length mismatches record boundary")
    }
    let payload = raw[off:off + pay_len].to_owned()
    off += pay_len
    out.push({
      track_key,
      group_id,
      subgroup_id,
      object_id,
      arrival_ms,
      properties,
      payload,
    })
  }
  out
}

///|
/// Streaming `.moqa` file writer with incremental disk-backed MSF `mediatimeline` indexing (`0600`).
pub struct MoqaFileWriter {
  priv moqa_path : String
  priv ndjson_path : String
  priv timeline_json_path : String
  priv moqa_file : @fs.File
  priv ndjson_file : @fs.File
  priv last_indexed_group : Map[String, UInt64]
  priv mut first_pts_ms : Int64?
  priv mut last_media_pts_ms : Int64
  priv mut records_written : UInt64
  priv mut timeline_entries : UInt64
  priv mut closed : Bool
}

///|
/// Open a new `.moqa` archive + incremental `.timeline.ndjson` index with strict `0600` permissions.
pub async fn MoqaFileWriter::create(moqa_path : String) -> MoqaFileWriter {
  let ndjson_path = "\{moqa_path}.timeline.ndjson"
  let timeline_json_path = "\{moqa_path}.mediatimeline.json"
  let moqa_file = @fs.open(
    moqa_path,
    mode=WriteOnly,
    create_mode=CreateOrTruncate,
    permission=0o600,
  )
  errdefer moqa_file.close()
  let ndjson_file = @fs.open(
    ndjson_path,
    mode=WriteOnly,
    create_mode=CreateOrTruncate,
    permission=0o600,
  )
  errdefer ndjson_file.close()
  moqa_file.write(moqa_magic)
  {
    moqa_path,
    ndjson_path,
    timeline_json_path,
    moqa_file,
    ndjson_file,
    last_indexed_group: Map([]),
    first_pts_ms: None,
    last_media_pts_ms: 0L,
    records_written: 0UL,
    timeline_entries: 0UL,
    closed: false,
  }
}

///|
pub fn MoqaFileWriter::records_written(self : MoqaFileWriter) -> UInt64 {
  self.records_written
}

///|
pub fn MoqaFileWriter::timeline_entries(self : MoqaFileWriter) -> UInt64 {
  self.timeline_entries
}

///|
pub fn MoqaFileWriter::moqa_path(self : MoqaFileWriter) -> String {
  self.moqa_path
}

///|
pub fn MoqaFileWriter::timeline_json_path(self : MoqaFileWriter) -> String {
  self.timeline_json_path
}

///|
/// Append one MOQT object verbatim to `.moqa` and incrementally append a `mediatimeline` index line
/// on each new Group boundary (constant O(1) memory regardless of recording duration).
pub async fn MoqaFileWriter::append_record(
  self : MoqaFileWriter,
  rec : MoqaRecord,
) -> Unit {
  if self.closed {
    raise ArchiveError("MoqaFileWriter is already closed")
  }
  let encoded = encode_moqa_record(rec)
  self.moqa_file.write(encoded)
  self.records_written += 1UL

  let prev_g = self.last_indexed_group.get(rec.track_key)
  let is_new_group = match prev_g {
    None => true
    Some(pg) => rec.group_id > pg
  }
  if is_new_group {
    self.last_indexed_group[rec.track_key] = rec.group_id
    let raw_pts_ms : Int64 = if !rec.properties.is_empty() {
      match
        (Some(@loc.parse_loc_properties(rec.properties[:])) catch { _ => None }) {
        Some(meta) =>
          match meta.timestamp_us() {
            Some(us) => (us / 1000UL).reinterpret_as_int64()
            None => rec.arrival_ms.reinterpret_as_int64()
          }
        None => rec.arrival_ms.reinterpret_as_int64()
      }
    } else {
      rec.arrival_ms.reinterpret_as_int64()
    }
    let base = match self.first_pts_ms {
      Some(b) => b
      None => {
        self.first_pts_ms = Some(raw_pts_ms)
        raw_pts_ms
      }
    }
    let mut rel_pts = if raw_pts_ms >= base { raw_pts_ms - base } else { 0L }
    if self.timeline_entries > 0UL && rel_pts < self.last_media_pts_ms {
      rel_pts = self.last_media_pts_ms
    }
    self.last_media_pts_ms = rel_pts
    let line = "[\{rel_pts},[\{rec.group_id},\{rec.object_id}],\{rec.arrival_ms}]\n"
    self.ndjson_file.write(@utf8.encode(line[:]))
    self.timeline_entries += 1UL
  }
}

///|
/// Close `.moqa` and materialize the compact standard MSF `mediatimeline` JSON file (`0600`)
/// directly from the incremental `.timeline.ndjson` file.
pub async fn MoqaFileWriter::close_and_finalize(
  self : MoqaFileWriter,
) -> String {
  if !self.closed {
    self.closed = true
    self.moqa_file.close()
    self.ndjson_file.close()
    let in_file = @fs.open(self.ndjson_path, mode=ReadOnly)
    defer in_file.close()
    let out_file = @fs.open(
      self.timeline_json_path,
      mode=WriteOnly,
      create_mode=CreateOrTruncate,
      permission=0o600,
    )
    defer out_file.close()
    out_file.write(b"[")
    let scratch = FixedArray::make(16_384, b'\x00')
    let line_buf = Buffer(capacity=128)
    let mut first = true
    let flush_line = async fn() -> Unit {
      if line_buf.length() == 0 {
        return
      }
      let lb = line_buf.to_bytes()
      line_buf.reset()
      let mut s = 0
      let mut e = lb.length()
      while s < e && (lb[s] == b' ' || lb[s] == b'\r' || lb[s] == b'\t') {
        s += 1
      }
      while e > s &&
            (lb[e - 1] == b' ' || lb[e - 1] == b'\r' || lb[e - 1] == b'\t') {
        e -= 1
      }
      if e <= s {
        return
      }
      if !first {
        out_file.write(b",")
      }
      first = false
      out_file.write(lb[s:e].to_owned())
    }
    while true {
      let n = in_file.read(scratch, offset=0, max_len=16_384)
      if n <= 0 {
        break
      }
      for i = 0; i < n; i = i + 1 {
        let ch = scratch[i]
        if ch == b'\n' {
          flush_line()
        } else {
          line_buf.write_byte(ch)
        }
      }
    }
    flush_line()
    out_file.write(b"]")
  }
  self.timeline_json_path
}

///|
/// Read all `MoqaRecord`s from a `.moqa` file on disk.
pub async fn read_moqa_file(path : String) -> Array[MoqaRecord] {
  let raw = @fs.read_file(path).binary()
  decode_moqa_bytes(raw[:])
}

///|
/// Load and parse an MSF `MediaTimeline` from a `.mediatimeline.json` file on disk.
pub async fn read_media_timeline_file(path : String) -> @msf.MediaTimeline {
  let text = @fs.read_file(path).text()
  @msf.decode_media_timeline(text)
}

///|
/// Extract a track's unique sorted list of `MoqaRecord`s starting at or after `start_group`.
pub fn filter_moqa_records_from_group(
  records : Array[MoqaRecord],
  track_key_filter~ : String = "",
  start_group~ : UInt64 = 0UL,
  end_group~ : UInt64 = 0xFFFF_FFFF_FFFF_FFFFUL,
) -> Array[MoqaRecord] {
  let out : Array[MoqaRecord] = []
  for r in records {
    if !track_key_filter.is_empty() && r.track_key != track_key_filter {
      continue
    }
    if r.group_id >= start_group && r.group_id <= end_group {
      out.push(r)
    }
  }
  out
}
