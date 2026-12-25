///|
/// Fixed seeds make failures reproducible on Native and Wasm-GC. Keep the
/// inputs shrinkable so QuickCheck can report a small offending value.
test "QuickCheck vi64 round trips and no proper prefix decodes" {
  @quickcheck.check(
    (x : UInt64) => {
      let buf = Buffer()
      @wire.write_varint(buf, x)
      let bytes = buf.to_bytes()
      for i in 0..<bytes.length() {
        if @wire.decode_varint(bytes[:i]) is Some(_) {
          return false
        }
      }
      bytes.length() == @wire.varint_size(x) &&
      @wire.decode_varint(bytes[:]) == Some((x, bytes.length()))
    },
    count=1024U,
    seed=0xC057_2301UL,
  )
}

///|
fn property_response(id : UInt64, metadata : Bytes) -> @wire.ControlMsg {
  SubscribeOk(track_alias=id, params=[], track_properties=[
    IntPair(@wire.prop_max_cache_duration, id),
    BytesPair(0x3C01UL, metadata),
  ])
}

///|
test "QuickCheck arbitrary control fragmentation agrees with whole messages" {
  @quickcheck.check(
    (input : (UInt64, Bytes, Bytes)) => {
      let (id, metadata, sizes) = input
      let first = property_response(id, metadata)
      let last = @wire.ControlMsg::PublishDone(
        status_code=@wire.pub_done_track_ended,
        stream_count=id,
        reason=b"done",
      )
      let header = @wire.encode_control_msg(first)
      let stream = header + @wire.encode_control_msg(last)
      guard @wire.decode_control_msg(stream[:]) ==
        Some((first, header.length())) else {
        return false
      }
      let decoded : Array[@wire.ControlMsg] = []
      let reader = @wire.ControlReader::new()
      let mut off = 0
      let mut n = 0
      while off < stream.length() {
        let size = if sizes.is_empty() {
          1
        } else {
          1 + sizes[n % sizes.length()].to_int() % 23
        }
        let end = (off + size).min(stream.length())
        reader.feed(stream[off:end], end == stream.length(), m => {
          decoded.push(m)
        })
        n += 1
        off = end
      }
      reader.buffered() == 0 && decoded == [first, last]
    },
    count=512U,
    max_size=128U,
    seed=0xC057_2302UL,
  )
}

///|
test "QuickCheck truncated messages wait for input and fail on premature FIN" {
  @quickcheck.check(
    (input : (UInt64, Bytes, UInt32)) => {
      let (id, metadata, cut) = input
      let bytes = @wire.encode_control_msg(property_response(id, metadata))
      let keep = 1 +
        (cut % (bytes.length() - 1).reinterpret_as_uint()).reinterpret_as_int()
      let partial = bytes[:keep]
      guard @wire.decode_control_msg(partial) is None else { return false }
      let reader = @wire.ControlReader::new()
      let mut delivered = 0
      reader.feed(partial, false, _ => delivered += 1)
      guard delivered == 0 && reader.buffered() == keep else { return false }
      err_code(() => reader.feed(b""[:], true, _ => delivered += 1)) ==
      @wire.err_malformed_message &&
      delivered == 0
    },
    count=512U,
    seed=0xC057_2303UL,
  )
}

///|
test "QuickCheck reserved subgroup modes and datagram flags are rejected" {
  @quickcheck.check(
    (input : (Byte, Bytes)) => {
      let (flags, tail) = input
      let h = Buffer()
      h.write_byte((flags & b'\x7F') | b'\x16')
      h.write_bytesview(tail[:])
      let raw = h.to_bytes()
      err_code(() => @wire.parse_uni_stream_header(raw[:])) ==
      @wire.err_invalid_stream_header &&
      err_code(() => @wire.parse_object_datagram(raw[:])) ==
      @wire.err_invalid_stream_header
    },
    count=512U,
    seed=0xC057_2304UL,
  )
}
