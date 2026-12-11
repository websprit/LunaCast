///|
/// Strict DoS-hardened AMF0 Codec (`rtmp/amf0.mbt`):
/// - Enforces recursion depth `<= 8`, element count `<= 256`, and string length `<= 65,535` bytes.

///|
let max_amf0_depth : Int32 = 8

///|
let max_amf0_elements : Int32 = 256

///|
#derive(Eq, Debug)
pub(all) suberror RtmpError {
  RtmpError(String)
}

///|
#derive(Eq, Debug)
pub(all) enum Amf0Value {
  Number(Double)
  Bool(Bool)
  Str(String)
  Obj(Map[String, Amf0Value])
  Null
  Undefined
  Arr(Array[Amf0Value])
}

///|
fn put_u16_be(buf : Buffer, v : Int32) -> Unit {
  buf.write_byte(((v >> 8) & 0xFF).to_byte())
  buf.write_byte((v & 0xFF).to_byte())
}

///|
fn put_u24_be(buf : Buffer, v : Int32) -> Unit {
  buf.write_byte(((v >> 16) & 0xFF).to_byte())
  buf.write_byte(((v >> 8) & 0xFF).to_byte())
  buf.write_byte((v & 0xFF).to_byte())
}

///|
fn put_u32_be(buf : Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte(((u >> 24) & 0xFFU).to_byte())
  buf.write_byte(((u >> 16) & 0xFFU).to_byte())
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte((u & 0xFFU).to_byte())
}

///|
fn put_u32_le(buf : Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte((u & 0xFFU).to_byte())
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte(((u >> 16) & 0xFFU).to_byte())
  buf.write_byte(((u >> 24) & 0xFFU).to_byte())
}

///|
fn put_f64_be(buf : Buffer, v : Double) -> Unit {
  let bits = v.reinterpret_as_uint64()
  for i = 7; i >= 0; i = i - 1 {
    buf.write_byte(((bits >> (i * 8)) & 0xFFUL).to_byte())
  }
}

///|
fn get_u16_be(b : BytesView, off : Int32) -> Int32 {
  (b[off].to_int() << 8) | b[off + 1].to_int()
}

///|
fn get_u24_be(b : BytesView, off : Int32) -> Int32 {
  (b[off].to_int() << 16) | (b[off + 1].to_int() << 8) | b[off + 2].to_int()
}

///|
fn get_u32_be(b : BytesView, off : Int32) -> Int32 {
  ((b[off].to_uint() << 24) |
  (b[off + 1].to_uint() << 16) |
  (b[off + 2].to_uint() << 8) |
  b[off + 3].to_uint()).reinterpret_as_int()
}

///|
fn get_u32_le(b : BytesView, off : Int32) -> Int32 {
  (b[off].to_uint() |
  (b[off + 1].to_uint() << 8) |
  (b[off + 2].to_uint() << 16) |
  (b[off + 3].to_uint() << 24)).reinterpret_as_int()
}

///|
fn get_f64_be(b : BytesView, off : Int32) -> Double {
  let mut bits = 0UL
  for i = 0; i < 8; i = i + 1 {
    bits = (bits << 8) | b[off + i].to_uint64()
  }
  bits.reinterpret_as_double()
}

///|
fn decode_amf0_one(
  raw : BytesView,
  off : Int32,
  depth : Int32,
) -> (Amf0Value, Int32) raise RtmpError {
  if depth > max_amf0_depth {
    raise RtmpError("AMF0 recursion depth exceeds limit (8)")
  }
  if off >= raw.length() {
    raise RtmpError("truncated AMF0 marker")
  }
  let marker = raw[off].to_int()
  let mut pos = off + 1
  match marker {
    0x00 => {
      if pos + 8 > raw.length() {
        raise RtmpError("truncated AMF0 number")
      }
      (Number(get_f64_be(raw, pos)), pos + 8)
    }
    0x01 => {
      if pos + 1 > raw.length() {
        raise RtmpError("truncated AMF0 boolean")
      }
      (Bool(raw[pos] != b'\x00'), pos + 1)
    }
    0x02 => {
      if pos + 2 > raw.length() {
        raise RtmpError("truncated AMF0 string length")
      }
      let slen = get_u16_be(raw, pos)
      pos += 2
      if pos + slen > raw.length() {
        raise RtmpError("truncated AMF0 string body")
      }
      let s = @utf8.decode(raw[pos:pos + slen]) catch {
        _ => raise RtmpError("invalid UTF-8 in AMF0 string")
      }
      (Str(s), pos + slen)
    }
    0x03 | 0x08 => {
      if marker == 0x08 {
        if pos + 4 > raw.length() {
          raise RtmpError("truncated AMF0 ECMA array count")
        }
        pos += 4
      }
      let m : Map[String, Amf0Value] = Map([])
      let mut count = 0
      while true {
        if pos + 3 <= raw.length() &&
          raw[pos] == b'\x00' &&
          raw[pos + 1] == b'\x00' &&
          raw[pos + 2] == b'\x09' {
          pos += 3
          break
        }
        if count >= max_amf0_elements {
          raise RtmpError("AMF0 object exceeds max key count")
        }
        if pos + 2 > raw.length() {
          raise RtmpError("truncated AMF0 object key length")
        }
        let klen = get_u16_be(raw, pos)
        pos += 2
        if pos + klen > raw.length() {
          raise RtmpError("truncated AMF0 object key")
        }
        let key = @utf8.decode(raw[pos:pos + klen]) catch {
          _ => raise RtmpError("invalid UTF-8 AMF0 object key")
        }
        pos += klen
        let (val, next_pos) = decode_amf0_one(raw, pos, depth + 1)
        m[key] = val
        pos = next_pos
        count += 1
      }
      (Obj(m), pos)
    }
    0x05 => (Null, pos)
    0x06 => (Undefined, pos)
    0x0A => {
      if pos + 4 > raw.length() {
        raise RtmpError("truncated AMF0 strict array length")
      }
      let n = get_u32_be(raw, pos)
      pos += 4
      if n < 0 || n > max_amf0_elements {
        raise RtmpError("AMF0 strict array exceeds limit")
      }
      let arr : Array[Amf0Value] = Array(capacity=n)
      for _i = 0; _i < n; _i = _i + 1 {
        let (v, next_pos) = decode_amf0_one(raw, pos, depth + 1)
        arr.push(v)
        pos = next_pos
      }
      (Arr(arr), pos)
    }
    0x0C => {
      if pos + 4 > raw.length() {
        raise RtmpError("truncated AMF0 long string length")
      }
      let slen = get_u32_be(raw, pos)
      pos += 4
      if slen < 0 || slen > 65_535 || pos + slen > raw.length() {
        raise RtmpError("invalid or oversized AMF0 long string")
      }
      let s = @utf8.decode(raw[pos:pos + slen]) catch {
        _ => raise RtmpError("invalid UTF-8 in AMF0 long string")
      }
      (Str(s), pos + slen)
    }
    _ => raise RtmpError("unsupported AMF0 type marker 0x\{marker}")
  }
}

///|
/// Decode a sequence of top-level AMF0 values from an RTMP command message payload.
pub fn decode_amf0_values(raw : BytesView) -> Array[Amf0Value] raise RtmpError {
  let out : Array[Amf0Value] = []
  let mut pos = 0
  while pos < raw.length() {
    if out.length() >= max_amf0_elements {
      raise RtmpError("too many top-level AMF0 values")
    }
    let (v, next_pos) = decode_amf0_one(raw, pos, 0)
    out.push(v)
    pos = next_pos
  }
  out
}

///|
/// Encode one `Amf0Value` into `buf`.
pub fn encode_amf0_value(buf : Buffer, val : Amf0Value) -> Unit {
  match val {
    Number(n) => {
      buf.write_byte(b'\x00')
      put_f64_be(buf, n)
    }
    Bool(b) => {
      buf.write_byte(b'\x01')
      buf.write_byte(if b { b'\x01' } else { b'\x00' })
    }
    Str(s) => {
      let sb = @utf8.encode(s[:])
      buf.write_byte(b'\x02')
      put_u16_be(buf, sb.length())
      buf.write_bytesview(sb[:])
    }
    Obj(m) => {
      buf.write_byte(b'\x03')
      for k, v in m {
        let kb = @utf8.encode(k[:])
        put_u16_be(buf, kb.length())
        buf.write_bytesview(kb[:])
        encode_amf0_value(buf, v)
      }
      buf.write_bytesview(b"\x00\x00\x09"[:])
    }
    Null => buf.write_byte(b'\x05')
    Undefined => buf.write_byte(b'\x06')
    Arr(items) => {
      buf.write_byte(b'\x0A')
      put_u32_be(buf, items.length())
      for item in items {
        encode_amf0_value(buf, item)
      }
    }
  }
}

///|
/// Encode an array of AMF0 command arguments into wire bytes.
pub fn encode_amf0_values(vals : Array[Amf0Value]) -> Bytes {
  let buf = Buffer(capacity=64)
  for v in vals {
    encode_amf0_value(buf, v)
  }
  buf.to_bytes()
}
