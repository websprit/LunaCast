///|
/// imquic 134ccba advertises draft-23 but its control-stream GOAWAY parser
/// still expects an odd server Request ID after Timeout. A SETUP hint is
/// untrusted. It selects no privileges, and ambiguous hints select nothing.
fn is_imquic_alpha(options : Array[@wire.KeyValuePair]) -> Bool {
  let mut matched = false
  for option in options {
    if option.key() == @wire.setup_opt_moqt_implementation {
      if matched || !(option is BytesPair(_, b"imquic 0.0.3/alpha")) {
        return false
      }
      matched = true
    }
  }
  matched
}

///|
/// Keep this opt-in exception at the native transport edge. The draft-23
/// codec, per-request GOAWAYs and the shared session state stay unchanged.
fn drain_control(
  frame : Bytes,
  enabled : Bool,
  legacy_peer : Bool,
  next_id : UInt64,
) -> Bytes {
  guard enabled &&
    legacy_peer &&
    @wire.decode_varint(frame[:]) is Some((kind, n)) &&
    kind == @wire.msg_goaway &&
    @wire.decode_varint(frame[n:]) is Some((size, m)) &&
    size == (frame.length() - n - m).to_uint64() else {
    return frame
  }
  let out = Buffer(capacity=frame.length() + 10)
  @wire.write_varint(out, kind)
  @wire.write_varint(out, size + @wire.varint_size(next_id).to_uint64())
  out.write_bytesview(frame[n + m:])
  @wire.write_varint(out, next_id)
  out.to_bytes()
}
