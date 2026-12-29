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
/// Pass `catalog_ns` when applying deltas to a catalog published under an explicit namespace so
/// omitted `parentNamespace` resolves strictly within the catalog's own namespace (§5.2.36).
pub fn apply_delta(
  cat : MsfCatalog,
  d : MsfDelta,
  catalog_ns? : String,
) -> MsfCatalog raise MsfError {
  match validate_delta(d) {
    Ok(_) => ()
    Err(errors) => raise MsfError(errors.join("; "))
  }
  let tracks = cat.tracks.copy()
  let complete = cat.is_complete()
  for op in d.ops {
    match op {
      Add(ts) => {
        if complete {
          raise MsfError("add: cannot add tracks after isComplete=true")
        }
        for t in ts {
          if find_parent(tracks, t.track_ref(), catalog_ns) is Some(_) {
            raise MsfError("add: track `\{t.name()}` already declared")
          }
          tracks.push(t)
        }
      }
      Remove(rs) =>
        for r in rs {
          match find_parent(tracks, r, catalog_ns) {
            Some(i) => ignore(tracks.remove(i))
            None => raise MsfError("remove: unknown track `\{r.name}`")
          }
        }
      Clone(ms) => {
        if complete {
          raise MsfError("clone: cannot clone tracks after isComplete=true")
        }
        for m in ms {
          let p = match find_parent(tracks, parent_ref(m), catalog_ns) {
            Some(i) => tracks[i]
            None => raise MsfError("clone: unknown parent track")
          }
          let t = MsfTrack::from_fields(merged(p.fields, m))
          if find_parent(tracks, t.track_ref(), catalog_ns) is Some(_) {
            raise MsfError("clone: track `\{t.name()}` already declared")
          }
          tracks.push(t)
        }
      }
      Update(ms) =>
        for m in ms {
          match find_parent(tracks, parent_ref(m), catalog_ns) {
            Some(i) => {
              let prev_t = tracks[i]
              let next_t = MsfTrack::from_fields(merged(prev_t.fields, m))
              if !prev_t.is_live() && next_t.is_live() {
                raise MsfError(
                  "update: cannot transition `isLive` from false to true",
                )
              }
              tracks[i] = next_t
            }
            None => raise MsfError("update: unknown track")
          }
        }
    }
  }
  check_catalog_tracks(tracks, catalog_ns~)
  let root : Map[String, Json] = Map([])
  for k, v in cat.root {
    root[k] = v
  }
  root["generatedAt"] = Json::number(d.generated_at_ms.to_double())
  let next = { root, tracks, }
  match validate_catalog(next) {
    Ok(_) => next
    Err(errors) => raise MsfError(errors.join("; "))
  }
}
