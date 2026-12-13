// Optional diagnostics for the two synthetic video tracks in the Chrome
// benchmark. Do not log request bodies, claims, real namespaces or key IDs.

///|
let group_trace_enabled : Bool = @env.get_env_var(
    "LUNACAST_TRACE_GROUP_UPDATES",
  ) ==
  Some("1")

///|
fn benchmark_video_source(track : @wire.FullTrackName) -> Int32 {
  guard track.track_ns.parts.length() == 3 &&
    track.track_ns.parts[0] == b"room" &&
    track.track_ns.parts[1] == b"netem" &&
    is_explicit_video_track_name(track.name) else {
    return 0
  }
  match track.track_ns.parts[2] {
    b"sender1" => 1
    b"sender2" => 2
    _ => 0
  }
}

///|
fn trace_video_group(
  track : @wire.FullTrackName,
  stage : String,
  value : UInt64,
) -> Unit {
  guard group_trace_enabled else { return }
  let source = benchmark_video_source(track)
  guard source != 0 else { return }
  let at = @env.now()
  println("LUNA_GROUP \{at} \{source} \{stage} \{value}")
}

///|
fn trace_group_update(
  track : @wire.FullTrackName,
  requested_group : UInt64,
  delivered : Bool,
) -> Unit {
  if group_trace_enabled {
    trace_video_group(
      track,
      if delivered {
        "enqueue"
      } else {
        "reject"
      },
      requested_group,
    )
  }
}
