///|
/// Each publisher can start its media clock at a different epoch. Align the
/// first timestamp to the recording's arrival clock, then use media deltas.
priv struct TrackTimelineClock {
  origin_ms : UInt64
  mut media_origin_ms : Int64?
  mut last_pts_ms : Int64
  mut group : UInt64?
}

///|
fn TrackTimelineClock::new(origin_ms : UInt64) -> TrackTimelineClock {
  { origin_ms, media_origin_ms: None, last_pts_ms: 0L, group: None, }
}

///|
fn TrackTimelineClock::observe(
  self : TrackTimelineClock,
  rec : MoqaRecord,
) -> @msf.MediaTimelineEntry? {
  if self.group is Some(last) && rec.group_id <= last {
    return None
  }
  self.group = Some(rec.group_id)
  let elapsed = if rec.arrival_ms >= self.origin_ms {
    (rec.arrival_ms - self.origin_ms).reinterpret_as_int64()
  } else {
    0L
  }
  let mut pts = elapsed
  if !rec.properties.is_empty() &&
    (Some(@loc.parse_loc_properties(rec.properties[:])) catch { _ => None })
    is Some(meta) &&
    meta.timestamp_us() is Some(us) {
    let media_ms = (us / 1000UL).reinterpret_as_int64()
    if self.media_origin_ms is None {
      self.media_origin_ms = Some(media_ms - elapsed)
    }
    pts = media_ms - self.media_origin_ms.unwrap()
  }
  self.last_pts_ms = if pts > self.last_pts_ms { pts } else { self.last_pts_ms }
  Some({
    media_pts_ms: self.last_pts_ms,
    group_id: rec.group_id,
    object_id: rec.object_id,
    wallclock_ms: rec.arrival_ms.reinterpret_as_int64(),
  })
}

///|
/// Rebuild per-track MSF timelines, including for v1 archives with a mixed
/// sidecar or a missing sidecar. Keep a common zero across all tracks.
pub fn moqa_track_timelines(
  records : Array[MoqaRecord],
) -> Map[String, @msf.MediaTimeline] {
  let result : Map[String, @msf.MediaTimeline] = Map([])
  if records.is_empty() {
    return result
  }
  let clocks : Map[String, TrackTimelineClock] = Map([])
  for rec in records {
    let clock = match clocks.get(rec.track_key) {
      Some(c) => c
      None => {
        let c = TrackTimelineClock::new(records[0].arrival_ms)
        clocks[rec.track_key] = c
        result[rec.track_key] = @msf.Explicit([])
        c
      }
    }
    if clock.observe(rec) is Some(e) &&
      result[rec.track_key] is @msf.Explicit(entries) {
      entries.push(e)
    }
  }
  result
}
