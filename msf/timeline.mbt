///|
/// MSF (`draft-ietf-moq-msf-02`) Event Timeline (`eventtimeline`) and Media Timeline
/// (`mediatimeline` — explicit records & 6-tuple template) codecs and DVR seek helpers.

///|
pub let default_max_timeline_records : Int32 = 16_384

///|
/// Index reference on an Event Timeline record: exactly one of `'T'` (wallclock ms),
/// `'L'` (`[group_id, object_id]`), or `'M'` (media PTS ms).
#derive(Eq, Debug)
pub(all) enum EventIndex {
  Wallclock(Int64)
  Location(UInt64, UInt64)
  MediaPts(Int64)
}

///|
/// Single MSF Event Timeline record (`{ "T"|"L"|"M": ..., "data": <Json> }`).
#derive(Eq, Debug)
pub(all) struct EventRecord {
  index : EventIndex
  data : Json
}

///|
/// Single MSF Media Timeline entry (`[media_pts_ms, [group_id, object_id], wallclock_ms]`).
#derive(Eq, Debug)
pub(all) struct MediaTimelineEntry {
  media_pts_ms : Int64
  group_id : UInt64
  object_id : UInt64
  wallclock_ms : Int64
}

///|
/// MSF 6-tuple Media Timeline Template:
/// `[startMediaTime, deltaMediaTime, [startGroup, startObj], [deltaGroup, deltaObj], startWallclock, deltaWallclock]`.
#derive(Eq, Debug)
pub(all) struct MediaTimelineTemplate {
  start_media_time_ms : Int64
  delta_media_time_ms : Int64
  start_group_id : UInt64
  start_object_id : UInt64
  delta_group_id : UInt64
  delta_object_id : UInt64
  start_wallclock_ms : Int64
  delta_wallclock_ms : Int64
}

///|
#derive(Eq, Debug)
pub(all) enum MediaTimeline {
  Explicit(Array[MediaTimelineEntry])
  Template(MediaTimelineTemplate)
}

///|
fn json_to_nonneg_i64(j : Json, label : String) -> Int64 raise MsfError {
  match j {
    Number(n, ..) if !n.is_nan() &&
      !n.is_inf() &&
      n >= 0.0 &&
      n == n.floor() &&
      n <= 9_007_199_254_740_991.0 => n.to_int64()
    _ => raise MsfError("expected non-negative safe integer for `\{label}`")
  }
}

///|
fn json_to_nonneg_u64(j : Json, label : String) -> UInt64 raise MsfError {
  json_to_nonneg_i64(j, label).reinterpret_as_uint64()
}

///|
fn json_to_location_pair(
  j : Json,
  label : String,
) -> (UInt64, UInt64) raise MsfError {
  match j {
    Array(items) if items.length() == 2 =>
      (
        json_to_nonneg_u64(items[0], "\{label}[0]"),
        json_to_nonneg_u64(items[1], "\{label}[1]"),
      )
    _ => raise MsfError("expected [group, object] pair for `\{label}`")
  }
}

///|
fn inflate_msf_payload(
  raw : BytesView,
  compression : UInt64,
  max_decompressed_bytes : Int32,
) -> String raise MsfError {
  let cap = if max_decompressed_bytes < 64 {
    64
  } else {
    max_decompressed_bytes
  }
  let plain : BytesView = if compression == msf_compression_none {
    if raw.length() > cap {
      raise MsfError("MSF timeline payload exceeds maximum size")
    }
    raw
  } else if compression == msf_compression_gzip {
    let inflated = @gzip.gunzip(raw, limit=cap) catch {
      e => raise MsfError("invalid GZIP timeline payload: \{e}")
    }
    inflated[:]
  } else {
    raise MsfError("unsupported MSF compression algorithm `\{compression}`")
  }
  decode_utf8_strict(plain)
}

///|
/// Build the `MSF_EVENT_TIMELINE_HEADER (0x7B)` Track Property KVP.
pub fn encode_event_timeline_header_prop(
  header_bytes : BytesView,
) -> @wire.KeyValuePair {
  BytesPair(msf_prop_event_timeline_header, header_bytes.to_owned())
}

///|
/// Extract invariant `MSF_EVENT_TIMELINE_HEADER (0x7B)` payload from Track Properties,
/// searching both top-level properties and `IMMUTABLE_PROPERTIES (0x0B)` (`draft-23` §10.7).
pub fn extract_event_timeline_header(
  track_props : Array[@wire.KeyValuePair],
) -> Bytes? {
  for p in track_props {
    match p {
      BytesPair(k, v) if k == msf_prop_event_timeline_header => return Some(v)
      BytesPair(k, raw) if k == @wire.prop_immutable_properties => {
        let mut inner_found : Bytes? = None
        let mut ok = true
        @wire.each_kvp(raw[:], @wire.err_malformed_object, fn(ik, _, ibv) {
          if ik == msf_prop_event_timeline_header && inner_found is None {
            inner_found = Some(ibv.to_owned())
          }
        }) catch {
          _ => ok = false
        }
        if ok && inner_found is Some(v) {
          return Some(v)
        }
      }
      _ => ()
    }
  }
  None
}

///|
/// Encode an MSF Event Timeline array as canonical JSON text.
pub fn encode_event_timeline(records : Array[EventRecord]) -> String {
  let arr : Array[Json] = Array(capacity=records.length())
  for r in records {
    let obj : Map[String, Json] = Map([])
    match r.index {
      Wallclock(t) => obj["T"] = Json::number(t.to_double())
      Location(g, o) =>
        obj["L"] = Json::array([
          Json::number(g.to_double()),
          Json::number(o.to_double()),
        ])
      MediaPts(m) => obj["M"] = Json::number(m.to_double())
    }
    obj["data"] = r.data
    arr.push(Json::object(obj))
  }
  Json::array(arr).stringify()
}

///|
/// Encode an MSF Event Timeline as UTF-8 bytes, optionally GZIP-compressed (`MSF_COMPRESSION=1`).
pub fn encode_event_timeline_bytes(
  records : Array[EventRecord],
  gzip~ : Bool = false,
) -> Bytes {
  let raw = encode_utf8_string(encode_event_timeline(records))
  if gzip {
    @gzip.gzip(raw[:])
  } else {
    raw
  }
}

///|
/// Decode and validate an MSF Event Timeline JSON array.
/// Every record MUST carry `"data"` and EXACTLY ONE of `"T"`, `"L"`, or `"M"`.
pub fn decode_event_timeline(
  text : String,
  max_records~ : Int32 = default_max_timeline_records,
) -> Array[EventRecord] raise MsfError {
  let root = @json.parse(text) catch {
    e => raise MsfError("invalid eventtimeline JSON: \{e}")
  }
  guard root is Array(items) else {
    raise MsfError("eventtimeline document must be a JSON array")
  }
  if items.length() > max_records {
    raise MsfError("eventtimeline record count exceeds limit")
  }
  let out : Array[EventRecord] = Array(capacity=items.length())
  for item in items {
    guard item is Object(obj) else {
      raise MsfError("eventtimeline record must be a JSON object")
    }
    guard obj.get("data") is Some(data) else {
      raise MsfError("eventtimeline record missing required `data` field")
    }
    let has_t = obj.contains("T")
    let has_l = obj.contains("L")
    let has_m = obj.contains("M")
    let idx_count = (if has_t { 1 } else { 0 }) +
      (if has_l { 1 } else { 0 }) +
      (if has_m { 1 } else { 0 })
    if idx_count != 1 {
      raise MsfError(
        "eventtimeline record must contain exactly one of `T`, `L`, or `M`",
      )
    }
    let index : EventIndex = if has_t {
      Wallclock(json_to_nonneg_i64(obj.get("T").unwrap(), "T"))
    } else if has_l {
      let (g, o) = json_to_location_pair(obj.get("L").unwrap(), "L")
      Location(g, o)
    } else {
      MediaPts(json_to_nonneg_i64(obj.get("M").unwrap(), "M"))
    }
    out.push({ index, data, })
  }
  out
}

///|
/// Decode an MSF Event Timeline from raw or GZIP-compressed bytes.
pub fn decode_event_timeline_bytes(
  raw : BytesView,
  compression~ : UInt64 = msf_compression_none,
  max_decompressed_bytes~ : Int32 = default_max_catalog_bytes,
  max_records~ : Int32 = default_max_timeline_records,
) -> Array[EventRecord] raise MsfError {
  let text = inflate_msf_payload(raw, compression, max_decompressed_bytes)
  decode_event_timeline(text, max_records~)
}

///|
/// Encode an MSF Media Timeline (either Explicit records or 6-tuple Template) to JSON text.
pub fn encode_media_timeline(tl : MediaTimeline) -> String {
  match tl {
    Explicit(entries) => {
      let arr : Array[Json] = Array(capacity=entries.length())
      for e in entries {
        arr.push(
          Json::array([
            Json::number(e.media_pts_ms.to_double()),
            Json::array([
              Json::number(e.group_id.to_double()),
              Json::number(e.object_id.to_double()),
            ]),
            Json::number(e.wallclock_ms.to_double()),
          ]),
        )
      }
      Json::array(arr).stringify()
    }
    Template(t) =>
      Json::array([
        Json::number(t.start_media_time_ms.to_double()),
        Json::number(t.delta_media_time_ms.to_double()),
        Json::array([
          Json::number(t.start_group_id.to_double()),
          Json::number(t.start_object_id.to_double()),
        ]),
        Json::array([
          Json::number(t.delta_group_id.to_double()),
          Json::number(t.delta_object_id.to_double()),
        ]),
        Json::number(t.start_wallclock_ms.to_double()),
        Json::number(t.delta_wallclock_ms.to_double()),
      ]).stringify()
  }
}

///|
/// Encode an MSF Media Timeline as UTF-8 bytes, optionally GZIP-compressed.
pub fn encode_media_timeline_bytes(
  tl : MediaTimeline,
  gzip~ : Bool = false,
) -> Bytes {
  let raw = encode_utf8_string(encode_media_timeline(tl))
  if gzip {
    @gzip.gzip(raw[:])
  } else {
    raw
  }
}

///|
/// MSF draft-02 §5.2.16 and §7.4 use the same JSON array in both a catalog
/// track and a standalone media timeline.
fn parse_media_template(value : Json) -> MediaTimelineTemplate raise MsfError {
  guard value is Array(items) && items.length() == 6 else {
    raise MsfError("mediatimeline template must contain exactly 6 elements")
  }
  let start_media_time_ms = json_to_nonneg_i64(items[0], "startMediaTime")
  let delta_media_time_ms = json_to_nonneg_i64(items[1], "deltaMediaTime")
  if delta_media_time_ms <= 0L {
    raise MsfError("mediatimeline template deltaMediaTime must be > 0")
  }
  let (start_group_id, start_object_id) = json_to_location_pair(
    items[2],
    "startLocation",
  )
  let (delta_group_id, delta_object_id) = json_to_location_pair(
    items[3],
    "deltaLocation",
  )
  if delta_group_id == 0UL && delta_object_id == 0UL {
    raise MsfError("mediatimeline template deltaLocation must be non-zero")
  }
  let start_wallclock_ms = json_to_nonneg_i64(items[4], "startWallclock")
  let delta_wallclock_ms = json_to_nonneg_i64(items[5], "deltaWallclock")
  {
    start_media_time_ms,
    delta_media_time_ms,
    start_group_id,
    start_object_id,
    delta_group_id,
    delta_object_id,
    start_wallclock_ms,
    delta_wallclock_ms,
  }
}

///|
/// Decode and validate an MSF Media Timeline document (auto-detects Explicit vs 6-tuple Template;
/// rejects mixed formats, negative deltas, or unsorted media timestamps).
pub fn decode_media_timeline(
  text : String,
  max_records~ : Int32 = default_max_timeline_records,
) -> MediaTimeline raise MsfError {
  let root = @json.parse(text) catch {
    e => raise MsfError("invalid mediatimeline JSON: \{e}")
  }
  guard root is Array(items) else {
    raise MsfError("mediatimeline document must be a JSON array")
  }
  if items.is_empty() {
    return Explicit([])
  }
  // Template starts with a JSON Number (`startMediaTime`), Explicit starts with a JSON Array record.
  if items[0] is Number(_, ..) {
    return Template(parse_media_template(root))
  }
  if items.length() > max_records {
    raise MsfError("mediatimeline record count exceeds limit")
  }
  let out : Array[MediaTimelineEntry] = Array(capacity=items.length())
  let mut prev_pts = -1L
  for item in items {
    guard item is Array(rec) && rec.length() == 3 else {
      raise MsfError(
        "explicit mediatimeline record must be a 3-element array [mediaTime, [group, object], wallclock]",
      )
    }
    let media_pts_ms = json_to_nonneg_i64(rec[0], "mediaTime")
    if prev_pts >= 0L && media_pts_ms < prev_pts {
      raise MsfError("explicit mediatimeline must be ordered by mediaTime")
    }
    prev_pts = media_pts_ms
    let (group_id, object_id) = json_to_location_pair(rec[1], "location")
    let wallclock_ms = json_to_nonneg_i64(rec[2], "wallclock")
    out.push({ media_pts_ms, group_id, object_id, wallclock_ms, })
  }
  Explicit(out)
}

///|
/// Decode an MSF Media Timeline from raw or GZIP-compressed bytes.
pub fn decode_media_timeline_bytes(
  raw : BytesView,
  compression~ : UInt64 = msf_compression_none,
  max_decompressed_bytes~ : Int32 = default_max_catalog_bytes,
  max_records~ : Int32 = default_max_timeline_records,
) -> MediaTimeline raise MsfError {
  let text = inflate_msf_payload(raw, compression, max_decompressed_bytes)
  decode_media_timeline(text, max_records~)
}

///|
fn sat_add_i64_mul(start : Int64, n : UInt64, delta : Int64) -> Int64 {
  if delta <= 0L || n == 0UL {
    return start
  }
  let max_i64 = 0x7FFF_FFFF_FFFF_FFFFL
  let max_u64_i = max_i64.reinterpret_as_uint64()
  if n > max_u64_i {
    return max_i64
  }
  let n_i = n.reinterpret_as_int64()
  let rem = max_i64 - start
  if n_i > rem / delta {
    max_i64
  } else {
    start + n_i * delta
  }
}

///|
fn sat_add_u64_mul(start : UInt64, n : UInt64, delta : UInt64) -> UInt64 {
  if delta == 0UL || n == 0UL {
    return start
  }
  let max_u64 = 0xFFFF_FFFF_FFFF_FFFFUL
  let rem = max_u64 - start
  if n > rem / delta {
    max_u64
  } else {
    start + n * delta
  }
}

///|
/// Evaluate zero-based entry `n` of a `MediaTimelineTemplate` (saturating on integer overflow).
pub fn MediaTimelineTemplate::entry_at(
  self : MediaTimelineTemplate,
  n : UInt64,
) -> MediaTimelineEntry {
  {
    media_pts_ms: sat_add_i64_mul(
      self.start_media_time_ms,
      n,
      self.delta_media_time_ms,
    ),
    group_id: sat_add_u64_mul(self.start_group_id, n, self.delta_group_id),
    object_id: sat_add_u64_mul(self.start_object_id, n, self.delta_object_id),
    wallclock_ms: sat_add_i64_mul(
      self.start_wallclock_ms,
      n,
      self.delta_wallclock_ms,
    ),
  }
}

///|
/// Seek to the latest entry with `media_pts_ms <= target_ms` (`O(log N)` for Explicit, `O(1)` for Template).
/// Returns `None` if the timeline is empty or `target_ms` precedes the first entry.
pub fn MediaTimeline::seek_by_media_time_ms(
  self : MediaTimeline,
  target_ms : Int64,
) -> MediaTimelineEntry? {
  match self {
    Template(t) =>
      if target_ms < t.start_media_time_ms || t.delta_media_time_ms <= 0L {
        None
      } else {
        let idx = ((target_ms - t.start_media_time_ms) / t.delta_media_time_ms).reinterpret_as_uint64()
        Some(t.entry_at(idx))
      }
    Explicit(entries) => {
      if entries.is_empty() || target_ms < entries[0].media_pts_ms {
        return None
      }
      let mut lo = 0
      let mut hi = entries.length() - 1
      let mut ans = 0
      while lo <= hi {
        let mid = lo + (hi - lo) / 2
        if entries[mid].media_pts_ms <= target_ms {
          ans = mid
          lo = mid + 1
        } else {
          hi = mid - 1
        }
      }
      Some(entries[ans])
    }
  }
}

///|
/// Seek to the latest entry with `wallclock_ms <= target_wallclock_ms` (ignoring zero/unknown wallclocks).
pub fn MediaTimeline::seek_by_wallclock_ms(
  self : MediaTimeline,
  target_wallclock_ms : Int64,
) -> MediaTimelineEntry? {
  match self {
    Template(t) =>
      if t.start_wallclock_ms <= 0L ||
        t.delta_wallclock_ms <= 0L ||
        target_wallclock_ms < t.start_wallclock_ms {
        None
      } else {
        let idx = ((target_wallclock_ms - t.start_wallclock_ms) /
        t.delta_wallclock_ms).reinterpret_as_uint64()
        Some(t.entry_at(idx))
      }
    Explicit(entries) => {
      let mut best : MediaTimelineEntry? = None
      for e in entries {
        if e.wallclock_ms > 0L && e.wallclock_ms <= target_wallclock_ms {
          best = Some(e)
        }
      }
      best
    }
  }
}

///|
/// Append incremental Media Timeline records (Object 1..N within a Group) onto an Explicit timeline.
pub fn MediaTimeline::merge_incremental(
  self : MediaTimeline,
  delta : Array[MediaTimelineEntry],
) -> MediaTimeline raise MsfError {
  match self {
    Template(_) =>
      raise MsfError(
        "cannot merge incremental records into a template timeline",
      )
    Explicit(existing) => {
      let merged = existing.copy()
      let mut last_pts = if merged.is_empty() {
        -1L
      } else {
        merged[merged.length() - 1].media_pts_ms
      }
      for e in delta {
        if last_pts >= 0L && e.media_pts_ms < last_pts {
          raise MsfError(
            "incremental mediatimeline record out of mediaTime order",
          )
        }
        last_pts = e.media_pts_ms
        merged.push(e)
      }
      Explicit(merged)
    }
  }
}
