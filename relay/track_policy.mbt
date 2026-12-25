///|
/// Apply the same restrictions to local PUBLISH and upstream SUBSCRIBE_OK,
/// including cascade hops. A zero duration explicitly disables cached replay.
/// Absence of the property leaves the configured caching policy in force.
fn publication_policy(
  track : @wire.FullTrackName,
  kind : TrackKind,
  mode : CacheMode?,
  props : Array[@wire.KeyValuePair],
) -> (TrackKind, CacheMode?) {
  let mut effective = mode
  for p in props {
    if p == @wire.lunacast_audio_track &&
      !is_system_lunacast_namespace(track.track_ns) &&
      !is_event_timeline_name(track.name) {
      return (Audio, Some(Disabled))
    }
    if p is IntPair(k, duration) && k == @wire.prop_max_cache_duration {
      if duration == 0UL {
        effective = Some(Disabled)
      } else if effective is None {
        effective = Some(Windowed)
      }
    }
  }
  (kind, effective)
}

///|
fn RelayEngine::configure_track_cache(
  self : RelayEngine,
  tid : TrackId,
  hub : TrackHub,
  kind : TrackKind,
  cache_mode : CacheMode?,
  cache_cap_bytes : Int32?,
) -> Unit {
  let (mode, cap) = self.default_cache_spec(kind, cache_mode, cache_cap_bytes)
  let actual_cap = if mode == Disabled || cap <= 0 {
    0L
  } else {
    cap.to_int64()
  }
  if hub.kind != kind ||
    hub.cache.mode() != mode ||
    hub.cache.cap_bytes != actual_cap {
    hub.cache.clear_and_unregister()
    hub.cache = TrackCache::new(
      tid,
      mode,
      cap,
      self.config.max_objects_per_group,
      self.budget,
    )
  }
  hub.kind = kind
}
