///|
/// MSF wire properties (`draft-ietf-moq-msf-02` §12):
/// - `MSF_COMPRESSION (0x78)`: 0 = None, 1 = GZIP (MUST be supported by all MSF implementations)
/// - `MSF_EVENT_TIMELINE_HEADER (0x7B)`: immutable Event Timeline header Track Property
/// - Bounded GZIP catalog payload encoding/decoding (default 1 MiB decompressed cap)

///|
pub let msf_prop_compression : UInt64 = 0x78UL

///|
pub let msf_compression_none : UInt64 = 0UL

///|
pub let msf_compression_gzip : UInt64 = 1UL

///|
pub let msf_prop_event_timeline_header : UInt64 = 0x7BUL

///|
pub let default_max_catalog_bytes : Int32 = 1_048_576

///|
fn encode_utf8_string(s : String) -> Bytes {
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
fn decode_utf8_strict(raw : BytesView) -> String raise MsfError {
  let sb = StringBuilder(capacity=raw.length())
  let n = raw.length()
  let mut i = 0
  while i < n {
    let b0 = raw.unsafe_get(i).to_int()
    if b0 < 0x80 {
      sb.write_char(b0.unsafe_to_char())
      i += 1
    } else if (b0 & 0xE0) == 0xC0 {
      if i + 1 >= n {
        raise MsfError("truncated UTF-8 sequence in catalog")
      }
      let b1 = raw.unsafe_get(i + 1).to_int()
      if (b1 & 0xC0) != 0x80 {
        raise MsfError("invalid UTF-8 continuation byte in catalog")
      }
      let cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F)
      if cp < 0x80 {
        raise MsfError("overlong UTF-8 sequence in catalog")
      }
      sb.write_char(cp.unsafe_to_char())
      i += 2
    } else if (b0 & 0xF0) == 0xE0 {
      if i + 2 >= n {
        raise MsfError("truncated UTF-8 sequence in catalog")
      }
      let b1 = raw.unsafe_get(i + 1).to_int()
      let b2 = raw.unsafe_get(i + 2).to_int()
      if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 {
        raise MsfError("invalid UTF-8 continuation byte in catalog")
      }
      let cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F)
      if cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF) {
        raise MsfError("invalid UTF-8 code point in catalog")
      }
      sb.write_char(cp.unsafe_to_char())
      i += 3
    } else if (b0 & 0xF8) == 0xF0 {
      if i + 3 >= n {
        raise MsfError("truncated UTF-8 sequence in catalog")
      }
      let b1 = raw.unsafe_get(i + 1).to_int()
      let b2 = raw.unsafe_get(i + 2).to_int()
      let b3 = raw.unsafe_get(i + 3).to_int()
      if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 {
        raise MsfError("invalid UTF-8 continuation byte in catalog")
      }
      let cp = ((b0 & 0x07) << 18) |
        ((b1 & 0x3F) << 12) |
        ((b2 & 0x3F) << 6) |
        (b3 & 0x3F)
      if cp < 0x10000 || cp > 0x10FFFF {
        raise MsfError("UTF-8 code point out of range in catalog")
      }
      sb.write_char(cp.unsafe_to_char())
      i += 4
    } else {
      raise MsfError("invalid UTF-8 leading byte in catalog")
    }
  }
  sb.to_string()
}

///|
/// Inspect MOQT Track or Object Properties (including `IMMUTABLE_PROPERTIES 0x0B`) for
/// `MSF_COMPRESSION (0x78)` (§12.1). Returns `msf_compression_none (0)` when absent.
pub fn compression_from_properties(props : BytesView) -> UInt64 raise MsfError {
  let mut found : UInt64? = None
  let mut saw_immutable = false
  let record_comp = fn(iv : UInt64) -> Unit raise @wire.WireError {
    if found is Some(_) {
      raise @wire.WireError(
        @wire.err_malformed_object, "duplicate MSF_COMPRESSION property",
      )
    }
    found = Some(iv)
  }
  @wire.each_kvp(props, @wire.err_malformed_object, fn(
    k,
    iv,
    bv,
  ) raise @wire.WireError {
    if k == msf_prop_compression {
      record_comp(iv)
    } else if k == @wire.prop_immutable_properties {
      if saw_immutable {
        raise @wire.WireError(
          @wire.err_malformed_object, "duplicate IMMUTABLE_PROPERTIES",
        )
      }
      saw_immutable = true
      @wire.each_kvp(bv, @wire.err_malformed_object, fn(
        ik,
        iiv,
        _ibv,
      ) raise @wire.WireError {
        if ik == @wire.prop_immutable_properties {
          raise @wire.WireError(
            @wire.err_malformed_object, "nested IMMUTABLE_PROPERTIES forbidden",
          )
        }
        if ik == msf_prop_compression {
          record_comp(iiv)
        }
      })
    }
  }) catch {
    @wire.WireError(_, why) => raise MsfError(why)
  }
  match found {
    None => msf_compression_none
    Some(v) =>
      if v == msf_compression_none || v == msf_compression_gzip {
        v
      } else {
        raise MsfError("unsupported MSF compression algorithm `\{v}`")
      }
  }
}

///|
/// Build an `MSF_COMPRESSION` KVP property list for a compressed/uncompressed object or track.
pub fn encode_compression_property(algo : UInt64) -> Bytes raise MsfError {
  if algo != msf_compression_none && algo != msf_compression_gzip {
    raise MsfError("unsupported MSF compression algorithm `\{algo}`")
  }
  let buf = Buffer(capacity=8)
  @wire.encode_kvps(buf, [IntPair(msf_prop_compression, algo)]) catch {
    @wire.WireError(_, why) => raise MsfError(why)
  }
  buf.to_bytes()
}

///|
/// Serialize a catalog or delta update as UTF-8 bytes, optionally GZIP-compressed (`MSF_COMPRESSION=1`).
pub fn encode_catalog_bytes(doc : CatalogDoc, gzip~ : Bool = false) -> Bytes {
  let json_str = match doc {
    Independent(c) => encode_catalog(c)
    Delta(d) => encode_delta(d)
  }
  let raw = encode_utf8_string(json_str)
  if gzip {
    @gzip.gzip(raw[:])
  } else {
    raw
  }
}

///|
/// Decode a catalog payload from raw or GZIP-compressed bytes (`MSF_COMPRESSION` 0 or 1),
/// bounded by `max_decompressed_bytes` to prevent decompression bombs.
pub fn decode_catalog_bytes(
  raw : BytesView,
  compression~ : UInt64 = msf_compression_none,
  max_decompressed_bytes~ : Int32 = default_max_catalog_bytes,
) -> CatalogDoc raise MsfError {
  let cap = if max_decompressed_bytes < 64 {
    64
  } else {
    max_decompressed_bytes
  }
  let plain : BytesView = if compression == msf_compression_none {
    if raw.length() > cap {
      raise MsfError("catalog payload exceeds maximum size")
    }
    raw
  } else if compression == msf_compression_gzip {
    let inflated = @gzip.gunzip(raw, limit=cap) catch {
      e => raise MsfError("invalid GZIP catalog payload: \{e}")
    }
    inflated[:]
  } else {
    raise MsfError("unsupported MSF compression algorithm `\{compression}`")
  }
  decode_catalog(decode_utf8_strict(plain))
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
