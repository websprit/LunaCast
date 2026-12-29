///|
fn parse_u32_simple(s : StringView) -> Int32? {
  if s.length() == 0 || s.length() > 10 {
    return None
  }
  let mut acc = 0L
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return None
    }
    acc = acc * 10L + (c - 48).to_int64()
    if acc > 2_147_483_647L {
      return None
    }
  }
  Some(acc.to_int())
}

///|
/// Derive a non-zero 16-bit `node_id` (`1..65535`) from a pod/host identity string:
/// 1. Exact integer `"1".."65535"` -> `1..65535`
/// 2. StatefulSet ordinal suffix `"<prefix>-<ordinal>"` (e.g. `"lunacast-0"`) -> `ordinal + 1`
/// 3. Arbitrary hostname (e.g. DaemonSet `"worker-node-a"`) -> deterministic FNV-1a fold in `1..65535`
pub fn derive_node_id_from_identity(ident : StringView) -> UInt16? {
  let trimmed = trim_ascii_whitespace(ident.to_owned())
  if trimmed.length() == 0 {
    return None
  }
  if parse_u32_simple(trimmed) is Some(direct) {
    if direct >= 1 && direct <= 65_535 {
      return Some(direct.to_uint16())
    }
    return None
  }
  // Check trailing `-<ordinal>` (Kubernetes StatefulSet pod naming convention).
  let mut last_dash = -1
  let mut idx = 0
  for ch in trimmed {
    if ch == '-' {
      last_dash = idx
    }
    idx += 1
  }
  if last_dash > 0 && last_dash + 1 < trimmed.length() {
    let tail = trimmed[last_dash + 1:]
    if parse_u32_simple(tail) is Some(ord) && ord >= 0 && ord <= 65_534 {
      return Some((ord + 1).to_uint16())
    }
  }
  // Deterministic FNV-1a 32-bit hash folded into `1..65535` for DaemonSet hostnames.
  let raw = @cluster.string_to_utf8_bytes(trimmed.to_owned())
  let mut h : UInt32 = 2166136261U
  for i = 0; i < raw.length(); i = i + 1 {
    h = (h ^ raw.unsafe_get(i).to_uint()) * 16777619U
  }
  let folded = (h ^ (h >> 16)) % 65_535U + 1U
  Some(folded.to_uint16())
}

///|
fn resolve_auto_node_id(
  read_env : (String) -> String?,
) -> Result[UInt16, String] {
  for env_key in ["LUNACAST_NODE_ID", "POD_NAME", "HOSTNAME"] {
    if read_env(env_key) is Some(val) && !val.is_empty() {
      match derive_node_id_from_identity(val[:]) {
        Some(nid) => return Ok(nid)
        None =>
          return Err(
            "failed to derive valid node_id (1..65535) from \{env_key}='\{val}'",
          )
      }
    }
  }
  Err(
    "--node-id-from-hostname requires LUNACAST_NODE_ID, POD_NAME, or HOSTNAME to be set",
  )
}

///|
fn split_csv(s : StringView) -> Array[String] {
  if s.length() == 0 {
    return []
  }
  let out : Array[String] = []
  let sb = StringBuilder(capacity=s.length())
  for ch in s {
    if ch == ',' {
      let item = sb.to_string()
      sb.reset()
      if !item.is_empty() {
        out.push(item)
      }
    } else {
      sb.write_char(ch)
    }
  }
  let tail = sb.to_string()
  if !tail.is_empty() {
    out.push(tail)
  }
  out
}

///|
fn parse_sibling_loops(s : StringView) -> Result[Array[(Byte, String)], String] {
  let out : Array[(Byte, String)] = []
  for entry in split_csv(s) {
    let mut at_pos = -1
    let mut idx = 0
    for ch in entry {
      if ch == '@' {
        at_pos = idx
        break
      }
      idx += 1
    }
    if at_pos <= 0 || at_pos + 1 >= entry.length() {
      return Err(
        "malformed --sibling-loops entry '\{entry}' (expected <slot>@<host:port>)",
      )
    }
    match parse_u32_simple(entry[0:at_pos]) {
      Some(slot) if slot >= 0 && slot <= 255 => {
        let addr_s = entry[at_pos + 1:].to_owned()
        if !is_loopback_bind_addr(addr_s) {
          return Err(
            "--sibling-loops entry '\{entry}' must target a loopback address",
          )
        }
        out.push((slot.to_byte(), addr_s))
      }
      _ => return Err("invalid worker slot in --sibling-loops entry '\{entry}'")
    }
  }
  Ok(out)
}

///|
fn trim_ascii_whitespace(s : String) -> StringView {
  let mut start = 0
  let mut end = s.length()
  while start < end {
    let c = s.code_unit_at(start).to_int()
    if c == 32 || c == 9 || c == 10 || c == 13 {
      start += 1
    } else {
      break
    }
  }
  while end > start {
    let c = s.code_unit_at(end - 1).to_int()
    if c == 32 || c == 9 || c == 10 || c == 13 {
      end -= 1
    } else {
      break
    }
  }
  s[start:end]
}
