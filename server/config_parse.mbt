///|
/// CLI flag parser, environment secret ingestion, dynamic hostname `node_id` derivation,
/// and mounted secret-file loader (`server/config_parse.mbt`).

///|
pub let version_string : String = "lunacast 0.2.11 (draft-ietf-moq-transport-23)"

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
fn resolve_auto_node_id() -> Result[UInt16, String] {
  for env_key in ["LUNACAST_NODE_ID", "POD_NAME", "HOSTNAME"] {
    if @env.get_env_var(env_key) is Some(val) && !val.is_empty() {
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
/// Parse command-line flags (`--key=value`) and environment variables (`LUNACAST_*`).
pub fn parse_cli_args(
  args : ArrayView[String],
) -> Result[LunaCastConfig, String] {
  let base_opt = Some(LunaCastConfig::default()) catch { _ => None }
  guard base_opt is Some(base) else {
    return Err("OS CSPRNG unavailable while initializing LunaCastConfig")
  }
  let mut role = base.role
  let mut dispatch = base.dispatch
  let mut ebpf_fallback_pure = base.ebpf_fallback_pure
  let mut node_id = base.node_id
  let mut node_id_from_host = false
  let mut workers = base.workers
  let mut worker_slot = base.worker_slot
  let mut listen_udp = base.listen_udp
  let mut worker_addrs = base.worker_addrs
  let mut public_uri = base.public_uri
  let mut mesh_listen_udp = base.mesh_listen_udp
  let mut mesh_sni = base.mesh_sni
  let mut loop_listen_tcp = base.loop_listen_tcp
  let mut sibling_loops = base.sibling_loops
  let mut supervisor_ctrl_tcp = base.supervisor_ctrl_tcp
  let mut proxy_return_udp = base.proxy_return_udp
  let mut admin_http = base.admin_http
  let mut ws_listen_tcp = base.ws_listen_tcp
  let mut enable_debug_http = base.enable_debug_http
  let mut admin_token = base.admin_token
  let mut admin_token_file = base.admin_token_file
  let mut metrics_token_file = @env.get_env_var("LUNACAST_METRICS_TOKEN_FILE").unwrap_or(
    "",
  )
  let mut drain_grace_ms = base.drain_grace_ms
  let mut imquic_legacy_goaway = base.imquic_legacy_goaway
  let mut cluster_kind = base.cluster_kind
  let mut cluster_endpoints = base.cluster_endpoints
  let mut gossip_listen_udp = base.gossip_listen_udp
  let mut redis_username = base.redis_username
  let mut redis_password = base.redis_password
  let mut redis_password_file = base.redis_password_file
  let mut cluster_secret = base.cluster_secret
  let mut cluster_secret_file = base.cluster_secret_file
  let mut local_l2_secret = base.local_l2_secret
  let mut etcd_token = base.etcd_token
  let mut etcd_token_file = base.etcd_token_file
  let mut cert_seed = base.cert_seed
  let mut cert_seed_file = base.cert_seed_file
  let mut trusted_cert_files = base.trusted_cert_files
  let mut allowed_origins = base.allowed_origins
  let mut require_origin = base.require_origin
  let mut require_origin_explicit = false
  let mut high_throughput = base.high_throughput
  let mut quic_cc = base.quic_cc
  let mut quic_engine = base.quic_engine
  let mut auth_jwt_secret = base.auth_jwt_secret
  let mut auth_jwt_secret_file = base.auth_jwt_secret_file
  let mut auth_jwt_ed25519_pub = base.auth_jwt_ed25519_pub
  let mut auth_jwt_ed25519_pub_file = base.auth_jwt_ed25519_pub_file
  let mut auth_required_root = base.auth_required_root
  let mut auth_issuer = @env.get_env_var("LUNACAST_AUTH_ISSUER").unwrap_or(
    base.auth_issuer,
  )
  let mut auth_audience = @env.get_env_var("LUNACAST_AUTH_AUDIENCE").unwrap_or(
    base.auth_audience,
  )
  let mut revocation_file = @env.get_env_var("LUNACAST_REVOCATION_FILE").unwrap_or(
    "",
  )
  let mut allow_unauthenticated = base.allow_unauthenticated
  let mut webhook_secret = base.webhook_secret
  let mut webhook_secret_file = base.webhook_secret_file
  let mut allow_private_webhooks = base.allow_private_webhooks
  let mut allow_insecure_transport = base.allow_insecure_transport
  let mut auto_room_catalog = base.auto_room_catalog
  let mut gossip_room_catalog = base.gossip_room_catalog
  let mut mesh_advertise = base.mesh_advertise
  let mut tls_cert_file = base.tls_cert_file
  let mut tls_key_file = base.tls_key_file
  let mut secrets_from_stdin = base.secrets_from_stdin
  let mut ebpf_sock_name = base.ebpf_sock_name
  let mut cascade_link_cost = base.cascade_link_cost
  let mut cascade_reannounce = base.cascade_reannounce
  let mut cascade_reannounce_holddown_ms = base.cascade_reannounce_holddown_ms
  let mut max_rooms_per_node = base.max_rooms_per_node
  let mut max_client_connections = base.max_client_connections
  let mut max_ingress_bps = base.max_ingress_bps
  let mut max_participants_per_room = base.max_participants_per_room
  let mut max_publish_ops_per_track = base.max_publish_ops_per_track
  let mut max_catalog_bytes = base.max_catalog_bytes
  let mut node_cache_mib = base.node_cache_mib
  let mut admin_rate_limit_rpm = base.admin_rate_limit_rpm
  let mut server_mode = base.server_mode
  let mut log_format = base.log_format
  let mut wt_max_sessions = base.wt_max_sessions
  let mut agent_dispatch_webhook = base.agent_dispatch_webhook

  // 1. Ingest configuration & secrets from environment variables (never CLI argv).
  if @env.get_env_var("LUNACAST_NODE_ID") is Some(nid_env) &&
    !nid_env.is_empty() {
    match derive_node_id_from_identity(nid_env[:]) {
      Some(n) => node_id = n
      None =>
        return Err(
          "LUNACAST_NODE_ID ('\{nid_env}') must be 1..65535 or a valid pod/host identity",
        )
    }
  }
  if @env.get_env_var("LUNACAST_CLUSTER_SECRET_FILE") is Some(p) &&
    !p.is_empty() {
    cluster_secret_file = p
  }
  if @env.get_env_var("LUNACAST_ETCD_TOKEN_FILE") is Some(p) && !p.is_empty() {
    etcd_token_file = p
  }
  if @env.get_env_var("LUNACAST_ETCD_TOKEN") is Some(t) && !t.is_empty() {
    etcd_token = t
  }
  if @env.get_env_var("LUNACAST_LOCAL_L2_SECRET") is Some(env_l2) &&
    !env_l2.is_empty() {
    match decode_hex_bytes(env_l2[:]) {
      Some(b) if b.length() >= 16 => local_l2_secret = b
      _ => return Err("LUNACAST_LOCAL_L2_SECRET must be valid hex >= 16 bytes")
    }
  }
  if @env.get_env_var("LUNACAST_CERT_SEED_FILE") is Some(p) && !p.is_empty() {
    cert_seed_file = p
  }
  if @env.get_env_var("LUNACAST_ADMIN_TOKEN_FILE") is Some(p) && !p.is_empty() {
    admin_token_file = p
  }
  if @env.get_env_var("LUNACAST_REDIS_PASSWORD_FILE") is Some(p) &&
    !p.is_empty() {
    redis_password_file = p
  }
  if @env.get_env_var("LUNACAST_AUTH_JWT_SECRET_FILE") is Some(p) &&
    !p.is_empty() {
    auth_jwt_secret_file = p
  }
  if @env.get_env_var("LUNACAST_WEBHOOK_SECRET_FILE") is Some(p) &&
    !p.is_empty() {
    webhook_secret_file = p
  }
  if @env.get_env_var("LUNACAST_MESH_ADVERTISE") is Some(p) && !p.is_empty() {
    mesh_advertise = p
  }
  if @env.get_env_var("LUNACAST_TLS_CERT_FILE") is Some(p) && !p.is_empty() {
    tls_cert_file = p
  }
  if @env.get_env_var("LUNACAST_TLS_KEY_FILE") is Some(p) && !p.is_empty() {
    tls_key_file = p
  }
  if @env.get_env_var("LUNACAST_CLUSTER_SECRET") is Some(env_sec) &&
    !env_sec.is_empty() {
    match decode_hex_bytes(env_sec[:]) {
      Some(b) if b.length() >= 16 => cluster_secret = b
      _ => return Err("LUNACAST_CLUSTER_SECRET must be valid hex >= 16 bytes")
    }
  }
  if @env.get_env_var("LUNACAST_CERT_SEED") is Some(env_seed) &&
    !env_seed.is_empty() {
    match decode_hex_bytes(env_seed[:]) {
      Some(b) if b.length() == 32 => cert_seed = b
      _ =>
        return Err(
          "LUNACAST_CERT_SEED must be valid hex 32 bytes (64 hex chars)",
        )
    }
  }
  if @env.get_env_var("LUNACAST_ADMIN_TOKEN") is Some(env_tok) &&
    !env_tok.is_empty() {
    if env_tok.length() < 16 {
      return Err("LUNACAST_ADMIN_TOKEN must be >= 16 bytes")
    }
    admin_token = env_tok
  }
  if @env.get_env_var("LUNACAST_REDIS_PASSWORD") is Some(env_rp) &&
    !env_rp.is_empty() {
    redis_password = env_rp
  }
  if @env.get_env_var("LUNACAST_AUTH_JWT_SECRET") is Some(env_jwt) &&
    !env_jwt.is_empty() {
    let jb = @cluster.string_to_utf8_bytes(env_jwt)
    if jb.length() < 32 {
      return Err("LUNACAST_AUTH_JWT_SECRET must be >= 32 bytes")
    }
    auth_jwt_secret = jb
  }
  if @env.get_env_var("LUNACAST_AUTH_JWT_SECRET_HEX") is Some(env_jh) &&
    !env_jh.is_empty() {
    match decode_hex_bytes(env_jh[:]) {
      Some(b) if b.length() >= 32 => auth_jwt_secret = b
      _ =>
        return Err("LUNACAST_AUTH_JWT_SECRET_HEX must be valid hex >= 32 bytes")
    }
  }
  if @env.get_env_var("LUNACAST_AUTH_JWT_ED25519_PUB") is Some(env_ed) &&
    !env_ed.is_empty() {
    match decode_hex_bytes(env_ed[:]) {
      Some(b) if b.length() == 32 => auth_jwt_ed25519_pub = b
      _ =>
        return Err(
          "LUNACAST_AUTH_JWT_ED25519_PUB must be valid 64-char hex (32 bytes)",
        )
    }
  }
  if @env.get_env_var("LUNACAST_AUTH_REQUIRED_ROOT") is Some(env_rr) &&
    !env_rr.is_empty() {
    auth_required_root = env_rr
  }
  if @env.get_env_var("LUNACAST_WEBHOOK_SECRET") is Some(env_wh) &&
    !env_wh.is_empty() {
    let wb = @cluster.string_to_utf8_bytes(env_wh)
    if wb.length() < 16 {
      return Err("LUNACAST_WEBHOOK_SECRET must be >= 16 bytes")
    }
    webhook_secret = wb
  }
  if @env.get_env_var("LUNACAST_WEBHOOK_SECRET_HEX") is Some(env_whx) &&
    !env_whx.is_empty() {
    match decode_hex_bytes(env_whx[:]) {
      Some(b) if b.length() >= 16 => webhook_secret = b
      _ =>
        return Err("LUNACAST_WEBHOOK_SECRET_HEX must be valid hex >= 16 bytes")
    }
  }

  if @env.get_env_var("LUNACAST_AUTO_ROOM_CATALOG") is Some(env_arc) &&
    !env_arc.is_empty() {
    auto_room_catalog = env_arc == "true" || env_arc == "1"
  }
  if @env.get_env_var("LUNACAST_ALLOW_UNAUTHENTICATED") is Some(env_au) &&
    !env_au.is_empty() {
    allow_unauthenticated = env_au == "true" || env_au == "1"
  }
  if @env.get_env_var("LUNACAST_ALLOW_INSECURE_TRANSPORT") is Some(env_ait) &&
    !env_ait.is_empty() {
    allow_insecure_transport = env_ait == "true" || env_ait == "1"
  }
  if @env.get_env_var("LUNACAST_CASCADE_LINK_COST") is Some(v) && !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 1 && n <= 100_000 =>
        cascade_link_cost = n.reinterpret_as_uint()
      _ => return Err("LUNACAST_CASCADE_LINK_COST must be in 1..100000")
    }
  }
  if @env.get_env_var("LUNACAST_CASCADE_REANNOUNCE") is Some(v) && !v.is_empty() {
    cascade_reannounce = v == "true" || v == "1"
  }
  if @env.get_env_var("LUNACAST_CASCADE_REANNOUNCE_HOLDDOWN_MS") is Some(v) &&
    !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 100 && n <= 60_000 => cascade_reannounce_holddown_ms = n
      _ =>
        return Err(
          "LUNACAST_CASCADE_REANNOUNCE_HOLDDOWN_MS must be in 100..60000",
        )
    }
  }
  if @env.get_env_var("LUNACAST_MAX_ROOMS_PER_NODE") is Some(v) && !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 1 && n <= 65_535 => max_rooms_per_node = n
      _ => return Err("LUNACAST_MAX_ROOMS_PER_NODE must be in 1..65535")
    }
  }
  if @env.get_env_var("LUNACAST_MAX_PARTICIPANTS_PER_ROOM") is Some(v) &&
    !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 1 && n <= 65_535 => max_participants_per_room = n
      _ => return Err("LUNACAST_MAX_PARTICIPANTS_PER_ROOM must be in 1..65535")
    }
  }
  if @env.get_env_var("LUNACAST_MAX_PUBLISH_OPS_PER_TRACK") is Some(v) &&
    !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 0 && n <= 1_000_000 => max_publish_ops_per_track = n
      _ =>
        return Err("LUNACAST_MAX_PUBLISH_OPS_PER_TRACK must be in 0..1000000")
    }
  }
  if @env.get_env_var("LUNACAST_NODE_CACHE_MIB") is Some(v) && !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n <= 1_048_576 => node_cache_mib = n
      _ => return Err("LUNACAST_NODE_CACHE_MIB must be in 0..1048576")
    }
  }
  if @env.get_env_var("LUNACAST_MAX_CATALOG_BYTES") is Some(v) && !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 4_096 && n <= 16_777_216 => max_catalog_bytes = n
      _ => return Err("LUNACAST_MAX_CATALOG_BYTES must be in 4096..16777216")
    }
  }
  if @env.get_env_var("LUNACAST_ADMIN_RATE_LIMIT_RPM") is Some(v) &&
    !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 0 && n <= 100_000 => admin_rate_limit_rpm = n
      _ => return Err("LUNACAST_ADMIN_RATE_LIMIT_RPM must be in 0..100000")
    }
  }
  if @env.get_env_var("LUNACAST_SERVER_MODE") is Some(v) && !v.is_empty() {
    match v.to_lower() {
      "sfu" => server_mode = Sfu
      "relay" => server_mode = Relay
      _ => return Err("LUNACAST_SERVER_MODE must be 'sfu' or 'relay'")
    }
  }
  if @env.get_env_var("LUNACAST_LOG_FORMAT") is Some(v) && !v.is_empty() {
    match v.to_lower() {
      "text" => log_format = Text
      "json" => log_format = Json
      _ => return Err("LUNACAST_LOG_FORMAT must be 'text' or 'json'")
    }
  }
  if @env.get_env_var("LUNACAST_WT_MAX_SESSIONS") is Some(v) && !v.is_empty() {
    match parse_u32_simple(v[:]) {
      Some(n) if n >= 1 && n <= 16 => wt_max_sessions = n.to_uint64()
      _ => return Err("LUNACAST_WT_MAX_SESSIONS must be in 1..16")
    }
  }
  if @env.get_env_var("LUNACAST_AGENT_DISPATCH_WEBHOOK") is Some(v) &&
    !v.is_empty() {
    agent_dispatch_webhook = v
  }
  if @env.get_env_var("LUNACAST_ALLOW_PRIVATE_WEBHOOKS") is Some(v) &&
    !v.is_empty() {
    allow_private_webhooks = v == "true" || v == "1"
  }

  // 2. Parse CLI flags (`args[0]` program name skipped when invoked from `@env.args()`).
  let start_idx = if args.length() > 0 && !args[0].has_prefix("--") {
    1
  } else {
    0
  }
  for i = start_idx; i < args.length(); i = i + 1 {
    let arg = args[i]
    if arg == "--high-throughput" {
      high_throughput = true
      continue
    }
    if arg == "--ebpf-fallback" || arg == "--ebpf-fallback=true" {
      ebpf_fallback_pure = true
      continue
    }
    if arg == "--node-id-from-hostname" || arg == "--node-id-from-hostname=true" {
      node_id_from_host = true
      continue
    }
    if arg == "--auto-room-catalog" || arg == "--auto-room-catalog=true" {
      auto_room_catalog = true
      continue
    }
    if arg == "--allow-unauthenticated" || arg == "--allow-unauthenticated=true" {
      allow_unauthenticated = true
      continue
    }
    if arg == "--allow-insecure-transport" ||
      arg == "--allow-insecure-transport=true" {
      allow_insecure_transport = true
      continue
    }
    if arg == "--secrets-from-stdin" || arg == "--secrets-from-stdin=true" {
      secrets_from_stdin = true
      continue
    }
    if !arg.has_prefix("--") {
      return Err("unrecognized positional argument: \{arg}")
    }
    let mut eq_idx = -1
    let mut k = 0
    for ch in arg {
      if ch == '=' {
        eq_idx = k
        break
      }
      k += 1
    }
    if eq_idx <= 2 {
      return Err("expected --flag=value syntax, got: \{arg}")
    }
    let key = arg[2:eq_idx].to_owned()
    let val = arg[eq_idx + 1:]
    match key {
      "role" =>
        if val == "standalone" {
          role = Standalone
        } else if val == "router" {
          role = Router
        } else if val == "worker" {
          role = Worker
        } else {
          return Err(
            "invalid --role=\{val} (expected standalone|router|worker)",
          )
        }
      "dispatch" =>
        if val == "pure" {
          dispatch = Pure
        } else if val == "ebpf" {
          dispatch = Ebpf
        } else {
          return Err("invalid --dispatch=\{val} (expected pure|ebpf)")
        }
      "ebpf-fallback" => ebpf_fallback_pure = val == "true" || val == "1"
      "node-id-from-hostname" => node_id_from_host = val == "true" || val == "1"
      "node-id" =>
        if val == "auto" {
          node_id_from_host = true
        } else {
          match parse_u32_simple(val) {
            Some(v) =>
              if v >= 1 && v <= 65_535 {
                node_id = v.to_uint16()
                node_id_from_host = false
              } else {
                return Err("--node-id must be in 1..65535 (or 'auto')")
              }
            None => return Err("invalid --node-id=\{val}")
          }
        }
      "workers" =>
        match parse_u32_simple(val) {
          Some(w) =>
            if w >= 1 && w <= 256 {
              workers = w
            } else {
              return Err("--workers must be in 1..256")
            }
          None => return Err("invalid --workers=\{val}")
        }
      "worker-slot" =>
        match parse_u32_simple(val) {
          Some(s) =>
            if s >= 0 && s <= 255 {
              worker_slot = s.to_byte()
            } else {
              return Err("--worker-slot must be in 0..255")
            }
          None => return Err("invalid --worker-slot=\{val}")
        }
      "listen" => listen_udp = val.to_owned()
      "worker-addrs" => worker_addrs = split_csv(val)
      "public-uri" => public_uri = val.to_owned()
      "mesh-listen" => mesh_listen_udp = val.to_owned()
      "mesh-advertise" => mesh_advertise = val.to_owned()
      "mesh-sni" => mesh_sni = val.to_owned()
      "loop-listen" => {
        let ll = val.to_owned()
        if !ll.is_empty() && !is_loopback_bind_addr(ll) {
          return Err("--loop-listen must bind strictly to a loopback address")
        }
        loop_listen_tcp = ll
      }
      "sibling-loops" =>
        match parse_sibling_loops(val) {
          Ok(parsed) => sibling_loops = parsed
          Err(msg) => return Err(msg)
        }
      "supervisor-ctrl" => supervisor_ctrl_tcp = val.to_owned()
      "proxy-return" => proxy_return_udp = val.to_owned()
      "admin-http" => admin_http = val.to_owned()
      "ws-listen" => ws_listen_tcp = val.to_owned()
      "tls-cert-file" => tls_cert_file = val.to_owned()
      "tls-key-file" => tls_key_file = val.to_owned()
      "allow-private-webhooks" =>
        allow_private_webhooks = val == "true" || val == "1"
      "enable-debug-http" => enable_debug_http = val == "true" || val == "1"
      "metrics-token-file" =>
        if val.is_empty() {
          return Err("--metrics-token-file must not be empty")
        } else {
          metrics_token_file = val.to_owned()
        }
      "admin-token-file" =>
        if !val.is_empty() {
          admin_token_file = val.to_owned()
        } else {
          return Err("--admin-token-file must not be empty")
        }
      "imquic-legacy-goaway" =>
        match val {
          "true" => imquic_legacy_goaway = true
          "false" => imquic_legacy_goaway = false
          _ => return Err("--imquic-legacy-goaway must be true or false")
        }
      "drain-grace-ms" =>
        match parse_u32_simple(val) {
          Some(ms) if ms >= 0 && ms <= 300_000 => drain_grace_ms = ms
          _ => return Err("--drain-grace-ms must be in 0..300000")
        }
      "cluster" =>
        if val == "standalone" {
          cluster_kind = StandaloneDir
        } else if val == "etcd" {
          cluster_kind = EtcdDir
        } else if val == "redis" {
          cluster_kind = RedisDir
        } else if val == "gossip" {
          cluster_kind = GossipDir
        } else {
          return Err(
            "invalid --cluster=\{val} (expected standalone|etcd|redis|gossip)",
          )
        }
      "cluster-endpoints" => cluster_endpoints = split_csv(val)
      "gossip-listen" => gossip_listen_udp = val.to_owned()
      "redis-username" => redis_username = val.to_owned()
      "redis-password-file" =>
        if !val.is_empty() {
          redis_password_file = val.to_owned()
        } else {
          return Err("--redis-password-file must not be empty")
        }
      "cluster-secret-file" =>
        if !val.is_empty() {
          cluster_secret_file = val.to_owned()
        } else {
          return Err("--cluster-secret-file must not be empty")
        }
      "etcd-token-file" =>
        if !val.is_empty() {
          etcd_token_file = val.to_owned()
        } else {
          return Err("--etcd-token-file must not be empty")
        }
      "cert-seed-file" =>
        if !val.is_empty() {
          cert_seed_file = val.to_owned()
        } else {
          return Err("--cert-seed-file must not be empty")
        }
      "auth-jwt-secret-file" =>
        if !val.is_empty() {
          auth_jwt_secret_file = val.to_owned()
        } else {
          return Err("--auth-jwt-secret-file must not be empty")
        }
      "auth-jwt-ed25519-pub-file" =>
        if !val.is_empty() {
          auth_jwt_ed25519_pub_file = val.to_owned()
        } else {
          return Err("--auth-jwt-ed25519-pub-file must not be empty")
        }
      "secrets-from-stdin" => secrets_from_stdin = val == "true" || val == "1"
      "ebpf-sock" => ebpf_sock_name = val.to_owned()
      "webhook-secret-file" =>
        if !val.is_empty() {
          webhook_secret_file = val.to_owned()
        } else {
          return Err("--webhook-secret-file must not be empty")
        }
      "admin-token"
      | "redis-password"
      | "cluster-secret"
      | "etcd-token"
      | "cert-seed"
      | "auth-jwt-secret"
      | "webhook-secret" =>
        return Err(
          "--\{key} is forbidden on the command line to prevent process argv exposure; set LUNACAST_* environment variable or --\{key}-file=<path>",
        )
      "trusted-cert-files" => trusted_cert_files = split_csv(val)
      "allowed-origins" => allowed_origins = split_csv(val)
      "require-origin" => {
        require_origin = val == "true" || val == "1"
        require_origin_explicit = true
      }
      "auto-room-catalog" => auto_room_catalog = val == "true" || val == "1"
      "gossip-room-catalog" =>
        if val == "true" || val == "1" {
          gossip_room_catalog = true
        } else if val == "false" || val == "0" {
          gossip_room_catalog = false
        } else {
          return Err("--gossip-room-catalog expects true or false")
        }
      "allow-unauthenticated" =>
        allow_unauthenticated = val == "true" || val == "1"
      "allow-insecure-transport" =>
        allow_insecure_transport = val == "true" || val == "1"
      "auth-required-root" => auth_required_root = val.to_owned()
      "auth-issuer" => auth_issuer = val.to_owned()
      "auth-audience" => auth_audience = val.to_owned()
      "revocation-file" =>
        if val.is_empty() {
          return Err("--revocation-file requires a path")
        } else {
          revocation_file = val.to_owned()
        }
      "cascade-link-cost" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 1 && n <= 100_000 =>
            cascade_link_cost = n.reinterpret_as_uint()
          _ => return Err("--cascade-link-cost must be in 1..100000")
        }
      "cascade-reannounce" => cascade_reannounce = val == "true" || val == "1"
      "cascade-reannounce-holddown-ms" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 100 && n <= 60_000 =>
            cascade_reannounce_holddown_ms = n
          _ =>
            return Err("--cascade-reannounce-holddown-ms must be in 100..60000")
        }
      "max-client-connections" =>
        match parse_u32_simple(val) {
          Some(n) if n <= 65_535 => max_client_connections = n
          _ => return Err("--max-client-connections must be in 0..65535")
        }
      "max-ingress-bps" =>
        match parse_u32_simple(val) {
          Some(n) => max_ingress_bps = n
          _ => return Err("--max-ingress-bps must be in 0..2147483647")
        }
      "max-rooms-per-node" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 1 && n <= 65_535 => max_rooms_per_node = n
          _ => return Err("--max-rooms-per-node must be in 1..65535")
        }
      "max-participants-per-room" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 1 && n <= 65_535 => max_participants_per_room = n
          _ => return Err("--max-participants-per-room must be in 1..65535")
        }
      "max-publish-ops-per-track" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 0 && n <= 1_000_000 => max_publish_ops_per_track = n
          _ => return Err("--max-publish-ops-per-track must be in 0..1000000")
        }
      "node-cache-mib" =>
        match parse_u32_simple(val[:]) {
          Some(n) if n <= 1_048_576 => node_cache_mib = n
          _ => return Err("--node-cache-mib must be in 0..1048576")
        }
      "max-catalog-bytes" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 4_096 && n <= 16_777_216 => max_catalog_bytes = n
          _ => return Err("--max-catalog-bytes must be in 4096..16777216")
        }
      "admin-rate-limit-rpm" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 0 && n <= 100_000 => admin_rate_limit_rpm = n
          _ => return Err("--admin-rate-limit-rpm must be in 0..100000")
        }
      "quic-engine" =>
        quic_engine = @driver.QuicEngine::parse(val.to_owned()) catch {
          Failure::Failure(msg) => return Err(msg)
          err => return Err(err.to_string())
        }
      "quic-cc" =>
        quic_cc = Some(@driver.QuicCongestion::parse(val.to_owned())) catch {
          Failure::Failure(msg) => return Err(msg)
          err => return Err(err.to_string())
        }
      "server-mode" =>
        match val.to_owned().to_lower() {
          "sfu" => server_mode = Sfu
          "relay" => server_mode = Relay
          _ => return Err("--server-mode must be 'sfu' or 'relay'")
        }
      "log-format" =>
        match val.to_owned().to_lower() {
          "text" => log_format = Text
          "json" => log_format = Json
          _ => return Err("--log-format must be 'text' or 'json'")
        }
      "wt-max-sessions" =>
        match parse_u32_simple(val) {
          Some(n) if n >= 1 && n <= 16 => wt_max_sessions = n.to_uint64()
          _ => return Err("--wt-max-sessions must be in 1..16")
        }
      "agent-dispatch-webhook" => agent_dispatch_webhook = val.to_owned()
      _ => return Err("unknown flag: --\{key}")
    }
  }

  if quic_engine != MoonQuic {
    if role == Router ||
      (role == Standalone && workers > 1) ||
      dispatch != Pure ||
      !proxy_return_udp.is_empty() ||
      !ebpf_sock_name.is_empty() {
      return Err(
        "--quic-engine requires a direct listener. CID routing and eBPF require moonquic",
      )
    }
    if quic_engine == MsQuic && quic_cc == Some(NewReno) {
      return Err("msquic does not support --quic-cc=newreno")
    }
  }
  if node_id_from_host {
    match resolve_auto_node_id() {
      Ok(nid) => node_id = nid
      Err(msg) => return Err(msg)
    }
  }

  if !require_origin_explicit && !allowed_origins.is_empty() {
    require_origin = true
  }

  if validate_ws_tls(
      ws_listen_tcp,
      tls_cert_file,
      tls_key_file,
      wss_accept is Some(_),
    )
    is Err(message) {
    return Err(message)
  }
  Ok({
    role,
    dispatch,
    ebpf_fallback_pure,
    node_id,
    workers,
    worker_slot,
    listen_udp,
    worker_addrs,
    public_uri,
    mesh_listen_udp,
    mesh_advertise,
    mesh_sni,
    loop_listen_tcp,
    sibling_loops,
    supervisor_ctrl_tcp,
    proxy_return_udp,
    admin_http,
    ws_listen_tcp,
    tls_cert_file,
    tls_key_file,
    enable_debug_http,
    admin_token,
    admin_token_file,
    metrics_token: "",
    metrics_token_file,
    drain_grace_ms,
    imquic_legacy_goaway,
    cluster_kind,
    cluster_endpoints,
    gossip_listen_udp,
    redis_username,
    redis_password,
    redis_password_file,
    cluster_secret,
    cluster_secret_file,
    local_l2_secret,
    etcd_token,
    etcd_token_file,
    cert_seed,
    cert_seed_file,
    trusted_cert_files,
    trusted_cert_ders: [],
    allowed_origins,
    require_origin,
    high_throughput,
    quic_cc,
    quic_engine,
    auth_jwt_secret,
    auth_jwt_secret_file,
    auth_jwt_ed25519_pub,
    auth_jwt_ed25519_pub_file,
    auth_required_root,
    auth_issuer,
    auth_audience,
    revocation_file,
    allow_unauthenticated,
    webhook_secret,
    webhook_secret_file,
    allow_private_webhooks,
    allow_insecure_transport,
    auto_room_catalog,
    gossip_room_catalog,
    cid_subkey: base.cid_subkey,
    public_cert_subseed: base.public_cert_subseed,
    mesh_cert_subseed: base.mesh_cert_subseed,
    secrets_from_stdin,
    ebpf_sock_name,
    mesh_leaf_cert_der: base.mesh_leaf_cert_der,
    mesh_ca_cert_der: base.mesh_ca_cert_der,
    cascade_link_cost,
    cascade_reannounce,
    cascade_reannounce_holddown_ms,
    max_rooms_per_node,
    max_client_connections,
    max_ingress_bps,
    max_participants_per_room,
    max_publish_ops_per_track,
    max_catalog_bytes,
    node_cache_mib,
    admin_rate_limit_rpm,
    server_mode,
    log_format,
    wt_max_sessions,
    agent_dispatch_webhook,
  })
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
