///|
/// Exp-Golomb unsigned fields in SPS test vectors.
fn sps_ue(n : Int32) -> String {
  let bits = (n + 1).to_string(radix=2)
  "0".repeat(bits.length() - 1) + bits
}

///|
fn sps_nal(profile : Byte, fields : String) -> Bytes {
  let raw = b"\x67" + Bytes::make(1, profile) + b"\x00\x1e"
  let bits = fields + "1" + "0".repeat(7 - fields.length() % 8)
  let out = Buffer()
  out.write_bytesview(raw[:])
  let mut zeros = 0
  for i in 0..<(bits.length() / 8) {
    let mut n = 0
    for j in 0..<8 {
      n = (n << 1) | (bits.code_unit_at(i * 8 + j).to_int() - 48)
    }
    if zeros >= 2 && n <= 3 {
      out.write_byte(3)
      zeros = 0
    }
    out.write_byte(n.to_byte())
    zeros = if n == 0 { zeros + 1 } else { 0 }
  }
  out.to_bytes()
}

///|
test "separate colour planes, scaling lists and interlaced picture order produce correct crop units" {
  // Profile 244, 4:4:4 separate colour planes. The first 4x4 and
  // 8x8 lists use delta_scale=-8 to select their defaults.
  let first = "1" + sps_ue(16) + "00000"
  let lists = first + first
  let high = sps_ue(0) + sps_ue(3) + "1" + sps_ue(0) + sps_ue(0) + "01" + lists
  let cycle = sps_ue(1) +
    "0" +
    sps_ue(0) +
    sps_ue(0) +
    sps_ue(2) +
    sps_ue(2) +
    sps_ue(1)
  let geometry = sps_ue(1) + "0" + sps_ue(1) + sps_ue(1) + "011"
  let crop = "1" + sps_ue(1) + sps_ue(0) + sps_ue(1) + sps_ue(0)
  let nal = sps_nal(244, high + sps_ue(0) + cycle + geometry + crop)
  assert_eq(h264_dimensions(nal), Some((31, 62)))
  for n in 0..<(nal.length() - 1) {
    assert_eq(h264_dimensions(nal[:n].to_owned()), None)
  }
}

///|
test "SPS rejects unsupported types, huge picture order cycles and out-of-frame crops" {
  assert_eq(h264_dimensions(sps_nal(100, sps_ue(0) + sps_ue(4))), None)
  let base = sps_ue(0) + sps_ue(0)
  assert_eq(h264_dimensions(sps_nal(66, base + sps_ue(3))), None)
  let bad_cycle = sps_ue(1) + "0" + sps_ue(0) + sps_ue(0) + sps_ue(256)
  assert_eq(h264_dimensions(sps_nal(66, base + bad_cycle)), None)
  let prefix = base + sps_ue(2) + sps_ue(1) + "0"
  for (columns, rows) in [(4097, 1), (1, 4097), (4096, 1), (1, 4096)] {
    let fields = prefix + sps_ue(columns - 1) + sps_ue(rows - 1) + "110"
    assert_eq(h264_dimensions(sps_nal(66, fields)), None)
  }
  let grid = prefix + sps_ue(0) + sps_ue(0) + "11"
  assert_eq(h264_dimensions(sps_nal(66, grid + "0")), Some((16, 16)))
  for (x, y) in [(16, 0), (0, 16), (8, 0), (0, 8)] {
    let crop = "1" + sps_ue(x) + sps_ue(0) + sps_ue(y) + sps_ue(0)
    assert_eq(h264_dimensions(sps_nal(66, grid + crop)), None)
  }
}
