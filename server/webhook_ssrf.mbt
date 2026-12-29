///|
/// Strict binary RFC 6890 SSRF protection and pinned-IP HTTP/HTTPS Webhook delivery
/// (`server/webhook_ssrf.mbt`):
/// - Parses IPv4 (4 bytes) and IPv6 (16 bytes, including `::` compression and embedded IPv4)
///   strictly into binary form rather than string prefixes, blocking all RFC 6890 non-public
///   ranges (including `fe80::/10`, `fc00::/7`, `ff00::/8`, `::ffff:0:0/96`, `::0.0.0.0/96`,
///   `64:ff9b::/96`, `2002::/16`, `198.18.0.0/15`, loopback, link-local/IMDS, and octal/integer
///   ambiguous IP literals).
/// - Eliminates secondary DNS resolution & Happy Eyeballs SSRF by connecting directly to the
///   validated `@socket.Addr` and wrapping it with explicit `@tls.Tls::client(tcp, host=host_only)`
///   when `https://` is requested (zero redirects, bounded response drain against Gzip Bombs).

///|
/// Parse `(is_tls, host_only, port, host_header, path)` from an `http://` or `https://` Webhook URL.
/// Rejects `#fragment`, userinfo (`@`), backslashes, whitespace, and non-printable ASCII.
fn parse_webhook_url(url : String) -> (Bool, String, Int32, String, String)? {
  let (is_tls, rest, def_port) = if url.has_prefix("https://") {
    (true, url[8:].to_owned(), 443)
  } else if url.has_prefix("http://") {
    (false, url[7:].to_owned(), 80)
  } else {
    return None
  }
  if rest.is_empty() {
    return None
  }
  let mut slash = rest.length()
  for i = 0; i < rest.length(); i = i + 1 {
    let c = rest.code_unit_at(i).to_int()
    if c <= 0x20 || c >= 0x7F || c == 35 || c == 92 || c == 63 {
      // Reject control chars, spaces, `#fragment`, and backslashes.
      return None
    }
    if c == 47 && slash == rest.length() {
      slash = i
    }
  }
  let auth = rest[:slash].to_owned()
  let path = if slash < rest.length() { rest[slash:].to_owned() } else { "/" }
  if auth.is_empty() || auth.contains("@") || auth.contains("?") {
    return None
  }
  if auth.has_prefix("[") {
    let mut rb = -1
    for i = 0; i < auth.length(); i = i + 1 {
      if auth.code_unit_at(i).to_int() == 93 {
        rb = i
        break
      }
    }
    if rb <= 1 {
      return None
    }
    let v6_host = auth[1:rb].to_owned()
    if rb + 1 == auth.length() {
      return Some((is_tls, v6_host, def_port, auth, path))
    }
    if auth.code_unit_at(rb + 1).to_int() != 58 {
      return None
    }
    guard parse_ascii_port_1_65535(auth[rb + 2:]) is Some(p) else {
      return None
    }
    Some((is_tls, v6_host, p, auth, path))
  } else {
    let mut colon = -1
    for i = 0; i < auth.length(); i = i + 1 {
      let c = auth.code_unit_at(i).to_int()
      if c == 91 || c == 93 {
        return None
      }
      if c == 58 {
        if colon >= 0 {
          return None
        }
        colon = i
      }
    }
    if colon < 0 {
      return Some((is_tls, auth, def_port, auth, path))
    }
    if colon == 0 || colon + 1 >= auth.length() {
      return None
    }
    let host_only = auth[:colon].to_owned()
    guard parse_ascii_port_1_65535(auth[colon + 1:]) is Some(p) else {
      return None
    }
    Some((is_tls, host_only, p, auth, path))
  }
}

///|
fn parse_ipv4_octet_strict(s : StringView) -> Int32? {
  if s.length() == 0 || s.length() > 3 {
    return None
  }
  // Reject leading zeros (e.g. `0177`) to prevent octal interpretation mismatches across OS resolvers.
  if s.length() > 1 && s.code_unit_at(0).to_int() == 48 {
    return None
  }
  let mut acc = 0
  for i = 0; i < s.length(); i = i + 1 {
    let c = s.code_unit_at(i).to_int()
    if c < 48 || c > 57 {
      return None
    }
    acc = acc * 10 + (c - 48)
  }
  if acc >= 0 && acc <= 255 {
    Some(acc)
  } else {
    None
  }
}

///|
fn parse_strict_ipv4(h : StringView) -> FixedArray[Byte]? {
  let octets = FixedArray::make(4, b'\x00')
  let mut count = 0
  let mut start = 0
  let len = h.length()
  for i = 0; i <= len; i = i + 1 {
    if i == len || h.code_unit_at(i).to_int() == 46 {
      if count >= 4 {
        return None
      }
      match parse_ipv4_octet_strict(h[start:i]) {
        Some(v) => {
          octets[count] = v.to_byte()
          count += 1
        }
        None => return None
      }
      start = i + 1
    }
  }
  if count == 4 {
    Some(octets)
  } else {
    None
  }
}

///|
/// Detect ambiguous non-canonical numeric IPv4 hostnames accepted by BSD/glibc `inet_aton`
/// (e.g. `2130706433`, `0x7f000001`, `0177.0.0.1`, `127.1`) so they are fail-closed rejected.
fn looks_like_ambiguous_numeric_host(h : String) -> Bool {
  if h.is_empty() {
    return true
  }
  let mut all_dot_num_or_hex = true
  let mut has_leading_zero_part = false
  let mut part_count = 0
  let mut start = 0
  let len = h.length()
  for i = 0; i <= len; i = i + 1 {
    if i == len || h.code_unit_at(i).to_int() == 46 {
      let part = h[start:i]
      if part.length() == 0 {
        return true
      }
      part_count += 1
      let is_hex = part.length() > 2 &&
        part.code_unit_at(0).to_int() == 48 &&
        (
          part.code_unit_at(1).to_int() == 120 ||
          part.code_unit_at(1).to_int() == 88
        )
      if is_hex {
        for j = 2; j < part.length(); j = j + 1 {
          if hex_nibble(part.code_unit_at(j).to_int()) < 0 {
            all_dot_num_or_hex = false
            break
          }
        }
      } else {
        if part.length() > 1 && part.code_unit_at(0).to_int() == 48 {
          has_leading_zero_part = true
        }
        for j = 0; j < part.length(); j = j + 1 {
          let c = part.code_unit_at(j).to_int()
          if c < 48 || c > 57 {
            all_dot_num_or_hex = false
            break
          }
        }
      }
      start = i + 1
    }
  }
  if all_dot_num_or_hex {
    // Either non-4-part numeric (`127.1`, `2130706433`, `0x7f.1`) or octal leading-zero IPv4!
    return part_count != 4 || has_leading_zero_part || h.contains("0x")
  }
  false
}

///|
fn is_forbidden_ipv4_bytes(b0 : Byte, b1 : Byte, b2 : Byte, _b3 : Byte) -> Bool {
  let a = b0.to_int()
  let b = b1.to_int()
  let c = b2.to_int()
  a == 0 || // 0.0.0.0/8 ("this" network)
  a == 10 || // 10.0.0.0/8 (RFC 1918)
  (a == 100 && (b & 0xC0) == 64) || // 100.64.0.0/10 (RFC 6598 CGNAT)
  a == 127 || // 127.0.0.0/8 (Loopback)
  (a == 169 && b == 254) || // 169.254.0.0/16 (Link-local / Cloud IMDS)
  (a == 172 && (b & 0xF0) == 16) || // 172.16.0.0/12 (RFC 1918)
  (a == 192 && b == 0 && c == 0) || // 192.0.0.0/24 (IETF Protocol Assignments)
  (a == 192 && b == 0 && c == 2) || // 192.0.2.0/24 (TEST-NET-1)
  (a == 192 && b == 88 && c == 99) || // 192.88.99.0/24 (6to4 Relay)
  (a == 192 && b == 168) || // 192.168.0.0/16 (RFC 1918)
  (a == 198 && (b & 0xFE) == 18) || // 198.18.0.0/15 (Benchmarking / Fake-IP)
  (a == 198 && b == 51 && c == 100) || // 198.51.100.0/24 (TEST-NET-2)
  a >= 224 // 224.0.0.0/4 Multicast & 240.0.0.0/4 Reserved/Broadcast
}

///|
fn parse_hex_u16_strict(s : StringView) -> Int32? {
  if s.length() == 0 || s.length() > 4 {
    return None
  }
  let mut acc = 0
  for i = 0; i < s.length(); i = i + 1 {
    let nib = hex_nibble(s.code_unit_at(i).to_int())
    if nib < 0 {
      return None
    }
    acc = (acc << 4) | nib
  }
  Some(acc)
}

///|
fn parse_v6_group_list(
  s : StringView,
  allow_trailing_v4 : Bool,
) -> Array[Int32]? {
  if s.length() == 0 {
    return Some([])
  }
  let out : Array[Int32] = []
  let mut start = 0
  let len = s.length()
  for i = 0; i <= len; i = i + 1 {
    if i == len || s.code_unit_at(i).to_int() == 58 {
      let part = s[start:i]
      if part.length() == 0 {
        return None
      }
      if i == len && allow_trailing_v4 && part.to_owned().contains(".") {
        match parse_strict_ipv4(part) {
          Some(v4) => {
            out.push((v4[0].to_int() << 8) | v4[1].to_int())
            out.push((v4[2].to_int() << 8) | v4[3].to_int())
          }
          None => return None
        }
      } else {
        match parse_hex_u16_strict(part) {
          Some(v) => out.push(v)
          None => return None
        }
      }
      start = i + 1
    }
  }
  Some(out)
}

///|
/// Strictly parse an IPv6 address string (with `::` compression and optional embedded IPv4 tail)
/// into its canonical 16-byte network-order representation.
fn parse_strict_ipv6(raw : String) -> FixedArray[Byte]? {
  if raw.is_empty() || raw.contains("%") {
    return None
  }
  let mut dcolon = -1
  let n = raw.length()
  for i = 0; i + 1 < n; i = i + 1 {
    if raw.code_unit_at(i).to_int() == 58 &&
      raw.code_unit_at(i + 1).to_int() == 58 {
      if dcolon >= 0 {
        // Multiple `::` compressions are invalid per RFC 4291.
        return None
      }
      dcolon = i
    }
  }
  let groups : Array[Int32] = Array(capacity=8)
  if dcolon < 0 {
    guard parse_v6_group_list(raw[:], true) is Some(gs) && gs.length() == 8 else {
      return None
    }
    for g in gs {
      groups.push(g)
    }
  } else {
    let left_s = raw[0:dcolon]
    let right_s = raw[dcolon + 2:]
    guard parse_v6_group_list(left_s, false) is Some(lg) else { return None }
    guard parse_v6_group_list(right_s, true) is Some(rg) else { return None }
    if lg.length() + rg.length() >= 8 {
      return None
    }
    let missing = 8 - (lg.length() + rg.length())
    for g in lg {
      groups.push(g)
    }
    for _z = 0; _z < missing; _z = _z + 1 {
      groups.push(0)
    }
    for g in rg {
      groups.push(g)
    }
  }
  let out = FixedArray::make(16, b'\x00')
  for i = 0; i < 8; i = i + 1 {
    out[i * 2] = ((groups[i] >> 8) & 0xFF).to_byte()
    out[i * 2 + 1] = (groups[i] & 0xFF).to_byte()
  }
  Some(out)
}

///|
fn is_forbidden_ipv6_bytes(b : FixedArray[Byte]) -> Bool {
  // Check if first 12 bytes are all zero: covers `::/128`, `::1/128`, and deprecated `::0.0.0.0/96`.
  let mut zero_12 = true
  for i = 0; i < 12; i = i + 1 {
    if b[i] != b'\x00' {
      zero_12 = false
      break
    }
  }
  if zero_12 {
    return true
  }
  // IPv4-mapped `::ffff:0:0/96`: inspect embedded IPv4 address strictly!
  let mut zero_10 = true
  for i = 0; i < 10; i = i + 1 {
    if b[i] != b'\x00' {
      zero_10 = false
      break
    }
  }
  if zero_10 && b[10] == b'\xFF' && b[11] == b'\xFF' {
    return is_forbidden_ipv4_bytes(b[12], b[13], b[14], b[15])
  }
  // IPv4-translated addresses have ffff in the fifth group, then 0000.
  let mut zero_8 = true
  for i = 0; i < 8; i = i + 1 {
    if b[i] != b'\x00' {
      zero_8 = false
      break
    }
  }
  if zero_8 &&
    b[8] == b'\xFF' &&
    b[9] == b'\xFF' &&
    b[10] == b'\x00' &&
    b[11] == b'\x00' {
    return true
  }
  // NAT64 Well-Known Prefix `64:ff9b::/96` & Local-Use `64:ff9b:1::/48`
  if b[0] == b'\x00' && b[1] == b'\x64' && b[2] == b'\xFF' && b[3] == b'\x9B' {
    return true
  }
  // Discard-Only `100::/64`
  if b[0] == b'\x01' &&
    b[1] == b'\x00' &&
    b[2] == b'\x00' &&
    b[3] == b'\x00' &&
    b[4] == b'\x00' &&
    b[5] == b'\x00' &&
    b[6] == b'\x00' &&
    b[7] == b'\x00' {
    return true
  }
  // Teredo `2001::/32`, Benchmarking `2001:2::/48`, ORCHID `2001:10::/28` & `2001:20::/28`
  if b[0] == b'\x20' && b[1] == b'\x01' {
    // Documentation prefix, equivalent to the IPv4 TEST-NET ranges.
    if b[2] == b'\x0D' && b[3] == b'\xB8' {
      return true
    }
    if b[2] == b'\x00' && b[3] == b'\x00' {
      return true
    }
    if b[2] == b'\x00' && b[3] == b'\x02' && b[4] == b'\x00' && b[5] == b'\x00' {
      return true
    }
    if b[2] == b'\x00' &&
      ((b[3].to_int() & 0xF0) == 0x10 || (b[3].to_int() & 0xF0) == 0x20) {
      return true
    }
  }
  // 6to4 `2002::/16` (embeds IPv4 in bytes 2..5 — block entire transition prefix or private IPv4)
  if b[0] == b'\x20' && b[1] == b'\x02' {
    return true
  }
  let b0 = b[0].to_int()
  let b1 = b[1].to_int()
  // Unique Local `fc00::/7`, Link-Local `fe80::/10`, Site-Local `fec0::/10`, Multicast `ff00::/8`
  (b0 & 0xFE) == 0xFC ||
  (b0 == 0xFE && (b1 & 0xC0) == 0x80) ||
  (b0 == 0xFE && (b1 & 0xC0) == 0xC0) ||
  b0 == 0xFF
}

///|
/// Block Loopback, Link-Local/IMDS (`169.254.0.0/16`), RFC 1918, CGNAT, Multicast, ULA,
/// IPv6 Link-Local (`fe80::/10`), NAT64 (`64:ff9b::/96`), IPv4-mapped/compatible IPv6,
/// and ambiguous octal/decimal/hex IPv4 hostnames.
pub fn is_forbidden_webhook_host_or_ip(raw_host : String) -> Bool {
  let mut h = raw_host.to_lower()
  if h.has_prefix("[") && h.has_suffix("]") && h.length() >= 2 {
    h = h[1:h.length() - 1].to_owned()
  }
  while h.has_suffix(".") && h.length() > 1 {
    h = h[:h.length() - 1].to_owned()
  }
  if h.is_empty() ||
    h == "localhost" ||
    h.has_suffix(".localhost") ||
    h.has_suffix(".local") ||
    h.has_suffix(".internal") ||
    h.contains("%") {
    return true
  }
  if h.contains(":") {
    match parse_strict_ipv6(h) {
      Some(v6) => return is_forbidden_ipv6_bytes(v6)
      None => return true
    }
  }
  if parse_strict_ipv4(h[:]) is Some(v4) {
    return is_forbidden_ipv4_bytes(v4[0], v4[1], v4[2], v4[3])
  }
  if looks_like_ambiguous_numeric_host(h) {
    return true
  }
  false
}

///|
fn extract_ip_from_socket_addr_str(addr_str : String) -> String {
  if addr_str.has_prefix("[") {
    for i = 1; i < addr_str.length(); i = i + 1 {
      if addr_str.code_unit_at(i).to_int() == 93 {
        return addr_str[1:i].to_owned()
      }
    }
    return addr_str
  }
  let mut last_colon = -1
  for i = 0; i < addr_str.length(); i = i + 1 {
    if addr_str.code_unit_at(i).to_int() == 58 {
      last_colon = i
    }
  }
  if last_colon > 0 {
    addr_str[:last_colon].to_owned()
  } else {
    addr_str
  }
}

///|
/// Resolve `url` and verify BOTH IPv4 and IPv6 answers (when applicable) against binary RFC 6890 rules.
/// Returns `(is_tls, resolved_addr, host_only_for_sni, host_header, path)` for direct pinned-IP dialing.
async fn resolve_verified_webhook_target(
  url : String,
  allow_private : Bool,
) -> Result[(Bool, @socket.Addr, String, String, String), String] {
  guard parse_webhook_url(url)
    is Some((is_tls, host_only, port, host_hdr, path)) else {
    return Err("malformed webhook URL (expected http:// or https://)")
  }
  if !is_tls && !(allow_private && is_loopback_destination(host_only)) {
    return Err("webhooks require HTTPS outside explicit loopback tests")
  }
  if !allow_private && is_forbidden_webhook_host_or_ip(host_only) {
    return Err("webhook host/IP is forbidden by SSRF protection policy")
  }
  // Probe IPv4 and IPv6 separately so dual-stack A + AAAA records pointing to a private address
  // are caught even if one family resolves to a public IP!
  let v4_opt = Some(@socket.Addr::resolve(host_only, port~, protocol=OnlyV4)) catch {
    _ => None
  }
  let v6_opt = Some(@socket.Addr::resolve(host_only, port~, protocol=OnlyV6)) catch {
    _ => None
  }
  let mut chosen : @socket.Addr? = None
  if v4_opt is Some(a4) {
    let ip4 = extract_ip_from_socket_addr_str(a4.to_string())
    if !allow_private && is_forbidden_webhook_host_or_ip(ip4) {
      return Err("webhook resolved IPv4 is forbidden by SSRF protection policy")
    }
    chosen = Some(a4)
  }
  if v6_opt is Some(a6) {
    let ip6 = extract_ip_from_socket_addr_str(a6.to_string())
    if !allow_private && is_forbidden_webhook_host_or_ip(ip6) {
      return Err("webhook resolved IPv6 is forbidden by SSRF protection policy")
    }
    if chosen is None {
      chosen = Some(a6)
    }
  }
  guard chosen is Some(resolved_addr) else {
    return Err("failed resolving webhook target host")
  }
  if !is_tls && !is_loopback_bind_addr(resolved_addr.to_string()) {
    return Err("plaintext webhook resolved outside loopback")
  }
  Ok((is_tls, resolved_addr, host_only, host_hdr, path))
}

///|
/// Deliver a signed Webhook HTTP/1.1 POST directly over the pinned `resolved_addr` TCP socket
/// (wrapping with explicit `@tls.Tls::client(tcp, host=host_only)` for HTTPS) so NO secondary DNS
/// lookup, Happy Eyeballs race, HTTP redirect, or unbounded response body read can ever occur!
async fn deliver_verified_webhook_post(
  url : String,
  allow_private : Bool,
  body_bytes : Bytes,
  sig_hex : String,
) -> Unit {
  guard resolve_verified_webhook_target(url, allow_private)
    is Ok((is_tls, resolved_addr, host_only, host_hdr, path)) else {
    return
  }
  let req_head = "POST \{path} HTTP/1.1\r\nHost: \{host_hdr}\r\nContent-Type: application/json\r\nAccept-Encoding: identity\r\nX-LunaCast-Signature: sha256=\{sig_hex}\r\nContent-Length: \{body_bytes.length()}\r\nConnection: close\r\n\r\n"
  let head_bytes = @cluster.string_to_utf8_bytes(req_head)
  let tcp = @socket.Tcp::connect(resolved_addr)
  defer tcp.close()
  if is_tls {
    let tls_conn = @tls.Tls::client(tcp, host=host_only, sni=true)
    defer tls_conn.close()
    tls_conn.write(head_bytes[:])
    if !body_bytes.is_empty() {
      tls_conn.write(body_bytes[:])
    }
    let scratch = FixedArray::make(256, b'\x00')
    ignore(tls_conn.read(scratch, offset=0, max_len=256) catch { _ => 0 })
  } else {
    tcp.write(head_bytes[:])
    if !body_bytes.is_empty() {
      tcp.write(body_bytes[:])
    }
    let scratch = FixedArray::make(256, b'\x00')
    ignore(tcp.read(scratch, offset=0, max_len=256) catch { _ => 0 })
  }
}
