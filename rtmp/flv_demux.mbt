///|
/// FLV / Enhanced RTMP Video & Audio Demuxer (`rtmp/flv_demux.mbt`):
/// - H.264 (`avcC` -> Annex-B with automatic `SPS+PPS` injection on every IDR keyframe)
/// - Enhanced RTMP H.265 (`hvcC` -> Annex-B with automatic `VPS+SPS+PPS` injection on IRAP)
/// - AAC-LC (`AudioSpecificConfig` -> LOC `AUDIO_CONFIG 0x0F` + MSF `mp4a.40.2` + raw AUs)
/// - Enhanced RTMP Opus (FourCC `"Opus"` -> raw Opus packets, MSF `opus`)
/// - Stream Key JWT extraction & namespace traversal sanitization (`../`, empty, `lunacast/`).

///|
#derive(Eq, Debug)
pub(all) struct DemuxedVideoFrame {
  codec : String
  is_keyframe : Bool
  pts_us : UInt64
  config_bytes : Bytes
  annexb_payload : Bytes
}

///|
#derive(Eq, Debug)
pub(all) struct DemuxedAudioFrame {
  codec : String
  sample_rate : Int32
  channels : Int32
  pts_us : UInt64
  audio_config : Bytes
  payload : Bytes
}

///|
/// Stateful FLV / Enhanced RTMP video demuxer converting AVCC / HVCC into Annex-B access units.
struct FlvVideoDemuxer {
  mut codec : String
  mut nal_len_size : Int32
  mut param_sets_annexb : Bytes
  mut raw_config : Bytes
}

///|
pub fn FlvVideoDemuxer::new() -> FlvVideoDemuxer {
  {
    codec: "avc1.42e01e",
    nal_len_size: 4,
    param_sets_annexb: b"",
    raw_config: b"",
  }
}

///|
pub fn FlvVideoDemuxer::codec(self : FlvVideoDemuxer) -> String {
  self.codec
}

///|
fn hex2_byte(b : Byte) -> String {
  let lut = b"0123456789abcdef"
  let v = b.to_int()
  let sb = StringBuilder(capacity=2)
  sb.write_char(lut[(v >> 4) & 0xF].to_int().unsafe_to_char())
  sb.write_char(lut[v & 0xF].to_int().unsafe_to_char())
  sb.to_string()
}

///|
fn FlvVideoDemuxer::parse_avcc_config(
  self : FlvVideoDemuxer,
  cfg : BytesView,
) -> Unit raise RtmpError {
  if cfg.length() < 7 || cfg[0] != b'\x01' {
    raise RtmpError("invalid AVCDecoderConfigurationRecord (avcC)")
  }
  let num_sps = cfg[5].to_int() & 0x1F
  let mut off = 6
  let ps = Buffer(capacity=cfg.length() + 16)
  for _i = 0; _i < num_sps; _i = _i + 1 {
    if off + 2 > cfg.length() {
      raise RtmpError("truncated SPS in avcC")
    }
    let slen = get_u16_be(cfg, off)
    off += 2
    if off + slen > cfg.length() {
      raise RtmpError("truncated SPS body in avcC")
    }
    ps.write_bytesview(b"\x00\x00\x00\x01"[:])
    ps.write_bytesview(cfg[off:off + slen])
    off += slen
  }
  if off >= cfg.length() {
    raise RtmpError("missing PPS count in avcC")
  }
  let num_pps = cfg[off].to_int()
  off += 1
  for _i = 0; _i < num_pps; _i = _i + 1 {
    if off + 2 > cfg.length() {
      raise RtmpError("truncated PPS in avcC")
    }
    let plen = get_u16_be(cfg, off)
    off += 2
    if off + plen > cfg.length() {
      raise RtmpError("truncated PPS body in avcC")
    }
    ps.write_bytesview(b"\x00\x00\x00\x01"[:])
    ps.write_bytesview(cfg[off:off + plen])
    off += plen
  }
  // The ingest loop can skip a rejected update and keep using the old decoder.
  self.codec = "avc1.\{hex2_byte(cfg[1])}\{hex2_byte(cfg[2])}\{hex2_byte(cfg[3])}"
  self.nal_len_size = (cfg[4].to_int() & 0x03) + 1
  self.raw_config = cfg.to_owned()
  self.param_sets_annexb = ps.to_bytes()
}

///|
fn FlvVideoDemuxer::parse_hvcc_config(
  self : FlvVideoDemuxer,
  cfg : BytesView,
) -> Unit raise RtmpError {
  if cfg.length() < 23 {
    raise RtmpError("invalid HEVCDecoderConfigurationRecord (hvcC)")
  }
  let num_arrays = cfg[22].to_int()
  let mut off = 23
  let ps = Buffer(capacity=cfg.length() + 24)
  for _a = 0; _a < num_arrays; _a = _a + 1 {
    if off + 3 > cfg.length() {
      raise RtmpError("truncated array header in hvcC")
    }
    let ntype = cfg[off].to_int() & 0x3F
    let num_nalus = get_u16_be(cfg, off + 1)
    off += 3
    for _n = 0; _n < num_nalus; _n = _n + 1 {
      if off + 2 > cfg.length() {
        raise RtmpError("truncated NALU length in hvcC")
      }
      let nlen = get_u16_be(cfg, off)
      off += 2
      if off + nlen > cfg.length() {
        raise RtmpError("truncated NALU body in hvcC")
      }
      // Keep VPS (32), SPS (33), PPS (34).
      if ntype == 32 || ntype == 33 || ntype == 34 {
        ps.write_bytesview(b"\x00\x00\x00\x01"[:])
        ps.write_bytesview(cfg[off:off + nlen])
      }
      off += nlen
    }
  }
  // Commit the new format only after every declared array has been read.
  self.codec = "hvc1.1.6.L120.B0"
  self.nal_len_size = (cfg[21].to_int() & 0x03) + 1
  self.raw_config = cfg.to_owned()
  self.param_sets_annexb = ps.to_bytes()
}

///|
fn FlvVideoDemuxer::convert_length_prefixed_to_annexb(
  self : FlvVideoDemuxer,
  raw : BytesView,
  is_keyframe : Bool,
) -> Bytes raise RtmpError {
  let out = Buffer(capacity=raw.length() + self.param_sets_annexb.length() + 16)
  if is_keyframe && !self.param_sets_annexb.is_empty() {
    out.write_bytesview(self.param_sets_annexb[:])
  }
  let lsz = if self.nal_len_size < 1 || self.nal_len_size > 4 {
    4
  } else {
    self.nal_len_size
  }
  let mut off = 0
  while off < raw.length() {
    if raw.length() - off < lsz {
      raise RtmpError("truncated NALU length in FLV video packet")
    }
    let mut nlen = 0
    for i = 0; i < lsz; i = i + 1 {
      nlen = (nlen << 8) | raw[off + i].to_int()
    }
    off += lsz
    if nlen < 0 || nlen > raw.length() - off {
      raise RtmpError("truncated length-prefixed NALU in FLV video packet")
    }
    if nlen > 0 {
      out.write_bytesview(b"\x00\x00\x00\x01"[:])
      out.write_bytesview(raw[off:off + nlen])
    }
    off += nlen
  }
  out.to_bytes()
}

///|
/// Demux one RTMP Video message (`msg_type_id == 0x09`) into an Annex-B `DemuxedVideoFrame?`
/// (`None` for sequence header packets, which update internal `SPS`/`PPS`/`VPS` state).
pub fn FlvVideoDemuxer::demux(
  self : FlvVideoDemuxer,
  timestamp_ms : UInt32,
  tag : BytesView,
) -> DemuxedVideoFrame? raise RtmpError {
  if tag.length() < 2 {
    return None
  }
  let b0 = tag[0].to_int()
  let is_ex = (b0 & 0x80) != 0
  if is_ex {
    // Enhanced RTMP video header: [1 | frameType(3) | packetType(4)] [fourCC(4)] ...
    if tag.length() < 5 {
      raise RtmpError("truncated Enhanced RTMP video header")
    }
    let frame_type = (b0 >> 4) & 0x07
    let pkt_type = b0 & 0x0F
    let is_kf = frame_type == 1
    let is_hevc = tag[1] == b'h' &&
      tag[2] == b'v' &&
      tag[3] == b'c' &&
      tag[4] == b'1'
    let is_avc = tag[1] == b'a' &&
      tag[2] == b'v' &&
      tag[3] == b'c' &&
      tag[4] == b'1'
    if !is_hevc && !is_avc {
      return None
    }
    if pkt_type == 0 {
      // SequenceStart
      if is_hevc {
        self.parse_hvcc_config(tag[5:])
      } else {
        self.parse_avcc_config(tag[5:])
      }
      return None
    }
    let (cts_ms, body_off) : (Int32, Int32) = if pkt_type == 1 {
      // CodedFrames carries 24-bit signed CompositionTime
      if tag.length() < 8 {
        raise RtmpError("truncated Enhanced RTMP CodedFrames")
      }
      let raw_cts = get_u24_be(tag, 5)
      let signed_cts = if (raw_cts & 0x80_0000) != 0 {
        raw_cts - 0x100_0000
      } else {
        raw_cts
      }
      (signed_cts, 8)
    } else if pkt_type == 3 {
      // CodedFramesX (CTS == 0)
      (0, 5)
    } else {
      return None
    }
    let annexb = self.convert_length_prefixed_to_annexb(tag[body_off:], is_kf)
    if annexb.is_empty() {
      return None
    }
    let pts_ms_i = timestamp_ms.to_int64() + cts_ms.to_int64()
    let pts_us = if pts_ms_i > 0L {
      (pts_ms_i * 1000L).reinterpret_as_uint64()
    } else {
      0UL
    }
    return Some({
      codec: self.codec,
      is_keyframe: is_kf,
      pts_us,
      config_bytes: if is_kf {
        self.raw_config
      } else {
        b""
      },
      annexb_payload: annexb,
    })
  }

  // Legacy FLV Video Tag (H.264 codec_id == 7)
  let frame_type = (b0 >> 4) & 0x0F
  let codec_id = b0 & 0x0F
  if codec_id != 7 || tag.length() < 5 {
    return None
  }
  let avc_pkt_type = tag[1].to_int()
  let raw_cts = get_u24_be(tag, 2)
  let signed_cts = if (raw_cts & 0x80_0000) != 0 {
    raw_cts - 0x100_0000
  } else {
    raw_cts
  }
  if avc_pkt_type == 0 {
    self.parse_avcc_config(tag[5:])
    return None
  }
  if avc_pkt_type != 1 {
    return None
  }
  let is_kf = frame_type == 1
  let annexb = self.convert_length_prefixed_to_annexb(tag[5:], is_kf)
  if annexb.is_empty() {
    return None
  }
  let pts_ms_i = timestamp_ms.to_int64() + signed_cts.to_int64()
  let pts_us = if pts_ms_i > 0L {
    (pts_ms_i * 1000L).reinterpret_as_uint64()
  } else {
    0UL
  }
  Some({
    codec: self.codec,
    is_keyframe: is_kf,
    pts_us,
    config_bytes: if is_kf {
      self.raw_config
    } else {
      b""
    },
    annexb_payload: annexb,
  })
}

///|
/// Stateful FLV / Enhanced RTMP Audio demuxer supporting AAC-LC (`mp4a.40.2`) and Opus (`opus`).
struct FlvAudioDemuxer {
  mut codec : String
  mut sample_rate : Int32
  mut channels : Int32
  mut audio_config : Bytes
}

///|
pub fn FlvAudioDemuxer::new() -> FlvAudioDemuxer {
  { codec: "mp4a.40.2", sample_rate: 48_000, channels: 2, audio_config: b"", }
}

///|
pub fn FlvAudioDemuxer::codec(self : FlvAudioDemuxer) -> String {
  self.codec
}

///|
pub fn FlvAudioDemuxer::sample_rate(self : FlvAudioDemuxer) -> Int32 {
  self.sample_rate
}

///|
pub fn FlvAudioDemuxer::channels(self : FlvAudioDemuxer) -> Int32 {
  self.channels
}

///|
pub fn FlvAudioDemuxer::audio_config(self : FlvAudioDemuxer) -> Bytes {
  self.audio_config
}

///|
fn aac_sample_rate_by_index(idx : Int32) -> Int32 {
  match idx {
    0 => 96_000
    1 => 88_200
    2 => 64_000
    3 => 48_000
    4 => 44_100
    5 => 32_000
    6 => 24_000
    7 => 22_050
    8 => 16_000
    9 => 12_000
    10 => 11_025
    11 => 8_000
    _ => 48_000
  }
}

///|
/// Demux one RTMP Audio message (`msg_type_id == 0x08`) into a `DemuxedAudioFrame?`.
pub fn FlvAudioDemuxer::demux(
  self : FlvAudioDemuxer,
  timestamp_ms : UInt32,
  tag : BytesView,
) -> DemuxedAudioFrame? raise RtmpError {
  if tag.length() < 2 {
    return None
  }
  let b0 = tag[0].to_int()
  let sound_format = (b0 >> 4) & 0x0F
  let pts_us = timestamp_ms.to_uint64() * 1000UL

  // Enhanced RTMP Audio ExHeader (`sound_format == 9`, FourCC `"Opus"` or `"mp4a"`).
  if sound_format == 9 {
    if tag.length() < 5 {
      raise RtmpError("truncated Enhanced RTMP audio header")
    }
    let pkt_type = b0 & 0x0F
    let is_opus = tag[1] == b'O' &&
      tag[2] == b'p' &&
      tag[3] == b'u' &&
      tag[4] == b's'
    let is_aac = tag[1] == b'm' &&
      tag[2] == b'p' &&
      tag[3] == b'4' &&
      tag[4] == b'a'
    if is_opus {
      self.codec = "opus"
      self.sample_rate = 48_000
      if pkt_type == 0 {
        self.audio_config = tag[5:].to_owned()
        if tag.length() >= 15 && tag[5] == b'O' && tag[6] == b'p' {
          // OpusHead byte 9 = channel count
          let ch = tag[14].to_int()
          if ch == 1 || ch == 2 {
            self.channels = ch
          }
        }
        return None
      }
      if pkt_type == 1 && tag.length() > 5 {
        return Some({
          codec: "opus",
          sample_rate: 48_000,
          channels: self.channels,
          pts_us,
          audio_config: self.audio_config,
          payload: tag[5:].to_owned(),
        })
      }
      return None
    }
    if is_aac {
      self.codec = "mp4a.40.2"
      if pkt_type == 0 {
        self.parse_aac_asc(tag[5:])
        return None
      }
      if pkt_type == 1 && tag.length() > 5 {
        return Some({
          codec: "mp4a.40.2",
          sample_rate: self.sample_rate,
          channels: self.channels,
          pts_us,
          audio_config: self.audio_config,
          payload: tag[5:].to_owned(),
        })
      }
    }
    return None
  }

  // Standard FLV AAC-LC (`sound_format == 10`)
  if sound_format == 10 {
    self.codec = "mp4a.40.2"
    let aac_type = tag[1].to_int()
    if aac_type == 0 {
      self.parse_aac_asc(tag[2:])
      return None
    }
    if aac_type == 1 && tag.length() > 2 {
      return Some({
        codec: "mp4a.40.2",
        sample_rate: self.sample_rate,
        channels: self.channels,
        pts_us,
        audio_config: self.audio_config,
        payload: tag[2:].to_owned(),
      })
    }
  }
  None
}

///|
fn FlvAudioDemuxer::parse_aac_asc(
  self : FlvAudioDemuxer,
  asc : BytesView,
) -> Unit {
  self.audio_config = asc.to_owned()
  if asc.length() >= 2 {
    let b0 = asc[0].to_int()
    let b1 = asc[1].to_int()
    let sr_idx = ((b0 & 0x07) << 1) | ((b1 >> 7) & 0x01)
    let ch = (b1 >> 3) & 0x0F
    self.sample_rate = aac_sample_rate_by_index(sr_idx)
    if ch >= 1 && ch <= 2 {
      self.channels = ch
    }
  }
}

///|
/// Sanitize RTMP `app` + `stream_key` (which may carry `?token=<jwt>` or `?jwt=<jwt>`) into
/// a safe MOQT `TrackNamespace` and optional JWT, strictly blocking `..`, `.`, empty segments,
/// control characters, and reserved `lunacast` system namespace escapes.
pub fn parse_rtmp_publish_target(
  app : String,
  raw_stream_key : String,
) -> (@wire.TrackNamespace, String?) raise RtmpError {
  let mut qpos = -1
  for i = 0; i < raw_stream_key.length(); i = i + 1 {
    if raw_stream_key.code_unit_at(i).to_int() == 63 {
      qpos = i
      break
    }
  }
  let stream_part = if qpos >= 0 {
    raw_stream_key[:qpos].to_owned()
  } else {
    raw_stream_key
  }
  let mut jwt_opt : String? = None
  if qpos >= 0 && qpos + 1 < raw_stream_key.length() {
    let query = raw_stream_key[qpos + 1:]
    for pair in query.split("&") {
      if pair.has_prefix("token=") {
        let v = pair[6:].to_owned()
        if !v.is_empty() {
          jwt_opt = Some(v)
        }
      } else if pair.has_prefix("jwt=") {
        let v = pair[4:].to_owned()
        if !v.is_empty() {
          jwt_opt = Some(v)
        }
      }
    }
  }
  let combined = if app.is_empty() {
    stream_part
  } else {
    "\{app}/\{stream_part}"
  }
  let parts : Array[Bytes] = []
  let mut first_seg = ""
  for seg_v in combined.split("/") {
    let seg = seg_v.to_owned()
    if seg.is_empty() || seg == "." || seg == ".." || seg.contains("\\") {
      raise RtmpError("illegal RTMP stream path segment '\{seg}'")
    }
    for ch in seg {
      let c = ch.to_int()
      if c <= 0x20 || c >= 0x7F {
        raise RtmpError("illegal control/non-ASCII char in RTMP stream name")
      }
    }
    if first_seg.is_empty() {
      first_seg = seg.to_lower()
    }
    parts.push(@utf8.encode(seg[:]))
  }
  if parts.is_empty() || parts.length() > @wire.max_namespace_fields {
    raise RtmpError("invalid RTMP stream namespace depth")
  }
  if first_seg == "lunacast" || first_seg == ".session" {
    raise RtmpError(
      "RTMP stream cannot publish into reserved namespace '\{first_seg}'",
    )
  }
  ({ parts, }, jwt_opt)
}
