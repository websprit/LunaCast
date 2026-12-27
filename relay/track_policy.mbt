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
  if kind != Audio &&
    effective == Some(Windowed) &&
    props.contains(@wire.lunacast_data_track) &&
    props.any(p => {
      p is IntPair(key, ms) && key == @wire.prop_max_cache_duration && ms > 0UL
    }) &&
    !is_system_lunacast_namespace(track.track_ns) &&
    !is_event_timeline_name(track.name) {
    return (Data, effective)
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

///|
/// An older agent can supply the kind only when sending its first object.
/// Apply the restriction before inserting any bytes. Already-connected hops
/// see the same hint on the object, while later hops get the track properties.
fn RelayEngine::apply_live_audio_hint(
  self : RelayEngine,
  tid : TrackId,
  hub : TrackHub,
) -> Unit {
  if hub.kind == Audio && hub.cache.mode() == Disabled {
    return
  }
  let kind = if is_system_lunacast_namespace(hub.full_name.track_ns) ||
    is_event_timeline_name(hub.full_name.name) {
    hub.kind
  } else {
    Audio
  }
  if hub.kind == kind && hub.cache.mode() == Disabled {
    return
  }
  self.configure_track_cache(tid, hub, kind, Some(Disabled), None)
  let props = hub.track_properties.filter(p => {
    p.key() != @wire.prop_max_cache_duration &&
    p.key() != @wire.lunacast_audio_track.key()
  })
  props.push(IntPair(@wire.prop_max_cache_duration, 0UL))
  props.push(@wire.lunacast_audio_track)
  hub.track_properties = props
}

///|
fn TrackHub::has_data_window(self : TrackHub) -> Bool {
  self.kind == Data &&
  self.cache.mode() == Windowed &&
  self.track_properties.contains(@wire.lunacast_data_track)
}
