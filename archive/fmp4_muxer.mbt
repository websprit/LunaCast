///|
/// Pure MoonBit ISO BMFF / CMAF Segmented fMP4 Muxer (`archive/fmp4_muxer.mbt`):
/// - Emits browser MSE / VLC / `ffplay` compatible CMAF initialization segments (`ftyp + moov`)
///   for H.264 (`avc1` + `avcC`) and Opus (`Opus` + `dOps`) tracks
/// - Streams per-GOP media segments (`moof + mdat`) and releases buffered GOP samples immediately
///   after flush so 4h+ live recordings maintain O(1) memory footprint!

///|
#derive(Eq, Debug)
pub(all) enum CmafCodec {
  H264(sps~ : Bytes, pps~ : Bytes, width~ : Int32, height~ : Int32)
  Opus(sample_rate~ : Int32, channels~ : Int32)
}

///|
#derive(Eq, Debug)
pub(all) struct CmafSample {
  duration : UInt32
  is_keyframe : Bool
  /// For H.264, already length-prefixed AVCC sample bytes; for Opus, raw Opus packet bytes.
  data : Bytes
}

///|
fn write_bmff_box(out : Buffer, fourcc : Bytes, body : BytesView) -> Unit {
  put_u32_be(out, 8 + body.length())
  out.write_bytesview(fourcc[0:4])
  out.write_bytesview(body)
}

///|
fn write_bmff_fullbox(
  out : Buffer,
  fourcc : Bytes,
  version : Byte,
  flags : Int32,
  body : BytesView,
) -> Unit {
  put_u32_be(out, 12 + body.length())
  out.write_bytesview(fourcc[0:4])
  out.write_byte(version)
  out.write_byte(((flags >> 16) & 0xFF).to_byte())
  out.write_byte(((flags >> 8) & 0xFF).to_byte())
  out.write_byte((flags & 0xFF).to_byte())
  out.write_bytesview(body)
}

///|
/// Split an Annex-B byte stream into individual raw NALUs (without start codes).
pub fn split_annexb_nalus(raw : BytesView) -> Array[Bytes] {
  let out : Array[Bytes] = []
  let n = raw.length()
  let starts : Array[(Int32, Int32)] = []
  let mut i = 0
  while i + 2 < n {
    if raw[i] == b'\x00' && raw[i + 1] == b'\x00' {
      if raw[i + 2] == b'\x01' {
        starts.push((i, 3))
        i += 3
        continue
      } else if i + 3 < n && raw[i + 2] == b'\x00' && raw[i + 3] == b'\x01' {
        starts.push((i, 4))
        i += 4
        continue
      }
    }
    i += 1
  }
  if starts.is_empty() {
    if n > 0 {
      out.push(raw.to_owned())
    }
    return out
  }
  for k = 0; k < starts.length(); k = k + 1 {
    let (pos, sc_len) = starts[k]
    let nal_start = pos + sc_len
    let nal_end = if k + 1 < starts.length() { starts[k + 1].0 } else { n }
    if nal_end > nal_start {
      out.push(raw[nal_start:nal_end].to_owned())
    }
  }
  out
}

///|
/// Extract the first H.264 SPS (`nal_type == 7`) and PPS (`nal_type == 8`) from an Annex-B access unit.
pub fn extract_h264_sps_pps(annexb : BytesView) -> (Bytes, Bytes)? {
  let mut sps : Bytes? = None
  let mut pps : Bytes? = None
  for nal in split_annexb_nalus(annexb) {
    if nal.length() == 0 {
      continue
    }
    let ntype = nal[0].to_int() & 0x1F
    if ntype == 7 && sps is None {
      sps = Some(nal)
    } else if ntype == 8 && pps is None {
      pps = Some(nal)
    }
  }
  match (sps, pps) {
    (Some(s), Some(p)) => Some((s, p))
    _ => None
  }
}

///|
/// Convert an H.264 Annex-B access unit into a 4-byte length-prefixed AVCC fMP4 sample
/// (dropping AUD/SPS/PPS parameter sets carried in `avcC` when `strip_param_sets == true`).
pub fn annexb_to_avcc_sample(
  annexb : BytesView,
  strip_param_sets~ : Bool = false,
) -> Bytes {
  let nalus = split_annexb_nalus(annexb)
  let buf = Buffer(capacity=annexb.length() + 16)
  for nal in nalus {
    if nal.length() == 0 {
      continue
    }
    let ntype = nal[0].to_int() & 0x1F
    if strip_param_sets && (ntype == 7 || ntype == 8 || ntype == 9) {
      continue
    }
    put_u32_be(buf, nal.length())
    buf.write_bytesview(nal[:])
  }
  buf.to_bytes()
}

///|
fn build_avcc_box(sps : BytesView, pps : BytesView) -> Bytes {
  let sps_len = if sps.length() > 65_535 { 65_535 } else { sps.length() }
  let pps_len = if pps.length() > 65_535 { 65_535 } else { pps.length() }
  let profile = if sps_len > 1 { sps[1] } else { b'\x42' }
  let compat = if sps_len > 2 { sps[2] } else { b'\xE0' }
  let level = if sps_len > 3 { sps[3] } else { b'\x1E' }
  let body = Buffer(capacity=16 + sps_len + pps_len)
  body.write_byte(b'\x01') // configurationVersion
  body.write_byte(profile)
  body.write_byte(compat)
  body.write_byte(level)
  body.write_byte(b'\xFF') // lengthSizeMinusOne = 3 (4-byte NAL length)
  body.write_byte(b'\xE1') // numOfSequenceParameterSets = 1
  put_u16_be(body, sps_len)
  body.write_bytesview(sps[0:sps_len])
  body.write_byte(b'\x01') // numOfPictureParameterSets = 1
  put_u16_be(body, pps_len)
  body.write_bytesview(pps[0:pps_len])
  let out = Buffer(capacity=8 + body.length())
  write_bmff_box(out, b"avcC", body.to_bytes()[:])
  out.to_bytes()
}

///|
fn build_dops_box(sample_rate : Int32, channels : Int32) -> Bytes {
  let body = Buffer(capacity=11)
  body.write_byte(b'\x00') // Version 0 (ISOBMFF Opus encapsulation)
  body.write_byte((if channels == 2 { 2 } else { 1 }).to_byte())
  put_u16_be(body, 312) // PreSkip (312 samples @ 48kHz)
  put_u32_be(body, sample_rate)
  put_u16_be(body, 0) // OutputGain
  body.write_byte(b'\x00') // ChannelMappingFamily
  let out = Buffer(capacity=19)
  write_bmff_box(out, b"dOps", body.to_bytes()[:])
  out.to_bytes()
}

///|
fn build_stsd_box(codec : CmafCodec) -> Bytes {
  let entry_buf = Buffer(capacity=160)
  match codec {
    H264(sps~, pps~, width~, height~) => {
      let avc1_body = Buffer(capacity=128)
      for _i = 0; _i < 6; _i = _i + 1 {
        avc1_body.write_byte(b'\x00')
      }
      put_u16_be(avc1_body, 1) // data_reference_index
      for _i = 0; _i < 16; _i = _i + 1 {
        avc1_body.write_byte(b'\x00')
      }
      put_u16_be(avc1_body, width)
      put_u16_be(avc1_body, height)
      put_u32_be(avc1_body, 0x0048_0000) // horizresolution 72 dpi
      put_u32_be(avc1_body, 0x0048_0000) // vertresolution 72 dpi
      put_u32_be(avc1_body, 0) // reserved
      put_u16_be(avc1_body, 1) // frame_count
      for _i = 0; _i < 32; _i = _i + 1 {
        avc1_body.write_byte(b'\x00') // compressorname
      }
      put_u16_be(avc1_body, 0x0018) // depth
      put_u16_be(avc1_body, 0xFFFF) // pre_defined = -1
      let avcc = build_avcc_box(sps[:], pps[:])
      avc1_body.write_bytesview(avcc[:])
      write_bmff_box(entry_buf, b"avc1", avc1_body.to_bytes()[:])
    }
    Opus(sample_rate~, channels~) => {
      let opus_body = Buffer(capacity=64)
      for _i = 0; _i < 6; _i = _i + 1 {
        opus_body.write_byte(b'\x00')
      }
      put_u16_be(opus_body, 1) // data_reference_index
      put_u32_be(opus_body, 0)
      put_u32_be(opus_body, 0)
      put_u16_be(opus_body, if channels == 2 { 2 } else { 1 })
      put_u16_be(opus_body, 16) // sampleSize
      put_u32_be(opus_body, 0)
      put_u32_be(opus_body, sample_rate << 16) // 16.16 fixed-point
      let dops = build_dops_box(sample_rate, channels)
      opus_body.write_bytesview(dops[:])
      write_bmff_box(entry_buf, b"Opus", opus_body.to_bytes()[:])
    }
  }
  let stsd_body = Buffer(capacity=4 + entry_buf.length())
  put_u32_be(stsd_body, 1) // entry_count = 1
  stsd_body.write_bytesview(entry_buf.to_bytes()[:])
  let out = Buffer(capacity=16 + stsd_body.length())
  write_bmff_fullbox(out, b"stsd", b'\x00', 0, stsd_body.to_bytes()[:])
  out.to_bytes()
}

///|
/// Build a CMAF / fMP4 initialization segment (`ftyp` + `moov`) for a single track (`track_id`).
pub fn build_cmaf_init_segment(
  track_id : Int32,
  timescale : Int32,
  codec : CmafCodec,
) -> Bytes {
  let out = Buffer(capacity=640)
  // 1. `ftyp` (`iso6`, `cmfc`, `mp41`, `dash`)
  let ftyp_body = Buffer(capacity=24)
  ftyp_body.write_bytesview(b"iso6"[:])
  put_u32_be(ftyp_body, 1)
  ftyp_body.write_bytesview(b"iso6cmfcmp41dash"[:])
  write_bmff_box(out, b"ftyp", ftyp_body.to_bytes()[:])

  // 2. `mvhd`
  let mvhd_body = Buffer(capacity=96)
  put_u32_be(mvhd_body, 0) // creation_time
  put_u32_be(mvhd_body, 0) // modification_time
  put_u32_be(mvhd_body, timescale)
  put_u32_be(mvhd_body, 0) // duration (fragmented)
  put_u32_be(mvhd_body, 0x0001_0000) // rate 1.0
  put_u16_be(mvhd_body, 0x0100) // volume 1.0
  put_u16_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0)
  // Unity matrix (36 bytes)
  put_u32_be(mvhd_body, 0x0001_0000)
  put_u32_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0x0001_0000)
  put_u32_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0)
  put_u32_be(mvhd_body, 0x4000_0000)
  for _i = 0; _i < 6; _i = _i + 1 {
    put_u32_be(mvhd_body, 0) // pre_defined
  }
  put_u32_be(mvhd_body, track_id + 1) // next_track_ID

  // 3. `trak` (`tkhd` + `mdia`)
  let is_video = codec is H264(..)
  let (vid_w, vid_h) = match codec {
    H264(width~, height~, ..) => (width, height)
    Opus(..) => (0, 0)
  }
  let tkhd_body = Buffer(capacity=84)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, track_id)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u16_be(tkhd_body, 0) // layer
  put_u16_be(tkhd_body, 0) // alternate_group
  put_u16_be(tkhd_body, if is_video { 0 } else { 0x0100 }) // volume
  put_u16_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0x0001_0000)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0x0001_0000)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0)
  put_u32_be(tkhd_body, 0x4000_0000)
  put_u32_be(tkhd_body, vid_w << 16)
  put_u32_be(tkhd_body, vid_h << 16)

  let mdhd_body = Buffer(capacity=20)
  put_u32_be(mdhd_body, 0)
  put_u32_be(mdhd_body, 0)
  put_u32_be(mdhd_body, timescale)
  put_u32_be(mdhd_body, 0)
  put_u16_be(mdhd_body, 0x55C4) // und
  put_u16_be(mdhd_body, 0)

  let hdlr_body = Buffer(capacity=32)
  put_u32_be(hdlr_body, 0)
  hdlr_body.write_bytesview(if is_video { b"vide"[:] } else { b"soun"[:] })
  put_u32_be(hdlr_body, 0)
  put_u32_be(hdlr_body, 0)
  put_u32_be(hdlr_body, 0)
  hdlr_body.write_bytesview(b"LunaCast\x00"[:])

  // `dinf` -> `dref` -> `url ` (self-contained)
  let url_box = Buffer(capacity=12)
  write_bmff_fullbox(url_box, b"url ", b'\x00', 1, b""[:])
  let dref_body = Buffer(capacity=16)
  put_u32_be(dref_body, 1)
  dref_body.write_bytesview(url_box.to_bytes()[:])
  let dref_box = Buffer(capacity=28)
  write_bmff_fullbox(dref_box, b"dref", b'\x00', 0, dref_body.to_bytes()[:])
  let dinf_box = Buffer(capacity=36)
  write_bmff_box(dinf_box, b"dinf", dref_box.to_bytes()[:])

  // `stbl` (`stsd` + empty `stts`, `stsc`, `stsz`, `stco`)
  let stbl_body = Buffer(capacity=256)
  stbl_body.write_bytesview(build_stsd_box(codec)[:])
  let zero4 = b"\x00\x00\x00\x00"
  write_bmff_fullbox(stbl_body, b"stts", b'\x00', 0, zero4[:])
  write_bmff_fullbox(stbl_body, b"stsc", b'\x00', 0, zero4[:])
  let stsz_body = b"\x00\x00\x00\x00\x00\x00\x00\x00"
  write_bmff_fullbox(stbl_body, b"stsz", b'\x00', 0, stsz_body[:])
  write_bmff_fullbox(stbl_body, b"stco", b'\x00', 0, zero4[:])

  let minf_body = Buffer(capacity=320)
  if is_video {
    write_bmff_fullbox(
      minf_body,
      b"vmhd",
      b'\x00',
      1,
      b"\x00\x00\x00\x00\x00\x00\x00\x00"[:],
    )
  } else {
    write_bmff_fullbox(minf_body, b"smhd", b'\x00', 0, b"\x00\x00\x00\x00"[:])
  }
  minf_body.write_bytesview(dinf_box.to_bytes()[:])
  write_bmff_box(minf_body, b"stbl", stbl_body.to_bytes()[:])

  let mdia_body = Buffer(capacity=400)
  write_bmff_fullbox(mdia_body, b"mdhd", b'\x00', 0, mdhd_body.to_bytes()[:])
  write_bmff_fullbox(mdia_body, b"hdlr", b'\x00', 0, hdlr_body.to_bytes()[:])
  write_bmff_box(mdia_body, b"minf", minf_body.to_bytes()[:])

  let trak_body = Buffer(capacity=512)
  write_bmff_fullbox(trak_body, b"tkhd", b'\x00', 3, tkhd_body.to_bytes()[:])
  write_bmff_box(trak_body, b"mdia", mdia_body.to_bytes()[:])

  // 4. `mvex` -> `trex`
  let trex_body = Buffer(capacity=20)
  put_u32_be(trex_body, track_id)
  put_u32_be(trex_body, 1) // default_sample_description_index
  put_u32_be(trex_body, 0)
  put_u32_be(trex_body, 0)
  put_u32_be(trex_body, 0)
  let mvex_body = Buffer(capacity=32)
  write_bmff_fullbox(mvex_body, b"trex", b'\x00', 0, trex_body.to_bytes()[:])

  let moov_body = Buffer(capacity=640)
  write_bmff_fullbox(moov_body, b"mvhd", b'\x00', 0, mvhd_body.to_bytes()[:])
  write_bmff_box(moov_body, b"trak", trak_body.to_bytes()[:])
  write_bmff_box(moov_body, b"mvex", mvex_body.to_bytes()[:])
  write_bmff_box(out, b"moov", moov_body.to_bytes()[:])
  out.to_bytes()
}

///|
/// Build one CMAF / fMP4 media segment (`moof` + `mdat`) for a batch of samples (one GOP).
pub fn build_cmaf_media_segment(
  sequence_number : UInt32,
  track_id : Int32,
  base_decode_time : UInt64,
  samples : Array[CmafSample],
) -> Bytes {
  let n = samples.length()
  let mut mdat_payload_len = 0
  for s in samples {
    mdat_payload_len += s.data.length()
  }

  // `mfhd`: 16 bytes
  let mfhd_body = Buffer(capacity=4)
  put_u32_be(mfhd_body, sequence_number.reinterpret_as_int())

  // `tfhd`: flags = 0x020000 (default-base-is-moof) -> 16 bytes
  let tfhd_body = Buffer(capacity=4)
  put_u32_be(tfhd_body, track_id)

  // `tfdt` v1 (64-bit baseMediaDecodeTime) -> 20 bytes
  let tfdt_body = Buffer(capacity=8)
  put_u64_be(tfdt_body, base_decode_time)

  // `trun` flags = 0x000701 (data-offset + duration + size + flags)
  // Exact byte offset from start of `moof` to start of `mdat` payload:
  //   moof header (8) + mfhd (16) + traf header (8) + tfhd (16) + tfdt (20)
  //   + trun header (12 + 4 sample_count + 4 data_offset + 12 * n) + mdat header (8)
  let trun_size = 20 + 12 * n
  let moof_size = 8 + 16 + 8 + 16 + 20 + trun_size
  let data_offset = moof_size + 8

  let trun_body = Buffer(capacity=8 + 12 * n)
  put_u32_be(trun_body, n)
  put_u32_be(trun_body, data_offset)
  for s in samples {
    put_u32_be(trun_body, s.duration.reinterpret_as_int())
    put_u32_be(trun_body, s.data.length())
    let sample_flags = if s.is_keyframe { 0x0200_0000 } else { 0x0101_0000 }
    put_u32_be(trun_body, sample_flags)
  }

  let traf_body = Buffer(capacity=36 + trun_size)
  write_bmff_fullbox(
    traf_body,
    b"tfhd",
    b'\x00',
    0x020000,
    tfhd_body.to_bytes()[:],
  )
  write_bmff_fullbox(traf_body, b"tfdt", b'\x01', 0, tfdt_body.to_bytes()[:])
  write_bmff_fullbox(
    traf_body,
    b"trun",
    b'\x00',
    0x000701,
    trun_body.to_bytes()[:],
  )

  let moof_body = Buffer(capacity=moof_size)
  write_bmff_fullbox(moof_body, b"mfhd", b'\x00', 0, mfhd_body.to_bytes()[:])
  write_bmff_box(moof_body, b"traf", traf_body.to_bytes()[:])

  let out = Buffer(capacity=moof_size + 8 + mdat_payload_len)
  write_bmff_box(out, b"moof", moof_body.to_bytes()[:])
  put_u32_be(out, 8 + mdat_payload_len)
  out.write_bytesview(b"mdat"[:])
  for s in samples {
    out.write_bytesview(s.data[:])
  }
  out.to_bytes()
}

///|
/// Per-GOP streaming CMAF muxer that flushes on each new keyframe / GOP boundary (or when the
/// hard per-segment sample cap is reached) and frees memory immediately.
pub struct CmafGopMuxer {
  priv track_id : Int32
  priv max_samples : Int32
  priv mut seq_num : UInt32
  priv mut decode_time : UInt64
  priv samples : Array[CmafSample]
  priv mut gop_start_decode_time : UInt64
}

///|
pub fn CmafGopMuxer::new(
  track_id~ : Int32 = 1,
  max_samples~ : Int32 = 600,
) -> CmafGopMuxer {
  {
    track_id,
    max_samples: if max_samples < 1 {
      1
    } else {
      max_samples
    },
    seq_num: 1U,
    decode_time: 0UL,
    samples: [],
    gop_start_decode_time: 0UL,
  }
}

///|
/// Push one sample; if `is_keyframe == true` (or buffered samples reach `max_samples`) and a
/// prior GOP is buffered, flushes and returns the completed segment while freeing memory.
pub fn CmafGopMuxer::push_sample(
  self : CmafGopMuxer,
  sample : CmafSample,
) -> Bytes? {
  let flushed : Bytes? = if !self.samples.is_empty() &&
    (sample.is_keyframe || self.samples.length() >= self.max_samples) {
    self.flush_segment()
  } else {
    None
  }
  if self.samples.is_empty() {
    self.gop_start_decode_time = self.decode_time
  }
  self.samples.push(sample)
  self.decode_time += sample.duration.to_uint64()
  flushed
}

///|
/// Flush any remaining buffered samples as a final `moof+mdat` segment and clear memory.
pub fn CmafGopMuxer::flush_segment(self : CmafGopMuxer) -> Bytes? {
  if self.samples.is_empty() {
    return None
  }
  let seg = build_cmaf_media_segment(
    self.seq_num,
    self.track_id,
    self.gop_start_decode_time,
    self.samples,
  )
  self.seq_num += 1U
  self.samples.clear()
  Some(seg)
}

///|
/// Inspect top-level ISO BMFF box `(fourcc_string, box_size)` entries for validation & testing.
pub fn parse_bmff_top_boxes(
  raw : BytesView,
) -> Array[(String, Int32)] raise ArchiveError {
  let out : Array[(String, Int32)] = []
  let mut off = 0
  while off < raw.length() {
    if raw.length() - off < 8 {
      raise ArchiveError("truncated BMFF box header")
    }
    let sz = get_u32_be(raw, off)
    if sz < 8 || off + sz > raw.length() {
      raise ArchiveError("invalid BMFF box size")
    }
    let cc = @utf8.decode(raw[off + 4:off + 8]) catch { _ => "????" }
    out.push((cc, sz))
    off += sz
  }
  out
}
