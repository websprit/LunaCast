///|
/// Unified RFC 6454 `Origin` and RFC 9110 `Host` validation policy shared across
/// Admin HTTP, WebSocket `QMUX-v1`, Native TLS WSS, and WebTransport gateways.
/// Strictly parses `(scheme, host, port)` rather than using prefix matching so
/// `https://localhost.attacker.com` and malformed `Host` headers are always rejected.

///|
fn parse_ascii_port_1_65535(s : StringView) -> Int32? {
  if s.length() == 0 || s.length() > 5 {
    return None
  }
  let mut acc = 0
  for i = 0; i < s.length(); i = i + 1 {
    let c = s.code_unit_at(i).to_int()
    if c < 48 || c > 57 {
      return None
    }
    if i == 0 && c == 48 {
      return None
    }
    acc = acc * 10 + (c - 48)
  }
  if acc >= 1 && acc <= 65_535 {
    Some(acc)
  } else {
    None
  }
}

///|
fn has_control_or_space_ascii(s : StringView) -> Bool {
  for i = 0; i < s.length(); i = i + 1 {
    let c = s.code_unit_at(i).to_int()
    if c <= 0x20 || c >= 0x7F {
      return true
    }
  }
  false
}

///|
/// Split a `host[:port]` authority (supporting IPv6 literals `[::1]:8080`) into lowercase `(host, port?)`.
/// Rejects control chars, whitespace, commas, userinfo (`@`), paths (`/`), and invalid ports.
pub fn parse_host_port_strict(raw : StringView) -> (String, Int32?)? {
  if raw.length() == 0 || raw.length() > 260 || has_control_or_space_ascii(raw) {
    return None
  }
  for i = 0; i < raw.length(); i = i + 1 {
    let c = raw.code_unit_at(i).to_int()
    // Forbid userinfo, path/query/fragment, commas, backslashes.
    if c == 64 || c == 47 || c == 63 || c == 35 || c == 44 || c == 92 {
      return None
    }
  }
  if raw.code_unit_at(0).to_int() == 91 {
    // Bracketed IPv6 literal: `[addr]` or `[addr]:port`
    let mut close_idx = -1
    for i = 1; i < raw.length(); i = i + 1 {
      if raw.code_unit_at(i).to_int() == 93 {
        close_idx = i
        break
      }
    }
    if close_idx <= 1 {
      return None
    }
    let host_part = raw[0:close_idx + 1].to_owned().to_lower()
    if close_idx + 1 == raw.length() {
      return Some((host_part, None))
    }
    if raw.code_unit_at(close_idx + 1).to_int() != 58 {
      return None
    }
    match parse_ascii_port_1_65535(raw[close_idx + 2:]) {
      Some(p) => Some((host_part, Some(p)))
      None => None
    }
  } else {
    let mut colon_idx = -1
    for i = 0; i < raw.length(); i = i + 1 {
      let c = raw.code_unit_at(i).to_int()
      if c == 91 || c == 93 {
        return None
      }
      if c == 58 {
        if colon_idx >= 0 {
          // Multiple colons outside brackets is invalid in HTTP Host / Origin authority.
          return None
        }
        colon_idx = i
      }
    }
    if colon_idx == 0 {
      return None
    }
    if colon_idx < 0 {
      let h = raw.to_owned().to_lower()
      return Some((h, None))
    }
    let h = raw[0:colon_idx].to_owned().to_lower()
    match parse_ascii_port_1_65535(raw[colon_idx + 1:]) {
      Some(p) => Some((h, Some(p)))
      None => None
    }
  }
}

///|
/// Parse an RFC 6454 serialized `Origin` (`http://host[:port]` or `https://host[:port]`)
/// into canonical `(scheme_lower, host_lower, effective_port)`.
pub fn parse_origin_strict(raw : StringView) -> (String, String, Int32)? {
  if raw.length() == 0 || raw.length() > 300 || has_control_or_space_ascii(raw) {
    return None
  }
  let mut sep = -1
  for i = 0; i + 2 < raw.length(); i = i + 1 {
    if raw.code_unit_at(i).to_int() == 58 &&
      raw.code_unit_at(i + 1).to_int() == 47 &&
      raw.code_unit_at(i + 2).to_int() == 47 {
      sep = i
      break
    }
  }
  if sep <= 0 {
    return None
  }
  let scheme = raw[0:sep].to_owned().to_lower()
  let def_port = if scheme == "http" {
    80
  } else if scheme == "https" {
    443
  } else {
    return None
  }
  let authority = raw[sep + 3:]
  match parse_host_port_strict(authority) {
    Some((host, port_opt)) => Some((scheme, host, port_opt.unwrap_or(def_port)))
    None => None
  }
}

///|
fn is_loopback_host_name(host_lower : String) -> Bool {
  host_lower == "localhost" ||
  host_lower == "127.0.0.1" ||
  host_lower == "[::1]"
}

///|
/// Return `true` iff `raw_host` is a strictly well-formed loopback `Host` header (`localhost`,
/// `127.0.0.1`, or `[::1]`, with an optional valid port `1..65535`).
pub fn is_strict_loopback_host_header(raw_host : StringView) -> Bool {
  match parse_host_port_strict(raw_host) {
    Some((host, _)) => is_loopback_host_name(host)
    None => false
  }
}

///|
/// Return `true` iff `raw_origin` is a valid RFC 6454 `http://` or `https://` Origin whose
/// exact parsed host is `localhost`, `127.0.0.1`, or `[::1]` (blocking `localhost.attacker.com`).
pub fn is_strict_loopback_origin(raw_origin : StringView) -> Bool {
  match parse_origin_strict(raw_origin) {
    Some((_, host, _)) => is_loopback_host_name(host)
    None => false
  }
}

///|
/// Return `true` iff a configured bind string (`ip:port`) targets a loopback interface.
fn is_loopback_bind_addr(addr : String) -> Bool {
  // Allow ephemeral port zero for local listeners only.
  let raw = if addr.has_suffix(":0") {
    addr[:addr.length() - 2]
  } else {
    addr[:]
  }
  match parse_host_port_strict(raw) {
    Some((host, port)) =>
      (!addr.has_suffix(":0") || port is None) && is_loopback_destination(host)
    None => false
  }
}

///|
fn is_loopback_destination(host : String) -> Bool {
  is_loopback_host_name(host) ||
  host == "::1" ||
  (parse_strict_ipv4(host[:]) is Some(ip) && ip[0] == b'\x7f')
}

///|
/// Unified Origin verification policy used by WebSocket (`ws_qmux_wire`), Native TLS WSS (`ws_tls`),
/// and Admin HTTP:
/// - Distinguishes absent `Origin` (`None`) from empty/malformed `Origin` (`Some("")`).
/// - Checks `require_origin` BEFORE any empty-allowlist shortcut.
/// - Normalizes `scheme`, `host`, and default port (`http=80`, `https=443`) per RFC 6454.
/// - Treats `"*"` in `allowed_origins` uniformly as wildcard (still requiring a syntactically valid Origin).
pub fn verify_origin_policy(
  allowed_origins : Array[String],
  require_origin : Bool,
  origin_opt : String?,
) -> Bool {
  match origin_opt {
    None => !require_origin
    Some(raw) => {
      guard parse_origin_strict(raw[:]) is Some(parsed_orig) else {
        return false
      }
      if allowed_origins.is_empty() {
        return true
      }
      for allow in allowed_origins {
        if allow == "*" {
          return true
        }
        match parse_origin_strict(allow[:]) {
          Some(parsed_allow) => if parsed_allow == parsed_orig { return true }
          None =>
            if !has_control_or_space_ascii(allow[:]) &&
              allow.to_lower() == raw.to_lower() {
              return true
            }
        }
      }
      false
    }
  }
}

///|
/// Strict `Origin` & `Host` validation for Admin / DX HTTP endpoints (`/metrics`, `/drain`,
/// `/announced`, `/fetch`, `/rooms/*`) preventing DNS Rebinding and prefix-bypass CSRF.
fn check_admin_host_origin(req : @http.Request, cfg : LunaCastConfig) -> Bool {
  if req.headers.get(@http.CaseInsensitiveString("origin")) is Some(orig) {
    let origin_ok = if !cfg.allowed_origins.is_empty() {
      verify_origin_policy(cfg.allowed_origins, true, Some(orig))
    } else {
      is_strict_loopback_origin(orig[:])
    }
    if !origin_ok {
      return false
    }
  }
  let bound_loop = is_loopback_bind_addr(cfg.admin_http)
  match req.headers.get(@http.CaseInsensitiveString("host")) {
    Some(h) =>
      if bound_loop {
        if !is_strict_loopback_host_header(h[:]) {
          return false
        }
      } else if parse_host_port_strict(h[:]) is None {
        return false
      }
    None => if bound_loop { return false }
  }
  true
}

///|
/// Reject unsafe HTTP request paths containing NUL bytes, backslashes, duplicate slashes (`//`),
/// dot traversal segments (`.` / `..`), or percent-encoded `.`/`/`/`\`/NUL bypasses.
fn has_unsafe_http_path(path : String) -> Bool {
  if path.is_empty() || path.code_unit_at(0).to_int() != 47 {
    return true
  }
  let low = path.to_lower()
  if low.contains("%00") ||
    low.contains("%2e") ||
    low.contains("%2f") ||
    low.contains("%5c") {
    return true
  }
  let len = path.length()
  let mut seg_start = 1
  for i = 1; i <= len; i = i + 1 {
    let is_end = i == len
    let c = if is_end { 47 } else { path.code_unit_at(i).to_int() }
    if !is_end && (c == 0 || c == 92 || c < 0x20 || c == 0x7F) {
      return true
    }
    if c == 47 {
      let seg_len = i - seg_start
      if seg_len == 0 && !is_end {
        return true
      }
      if seg_len == 1 && path.code_unit_at(seg_start).to_int() == 46 {
        return true
      }
      if seg_len == 2 &&
        path.code_unit_at(seg_start).to_int() == 46 &&
        path.code_unit_at(seg_start + 1).to_int() == 46 {
        return true
      }
      seg_start = i + 1
    }
  }
  false
}

///|
priv enum WtProtocolOffer {
  Matched
  Omitted
  Mismatch
}

///|
/// Strict RFC 9651 Structured Field List of Strings matcher for `wt-available-protocols`.
/// Accepts quoted string items (e.g. `"moqt-23", "other";foo=1`), handles `\"` / `\\` escapes,
/// and never falsely matches substrings like `"moqt-230"`.
fn sf_list_contains_string(raw : BytesView, target : BytesView) -> Bool {
  let n = raw.length()
  let mut i = 0
  while i < n {
    while i < n &&
          (
            raw.unsafe_get(i) == b' ' ||
            raw.unsafe_get(i) == b'\t' ||
            raw.unsafe_get(i) == b','
          ) {
      i += 1
    }
    if i >= n {
      break
    }
    if raw.unsafe_get(i) == b'"' {
      i += 1
      let buf = Buffer(capacity=target.length() + 4)
      let mut closed = false
      while i < n {
        let c = raw.unsafe_get(i)
        if c == b'\\' && i + 1 < n {
          buf.write_byte(raw.unsafe_get(i + 1))
          i += 2
        } else if c == b'"' {
          i += 1
          closed = true
          break
        } else {
          buf.write_byte(c)
          i += 1
        }
      }
      if closed {
        let item = buf.to_bytes()
        if item.length() == target.length() {
          let mut eq = true
          for j = 0; j < target.length(); j = j + 1 {
            if item.unsafe_get(j) != target.unsafe_get(j) {
              eq = false
              break
            }
          }
          if eq {
            return true
          }
        }
      }
    }
    let mut in_quotes = false
    while i < n {
      let c = raw.unsafe_get(i)
      if in_quotes {
        if c == b'\\' && i + 1 < n {
          i += 2
          continue
        }
        if c == b'"' {
          in_quotes = false
        }
      } else if c == b'"' {
        in_quotes = true
      } else if c == b',' {
        i += 1
        break
      }
      i += 1
    }
  }
  false
}

///|
/// Inspect WebTransport `wt-available-protocols` header (draft-ietf-webtrans-http3-17 §3.3).
fn wt_check_protocol_offer(
  headers : ArrayView[@header.Header],
) -> WtProtocolOffer {
  let mut saw_header = false
  for h in headers {
    if h.name == b"wt-available-protocols" {
      saw_header = true
      if sf_list_contains_string(h.value[:], b"moqt-23"[:]) {
        return Matched
      }
    }
  }
  if saw_header {
    Mismatch
  } else {
    Omitted
  }
}
