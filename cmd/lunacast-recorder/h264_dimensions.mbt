///|
/// Read the sequence parameter set through frame_cropping_flag. All input is
/// untrusted. Reject truncated codes and oversized dimensions before arithmetic.
priv struct SpsReader {
  rbsp : Bytes
  mut bit : Int32
}

///|
fn SpsReader::read(self : SpsReader, n : Int32) -> Int32 raise {
  guard self.bit + n <= self.rbsp.length() * 8 else {
    raise Failure::Failure("truncated SPS")
  }
  let mut value = 0
  for _ in 0..<n {
    let shift = 7 - self.bit % 8
    value = (value << 1) | ((self.rbsp[self.bit / 8].to_int() >> shift) & 1)
    self.bit += 1
  }
  value
}

///|
fn SpsReader::ue(self : SpsReader) -> Int32 raise {
  let mut zeros = 0
  while self.read(1) == 0 {
    zeros += 1
    if zeros > 29 {
      raise Failure::Failure("oversized SPS Exp-Golomb code")
    }
  }
  (1 << zeros) - 1 + self.read(zeros)
}

///|
fn SpsReader::skip_scaling_list(self : SpsReader, size : Int32) -> Unit raise {
  let mut scale = 8
  for _ in 0..<size {
    let code = self.ue()
    let delta = if code % 2 == 0 { -(code / 2) } else { (code + 1) / 2 }
    scale = (scale + delta) & 255
    if scale == 0 {
      break
    }
  }
}

///|
fn SpsReader::dimensions(self : SpsReader) -> (Int32, Int32)? raise {
  let profile = self.read(8)
  ignore(self.read(16)) // constraint flags and level
  ignore(self.ue()) // seq_parameter_set_id
  let mut chroma = 1
  match profile {
    100
    | 110
    | 122
    | 244
    | 44
    | 83
    | 86
    | 118
    | 128
    | 138
    | 139
    | 134
    | 135
    | 144 => {
      let format = self.ue()
      guard format <= 3 else { return None }
      chroma = if format == 3 && self.read(1) == 1 { 0 } else { format }
      ignore(self.ue()) // bit_depth_luma_minus8
      ignore(self.ue()) // bit_depth_chroma_minus8
      ignore(self.read(1))
      if self.read(1) == 1 {
        let lists = if format == 3 { 12 } else { 8 }
        for i in 0..<lists {
          if self.read(1) == 1 {
            self.skip_scaling_list(if i < 6 { 16 } else { 64 })
          }
        }
      }
    }
    _ => ()
  }
  ignore(self.ue()) // log2_max_frame_num_minus4
  match self.ue() { // pic_order_cnt_type
    0 => ignore(self.ue())
    1 => {
      ignore(self.read(1))
      ignore(self.ue())
      ignore(self.ue())
      let count = self.ue()
      guard count <= 255 else { return None }
      for _ in 0..<count {
        ignore(self.ue())
      }
    }
    2 => ()
    _ => return None
  }
  ignore(self.ue()) // max_num_ref_frames
  ignore(self.read(1))
  let columns = self.ue() + 1
  let rows = self.ue() + 1
  guard columns <= 4096 && rows <= 4096 else { return None }
  let frame_factor = 2 - self.read(1)
  if frame_factor == 2 {
    ignore(self.read(1)) // mb_adaptive_frame_field_flag
  }
  ignore(self.read(1)) // direct_8x8_inference_flag
  let mut width = columns * 16
  let mut height = rows * 16 * frame_factor
  if self.read(1) == 1 {
    let unit_x = if chroma == 1 || chroma == 2 { 2 } else { 1 }
    let unit_y = if chroma == 1 { 2 * frame_factor } else { frame_factor }
    let x = self.ue() + self.ue()
    let y = self.ue() + self.ue()
    guard x < width && y < height else { return None }
    width -= x * unit_x
    height -= y * unit_y
  }
  guard width > 0 && height > 0 && width <= 65535 && height <= 65535 else {
    return None
  }
  Some((width, height))
}

///|
fn h264_dimensions(sps : Bytes) -> (Int32, Int32)? {
  guard sps.length() >= 5 &&
    sps.length() <= 65535 &&
    (sps[0].to_int() & 0x9f) == 7 else {
    return None
  }
  let buf = Buffer(capacity=sps.length())
  let mut zeros = 0
  // Unescape the NAL unit, dropping 00 00 03 emulation-prevention bytes.
  for i in 1..<sps.length() {
    let b = sps[i]
    if zeros >= 2 && b == b'\x03' {
      zeros = 0
      continue
    }
    buf.write_byte(b)
    zeros = if b == b'\x00' { zeros + 1 } else { 0 }
  }
  let reader : SpsReader = { rbsp: buf.to_bytes(), bit: 0, }
  reader.dimensions() catch {
    _ => None
  }
}
