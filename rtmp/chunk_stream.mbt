///|
/// Pure MoonBit RTMP 1.0 Handshake & Chunk Stream Demuxer/Muxer (`rtmp/chunk_stream.mbt`):
/// - Enforces hard DoS caps: `SetChunkSize <= 64 KiB`, incomplete message buffer `<= 2 MiB`,
///   and active chunk streams `<= 64`.

///|
pub let rtmp_version : Byte = b'\x03'

///|
pub let rtmp_handshake_packet_len : Int32 = 1_536

///|
pub let max_rtmp_chunk_size : Int32 = 65_536

///|
pub let max_rtmp_incomplete_bytes : Int32 = 2_097_152

///|
let max_rtmp_csids : Int32 = 64

///|
pub let rtmp_msg_set_chunk_size : Byte = b'\x01'

///|
pub let rtmp_msg_abort : Byte = b'\x02'

///|
pub let rtmp_msg_ack : Byte = b'\x03'

///|
pub let rtmp_msg_user_control : Byte = b'\x04'

///|
pub let rtmp_msg_window_ack_size : Byte = b'\x05'

///|
pub let rtmp_msg_set_peer_bandwidth : Byte = b'\x06'

///|
pub let rtmp_msg_audio : Byte = b'\x08'

///|
pub let rtmp_msg_video : Byte = b'\x09'

///|
pub let rtmp_msg_data_amf0 : Byte = b'\x12'

///|
pub let rtmp_msg_command_amf0 : Byte = b'\x14'

///|
/// Build standard RTMP 1.0 server handshake response `S0 (1B) + S1 (1536B) + S2 (1536B)`
/// echoing client `c1` (must be 1536 bytes).
pub fn build_rtmp_s0_s1_s2(c1 : BytesView) -> Bytes raise RtmpError {
  if c1.length() != rtmp_handshake_packet_len {
    raise RtmpError("RTMP C1 must be 1536 bytes")
  }
  let buf = Buffer(capacity=1 + 1536 + 1536)
  buf.write_byte(rtmp_version) // S0
  // S1: time(4)=0, zero(4)=0, deterministic pattern(1528)
  for _i = 0; _i < 8; _i = _i + 1 {
    buf.write_byte(b'\x00')
  }
  for i = 0; i < 1528; i = i + 1 {
    buf.write_byte(((i * 31 + 17) & 0xFF).to_byte())
  }
  // S2: echo C1
  buf.write_bytesview(c1)
  buf.to_bytes()
}

///|
/// Build a valid RTMP 1.0 client `C0 + C1` (`1 + 1536 = 1537` bytes).
pub fn build_rtmp_c0_c1() -> Bytes {
  let buf = Buffer(capacity=1537)
  buf.write_byte(rtmp_version)
  for _i = 0; _i < 8; _i = _i + 1 {
    buf.write_byte(b'\x00')
  }
  for i = 0; i < 1528; i = i + 1 {
    buf.write_byte(((i * 13 + 7) & 0xFF).to_byte())
  }
  buf.to_bytes()
}

///|
#derive(Eq, Debug)
pub(all) struct RtmpMessage {
  csid : Int32
  msg_type_id : Byte
  timestamp : UInt32
  msg_stream_id : Int32
  payload : Bytes
}

///|
priv struct ChunkStreamState {
  mut timestamp : UInt32
  mut ts_delta : UInt32
  mut msg_len : Int32
  mut msg_type_id : Byte
  mut msg_stream_id : Int32
  mut has_ext_ts : Bool
  buf : Buffer
  mut initialized : Bool
}

///|
/// Incremental RTMP Chunk Stream demuxer with strict DoS bounds.
struct RtmpChunkReader {
  mut chunk_size : Int32
  streams : Map[Int32, ChunkStreamState]
  mut pending_bytes : Bytes
  mut total_buffered : Int32
}

///|
pub fn RtmpChunkReader::new() -> RtmpChunkReader {
  { chunk_size: 128, streams: Map([]), pending_bytes: b"", total_buffered: 0, }
}

///|
pub fn RtmpChunkReader::chunk_size(self : RtmpChunkReader) -> Int32 {
  self.chunk_size
}

///|
/// Feed raw TCP bytes after RTMP handshake; invokes `on_msg` for every reassembled `RtmpMessage`.
pub fn RtmpChunkReader::feed(
  self : RtmpChunkReader,
  data : BytesView,
  on_msg : (RtmpMessage) -> Unit,
) -> Unit raise RtmpError {
  if data.length() == 0 {
    return
  }
  if self.pending_bytes.length() + data.length() > max_rtmp_incomplete_bytes * 2 {
    raise RtmpError("RTMP input buffer exceeds 4 MiB cap")
  }
  let combined = if self.pending_bytes.is_empty() {
    data.to_owned()
  } else {
    let b = Buffer(capacity=self.pending_bytes.length() + data.length())
    b.write_bytesview(self.pending_bytes[:])
    b.write_bytesview(data)
    b.to_bytes()
  }
  let view = combined[:]
  let mut off = 0
  while off < view.length() {
    let start_off = off
    let b0 = view[off].to_int()
    let fmt = (b0 >> 6) & 0x03
    let raw_csid = b0 & 0x3F
    off += 1
    let csid = if raw_csid == 0 {
      if off + 1 > view.length() {
        off = start_off
        break
      }
      let v = 64 + view[off].to_int()
      off += 1
      v
    } else if raw_csid == 1 {
      if off + 2 > view.length() {
        off = start_off
        break
      }
      let v = 64 + view[off].to_int() + view[off + 1].to_int() * 256
      off += 2
      v
    } else {
      raw_csid
    }

    let st = match self.streams.get(csid) {
      Some(s) => s
      None => {
        if self.streams.length() >= max_rtmp_csids {
          raise RtmpError("RTMP active chunk stream count exceeds 64")
        }
        let created : ChunkStreamState = {
          timestamp: 0U,
          ts_delta: 0U,
          msg_len: 0,
          msg_type_id: b'\x00',
          msg_stream_id: 0,
          has_ext_ts: false,
          buf: Buffer(capacity=256),
          initialized: false,
        }
        self.streams[csid] = created
        created
      }
    }

    let mut hdr_ts = 0U
    let mut hdr_len = st.msg_len
    let mut hdr_type = st.msg_type_id
    let mut hdr_sid = st.msg_stream_id
    let mut hdr_ext = false
    if fmt == 0 {
      if off + 11 > view.length() {
        off = start_off
        break
      }
      hdr_ts = get_u24_be(view, off).reinterpret_as_uint()
      hdr_len = get_u24_be(view, off + 3)
      hdr_type = view[off + 6]
      hdr_sid = get_u32_le(view, off + 7)
      off += 11
      hdr_ext = hdr_ts == 0xFF_FFFFU
    } else if fmt == 1 {
      if !st.initialized {
        raise RtmpError("RTMP Type 1 chunk before Type 0")
      }
      if off + 7 > view.length() {
        off = start_off
        break
      }
      hdr_ts = get_u24_be(view, off).reinterpret_as_uint()
      hdr_len = get_u24_be(view, off + 3)
      hdr_type = view[off + 6]
      off += 7
      hdr_ext = hdr_ts == 0xFF_FFFFU
    } else if fmt == 2 {
      if !st.initialized {
        raise RtmpError("RTMP Type 2 chunk before Type 0")
      }
      if off + 3 > view.length() {
        off = start_off
        break
      }
      hdr_ts = get_u24_be(view, off).reinterpret_as_uint()
      off += 3
      hdr_ext = hdr_ts == 0xFF_FFFFU
    } else {
      if !st.initialized {
        raise RtmpError("RTMP Type 3 chunk before Type 0")
      }
      hdr_ext = st.has_ext_ts
    }

    let mut ext_ts_val = 0U
    if hdr_ext {
      if off + 4 > view.length() {
        off = start_off
        break
      }
      ext_ts_val = get_u32_be(view, off).reinterpret_as_uint()
      off += 4
    }

    if fmt != 3 && st.buf.length() > 0 {
      raise RtmpError("RTMP non-continuation chunk received mid-message")
    }
    if hdr_len < 0 || hdr_len > max_rtmp_incomplete_bytes {
      raise RtmpError("RTMP message length exceeds 2 MiB cap")
    }
    let rem_in_msg = hdr_len - st.buf.length()
    if rem_in_msg < 0 {
      raise RtmpError("RTMP chunk overflow")
    }
    let take = if rem_in_msg < self.chunk_size {
      rem_in_msg
    } else {
      self.chunk_size
    }
    if off + take > view.length() {
      off = start_off
      break
    }

    // Commit header state once full chunk payload is available.
    if fmt == 0 {
      st.timestamp = if hdr_ext { ext_ts_val } else { hdr_ts }
      // RTMP 1.0 §5.3.1.2.4: a new type 3 message after type 0
      // inherits the absolute timestamp as its delta.
      st.ts_delta = st.timestamp
      st.msg_len = hdr_len
      st.msg_type_id = hdr_type
      st.msg_stream_id = hdr_sid
      st.has_ext_ts = hdr_ext
      st.initialized = true
    } else if fmt == 1 {
      let delta = if hdr_ext { ext_ts_val } else { hdr_ts }
      st.ts_delta = delta
      if st.buf.length() == 0 {
        st.timestamp += delta
      }
      st.msg_len = hdr_len
      st.msg_type_id = hdr_type
      st.has_ext_ts = hdr_ext
    } else if fmt == 2 {
      let delta = if hdr_ext { ext_ts_val } else { hdr_ts }
      st.ts_delta = delta
      if st.buf.length() == 0 {
        st.timestamp += delta
      }
      st.has_ext_ts = hdr_ext
    } else if st.buf.length() == 0 {
      if hdr_ext {
        st.timestamp += ext_ts_val
      } else {
        st.timestamp += st.ts_delta
      }
    }

    if self.total_buffered + take > max_rtmp_incomplete_bytes {
      raise RtmpError("RTMP total incomplete message buffer exceeds 2 MiB cap")
    }
    st.buf.write_bytesview(view[off:off + take])
    self.total_buffered += take
    off += take

    if st.buf.length() == st.msg_len {
      let payload = st.buf.to_bytes()
      self.total_buffered -= payload.length()
      st.buf.reset()
      if st.msg_type_id == rtmp_msg_set_chunk_size {
        if csid != 2 || st.msg_stream_id != 0 || payload.length() != 4 {
          raise RtmpError("invalid SetChunkSize control message")
        }
        let next_cs = get_u32_be(payload[:], 0) & 0x7FFF_FFFF
        if next_cs <= 0 || next_cs > max_rtmp_chunk_size {
          raise RtmpError(
            "RTMP SetChunkSize \{next_cs} out of bounds (1..\{max_rtmp_chunk_size})",
          )
        }
        self.chunk_size = next_cs
      } else if st.msg_type_id == rtmp_msg_abort && payload.length() == 4 {
        let abort_csid = get_u32_be(payload[:], 0)
        if self.streams.get(abort_csid) is Some(ab_st) {
          self.total_buffered -= ab_st.buf.length()
          ab_st.buf.reset()
        }
      } else {
        on_msg({
          csid,
          msg_type_id: st.msg_type_id,
          timestamp: st.timestamp,
          msg_stream_id: st.msg_stream_id,
          payload,
        })
      }
    }
  }
  self.pending_bytes = if off < view.length() {
    view[off:view.length()].to_owned()
  } else {
    b""
  }
}

///|
/// Encode one RTMP message into chunked wire bytes (`csid` in `2..63`).
pub fn encode_rtmp_chunks(
  csid : Int32,
  msg_type_id : Byte,
  timestamp : UInt32,
  msg_stream_id : Int32,
  payload : BytesView,
  chunk_size~ : Int32 = 4_096,
) -> Bytes {
  // RTMP 1.0 §5.4.1 allows positive negotiated sizes below the 128-byte default.
  let cs = if chunk_size <= 0 { 128 } else { chunk_size }
  let total = payload.length()
  let use_ext = timestamp >= 0xFF_FFFFU
  // One 11-byte message header plus a basic header and optional timestamp
  // per chunk. An empty message still emits its first header.
  let chunks = if total == 0 { 1 } else { 1 + (total - 1) / cs }
  let header_bytes = if use_ext { 5 } else { 1 }
  let buf = Buffer(capacity=11 + total + chunks * header_bytes)
  let mut off = 0
  let mut first = true
  while off < total || (total == 0 && first) {
    let take = if total - off < cs { total - off } else { cs }
    if first {
      buf.write_byte((csid & 0x3F).to_byte()) // fmt = 0
      put_u24_be(
        buf,
        if use_ext {
          0xFF_FFFF
        } else {
          timestamp.reinterpret_as_int()
        },
      )
      put_u24_be(buf, total)
      buf.write_byte(msg_type_id)
      put_u32_le(buf, msg_stream_id)
      if use_ext {
        put_u32_be(buf, timestamp.reinterpret_as_int())
      }
      first = false
    } else {
      buf.write_byte((0xC0 | (csid & 0x3F)).to_byte()) // fmt = 3
      if use_ext {
        put_u32_be(buf, timestamp.reinterpret_as_int())
      }
    }
    if take > 0 {
      buf.write_bytesview(payload[off:off + take])
      off += take
    } else {
      break
    }
  }
  buf.to_bytes()
}

///|
pub fn build_set_chunk_size(size : Int32) -> Bytes {
  let b = Buffer(capacity=4)
  put_u32_be(b, size)
  encode_rtmp_chunks(2, rtmp_msg_set_chunk_size, 0U, 0, b.to_bytes()[:])
}

///|
pub fn build_window_ack_size(size : Int32) -> Bytes {
  let b = Buffer(capacity=4)
  put_u32_be(b, size)
  encode_rtmp_chunks(2, rtmp_msg_window_ack_size, 0U, 0, b.to_bytes()[:])
}

///|
pub fn build_set_peer_bandwidth(
  size : Int32,
  limit_type~ : Byte = b'\x02',
) -> Bytes {
  let b = Buffer(capacity=5)
  put_u32_be(b, size)
  b.write_byte(limit_type)
  encode_rtmp_chunks(2, rtmp_msg_set_peer_bandwidth, 0U, 0, b.to_bytes()[:])
}

///|
pub fn build_stream_begin(stream_id : Int32) -> Bytes {
  let b = Buffer(capacity=6)
  put_u16_be(b, 0) // Event Type = StreamBegin (0)
  put_u32_be(b, stream_id)
  encode_rtmp_chunks(2, rtmp_msg_user_control, 0U, 0, b.to_bytes()[:])
}

///|
pub fn build_connect_result(
  txn_id : Double,
  chunk_size~ : Int32 = 4_096,
) -> Bytes {
  let props = Map([
    ("fmsVer", Amf0Value::Str("FMS/3,5,7,7009")),
    ("capabilities", Amf0Value::Number(31.0)),
  ])
  let info = Map([
    ("level", Amf0Value::Str("status")),
    ("code", Amf0Value::Str("NetConnection.Connect.Success")),
    ("description", Amf0Value::Str("Connection succeeded.")),
    ("objectEncoding", Amf0Value::Number(0.0)),
  ])
  let pay = encode_amf0_values([
    Str("_result"),
    Number(txn_id),
    Obj(props),
    Obj(info),
  ])
  encode_rtmp_chunks(3, rtmp_msg_command_amf0, 0U, 0, pay[:], chunk_size~)
}

///|
pub fn build_simple_result(
  txn_id : Double,
  chunk_size~ : Int32 = 4_096,
) -> Bytes {
  let pay = encode_amf0_values([Str("_result"), Number(txn_id), Null, Undefined])
  encode_rtmp_chunks(3, rtmp_msg_command_amf0, 0U, 0, pay[:], chunk_size~)
}

///|
pub fn build_create_stream_result(
  txn_id : Double,
  stream_id : Int32,
  chunk_size~ : Int32 = 4_096,
) -> Bytes {
  let pay = encode_amf0_values([
    Str("_result"),
    Number(txn_id),
    Null,
    Number(stream_id.to_double()),
  ])
  encode_rtmp_chunks(3, rtmp_msg_command_amf0, 0U, 0, pay[:], chunk_size~)
}

///|
pub fn build_on_status_publish_start(
  stream_id : Int32,
  chunk_size~ : Int32 = 4_096,
) -> Bytes {
  let info = Map([
    ("level", Amf0Value::Str("status")),
    ("code", Amf0Value::Str("NetStream.Publish.Start")),
    ("description", Amf0Value::Str("Publishing to LunaCast MOQT.")),
  ])
  let pay = encode_amf0_values([Str("onStatus"), Number(0.0), Null, Obj(info)])
  encode_rtmp_chunks(
    5,
    rtmp_msg_command_amf0,
    0U,
    stream_id,
    pay[:],
    chunk_size~,
  )
}
