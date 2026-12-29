// ---------------------------------------------------------------------------
// Varint primitives
// ---------------------------------------------------------------------------

///|
/// Write `v` using MOQT `draft-23` §8.1 `vi64` variable-length integer encoding directly into
/// `dst` at `off`, returning the updated offset with zero heap allocations.
pub fn put_varint_into(
  dst : FixedArray[Byte],
  off : Int32,
  v : UInt64,
) -> Int32 {
  if v <= 0x7FUL {
    dst[off] = v.to_byte()
    off + 1
  } else if v <= 0x3FFFUL {
    dst[off] = (0x80UL | (v >> 8)).to_byte()
    dst[off + 1] = v.to_byte()
    off + 2
  } else if v <= 0x1F_FFFFUL {
    dst[off] = (0xC0UL | (v >> 16)).to_byte()
    dst[off + 1] = (v >> 8).to_byte()
    dst[off + 2] = v.to_byte()
    off + 3
  } else if v <= 0x0FFF_FFFFUL {
    dst[off] = (0xE0UL | (v >> 24)).to_byte()
    dst[off + 1] = (v >> 16).to_byte()
    dst[off + 2] = (v >> 8).to_byte()
    dst[off + 3] = v.to_byte()
    off + 4
  } else if v <= 0x07_FFFF_FFFFUL {
    dst[off] = (0xF0UL | (v >> 32)).to_byte()
    dst[off + 1] = (v >> 24).to_byte()
    dst[off + 2] = (v >> 16).to_byte()
    dst[off + 3] = (v >> 8).to_byte()
    dst[off + 4] = v.to_byte()
    off + 5
  } else if v <= 0x03FF_FFFF_FFFFUL {
    dst[off] = (0xF8UL | (v >> 40)).to_byte()
    dst[off + 1] = (v >> 32).to_byte()
    dst[off + 2] = (v >> 24).to_byte()
    dst[off + 3] = (v >> 16).to_byte()
    dst[off + 4] = (v >> 8).to_byte()
    dst[off + 5] = v.to_byte()
    off + 6
  } else if v <= 0x01_FFFF_FFFF_FFFFUL {
    dst[off] = (0xFCUL | (v >> 48)).to_byte()
    dst[off + 1] = (v >> 40).to_byte()
    dst[off + 2] = (v >> 32).to_byte()
    dst[off + 3] = (v >> 24).to_byte()
    dst[off + 4] = (v >> 16).to_byte()
    dst[off + 5] = (v >> 8).to_byte()
    dst[off + 6] = v.to_byte()
    off + 7
  } else if v <= 0x00FF_FFFF_FFFF_FFFFUL {
    dst[off] = b'\xFE'
    dst[off + 1] = (v >> 48).to_byte()
    dst[off + 2] = (v >> 40).to_byte()
    dst[off + 3] = (v >> 32).to_byte()
    dst[off + 4] = (v >> 24).to_byte()
    dst[off + 5] = (v >> 16).to_byte()
    dst[off + 6] = (v >> 8).to_byte()
    dst[off + 7] = v.to_byte()
    off + 8
  } else {
    dst[off] = b'\xFF'
    dst[off + 1] = (v >> 56).to_byte()
    dst[off + 2] = (v >> 48).to_byte()
    dst[off + 3] = (v >> 40).to_byte()
    dst[off + 4] = (v >> 32).to_byte()
    dst[off + 5] = (v >> 24).to_byte()
    dst[off + 6] = (v >> 16).to_byte()
    dst[off + 7] = (v >> 8).to_byte()
    dst[off + 8] = v.to_byte()
    off + 9
  }
}

///|
/// Write `v` using MOQT `draft-23` §8.1 `vi64` variable-length integer encoding (1..9 bytes,
/// leading-ones unary length prefix, full 64-bit unsigned range `0..2^64-1`).
pub fn write_varint(buf : Buffer, v : UInt64) -> Unit {
  if v <= 0x7FUL {
    buf.write_byte(v.to_byte())
  } else if v <= 0x3FFFUL {
    buf.write_byte((0x80UL | (v >> 8)).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x1F_FFFFUL {
    buf.write_byte((0xC0UL | (v >> 16)).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x0FFF_FFFFUL {
    buf.write_byte((0xE0UL | (v >> 24)).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x07_FFFF_FFFFUL {
    buf.write_byte((0xF0UL | (v >> 32)).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x03FF_FFFF_FFFFUL {
    buf.write_byte((0xF8UL | (v >> 40)).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x01_FFFF_FFFF_FFFFUL {
    buf.write_byte((0xFCUL | (v >> 48)).to_byte())
    buf.write_byte((v >> 40).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x00FF_FFFF_FFFF_FFFFUL {
    buf.write_byte(b'\xFE')
    buf.write_byte((v >> 48).to_byte())
    buf.write_byte((v >> 40).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else {
    buf.write_byte(b'\xFF')
    buf.write_byte((v >> 56).to_byte())
    buf.write_byte((v >> 48).to_byte())
    buf.write_byte((v >> 40).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  }
}

///|
/// Decode one MOQT `draft-23` §8.1 `vi64` variable-length integer (including valid non-minimal
/// encodings such as `0x8000` or `0xc00000` for `0`). Returns `None` if `view` is truncated.
pub fn decode_varint(view : BytesView) -> (UInt64, Int32)? {
  let v = read_vi64(view)
  if v.size == 0 {
    None
  } else {
    Some((v.value, v.size))
  }
}

///|
/// Minimal encoded byte length of a `draft-23` §8.1 `vi64` (1..9 bytes).
pub fn varint_size(v : UInt64) -> Int32 {
  if v <= 0x7FUL {
    1
  } else if v <= 0x3FFFUL {
    2
  } else if v <= 0x1F_FFFFUL {
    3
  } else if v <= 0x0FFF_FFFFUL {
    4
  } else if v <= 0x07_FFFF_FFFFUL {
    5
  } else if v <= 0x03FF_FFFF_FFFFUL {
    6
  } else if v <= 0x01_FFFF_FFFF_FFFFUL {
    7
  } else if v <= 0x00FF_FFFF_FFFF_FFFFUL {
    8
  } else {
    9
  }
}

///|
fn write_len_bytes(buf : Buffer, b : BytesView) -> Unit {
  write_varint(buf, b.length().to_uint64())
  buf.write_bytesview(b)
}

///|
/// Bounds-checked cursor over a fully received message body. Every read failure raises
/// `WireError(trunc_code, ..)`.
priv struct Cursor {
  buf : BytesView
  mut off : Int32
  trunc_code : UInt64
}

///|
fn Cursor::new(buf : BytesView, trunc_code : UInt64) -> Cursor {
  { buf, off: 0, trunc_code, }
}

///|
fn Cursor::remaining(self : Cursor) -> Int32 {
  self.buf.length() - self.off
}

///|
fn Cursor::u64(self : Cursor) -> UInt64 raise WireError {
  let v = read_vi64(self.buf[self.off:])
  if v.size == 0 {
    raise WireError(self.trunc_code, "truncated varint")
  }
  self.off += v.size
  v.value
}

///|
fn Cursor::byte(self : Cursor) -> Byte raise WireError {
  if self.off >= self.buf.length() {
    raise WireError(self.trunc_code, "truncated uint8")
  }
  let b = self.buf.unsafe_get(self.off)
  self.off += 1
  b
}

///|
/// Read a length-prefixed field. Lengths above `max_len` raise `over_code`.
fn Cursor::len_view(
  self : Cursor,
  max_len : Int32,
  over_code : UInt64,
) -> BytesView raise WireError {
  let n = self.u64()
  if n > max_len.to_uint64() {
    raise WireError(over_code, "length-prefixed field exceeds \{max_len} bytes")
  }
  let ni = n.to_int()
  if self.remaining() < ni {
    raise WireError(self.trunc_code, "truncated length-prefixed field")
  }
  let v = self.buf[self.off:self.off + ni]
  self.off += ni
  v
}

///|
fn Cursor::finish(self : Cursor) -> Unit raise WireError {
  if self.off != self.buf.length() {
    raise WireError(err_malformed_message, "trailing bytes in control message")
  }
}
