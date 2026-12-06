///|
/// Relay inspection, server-side track mute enforcement, and DX discovery helpers (`relay/engine_query.mbt`).

///|
/// Enforce or lift server-side data-plane mute on `track` (survives track re-creation until unmuted).
pub fn RelayEngine::set_track_muted(
  self : RelayEngine,
  track : @wire.FullTrackName,
  muted : Bool,
) -> Unit {
  let tkey = encode_track_key(track)
  if muted {
    self.muted_tracks[tkey] = true
  } else {
    self.muted_tracks.remove(tkey)
  }
  if self.track_index.get(tkey) is Some(tid) &&
    self.tracks.get(tid.key) is Some(hub) {
    hub.muted = muted
  }
}

///|
pub fn RelayEngine::is_track_muted(
  self : RelayEngine,
  track : @wire.FullTrackName,
) -> Bool {
  self.muted_tracks.contains(encode_track_key(track))
}

///|
/// List deduplicated announced track namespaces currently known to this `RelayEngine`
/// (from both active `TrackHub`s and `PUBLISH_NAMESPACE` trie entries), optionally filtered
/// by `prefix` (used by authenticated DX `GET /announced` endpoints).
pub fn RelayEngine::list_announced_namespaces(
  self : RelayEngine,
  prefix~ : @wire.TrackNamespace = { parts: [], },
) -> Array[@wire.TrackNamespace] {
  let out : Array[@wire.TrackNamespace] = []
  let push_unique = fn(ns : @wire.TrackNamespace) -> Unit {
    if !namespace_has_prefix(ns, prefix) {
      return
    }
    for existing in out {
      if existing == ns {
        return
      }
    }
    out.push(ns)
  }
  for _, tid in self.track_index {
    if self.tracks.get(tid.key) is Some(hub) &&
      (hub.publisher_bound || hub.publisher_peer.is_valid()) {
      push_unique(hub.full_name.track_ns)
    }
  }
  self.ns_trie.each_published_under(prefix, fn(suffix, _peer) {
    let full_parts : Array[Bytes] = Array(
      capacity=prefix.parts.length() + suffix.parts.length(),
    )
    for p in prefix.parts {
      full_parts.push(p)
    }
    for s in suffix.parts {
      full_parts.push(s)
    }
    push_unique({ parts: full_parts, })
  })
  out
}

///|
/// Return the latest non-expired cached object `(group_id, object_id, payload)` for `track`:
/// picks the highest `object_id` within the newest non-expired `group_id`!
pub fn RelayEngine::latest_cached_object(
  self : RelayEngine,
  track : @wire.FullTrackName,
  now_ms~ : UInt64 = 0UL,
) -> (UInt64, UInt64, Bytes)? {
  guard self.find_track(track) is Some(tid) else { return None }
  guard self.tracks.get(tid.key) is Some(hub) else { return None }
  let mut latest_gid : UInt64? = None
  let mut latest : (UInt64, UInt64, Bytes)? = None
  ignore(
    hub.cache.query_range(
      ResolvedRange::all(),
      true,
      fn(o) {
        match latest_gid {
          None => {
            latest_gid = Some(o.group_id)
            latest = Some((o.group_id, o.object_id, o.payload))
          }
          Some(gid) if o.group_id == gid =>
            // `query_range(descending=true)` visits groups newest-first and objects ascending;
            // keep overwriting within the newest group so we return its true latest object!
            latest = Some((o.group_id, o.object_id, o.payload))
          _ => ()
        }
      },
      now_ms~,
    ),
  )
  latest
}
