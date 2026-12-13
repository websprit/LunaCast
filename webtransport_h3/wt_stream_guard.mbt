///|
/// Stream isolation guards and RFC 6454 Origin matching for `H3WebTransportServer`
/// (`webtransport_h3/wt_stream_guard.mbt`).
/// Replaces bounded-ring eviction (which allowed rejected/closed stream resurrection after 64 streams)
/// with exact bounded Maps that fail-closed via `H3_EXCESSIVE_LOAD` when abused.

///|
let max_ignored_streams : Int32 = 512

///|
let max_closed_sessions : Int32 = 512

///|
/// Retire a WebTransport request when both halves have completed in
/// the application. The caller owns the corresponding QUIC release.
/// Cancellation can precede the read FIN. Ignore that stream until
/// the peer finishes, even if more request bytes are already in flight.
pub fn H3WebTransportServer::release_bidi_stream(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Bool {
  match self.stream_get(sid) {
    Some(WtBidiReadClosed(_)) => self.stream_remove(sid)
    Some(WtClientBidi(_)) | Some(WtServerBidi(_)) =>
      self.mark_ignored_stream(sid)
    _ => return false
  }
  true
}

///|
fn H3WebTransportServer::is_ignored_stream(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Bool {
  self.ignored_streams.contains(sid)
}

///|
fn H3WebTransportServer::mark_ignored_stream(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Unit {
  self.stream_remove(sid)
  if self.ignored_streams.contains(sid) {
    return
  }
  if self.ignored_streams.length() >= max_ignored_streams {
    self.fail_conn(
      h3_excessive_load, "too many open ignored/rejected streams on connection",
    )
    return
  }
  self.ignored_streams[sid] = true
}

///|
fn H3WebTransportServer::clear_ignored_stream(
  self : H3WebTransportServer,
  sid : UInt64,
) -> Unit {
  self.ignored_streams.remove(sid)
}

///|
fn H3WebTransportServer::is_session_terminated(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Bool {
  self.closed_sessions.contains(session_id)
}

///|
fn H3WebTransportServer::mark_session_terminated(
  self : H3WebTransportServer,
  session_id : UInt64,
) -> Unit {
  if self.closed_sessions.contains(session_id) {
    return
  }
  if self.closed_sessions.length() >= max_closed_sessions {
    self.fail_conn(
      h3_excessive_load, "too many terminated WebTransport sessions on connection",
    )
    return
  }
  self.closed_sessions[session_id] = true
}

///|
fn wt_parse_port_1_65535(s : StringView) -> Int32? {
  if s.length() == 0 || s.length() > 5 {
    return None
  }
  let mut acc = 0
  for i = 0; i < s.length(); i = i + 1 {
    let c = s.code_unit_at(i).to_int()
    if c < 48 || c > 57 || (i == 0 && c == 48) {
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
/// Parse an RFC 6454 `Origin` (`http://host[:port]` or `https://host[:port]`)
/// into normalized `(scheme_lower, host_lower, effective_port)`.
fn wt_parse_origin_normalized(raw : StringView) -> (String, String, Int32)? {
  if raw.length() == 0 || raw.length() > 300 {
    return None
  }
  for i = 0; i < raw.length(); i = i + 1 {
    let c = raw.code_unit_at(i).to_int()
    if c <= 0x20 || c >= 0x7F {
      return None
    }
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
  let auth = raw[sep + 3:]
  if auth.length() == 0 {
    return None
  }
  for i = 0; i < auth.length(); i = i + 1 {
    let c = auth.code_unit_at(i).to_int()
    if c == 64 || c == 47 || c == 63 || c == 35 || c == 44 || c == 92 {
      return None
    }
  }
  if auth.code_unit_at(0).to_int() == 91 {
    let mut close_idx = -1
    for i = 1; i < auth.length(); i = i + 1 {
      if auth.code_unit_at(i).to_int() == 93 {
        close_idx = i
        break
      }
    }
    if close_idx <= 1 {
      return None
    }
    let host = auth[0:close_idx + 1].to_owned().to_lower()
    if close_idx + 1 == auth.length() {
      return Some((scheme, host, def_port))
    }
    if auth.code_unit_at(close_idx + 1).to_int() != 58 {
      return None
    }
    match wt_parse_port_1_65535(auth[close_idx + 2:]) {
      Some(p) => Some((scheme, host, p))
      None => None
    }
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
    if colon == 0 {
      return None
    }
    if colon < 0 {
      return Some((scheme, auth.to_owned().to_lower(), def_port))
    }
    let host = auth[0:colon].to_owned().to_lower()
    match wt_parse_port_1_65535(auth[colon + 1:]) {
      Some(p) => Some((scheme, host, p))
      None => None
    }
  }
}

///|
/// Unified RFC 6454 Origin verification aligned with HTTP/WS gateways:
/// - Distinguishes absent `Origin` (`!has_origin`) from empty/malformed `Origin: ""`.
/// - Supports `"*"` wildcard and case-/default-port-normalized matching.
fn H3WebTransportServer::is_origin_allowed(
  self : H3WebTransportServer,
  has_origin : Bool,
  origin : String,
) -> Bool {
  if !has_origin {
    return !self.require_origin
  }
  guard wt_parse_origin_normalized(origin[:]) is Some(parsed_orig) else {
    return false
  }
  if self.allowed_origins.is_empty() {
    return true
  }
  for allow in self.allowed_origins {
    if allow == "*" {
      return true
    }
    match wt_parse_origin_normalized(allow[:]) {
      Some(parsed_allow) => if parsed_allow == parsed_orig { return true }
      None => if allow.to_lower() == origin.to_lower() { return true }
    }
  }
  false
}
