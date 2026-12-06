///|
/// MOQT Streaming Format catalog (`draft-ietf-moq-msf-02`, §5) and room catalog aggregation.
///
/// - Tracks are kept as their JSON field maps, so unknown and optional fields survive parsing,
///   delta application and re-serialization unchanged (§5: parsers ignore unknown fields).
/// - Independent catalogs carry `version: "draft-02"`; delta updates carry only `generatedAt`
///   and an ordered `deltaUpdate` array of `add` / `remove` / `clone` / `update` operations
///   (§5.1.6, §5.3).
/// - Namespace and name strings map to MOQT bytes as UTF-8 without normalization (§11.2);
///   strings with unpaired surrogates or NUL are rejected.

///|
pub let msf_version : String = "draft-02"

///|
pub let msf_packaging_loc : String = "loc"

///|
#derive(Eq, Debug)
pub(all) suberror MsfError {
  MsfError(String)
}

///|
/// One catalog track object (§5.2), validated as a complete declaration.
#derive(Eq, Debug)
pub struct MsfTrack {
  priv fields : Map[String, Json]
}

///|
/// Track identity: optional namespace string (absent = inherited from the catalog track) + name.
#derive(Eq, Debug)
pub(all) struct TrackRef {
  track_ns : String?
  name : String
}

///|
#derive(Eq, Debug)
pub struct MsfCatalog {
  priv root : Map[String, Json]
  priv tracks : Array[MsfTrack]
}

///|
#derive(Eq, Debug)
pub(all) enum DeltaOp {
  Add(Array[MsfTrack])
  Remove(Array[TrackRef])
  /// Partial track objects with `parentName` (and optional `parentNamespace`) plus a new `name`.
  Clone(Array[Map[String, Json]])
  /// Partial track objects with `parentName` (and optional `parentNamespace`).
  Update(Array[Map[String, Json]])
}

///|
#derive(Eq, Debug)
pub(all) struct MsfDelta {
  generated_at_ms : Int64
  ops : Array[DeltaOp]
}

///|
#derive(Eq, Debug)
pub(all) enum CatalogDoc {
  Independent(MsfCatalog)
  Delta(MsfDelta)
}

// ---------------------------------------------------------------------------
// Name mapping (§11.2) and namespace strings (§5.2.2)
// ---------------------------------------------------------------------------

///|
/// UTF-8 bytes of a catalog name string. Rejects unpaired surrogates and NUL (§11.2.1).
pub fn name_bytes(s : StringView) -> Bytes raise MsfError {
  let buf = Buffer(capacity=s.length())
  for ch in s {
    let cp = ch.to_int()
    if cp == 0 {
      raise MsfError("NUL in track name or namespace")
    }
    if cp >= 0xD800 && cp <= 0xDFFF {
      raise MsfError("unpaired surrogate in track name or namespace")
    }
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
/// Split a namespace string into MOQT fields: 1..32 non-empty fields separated by '/'.
pub fn namespace_from_string(s : String) -> @wire.TrackNamespace raise MsfError {
  if s.length() == 0 {
    raise MsfError("empty namespace string")
  }
  let parts : Array[Bytes] = []
  for seg in s.split("/") {
    if seg.length() == 0 {
      raise MsfError("namespace has an empty field")
    }
    parts.push(name_bytes(seg))
    if parts.length() > @wire.max_namespace_fields {
      raise MsfError("namespace has more than 32 fields")
    }
  }
  { parts, }
}

// ---------------------------------------------------------------------------
// Field validation helpers
// ---------------------------------------------------------------------------

///|
fn opt_string(m : Map[String, Json], key : String) -> String? raise MsfError {
  match m.get(key) {
    None => None
    Some(String(s)) => Some(s)
    Some(_) => raise MsfError("`\{key}` must be a string")
  }
}

///|
fn opt_number(m : Map[String, Json], key : String) -> Double? raise MsfError {
  match m.get(key) {
    None => None
    Some(Number(n, ..)) =>
      if n.is_nan() || n.is_inf() || n < 0.0 {
        raise MsfError("`\{key}` must be a finite non-negative number")
      } else {
        Some(n)
      }
    Some(_) => raise MsfError("`\{key}` must be a number")
  }
}

///|
fn opt_integer(m : Map[String, Json], key : String) -> Int64? raise MsfError {
  match opt_number(m, key) {
    None => None
    Some(n) =>
      if n != n.floor() || n > 9_007_199_254_740_991.0 {
        raise MsfError("`\{key}` must be a non-negative integer")
      } else {
        Some(n.to_int64())
      }
  }
}

///|
fn require(
  m : Map[String, Json],
  key : String,
  why : String,
) -> Unit raise MsfError {
  if !m.contains(key) {
    raise MsfError("track `\{why}` requires `\{key}`")
  }
}

///|
/// Validate field types of a (possibly partial) track object.
fn check_field_types(m : Map[String, Json]) -> Unit raise MsfError {
  for
    key in [
      "name", "packaging", "packagingMetadata", "eventType", "role", "label", "initRef",
      "template", "codec", "mimeType", "channelConfig", "lang", "parentName", "connectionURI",
      "encryptionScheme", "cipherSuite", "keyId", "trackBaseKey",
    ] {
    ignore(opt_string(m, key))
  }
  for key in ["framerate", "trackDuration", "accessibleWindowTime"] {
    ignore(opt_number(m, key))
  }
  for
    key in [
      "targetLatency", "renderGroup", "altGroup", "temporalId", "spatialId", "timescale",
      "bitrate", "avgBitrate", "maxGopDuration", "maxGroupDuration", "width", "height",
      "samplerate", "displayWidth", "displayHeight", "keyframeSpacing",
    ] {
    ignore(opt_integer(m, key))
  }
  match m.get("isLive") {
    None | Some(True) | Some(False) => ()
    Some(_) => raise MsfError("`isLive` must be a boolean")
  }
  match opt_string(m, "name") {
    Some(n) => {
      if n.length() == 0 {
        raise MsfError("empty track name")
      }
      ignore(name_bytes(n))
    }
    None => ()
  }
  match opt_string(m, "namespace") {
    Some(ns) => ignore(namespace_from_string(ns))
    None =>
      if m.get("namespace") is Some(_) {
        raise MsfError("`namespace` must be a string")
      }
  }
  match opt_string(m, "parentNamespace") {
    Some(ns) => ignore(namespace_from_string(ns))
    None => ()
  }
  match m.get("depends") {
    None => ()
    Some(Array(items)) =>
      for it in items {
        match it {
          String(_) => ()
          Number(n, ..) =>
            if n != n.floor() || n < 0.0 {
              raise MsfError(
                "`depends` renderGroup must be a non-negative integer",
              )
            }
          _ => raise MsfError("`depends` entries must be strings or numbers")
        }
      }
    Some(_) => raise MsfError("`depends` must be an array")
  }
  if m.contains("targetLatency") && m.contains("buffers") {
    raise MsfError("`targetLatency` and `buffers` are mutually exclusive")
  }
}

///|
/// Validate a complete track declaration (§5.2.4.1).
fn check_full_track(m : Map[String, Json]) -> Unit raise MsfError {
  check_field_types(m)
  guard opt_string(m, "name") is Some(name) else {
    raise MsfError("track requires `name`")
  }
  guard opt_string(m, "packaging") is Some(packaging) else {
    raise MsfError("track `\{name}` requires `packaging`")
  }
  require(m, "isLive", name)
  if m.contains("parentName") || m.contains("parentNamespace") {
    raise MsfError(
      "track `\{name}` declares parent fields outside clone/update",
    )
  }
  match (packaging, opt_string(m, "role")) {
    ("loc", Some("audio")) =>
      for k in ["codec", "bitrate", "samplerate", "channelConfig"] {
        require(m, k, name)
      }
    ("loc", Some("video")) =>
      for k in ["codec", "bitrate", "framerate"] {
        require(m, k, name)
      }
    ("loc", Some("audiodescription")) =>
      for k in ["codec", "samplerate", "channelConfig", "lang"] {
        require(m, k, name)
      }
    ("loc", Some("signlanguage")) =>
      for k in ["codec", "framerate"] {
        require(m, k, name)
      }
    ("eventtimeline", Some("eventtimeline")) => require(m, "eventType", name)
    _ => ()
  }
}

// ---------------------------------------------------------------------------
// MsfTrack
// ---------------------------------------------------------------------------

///|
/// Wrap a JSON track object after validating it as a complete declaration.
pub fn MsfTrack::from_fields(
  fields : Map[String, Json],
) -> MsfTrack raise MsfError {
  let copy_map = fields.copy()
  check_full_track(copy_map)
  { fields: copy_map, }
}

///|
pub fn MsfTrack::fields(self : MsfTrack) -> Map[String, Json] {
  self.fields.copy()
}

///|
pub fn MsfTrack::name(self : MsfTrack) -> String {
  match self.fields.get("name") {
    Some(String(s)) => s
    _ => ""
  }
}

///|
pub fn MsfTrack::track_ns(self : MsfTrack) -> String? {
  match self.fields.get("namespace") {
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
pub fn MsfTrack::track_ref(self : MsfTrack) -> TrackRef {
  { track_ns: self.track_ns(), name: self.name(), }
}

///|
pub fn MsfTrack::get_string(self : MsfTrack, key : String) -> String? {
  match self.fields.get(key) {
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
pub fn MsfTrack::get_number(self : MsfTrack, key : String) -> Double? {
  match self.fields.get(key) {
    Some(Number(n, ..)) => Some(n)
    _ => None
  }
}

///|
pub fn MsfTrack::is_live(self : MsfTrack) -> Bool {
  self.fields.get("isLive") is Some(True)
}

///|
/// Full Track Name for MOQT; tracks without `namespace` inherit `catalog_ns` (§5.2.2).
pub fn MsfTrack::to_wire_track(
  self : MsfTrack,
  catalog_ns : @wire.TrackNamespace,
) -> @wire.FullTrackName raise MsfError {
  let ns = match self.track_ns() {
    Some(s) => namespace_from_string(s)
    None => catalog_ns
  }
  { track_ns: ns, name: name_bytes(self.name()), }
}

///|
fn put_opt_str(m : Map[String, Json], key : String, v : String?) -> Unit {
  if v is Some(s) {
    m[key] = Json::string(s)
  }
}

///|
fn put_opt_int(m : Map[String, Json], key : String, v : Int64?) -> Unit {
  if v is Some(n) {
    m[key] = Json::number(n.to_double())
  }
}

///|
/// LOC video track (role `video`): `codec`, `bitrate` and `framerate` are required (§5.2.4.1).
pub fn MsfTrack::video(
  name : String,
  codec~ : String,
  bitrate~ : Int64,
  framerate~ : Double,
  track_ns? : String,
  width? : Int64,
  height? : Int64,
  render_group? : Int64,
  alt_group? : Int64,
  target_latency_ms? : Int64,
  is_live~ : Bool = true,
) -> MsfTrack raise MsfError {
  let m : Map[String, Json] = Map([])
  put_opt_str(m, "namespace", track_ns)
  m["name"] = Json::string(name)
  m["packaging"] = Json::string(msf_packaging_loc)
  m["isLive"] = Json::boolean(is_live)
  m["role"] = Json::string("video")
  m["codec"] = Json::string(codec)
  m["bitrate"] = Json::number(bitrate.to_double())
  m["framerate"] = Json::number(framerate)
  put_opt_int(m, "width", width)
  put_opt_int(m, "height", height)
  put_opt_int(m, "renderGroup", render_group)
  put_opt_int(m, "altGroup", alt_group)
  put_opt_int(m, "targetLatency", target_latency_ms)
  MsfTrack::from_fields(m)
}

///|
/// LOC audio track (role `audio`): `codec`, `bitrate`, `samplerate`, `channelConfig` required.
pub fn MsfTrack::audio(
  name : String,
  codec~ : String,
  bitrate~ : Int64,
  samplerate~ : Int64,
  channel_config~ : String,
  track_ns? : String,
  render_group? : Int64,
  target_latency_ms? : Int64,
  is_live~ : Bool = true,
) -> MsfTrack raise MsfError {
  let m : Map[String, Json] = Map([])
  put_opt_str(m, "namespace", track_ns)
  m["name"] = Json::string(name)
  m["packaging"] = Json::string(msf_packaging_loc)
  m["isLive"] = Json::boolean(is_live)
  m["role"] = Json::string("audio")
  m["codec"] = Json::string(codec)
  m["bitrate"] = Json::number(bitrate.to_double())
  m["samplerate"] = Json::number(samplerate.to_double())
  m["channelConfig"] = Json::string(channel_config)
  put_opt_int(m, "renderGroup", render_group)
  put_opt_int(m, "targetLatency", target_latency_ms)
  MsfTrack::from_fields(m)
}

// ---------------------------------------------------------------------------
// Catalog validation and serialization
// ---------------------------------------------------------------------------

///|
fn find_track(tracks : Array[MsfTrack], r : TrackRef) -> Int32? {
  for i = 0; i < tracks.length(); i = i + 1 {
    if tracks[i].track_ref() == r {
      return Some(i)
    }
  }
  None
}

///|
/// Resolve a parent reference: exact (namespace, name) match first; without a namespace,
/// fall back to a unique match by name.
fn find_parent(tracks : Array[MsfTrack], r : TrackRef) -> Int32? {
  match find_track(tracks, r) {
    Some(i) => Some(i)
    None =>
      if r.track_ns is None {
        let mut found : Int32? = None
        for i = 0; i < tracks.length(); i = i + 1 {
          if tracks[i].name() == r.name {
            if found is Some(_) {
              return None
            }
            found = Some(i)
          }
        }
        found
      } else {
        None
      }
  }
}

///|
/// Catalog-level rules: unique Full Track Names (§5.2.3) and resolvable `depends` (§5.2.15).
fn check_catalog_tracks(tracks : Array[MsfTrack]) -> Unit raise MsfError {
  for i = 0; i < tracks.length(); i = i + 1 {
    for j = i + 1; j < tracks.length(); j = j + 1 {
      if tracks[i].track_ref() == tracks[j].track_ref() {
        raise MsfError("duplicate track `\{tracks[i].name()}`")
      }
    }
  }
  for t in tracks {
    match t.fields.get("depends") {
      Some(Array(items)) =>
        for it in items {
          let matches = match it {
            String(s) =>
              if s == t.name() {
                0
              } else {
                let same_ns = tracks
                  .iter()
                  .filter(fn(o) {
                    o.track_ns() == t.track_ns() && o.name() == s
                  })
                  .count()
                if same_ns > 0 {
                  same_ns
                } else {
                  tracks.iter().filter(fn(o) { o.name() == s }).count()
                }
              }
            Number(n, ..) => {
              let same_ns_groups : Array[Double] = []
              let all_groups : Array[Double] = []
              for o in tracks {
                if o.get_number("renderGroup") is Some(g) {
                  if o.track_ns() == t.track_ns() && !same_ns_groups.contains(g) {
                    same_ns_groups.push(g)
                  }
                  if !all_groups.contains(g) {
                    all_groups.push(g)
                  }
                }
              }
              let ns_cnt = same_ns_groups
                .iter()
                .filter(fn(g) { g == n })
                .count()
              if ns_cnt > 0 {
                ns_cnt
              } else {
                all_groups.iter().filter(fn(g) { g == n }).count()
              }
            }
            _ => 0
          }
          if matches != 1 {
            raise MsfError("unresolved dependency in track `\{t.name()}`")
          }
        }
      _ => ()
    }
  }
}

///|
/// Build an independent catalog.
pub fn MsfCatalog::new(
  tracks : Array[MsfTrack],
  generated_at_ms? : Int64,
  is_complete~ : Bool = false,
) -> MsfCatalog raise MsfError {
  check_catalog_tracks(tracks)
  let root : Map[String, Json] = Map([])
  root["version"] = Json::string(msf_version)
  put_opt_int(root, "generatedAt", generated_at_ms)
  if is_complete {
    root["isComplete"] = Json::boolean(true)
  }
  { root, tracks: tracks.copy(), }
}

///|
pub fn MsfCatalog::tracks(self : MsfCatalog) -> Array[MsfTrack] {
  self.tracks.copy()
}

///|
pub fn MsfCatalog::generated_at_ms(self : MsfCatalog) -> Int64? {
  match self.root.get("generatedAt") {
    Some(Number(n, ..)) => Some(n.to_int64())
    _ => None
  }
}

///|
pub fn MsfCatalog::is_complete(self : MsfCatalog) -> Bool {
  self.root.get("isComplete") is Some(True)
}

///|
/// Serialize an independent catalog. `tracks` precedes `initDataList` (§5.1.7).
pub fn encode_catalog(cat : MsfCatalog) -> String {
  let root : Map[String, Json] = Map([])
  root["version"] = Json::string(msf_version)
  for k, v in cat.root {
    if k != "version" && k != "tracks" && k != "initDataList" {
      root[k] = v
    }
  }
  let arr : Array[Json] = Array(capacity=cat.tracks.length())
  for t in cat.tracks {
    arr.push(Json::object(t.fields))
  }
  root["tracks"] = Json::array(arr)
  if cat.root.get("initDataList") is Some(v) {
    root["initDataList"] = v
  }
  Json::object(root).stringify()
}

///|
fn ref_to_json(r : TrackRef) -> Json {
  let m : Map[String, Json] = Map([])
  put_opt_str(m, "namespace", r.track_ns)
  m["name"] = Json::string(r.name)
  Json::object(m)
}

///|
/// Serialize a delta update (§5.1.6): only `generatedAt` and `deltaUpdate`.
pub fn encode_delta(d : MsfDelta) -> String {
  let ops : Array[Json] = []
  for op in d.ops {
    let (name, tracks) = match op {
      Add(ts) => ("add", ts.map(fn(t) { Json::object(t.fields) }))
      Remove(rs) => ("remove", rs.map(ref_to_json))
      Clone(ms) => ("clone", ms.map(fn(m) { Json::object(m) }))
      Update(ms) => ("update", ms.map(fn(m) { Json::object(m) }))
    }
    let o : Map[String, Json] = Map([])
    o["op"] = Json::string(name)
    o["tracks"] = Json::array(tracks)
    ops.push(Json::object(o))
  }
  let root : Map[String, Json] = Map([])
  root["generatedAt"] = Json::number(d.generated_at_ms.to_double())
  root["deltaUpdate"] = Json::array(ops)
  Json::object(root).stringify()
}

///|
fn parse_track_array(
  v : Json?,
  what : String,
) -> Array[Map[String, Json]] raise MsfError {
  match v {
    Some(Array(items)) => {
      let out : Array[Map[String, Json]] = []
      for it in items {
        guard it is Object(m) else {
          raise MsfError("`\{what}` entries must be objects")
        }
        out.push(m)
      }
      out
    }
    _ => raise MsfError("`\{what}` must be an array")
  }
}

///|
fn parse_delta(root : Map[String, Json]) -> MsfDelta raise MsfError {
  for k in ["version", "isComplete", "tracks", "publishTracks", "initDataList"] {
    if root.contains(k) {
      raise MsfError("delta update must not include `\{k}`")
    }
  }
  guard opt_integer(root, "generatedAt") is Some(ts) else {
    raise MsfError("delta update requires `generatedAt`")
  }
  guard root.get("deltaUpdate") is Some(Array(items)) else {
    raise MsfError("`deltaUpdate` must be an array")
  }
  if items.length() == 0 {
    raise MsfError("`deltaUpdate` needs at least one operation")
  }
  let ops : Array[DeltaOp] = []
  for it in items {
    guard it is Object(o) else { raise MsfError("operation must be an object") }
    let tracks = parse_track_array(o.get("tracks"), "tracks")
    match opt_string(o, "op") {
      Some("add") => {
        let ts : Array[MsfTrack] = []
        for m in tracks {
          ts.push(MsfTrack::from_fields(m))
        }
        ops.push(Add(ts))
      }
      Some("remove") => {
        let rs : Array[TrackRef] = []
        for m in tracks {
          for k, _ in m {
            if k != "name" && k != "namespace" {
              raise MsfError("remove entries hold only `name` and `namespace`")
            }
          }
          check_field_types(m)
          guard opt_string(m, "name") is Some(n) else {
            raise MsfError("remove entry requires `name`")
          }
          rs.push({ track_ns: opt_string(m, "namespace"), name: n, })
        }
        ops.push(Remove(rs))
      }
      Some("clone") => {
        for m in tracks {
          check_field_types(m)
          if !m.contains("parentName") || !m.contains("name") {
            raise MsfError("clone entry requires `parentName` and `name`")
          }
        }
        ops.push(Clone(tracks))
      }
      Some("update") => {
        for m in tracks {
          check_field_types(m)
          if !m.contains("parentName") {
            raise MsfError("update entry requires `parentName`")
          }
          if m.contains("name") || m.contains("namespace") {
            raise MsfError("update entry cannot rename a track")
          }
        }
        ops.push(Update(tracks))
      }
      _ => raise MsfError("unknown delta operation")
    }
  }
  { generated_at_ms: ts, ops, }
}

///|
/// Parse a catalog object payload: an independent catalog or a delta update.
pub fn decode_catalog(raw : String) -> CatalogDoc raise MsfError {
  let doc = @json.parse(raw) catch { e => raise MsfError("invalid JSON: \{e}") }
  guard doc is Object(root) else {
    raise MsfError("catalog root must be an object")
  }
  if root.contains("deltaUpdate") {
    return Delta(parse_delta(root))
  }
  match root.get("version") {
    Some(String(v)) if v == msf_version => ()
    Some(String(v)) => raise MsfError("unsupported MSF version `\{v}`")
    _ => raise MsfError("catalog requires a string `version`")
  }
  ignore(opt_integer(root, "generatedAt"))
  match root.get("isComplete") {
    None | Some(True) | Some(False) => ()
    Some(_) => raise MsfError("`isComplete` must be a boolean")
  }
  let tracks : Array[MsfTrack] = []
  for m in parse_track_array(root.get("tracks"), "tracks") {
    tracks.push(MsfTrack::from_fields(m))
  }
  check_catalog_tracks(tracks)
  let kept : Map[String, Json] = Map([])
  for k, v in root {
    if k != "tracks" {
      kept[k] = v
    }
  }
  if root.get("isComplete") is Some(False) {
    kept.remove("isComplete")
  }
  Independent({ root: kept, tracks, })
}

///|
fn parent_ref(m : Map[String, Json]) -> TrackRef raise MsfError {
  guard opt_string(m, "parentName") is Some(n) else {
    raise MsfError("missing `parentName`")
  }
  { track_ns: opt_string(m, "parentNamespace"), name: n, }
}

///|
fn merged(
  base : Map[String, Json],
  over : Map[String, Json],
) -> Map[String, Json] {
  let out : Map[String, Json] = Map([])
  for k, v in base {
    out[k] = v
  }
  for k, v in over {
    if k != "parentName" && k != "parentNamespace" {
      out[k] = v
    }
  }
  out
}

///|
/// Apply a delta update to a catalog (§5.3). Illogical operations make the update invalid.
pub fn apply_delta(cat : MsfCatalog, d : MsfDelta) -> MsfCatalog raise MsfError {
  let tracks = cat.tracks.copy()
  for op in d.ops {
    match op {
      Add(ts) =>
        for t in ts {
          if find_track(tracks, t.track_ref()) is Some(_) {
            raise MsfError("add: track `\{t.name()}` already declared")
          }
          tracks.push(t)
        }
      Remove(rs) =>
        for r in rs {
          match find_track(tracks, r) {
            Some(i) => ignore(tracks.remove(i))
            None => raise MsfError("remove: unknown track `\{r.name}`")
          }
        }
      Clone(ms) =>
        for m in ms {
          let p = match find_parent(tracks, parent_ref(m)) {
            Some(i) => tracks[i]
            None => raise MsfError("clone: unknown parent track")
          }
          let t = MsfTrack::from_fields(merged(p.fields, m))
          if find_track(tracks, t.track_ref()) is Some(_) {
            raise MsfError("clone: track `\{t.name()}` already declared")
          }
          tracks.push(t)
        }
      Update(ms) =>
        for m in ms {
          match find_parent(tracks, parent_ref(m)) {
            Some(i) =>
              tracks[i] = MsfTrack::from_fields(merged(tracks[i].fields, m))
            None => raise MsfError("update: unknown track")
          }
        }
    }
  }
  check_catalog_tracks(tracks)
  let root : Map[String, Json] = Map([])
  for k, v in cat.root {
    root[k] = v
  }
  root["generatedAt"] = Json::number(d.generated_at_ms.to_double())
  { root, tracks, }
}

// ---------------------------------------------------------------------------
// Room catalog aggregation (architecture §6.3)
// ---------------------------------------------------------------------------

///|
/// Room catalog track: namespace `lunacast/v1/room/<room_id>`, name `catalog` (MSF §5).
pub fn room_catalog_track(
  room_id : Bytes,
) -> @wire.FullTrackName raise MsfError {
  if room_id.length() == 0 {
    raise MsfError("empty room id")
  }
  {
    track_ns: { parts: [b"lunacast", b"v1", b"room", room_id], },
    name: b"catalog",
  }
}

///|
/// Merges per-publisher track lists into one room catalog and emits minimal delta updates.
/// Full Track Names must be unique across publishers.
pub struct CatalogAggregator {
  priv publishers : Map[String, Array[MsfTrack]]
  priv order : Array[String]
}

///|
pub fn CatalogAggregator::new() -> CatalogAggregator {
  { publishers: Map([]), order: [], }
}

///|
fn same_fields(a : Map[String, Json], b : Map[String, Json]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for k, v in a {
    match b.get(k) {
      Some(w) if w == v => ()
      _ => return false
    }
  }
  true
}

///|
/// Replace a publisher's tracks. Returns the delta to publish, or `None` when nothing changed.
pub fn CatalogAggregator::upsert_publisher(
  self : CatalogAggregator,
  publisher_id : String,
  tracks : Array[MsfTrack],
  now_ms : Int64,
) -> MsfDelta? raise MsfError {
  check_catalog_tracks(tracks)
  for pid, ts in self.publishers {
    if pid != publisher_id {
      for t in tracks {
        if find_track(ts, t.track_ref()) is Some(_) {
          raise MsfError(
            "track `\{t.name()}` already published by another publisher",
          )
        }
      }
    }
  }
  let old = match self.publishers.get(publisher_id) {
    Some(ts) => ts
    None => {
      self.order.push(publisher_id)
      []
    }
  }
  let removes : Array[TrackRef] = []
  let adds : Array[MsfTrack] = []
  let updates : Array[Map[String, Json]] = []
  for o in old {
    match find_track(tracks, o.track_ref()) {
      None => removes.push(o.track_ref())
      Some(i) => {
        let n = tracks[i]
        if !same_fields(o.fields, n.fields) {
          // `update` cannot delete fields: fall back to remove + add when a field disappears.
          let mut dropped = false
          for k, _ in o.fields {
            if !n.fields.contains(k) {
              dropped = true
            }
          }
          if dropped {
            removes.push(o.track_ref())
            adds.push(n)
          } else {
            let m : Map[String, Json] = Map([])
            m["parentName"] = Json::string(n.name())
            put_opt_str(m, "parentNamespace", n.track_ns())
            for k, v in n.fields {
              if k != "name" && k != "namespace" {
                match o.fields.get(k) {
                  Some(w) if w == v => ()
                  _ => m[k] = v
                }
              }
            }
            updates.push(m)
          }
        }
      }
    }
  }
  for n in tracks {
    if find_track(old, n.track_ref()) is None {
      adds.push(n)
    }
  }
  self.publishers[publisher_id] = tracks.copy()
  let ops : Array[DeltaOp] = []
  if removes.length() > 0 {
    ops.push(Remove(removes))
  }
  if updates.length() > 0 {
    ops.push(Update(updates))
  }
  if adds.length() > 0 {
    ops.push(Add(adds))
  }
  if ops.length() == 0 {
    None
  } else {
    Some({ generated_at_ms: now_ms, ops, })
  }
}

///|
/// Remove a publisher. Returns the delta removing its tracks, or `None` if unknown or empty.
pub fn CatalogAggregator::remove_publisher(
  self : CatalogAggregator,
  publisher_id : String,
  now_ms : Int64,
) -> MsfDelta? {
  guard self.publishers.get(publisher_id) is Some(ts) else { return None }
  self.publishers.remove(publisher_id)
  match self.order.search(publisher_id) {
    Some(i) => ignore(self.order.remove(i))
    None => ()
  }
  if ts.length() == 0 {
    return None
  }
  Some({
    generated_at_ms: now_ms,
    ops: [Remove(ts.map(fn(t) { t.track_ref() }))],
  })
}

///|
/// Independent room catalog (publishers in join order).
pub fn CatalogAggregator::snapshot(
  self : CatalogAggregator,
  now_ms : Int64,
) -> MsfCatalog raise MsfError {
  let all : Array[MsfTrack] = []
  for pid in self.order {
    match self.publishers.get(pid) {
      Some(ts) =>
        for t in ts {
          all.push(t)
        }
      None => ()
    }
  }
  MsfCatalog::new(all, generated_at_ms=now_ms)
}
