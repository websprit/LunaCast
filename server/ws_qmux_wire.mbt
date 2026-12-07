///|
/// WebSocket `QMUX-v1` Wire Framing Codec (`server/ws_qmux_wire.mbt`):
/// - Multiplexes MOQT `draft-23` bidirectional request streams, unidirectional Subgroup/Fetch
///   data streams, Datagrams, and transport close frames over binary WebSocket messages.

///|
let max_ws_qmux_frame_bytes : Int32 = 524_288

///|
let ws_qmux_rx_slice_bytes : Int32 = 16_384

///|
let ws_qmux_tx_slice_bytes : Int32 = 32_768

///|
fn remove_ws_track_once(
  arr : Array[@wire.FullTrackName],
  tr : @wire.FullTrackName,
) -> Unit {
  for i = 0; i < arr.length(); i = i + 1 {
    if arr[i] == tr {
      ignore(arr.remove(i))
      break
    }
  }
}

///|
fn remove_ws_ns_once(
  arr : Array[@wire.TrackNamespace],
  pfx : @wire.TrackNamespace,
) -> Unit {
  for i = 0; i < arr.length(); i = i + 1 {
    if arr[i] == pfx {
      ignore(arr.remove(i))
      break
    }
  }
}

///|
pub let qmux_frame_stream_data : Byte = b'\x01'

///|
pub let qmux_frame_reset_stream : Byte = b'\x02'

///|
pub let qmux_frame_stop_sending : Byte = b'\x03'

///|
pub let qmux_frame_datagram : Byte = b'\x04'

///|
pub let qmux_frame_close : Byte = b'\x05'

///|
#derive(Eq, Debug)
pub(all) enum QmuxFrame {
  StreamData(stream_id~ : UInt64, fin~ : Bool, data~ : Bytes)
  ResetStream(stream_id~ : UInt64, code~ : UInt64)
  StopSending(stream_id~ : UInt64, code~ : UInt64)
  Datagram(data~ : Bytes)
  Close(code~ : UInt64, reason~ : Bytes)
}

///|
priv enum WsRxEvent {
  Frame(Bytes)
  Wake
  TooBig
  UnsupportedKind
  Closed
}

///|
priv struct WsTxItem {
  wire : Bytes
  ack_psid : UInt64
  ack_bytes : Int32
  is_ws_close : Bool
  close_code : @websocket.CloseCode
  close_reason : String
}

///|
priv struct WsTransportAdapter {
  recv_ev : async () -> WsRxEvent
  send_binary : async (BytesView) -> Bool
  send_close : async (@websocket.CloseCode, String) -> Unit
  ping : async () -> Bool
  close : () -> Unit
}

///|
async fn verify_ws_origin_allowed(
  cfg : LunaCastConfig,
  req : @http.Request,
  conn : @http.ServerConnection,
) -> Bool {
  if cfg.allowed_origins.is_empty() {
    return true
  }
  let origin_ok = match req.headers.get(@http.CaseInsensitiveString("origin")) {
    Some(orig) => {
      let mut hit = false
      for allow in cfg.allowed_origins {
        if allow == "*" || allow == orig {
          hit = true
          break
        }
      }
      hit
    }
    None => !cfg.require_origin
  }
  if !origin_ok {
    let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("content-type"), "application/json"),
    ])
    conn.send_response(403, "Forbidden", extra_headers=hdrs)
    conn.write(json_err("websocket origin not allowed"))
    conn.end_response()
    return false
  }
  true
}

///|
pub fn encode_qmux_frame(frame : QmuxFrame) -> Bytes {
  let cap = match frame {
    StreamData(data~, ..) => 12 + data.length()
    Datagram(data~) => 4 + data.length()
    Close(reason~, ..) => 12 + reason.length()
    _ => 24
  }
  let buf = Buffer(capacity=cap)
  match frame {
    StreamData(stream_id~, fin~, data~) => {
      buf.write_byte(qmux_frame_stream_data)
      @wire.write_varint(buf, stream_id)
      buf.write_byte(if fin { b'\x01' } else { b'\x00' })
      buf.write_bytesview(data[:])
    }
    ResetStream(stream_id~, code~) => {
      buf.write_byte(qmux_frame_reset_stream)
      @wire.write_varint(buf, stream_id)
      @wire.write_varint(buf, code)
    }
    StopSending(stream_id~, code~) => {
      buf.write_byte(qmux_frame_stop_sending)
      @wire.write_varint(buf, stream_id)
      @wire.write_varint(buf, code)
    }
    Datagram(data~) => {
      buf.write_byte(qmux_frame_datagram)
      buf.write_bytesview(data[:])
    }
    Close(code~, reason~) => {
      buf.write_byte(qmux_frame_close)
      @wire.write_varint(buf, code)
      buf.write_bytesview(reason[:])
    }
  }
  buf.to_bytes()
}

///|
/// Single-allocation QMUX `StreamData` encoder combining `(prefix, payload)` directly.
fn encode_qmux_stream_parts(
  stream_id : UInt64,
  fin : Bool,
  prefix : BytesView,
  payload : BytesView,
) -> Bytes {
  let buf = Buffer(capacity=12 + prefix.length() + payload.length())
  buf.write_byte(qmux_frame_stream_data)
  @wire.write_varint(buf, stream_id)
  buf.write_byte(if fin { b'\x01' } else { b'\x00' })
  if prefix.length() > 0 {
    buf.write_bytesview(prefix)
  }
  if payload.length() > 0 {
    buf.write_bytesview(payload)
  }
  buf.to_bytes()
}

///|
pub fn decode_qmux_frame(raw : BytesView) -> QmuxFrame? {
  if raw.length() == 0 {
    return None
  }
  let kind = raw.unsafe_get(0)
  let mut off = 1
  if kind == qmux_frame_stream_data {
    guard @wire.decode_varint(raw[off:]) is Some((sid, u1)) else { return None }
    off += u1
    if off >= raw.length() {
      return None
    }
    let fin = (raw.unsafe_get(off).to_int() & 1) != 0
    off += 1
    Some(StreamData(stream_id=sid, fin~, data=raw[off:].to_owned()))
  } else if kind == qmux_frame_reset_stream {
    guard @wire.decode_varint(raw[off:]) is Some((sid, u1)) else { return None }
    off += u1
    guard @wire.decode_varint(raw[off:]) is Some((code, u2)) else {
      return None
    }
    if off + u2 != raw.length() {
      return None
    }
    Some(ResetStream(stream_id=sid, code~))
  } else if kind == qmux_frame_stop_sending {
    guard @wire.decode_varint(raw[off:]) is Some((sid, u1)) else { return None }
    off += u1
    guard @wire.decode_varint(raw[off:]) is Some((code, u2)) else {
      return None
    }
    if off + u2 != raw.length() {
      return None
    }
    Some(StopSending(stream_id=sid, code~))
  } else if kind == qmux_frame_datagram {
    Some(Datagram(data=raw[off:].to_owned()))
  } else if kind == qmux_frame_close {
    guard @wire.decode_varint(raw[off:]) is Some((code, u1)) else {
      return None
    }
    off += u1
    Some(Close(code~, reason=raw[off:].to_owned()))
  } else {
    None
  }
}
