///|
/// Media encryption binds the publisher and source role, including screen
/// shares. A room or user ID containing "mic" must not affect the decision.
fn media_kind(name : String, description : @msf.MsfTrack?) -> String {
  if description is Some(t) {
    match t.get_string("role") {
      Some("screen") | Some("screenshare") => return "screen"
      Some("audio") | Some("microphone") => return "audio"
      Some("camera") => return "video"
      _ => ()
    }
  }
  let low = name.to_lower()
  if low.contains("audio") || low.contains("mic") {
    "audio"
  } else if low.contains("screen") || low.contains("share") {
    "screen"
  } else {
    "video"
  }
}

///|
fn is_cmaf_track(description : @msf.MsfTrack?) -> Bool {
  if description is Some(t) {
    match t.get_string("packaging") {
      Some("eventtimeline") | Some("mediatimeline") => return false
      _ => ()
    }
  }
  true
}

///|
priv struct TrackCmafState {
  path_prefix : String
  kind : String
  publisher : String
  description : @msf.MsfTrack?
  mut init_written : Bool
  mux : @archive.CmafGopMuxer
  mut segments : Int32
  mut decrypt_failures : Int32
  files : Array[String]
  mut pending : @archive.CmafSample?
  mut prev_us : UInt64?
  mut duration : UInt32
}

///|
fn TrackCmafState::new(
  tk : String,
  base : String,
  description : @msf.MsfTrack?,
) -> TrackCmafState {
  let (ns, name) = split_track_key(tk)
  let kind = media_kind(name, description)
  let parts = ns.split("/").to_array()
  let publisher = if parts.length() >= 3 && parts[0] == "room" {
    parts[2].to_owned()
  } else {
    "recorder"
  }
  let duration = if kind == "audio" {
    960U
  } else if description is Some(t) &&
    t.get_number("framerate") is Some(fps) &&
    fps <= 1000.0 &&
    fps >= 0.01 {
    (90_000.0 / fps + 0.5).to_int().reinterpret_as_uint()
  } else {
    3000U
  }
  {
    path_prefix: "\{base}_\{safe_filename_part(tk)}",
    publisher,
    kind,
    description,
    init_written: false,
    mux: @archive.CmafGopMuxer::new(track_id=1),
    segments: 0,
    decrypt_failures: 0,
    files: [],
    pending: None,
    prev_us: None,
    duration,
  }
}

///|
fn TrackCmafState::make_init(self : TrackCmafState, media : Bytes) -> Bytes? {
  if self.kind == "audio" {
    let channels = if self.description is Some(t) &&
      t.get_string("channelConfig") == Some("2") {
      2
    } else {
      1
    }
    return Some(
      @archive.build_cmaf_init_segment(
        1,
        48_000,
        Opus(sample_rate=48_000, channels~),
      ),
    )
  }
  guard @archive.extract_h264_sps_pps(media[:]) is Some((sps, pps)) else {
    return None
  }
  let (width, height) = if h264_dimensions(sps) is Some(size) {
    size
  } else if self.description is Some(t) &&
    t.get_number("width") is Some(w) &&
    t.get_number("height") is Some(h) &&
    w >= 1.0 &&
    h >= 1.0 &&
    w <= 65535.0 &&
    h <= 65535.0 {
    (w.to_int(), h.to_int())
  } else {
    (1280, 720)
  }
  Some(
    @archive.build_cmaf_init_segment(
      1,
      90_000,
      H264(sps~, pps~, width~, height~),
    ),
  )
}

///|
/// A sample spans its own PTS to the following PTS. Keep the most recent
/// valid duration for the last frame and absent or discontinuous timestamps.
fn TrackCmafState::sample_duration(
  self : TrackCmafState,
  next : UInt64?,
) -> UInt32 {
  if self.prev_us is Some(prev) && next is Some(now) && now > prev {
    let delta = now - prev
    let scale = if self.kind == "audio" { 48_000UL } else { 90_000UL }
    if delta <= 0xFFFF_FFFFUL * 1_000_000UL / scale {
      let ticks = (delta * scale + 500_000UL) / 1_000_000UL
      if ticks > 0UL {
        self.duration = ticks.to_uint()
      }
    }
  }
  self.prev_us = next
  self.duration
}

///|
async fn TrackCmafState::write_segment(
  self : TrackCmafState,
  bytes : Bytes,
) -> Unit {
  let path = "\{self.path_prefix}_seg\{self.segments + 1}.m4s"
  write_file_0600(path, bytes)
  self.segments += 1
  self.files.push(path)
}

///|
async fn TrackCmafState::push_pending(
  self : TrackCmafState,
  next : UInt64?,
) -> Unit {
  let duration = self.sample_duration(next)
  if self.pending is Some(sample) {
    self.pending = None
    if self.mux.push_sample({ ..sample, duration, }) is Some(bytes) {
      self.write_segment(bytes)
    }
  }
}

///|
async fn TrackCmafState::finish(self : TrackCmafState) -> Unit {
  self.push_pending(None)
  if self.mux.flush_segment() is Some(bytes) {
    self.write_segment(bytes)
  }
}

///|
async fn TrackCmafState::record(
  self : TrackCmafState,
  obj : @client.ReceivedObject,
  decryptor : @client.SFrameMediaAdapter?,
  now_ms : UInt64,
) -> Unit {
  let meta = @loc.parse_loc_properties(obj.properties[:]) catch {
    _ => @loc.LocFastMeta::empty()
  }
  let is_keyframe = if meta.has_video_marking() {
    meta.is_independent()
  } else {
    obj.object_id == 0UL
  }
  let plain = match decryptor {
    Some(sf) =>
      sf.decrypt_frame_for(
        obj.payload[:],
        self.publisher,
        self.kind,
        obj.group_id,
        obj.object_id,
        is_keyframe,
        now_ms~,
      ) catch {
        _ => {
          self.decrypt_failures += 1
          return
        }
      }
    None => obj.payload
  }
  if !self.init_written {
    guard self.make_init(plain) is Some(init) else { return }
    let path = "\{self.path_prefix}_init.mp4"
    write_file_0600(path, init)
    self.init_written = true
    self.files.push(path)
  }
  let data = if self.kind == "audio" {
    plain
  } else {
    @archive.annexb_to_avcc_sample(plain[:], strip_param_sets=true)
  }
  if data.is_empty() {
    return
  }
  self.push_pending(meta.timestamp_us())
  self.pending = Some({ duration: self.duration, is_keyframe, data, })
}
