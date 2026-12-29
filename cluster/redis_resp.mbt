///|
let max_resp_bulk_len : Int32 = 65_536

///|
let max_resp_array_len : Int32 = 20_000

///|
priv enum RespVal {
  OkScalar
  ErrMsg(String)
  Bulk(Bytes?)
  Arr(Array[RespVal])
}

///|
fn parse_decimal_int64(s : StringView) -> Int64 raise ClusterError {
  if s.length() == 0 {
    raise WireMalformed("empty RESP integer")
  }
  let mut neg = false
  let mut idx = 0
  let mut digits = 0
  let mut acc = 0L
  for ch in s {
    let c = ch.to_int()
    if idx == 0 && c == 45 {
      neg = true
      idx += 1
      continue
    }
    if c < 48 || c > 57 {
      raise WireMalformed("non-digit in RESP integer")
    }
    let d = (c - 48).to_int64()
    if acc > (9_223_372_036_854_775_807L - d) / 10L {
      raise WireMalformed("RESP integer overflow")
    }
    acc = acc * 10L + d
    digits += 1
    idx += 1
  }
  if digits == 0 {
    raise WireMalformed("lone minus sign in RESP integer")
  }
  if neg {
    -acc
  } else {
    acc
  }
}

///|
fn encode_resp_command(args : ArrayView[Bytes]) -> Bytes {
  let buf = Buffer(capacity=128)
  buf.write_byte(b'*')
  buf.write_string_utf8(args.length().to_string()[:])
  buf.write_bytesview(b"\r\n"[:])
  for i = 0; i < args.length(); i = i + 1 {
    let a = args[i]
    buf.write_byte(b'$')
    buf.write_string_utf8(a.length().to_string()[:])
    buf.write_bytesview(b"\r\n"[:])
    buf.write_bytesview(a[:])
    buf.write_bytesview(b"\r\n"[:])
  }
  buf.to_bytes()
}

///|
/// The directory serializes commands and reads a single reply at a time.
/// Keep the read-ahead buffer across nested RESP values and stop growing
/// header storage at the byte limit, even if the peer never finishes a line.
priv struct RespReader {
  source : &@io.Reader
  mut pending : BytesView
}

///|
async fn RespReader::refill(self : RespReader) -> Unit {
  if self.pending.is_empty() {
    let data = self.source.read_some(max_len=4096) catch {
      _ => raise IoFailure("socket error reading RESP line")
    }
    guard data is Some(block) else {
      raise IoFailure("unexpected EOF reading RESP line")
    }
    self.pending = block[:]
  }
}

///|
async fn RespReader::read_line(self : RespReader) -> String {
  let out = Buffer(capacity=32)
  for ;; {
    self.refill()
    let part = self.pending
    let mut n = 0
    while n < part.length() && part[n] != b'\r' {
      if part[n] == b'\n' {
        raise WireMalformed("missing CR in RESP line")
      }
      n += 1
    }
    if n > max_resp_bulk_len - out.length() {
      raise CapacityExceeded("RESP header line exceeds 64 KiB cap")
    }
    out.write_bytesview(part[:n])
    if n < part.length() {
      self.pending = part[n + 1:]
      self.refill()
      guard self.pending[0] == b'\n' else {
        raise WireMalformed("missing LF in RESP line")
      }
      self.pending = self.pending[1:]
      guard out.length() > 0 else { raise IoFailure("empty RESP line") }
      return decode_utf8_strict(out.to_bytes()[:])
    }
    self.pending = part[n:]
  }
}

///|
async fn RespReader::read_payload(self : RespReader, len : Int32) -> Bytes {
  let part = self.pending
  if part.length() >= len {
    self.pending = part[len:]
    return part[:len].to_owned()
  }
  self.pending = b""[:]
  let rest = self.source.read_exactly(len - part.length()) catch {
    _ => raise WireMalformed("truncated RESP bulk payload")
  }
  part.to_owned() + rest
}

///|
async fn read_resp_val_reader(stream : &@io.Reader) -> RespVal {
  let input : RespReader = { source: stream, pending: b""[:], }
  input.read_value(0)
}

///|
async fn RespReader::read_value(self : RespReader, depth : Int32) -> RespVal {
  if depth > 4 {
    raise WireMalformed("RESP nesting depth exceeded")
  }
  let line = self.read_line()
  let tag = line[0].to_int()
  let rest = line[1:]
  match tag {
    43 => OkScalar // '+'
    45 => ErrMsg(rest.to_owned()) // '-'
    58 => {
      // ':'
      ignore(parse_decimal_int64(rest))
      OkScalar
    }
    36 => {
      // '$'
      let n64 = parse_decimal_int64(rest)
      if n64 < 0L {
        return Bulk(None)
      }
      if n64 > max_resp_bulk_len.to_int64() {
        raise CapacityExceeded("RESP bulk string exceeds 64 KiB cap")
      }
      let n = n64.to_int()
      let raw = self.read_payload(n + 2)
      if raw[n] != b'\r' || raw[n + 1] != b'\n' {
        raise WireMalformed("malformed RESP bulk CRLF")
      }
      Bulk(Some(raw[0:n].to_owned()))
    }
    42 => {
      // '*'
      let cnt64 = parse_decimal_int64(rest)
      if cnt64 < 0L {
        return Arr([])
      }
      if cnt64 > max_resp_array_len.to_int64() {
        raise CapacityExceeded("RESP array length exceeds safety cap")
      }
      let cnt = cnt64.to_int()
      let items : Array[RespVal] = Array(capacity=cnt)
      for i = 0; i < cnt; i = i + 1 {
        items.push(self.read_value(depth + 1))
      }
      Arr(items)
    }
    _ => raise WireMalformed("unknown RESP type byte")
  }
}
