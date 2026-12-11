///|
/// Binary RFC 6890 SSRF IPv4/IPv6 Guard & SigV4 / XML Escaping Helpers (`archive/s3_ssrf.mbt`).

///|
fn is_loopback_host(host : String) -> Bool {
  let low = host.to_lower()
  low == "127.0.0.1" || low == "::1" || low == "localhost"
}

///|
fn parse_ipv4_4bytes(host : String) -> (Int32, Int32, Int32, Int32)? {
  let octs : Array[Int32] = []
  for seg in host.split(".") {
    if seg.length() == 0 || seg.length() > 3 {
      return None
    }
    if seg.length() > 1 && seg.code_unit_at(0).to_int() == 48 {
      return None
    }
    let mut v = 0
    for ch in seg {
      let c = ch.to_int()
      if c < 48 || c > 57 {
        return None
      }
      v = v * 10 + (c - 48)
    }
    if v > 255 {
      return None
    }
    octs.push(v)
  }
  if octs.length() == 4 {
    Some((octs[0], octs[1], octs[2], octs[3]))
  } else {
    None
  }
}

///|
fn parse_hex_u16_group(seg : StringView) -> Int32? {
  if seg.length() == 0 || seg.length() > 4 {
    return None
  }
  let mut v = 0
  for ch in seg {
    let c = ch.to_int()
    if c >= 48 && c <= 57 {
      v = (v << 4) | (c - 48)
    } else if c >= 97 && c <= 102 {
      v = (v << 4) | (c - 87)
    } else if c >= 65 && c <= 70 {
      v = (v << 4) | (c - 55)
    } else {
      return None
    }
  }
  Some(v)
}

///|
/// Parse any valid IPv6 literal (compressed `::`, uncompressed, or embedded IPv4 suffix) into 16 bytes.
fn parse_ipv6_16bytes(raw_host : String) -> FixedArray[Int32]? {
  let host = if raw_host.has_prefix("[") && raw_host.has_suffix("]") {
    raw_host[1:raw_host.length() - 1].to_owned()
  } else {
    raw_host
  }
  let mut pct = host.length()
  for i = 0; i < host.length(); i = i + 1 {
    if host.code_unit_at(i).to_int() == 37 {
      pct = i
      break
    }
  }
  let s = host[:pct].to_owned()
  if !s.contains(":") {
    return None
  }
  let mut dcolon = -1
  for i = 0; i + 1 < s.length(); i = i + 1 {
    if s.code_unit_at(i).to_int() == 58 && s.code_unit_at(i + 1).to_int() == 58 {
      if dcolon >= 0 {
        return None
      }
      dcolon = i
    }
  }
  let parse_side = fn(part : String, allow_v4 : Bool) -> Array[Int32]? {
    let out : Array[Int32] = []
    if part.is_empty() {
      return Some(out)
    }
    let toks : Array[String] = []
    for seg in part.split(":") {
      toks.push(seg.to_owned())
    }
    for i = 0; i < toks.length(); i = i + 1 {
      let tok = toks[i]
      if allow_v4 && i + 1 == toks.length() && tok.contains(".") {
        guard parse_ipv4_4bytes(tok) is Some((a, b, c, d)) else { return None }
        out.push((a << 8) | b)
        out.push((c << 8) | d)
      } else {
        guard parse_hex_u16_group(tok[:]) is Some(g) else { return None }
        out.push(g)
      }
    }
    Some(out)
  }
  let groups : Array[Int32] = []
  if dcolon >= 0 {
    let left_s = s[:dcolon].to_owned()
    let right_s = s[dcolon + 2:].to_owned()
    guard parse_side(left_s, false) is Some(left) else { return None }
    guard parse_side(right_s, true) is Some(right) else { return None }
    let missing = 8 - (left.length() + right.length())
    if missing < 1 {
      return None
    }
    for g in left {
      groups.push(g)
    }
    for _m = 0; _m < missing; _m = _m + 1 {
      groups.push(0)
    }
    for g in right {
      groups.push(g)
    }
  } else {
    guard parse_side(s, true) is Some(all) else { return None }
    if all.length() != 8 {
      return None
    }
    for g in all {
      groups.push(g)
    }
  }
  if groups.length() != 8 {
    return None
  }
  let out = FixedArray::make(16, 0)
  for i = 0; i < 8; i = i + 1 {
    out[i * 2] = (groups[i] >> 8) & 0xFF
    out[i * 2 + 1] = groups[i] & 0xFF
  }
  Some(out)
}

///|
fn is_forbidden_ipv4(a : Int32, b : Int32, c : Int32, _d : Int32) -> Bool {
  a == 0 ||
  a == 10 ||
  a == 127 ||
  (a == 100 && b >= 64 && b <= 127) ||
  (a == 169 && b == 254) ||
  (a == 172 && b >= 16 && b <= 31) ||
  (a == 192 && b == 0 && (c == 0 || c == 2)) ||
  (a == 192 && b == 168) ||
  (a == 198 && (b == 18 || b == 19)) ||
  (a == 198 && b == 51 && c == 100) ||
  (a == 203 && b == 0 && c == 113) ||
  a >= 224
}

///|
fn is_loopback_ipv6_bytes(b : FixedArray[Int32]) -> Bool {
  for i = 0; i < 15; i = i + 1 {
    if b[i] != 0 {
      return false
    }
  }
  b[15] == 1
}

///|
fn is_forbidden_ipv6_bytes(b : FixedArray[Int32]) -> Bool {
  let mut first15_zero = true
  for i = 0; i < 15; i = i + 1 {
    if b[i] != 0 {
      first15_zero = false
      break
    }
  }
  if first15_zero && (b[15] == 0 || b[15] == 1) {
    return true
  }
  let mut zero10 = true
  for i = 0; i < 10; i = i + 1 {
    if b[i] != 0 {
      zero10 = false
      break
    }
  }
  if zero10 && b[10] == 0xFF && b[11] == 0xFF {
    return is_forbidden_ipv4(b[12], b[13], b[14], b[15])
  }
  if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B {
    return true
  }
  (b[0] == 0x01 && b[1] == 0x00) ||
  (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8) ||
  (b[0] & 0xFE) == 0xFC ||
  (b[0] == 0xFE && (b[1] & 0xC0) == 0x80) ||
  (b[0] == 0xFE && (b[1] & 0xC0) == 0xC0) ||
  b[0] == 0xFF
}

///|
fn is_loopback_ip_literal(ip : String) -> Bool {
  if parse_ipv4_4bytes(ip) is Some((a, _, _, _)) {
    return a == 127
  }
  if parse_ipv6_16bytes(ip) is Some(b) {
    return is_loopback_ipv6_bytes(b)
  }
  false
}

///|
fn extract_addr_ip_only(addr_s : String) -> String {
  if addr_s.has_prefix("[") {
    for i = 1; i < addr_s.length(); i = i + 1 {
      if addr_s.code_unit_at(i).to_int() == 93 {
        return addr_s[1:i].to_owned()
      }
    }
  }
  for i = addr_s.length() - 1; i >= 0; i = i - 1 {
    if addr_s.code_unit_at(i).to_int() == 58 {
      return addr_s[:i].to_owned()
    }
  }
  addr_s
}

///|
/// Binary RFC 6890 non-public IP / internal hostname SSRF check for S3 endpoints.
pub fn is_forbidden_s3_host(host : String) -> Bool {
  let low = host.to_lower()
  if low.is_empty() ||
    low == "localhost" ||
    low.has_suffix(".localhost") ||
    low.has_suffix(".local") ||
    low.has_suffix(".internal") {
    return true
  }
  if parse_ipv4_4bytes(low) is Some((a, b, c, d)) {
    return is_forbidden_ipv4(a, b, c, d)
  }
  if low.contains(":") {
    match parse_ipv6_16bytes(low) {
      Some(bytes16) => return is_forbidden_ipv6_bytes(bytes16)
      None => return true
    }
  }
  false
}

///|
fn is_sigv4_unreserved(c : Int32) -> Bool {
  (c >= 65 && c <= 90) ||
  (c >= 97 && c <= 122) ||
  (c >= 48 && c <= 57) ||
  c == 45 ||
  c == 95 ||
  c == 46 ||
  c == 126
}

///|
fn sigv4_percent_encode(s : String, keep_slash~ : Bool = false) -> String {
  let lut = b"0123456789ABCDEF"
  let raw = @utf8.encode(s[:])
  let sb = StringBuilder(capacity=raw.length() + 16)
  for i = 0; i < raw.length(); i = i + 1 {
    let b = raw[i].to_int()
    if is_sigv4_unreserved(b) || (keep_slash && b == 47) {
      sb.write_char(b.unsafe_to_char())
    } else {
      sb.write_char('%')
      sb.write_char(lut[(b >> 4) & 0xF].to_int().unsafe_to_char())
      sb.write_char(lut[b & 0xF].to_int().unsafe_to_char())
    }
  }
  sb.to_string()
}

///|
fn xml_escape_text(s : String) -> String {
  let sb = StringBuilder(capacity=s.length() + 8)
  for ch in s {
    match ch {
      '&' => sb.write_string("&amp;")
      '<' => sb.write_string("&lt;")
      '>' => sb.write_string("&gt;")
      '\r' | '\n' => ()
      _ => sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
fn has_header_ctl(s : String) -> Bool {
  for ch in s {
    let c = ch.to_int()
    if c < 0x20 || c == 0x7F {
      return true
    }
  }
  false
}
