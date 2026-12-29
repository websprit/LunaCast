///|
/// Drain pending `ClientAction` items into `out_buf` as a little-endian binary TLV list.
/// Returns the action count (`-1` on invalid handle).
#export_name("lunacast_client_poll_actions")
pub fn lunacast_client_poll_actions(handle : Int32) -> Int32 {
  guard get_client(handle) is Some(cli) else { return -1 }
  let acts = cli.take_actions()
  if acts.is_empty() {
    wasm_host.out_buf = b""
    return 0
  }
  let buf = Buffer(capacity=128)
  write_u32_le(buf, acts.length())
  for act in acts {
    match act {
      OpenControlStream(data) => {
        buf.write_byte(b'\x01')
        write_u32_le(buf, data.length())
        buf.write_bytesview(data[:])
      }
      WriteStream(stream_id~, data~, fin~) => {
        buf.write_byte(b'\x02')
        write_u64_le(buf, stream_id)
        buf.write_byte(if fin { b'\x01' } else { b'\x00' })
        write_u32_le(buf, data.length())
        buf.write_bytesview(data[:])
      }
      OpenUniDataStream(data~, fin~) => {
        buf.write_byte(b'\x03')
        buf.write_byte(if fin { b'\x01' } else { b'\x00' })
        write_u32_le(buf, data.length())
        buf.write_bytesview(data[:])
      }
      ResetStream(stream_id~, code~) => {
        buf.write_byte(b'\x04')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, code)
      }
      StopSending(stream_id~, code~) => {
        buf.write_byte(b'\x05')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, code)
      }
      CloseSession(code~, reason~) => {
        let rb = utf8_encode_str(reason)
        buf.write_byte(b'\x06')
        write_u64_le(buf, code)
        write_u32_le(buf, rb.length())
        buf.write_bytesview(rb[:])
      }
    }
  }
  wasm_host.out_buf = buf.to_bytes()
  acts.length()
}

///|
/// Drain pending `ClientEvent` items into `out_buf` as a little-endian binary TLV list.
/// Returns the event count (`-1` on invalid handle).
#export_name("lunacast_client_poll_events")
pub fn lunacast_client_poll_events(handle : Int32) -> Int32 {
  guard get_client(handle) is Some(cli) else { return -1 }
  let evs = cli.take_events()
  if evs.is_empty() {
    wasm_host.out_buf = b""
    return 0
  }
  let buf = Buffer(capacity=256)
  write_u32_le(buf, evs.length())
  for ev in evs {
    match ev {
      Connected => buf.write_byte(b'\x01')
      PublishAccepted(stream_id~) => {
        buf.write_byte(b'\x02')
        write_u64_le(buf, stream_id)
      }
      SubscribeAccepted(stream_id~, track_alias~) => {
        buf.write_byte(b'\x03')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, track_alias)
      }
      RequestRejected(stream_id~, code~, reason~) => {
        buf.write_byte(b'\x04')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, code)
        write_u32_le(buf, reason.length())
        buf.write_bytesview(reason[:])
      }
      TrackEnded(stream_id~, status_code~, reason~) => {
        buf.write_byte(b'\x08')
        write_u64_le(buf, stream_id)
        write_u64_le(buf, status_code)
        write_u32_le(buf, reason.length())
        buf.write_bytesview(reason[:])
      }
      PublisherUpdateRequested(
        stream_id~,
        paused~,
        request_keyframe~,
        requested_group~,
      ) => {
        // Preserve tag 9 and its original width for untargeted updates.
        buf.write_byte(if requested_group == 0UL { b'\x09' } else { b'\x0C' })
        write_u64_le(buf, stream_id)
        let p_code : Byte = match paused {
          None => b'\xFF'
          Some(false) => b'\x00'
          Some(true) => b'\x01'
        }
        buf.write_byte(p_code)
        buf.write_byte(if request_keyframe { b'\x01' } else { b'\x00' })
        if requested_group != 0UL {
          write_u64_le(buf, requested_group)
        }
      }
      RepairRequested(stream_id~, track~, group_id~, object_id~) => {
        buf.write_byte(b'\x0D')
        write_u64_le(buf, stream_id)
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, object_id)
      }
      RepairFrame(
        stream_id~,
        track~,
        group_id~,
        object_id~,
        timestamp_us~,
        payload~,
      ) => {
        buf.write_byte(b'\x0E')
        write_u64_le(buf, stream_id)
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, object_id)
        write_u64_le(buf, timestamp_us.reinterpret_as_uint64())
        // Other publishers can deliver audio between a gap and its
        // repair. Sample only this publisher's clock without updating it.
        let key = format_track_ns_string(track.track_ns)
        let playhead = cli.playheads.get(key).unwrap_or(cli.default_playhead)
        write_u64_le(buf, playhead.clock_offset_us().reinterpret_as_uint64())
        write_u32_le(buf, payload.length())
        buf.write_bytesview(payload[:])
      }
      CatalogUpdated(tracks) => {
        let jarr : Array[@json.Json] = Array(capacity=tracks.length())
        for t in tracks {
          jarr.push(@json.Json::object(t.fields()))
        }
        let jb = utf8_encode_str(@json.Json::array(jarr).stringify())
        buf.write_byte(b'\x05')
        write_u32_le(buf, jb.length())
        buf.write_bytesview(jb[:])
      }
      EventTimelineUpdated(track~, group_id~, object_id~, records~) => {
        let jb = utf8_encode_str(@msf.encode_event_timeline(records))
        buf.write_byte(b'\x0A')
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, object_id)
        write_u32_le(buf, jb.length())
        buf.write_bytesview(jb[:])
      }
      SubgroupAborted(track~, group_id~, subgroup_id~, code~) => {
        buf.write_byte(b'\x0B')
        encode_track_name_le(buf, track)
        write_u64_le(buf, group_id)
        write_u64_le(buf, subgroup_id)
        write_u64_le(buf, code)
      }
      MediaFrame(f) => {
        buf.write_byte(b'\x06')
        encode_track_name_le(buf, f.track)
        write_u64_le(buf, f.group_id)
        write_u64_le(buf, f.subgroup_id)
        write_u64_le(buf, f.object_id)
        let mut fl = 0
        if f.is_keyframe {
          fl = fl | 1
        }
        let dbov = match f.audio_level_dbov {
          Some(d) => {
            fl = fl | 2
            d
          }
          None => b'\x00'
        }
        let (s1, s2) = match f.schedule {
          RenderAt(present_at_us~, delay_us~) =>
            (
              present_at_us.reinterpret_as_uint64(),
              delay_us.reinterpret_as_uint64(),
            )
          DropLate(late_by_us~) => {
            fl = fl | 4
            (late_by_us.reinterpret_as_uint64(), 0UL)
          }
        }
        if !f.audio_config.is_empty() {
          fl = fl | 8
        }
        buf.write_byte(fl.to_byte())
        buf.write_byte(dbov)
        write_u64_le(buf, f.timestamp_us.reinterpret_as_uint64())
        write_u64_le(buf, s1)
        write_u64_le(buf, s2)
        write_u32_le(buf, f.payload.length())
        buf.write_bytesview(f.payload[:])
        if !f.audio_config.is_empty() {
          write_u32_le(buf, f.audio_config.length())
          buf.write_bytesview(f.audio_config[:])
        }
      }
      Goaway(new_session_uri~, timeout_ms~) => {
        buf.write_byte(b'\x07')
        write_u64_le(buf, timeout_ms)
        write_u32_le(buf, new_session_uri.length())
        buf.write_bytesview(new_session_uri[:])
      }
    }
  }
  wasm_host.out_buf = buf.to_bytes()
  evs.length()
}
