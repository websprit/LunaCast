///|
/// Accumulate only a partial frame. Never reparse bytes after a bad length
/// as a fresh header, even when the next read happens to be well formed.
priv struct Len32Reader {
  mut offset : UInt64
  mut header_bytes : Int32
  mut size : UInt32
  payload : Buffer
  mut error : String?
}

///|
fn Len32Reader::new() -> Len32Reader {
  { offset: 0UL, header_bytes: 0, size: 0U, payload: Buffer(), error: None, }
}

///|
fn Len32Reader::feed(
  self : Len32Reader,
  chunk : BytesView,
  out : Array[(Bytes, Bool)],
) -> Unit {
  guard self.error is None else { return }
  let mut i = 0
  while i < chunk.length() {
    while self.header_bytes < 4 && i < chunk.length() {
      self.size = (self.size << 8) | chunk[i].to_uint()
      self.header_bytes += 1
      i += 1
    }
    guard self.header_bytes == 4 else { return }
    guard self.size <= max_splitter_frame_bytes.reinterpret_as_uint() else {
      self.error = Some(
        "invalid len32 length at byte \{self.offset}: \{self.size} exceeds \{max_splitter_frame_bytes}",
      )
      return
    }
    let need = self.size.reinterpret_as_int() - self.payload.length()
    if chunk.length() - i < need {
      self.payload.write_bytesview(chunk[i:])
      return
    }
    let tail = chunk[i:i + need]
    if self.payload.is_empty() {
      out.push((tail.to_owned(), true))
    } else {
      self.payload.write_bytesview(tail)
      out.push((self.payload.to_bytes(), true))
      self.payload.reset()
    }
    i += need
    self.offset += 4UL + self.size.to_uint64()
    self.header_bytes = 0
    self.size = 0U
  }
}

///|
fn Len32Reader::finish(self : Len32Reader) -> Unit {
  guard self.error is None && self.header_bytes != 0 else { return }
  self.error = if self.header_bytes < 4 {
    Some(
      "truncated len32 header at byte \{self.offset}: expected 4 bytes, got \{self.header_bytes}",
    )
  } else {
    Some(
      "truncated len32 payload for frame at byte \{self.offset}: expected \{self.size} bytes, got \{self.payload.length()}",
    )
  }
}
