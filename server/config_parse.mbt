///|
/// CLI flag parser, environment secret ingestion, dynamic hostname `node_id` derivation,
/// and mounted secret-file loader (`server/config_parse.mbt`).

///|
pub let version_string : String = "lunacast 0.1.0 (draft-ietf-moq-transport-23)"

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
  let mut drain_grace_ms = base.drain_grace_ms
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
  let mut auth_jwt_secret = base.auth_jwt_secret
  let mut auth_jwt_secret_file = base.auth_jwt_secret_file
  let mut auth_jwt_ed25519_pub = base.auth_jwt_ed25519_pub
  let mut auth_required_root = base.auth_required_root
  let mut allow_unauthenticated = base.allow_unauthenticated
  let mut webhook_secret = base.webhook_secret
  let mut webhook_secret_file = base.webhook_secret_file
  let mut allow_private_webhooks = base.allow_private_webhooks
  let mut auto_room_catalog = base.auto_room_catalog
  let mut mesh_advertise = base.mesh_advertise
  let mut tls_cert_file = base.tls_cert_file
  let mut tls_key_file = base.tls_key_file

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
    if jb.length() < 16 {
      return Err("LUNACAST_AUTH_JWT_SECRET must be >= 16 bytes")
    }
    auth_jwt_secret = jb
  }
  if @env.get_env_var("LUNACAST_AUTH_JWT_SECRET_HEX") is Some(env_jh) &&
    !env_jh.is_empty() {
    match decode_hex_bytes(env_jh[:]) {
      Some(b) if b.length() >= 16 => auth_jwt_secret = b
      _ =>
        return Err("LUNACAST_AUTH_JWT_SECRET_HEX must be valid hex >= 16 bytes")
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
      "admin-token-file" =>
        if !val.is_empty() {
          admin_token_file = val.to_owned()
        } else {
          return Err("--admin-token-file must not be empty")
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
      "allow-unauthenticated" =>
        allow_unauthenticated = val == "true" || val == "1"
      "auth-required-root" => auth_required_root = val.to_owned()
      _ => return Err("unknown flag: --\{key}")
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

  if tls_cert_file.is_empty() != tls_key_file.is_empty() {
    return Err(
      "--tls-cert-file and --tls-key-file must both be provided together",
    )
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
    drain_grace_ms,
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
    auth_jwt_secret,
    auth_jwt_secret_file,
    auth_jwt_ed25519_pub,
    auth_required_root,
    allow_unauthenticated,
    webhook_secret,
    webhook_secret_file,
    allow_private_webhooks,
    auto_room_catalog,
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

///|
async fn read_trimmed_secret_file(path : String) -> Result[String, String] {
  let text_opt = Some(@fs.read_file(path).text()) catch { _ => None }
  guard text_opt is Some(raw) else {
    return Err("failed to read secret file: \{path}")
  }
  let trimmed = trim_ascii_whitespace(raw).to_owned()
  if trimmed.is_empty() {
    return Err("secret file is empty: \{path}")
  }
  Ok(trimmed)
}

///|
/// Resolve any configured `*_file` secret paths (Kubernetes / systemd mounted secrets) into memory.
pub async fn LunaCastConfig::resolve_secret_files(
  self : LunaCastConfig,
) -> Result[LunaCastConfig, String] {
  let mut cluster_secret = self.cluster_secret
  let mut etcd_token = self.etcd_token
  let mut cert_seed = self.cert_seed
  let mut admin_token = self.admin_token
  let mut redis_password = self.redis_password
  let mut auth_jwt_secret = self.auth_jwt_secret
  let mut webhook_secret = self.webhook_secret
  if !self.cluster_secret_file.is_empty() {
    match read_trimmed_secret_file(self.cluster_secret_file) {
      Ok(hex_s) =>
        match decode_hex_bytes(hex_s[:]) {
          Some(b) if b.length() >= 16 => cluster_secret = b
          _ =>
            return Err(
              "cluster_secret_file (\{self.cluster_secret_file}) must contain valid hex >= 16 bytes",
            )
        }
      Err(msg) => return Err(msg)
    }
  }
  if !self.etcd_token_file.is_empty() {
    match read_trimmed_secret_file(self.etcd_token_file) {
      Ok(tok) => etcd_token = tok
      Err(msg) => return Err(msg)
    }
  }
  if !self.cert_seed_file.is_empty() {
    match read_trimmed_secret_file(self.cert_seed_file) {
      Ok(hex_s) =>
        match decode_hex_bytes(hex_s[:]) {
          Some(b) if b.length() == 32 => cert_seed = b
          _ =>
            return Err(
              "cert_seed_file (\{self.cert_seed_file}) must contain valid 64-char hex (32 bytes)",
            )
        }
      Err(msg) => return Err(msg)
    }
  }
  if !self.admin_token_file.is_empty() {
    match read_trimmed_secret_file(self.admin_token_file) {
      Ok(tok) => {
        if tok.length() < 16 {
          return Err(
            "admin_token_file (\{self.admin_token_file}) must be >= 16 bytes",
          )
        }
        admin_token = tok
      }
      Err(msg) => return Err(msg)
    }
  }
  if !self.redis_password_file.is_empty() {
    match read_trimmed_secret_file(self.redis_password_file) {
      Ok(pw) => redis_password = pw
      Err(msg) => return Err(msg)
    }
  }
  if !self.auth_jwt_secret_file.is_empty() {
    match read_trimmed_secret_file(self.auth_jwt_secret_file) {
      Ok(js) => {
        let jb = @cluster.string_to_utf8_bytes(js)
        if jb.length() < 16 {
          return Err(
            "auth_jwt_secret_file (\{self.auth_jwt_secret_file}) must be >= 16 bytes",
          )
        }
        auth_jwt_secret = jb
      }
      Err(msg) => return Err(msg)
    }
  }
  if !self.webhook_secret_file.is_empty() {
    match read_trimmed_secret_file(self.webhook_secret_file) {
      Ok(ws) => {
        let wb = @cluster.string_to_utf8_bytes(ws)
        if wb.length() < 16 {
          return Err(
            "webhook_secret_file (\{self.webhook_secret_file}) must be >= 16 bytes",
          )
        }
        webhook_secret = wb
      }
      Err(msg) => return Err(msg)
    }
  }
  Ok({
    ..self,
    cluster_secret,
    etcd_token,
    cert_seed,
    admin_token,
    redis_password,
    auth_jwt_secret,
    webhook_secret,
  })
}

///|
/// Run the standalone `--role=router` UDP CID front-end using the encapsulated `cluster_secret`.
pub async fn run_standalone_router(
  cfg : LunaCastConfig,
  on_ready~ : (@socket.Addr, @socket.Addr, Int32) -> Unit = (_, _, _) => (),
) -> Unit {
  let parsed_workers : Array[@socket.Addr] = Array(
    capacity=cfg.worker_addrs.length(),
  )
  for wa in cfg.worker_addrs {
    parsed_workers.push(@socket.Addr::parse(wa[:]))
  }
  let secret = cid_secret_from_cluster_secret(cfg.cluster_secret[:])
  let proxy_auth_key = proxy_auth_key_from_cluster_secret(cfg.cluster_secret[:])
  let router = @cascade.PureCidRouter::new(
    local_node=cfg.node_id,
    secret~,
    worker_addrs=parsed_workers,
    proxy_auth_key~,
  )
  defer router.set_draining(true)
  router.run(public_bind_addr=cfg.listen_udp, on_ready=(pub_a, ret_a) => {
    on_ready(pub_a, ret_a, parsed_workers.length())
  })
}

///|
pub fn cli_usage_text() -> String {
  "Usage: lunacast [OPTIONS]\n\n" +
  "Core options:\n" +
  "  --role=standalone|worker|router   Server role (default: standalone)\n" +
  "  --dispatch=pure|ebpf              Packet dispatch mode (default: pure)\n" +
  "  --node-id=<1..65535|auto>         Cluster node ID or 'auto' from hostname\n" +
  "  --node-id-from-hostname           Derive node ID from POD_NAME / HOSTNAME\n" +
  "  --workers=<1..256>                Worker count in standalone mode (default: 1)\n" +
  "  --listen=<ip:port>                Client QUIC/WebTransport UDP bind address\n" +
  "  --public-uri=<uri>                Advertised public URI for GOAWAY migration\n" +
  "  --mesh-listen=<ip:port>           Inter-node mTLS Raw QUIC UDP bind address\n" +
  "  --admin-http=<ip:port>            Authenticated HTTP admin/metrics bind address\n" +
  "  --ws-listen=<ip:port>             Dedicated WebSocket QMUX-v1 bind address\n" +
  "  --enable-debug-http=true|false    Toggle DX /announced & /fetch endpoints (default: false)\n" +
  "  --allow-unauthenticated=true|false Allow startup without JWT keys (dev only, default: false)\n" +
  "  --auto-room-catalog=true|false    Auto-synthesize room MSF catalog on PUBLISH\n" +
  "  --auth-required-root=<prefix>     Enforce scoped JWT root confinement prefix\n" +
  "  --cluster=standalone|etcd|redis|gossip\n" +
  "  --cluster-endpoints=<ep1,ep2,...> Directory endpoints or gossip seed peers\n" +
  "  --allowed-origins=<o1,o2,...>     WebTransport/HTTP Origin allowlist\n" +
  "  --high-throughput                 Enable benchmark QUIC flow-control profile\n" +
  "  -h, --help                        Print this help message and exit\n" +
  "  -V, --version                     Print version string and exit\n\n" +
  "Subcommands:\n" +
  "  lunacast token [OPTIONS]          Mint an HS256 / EdDSA room JWT (run 'lunacast token --help')"
}

///|
/// Load and X.509-validate trusted peer public certificates from `cfg.trusted_cert_files` plus
/// any in-memory `cfg.trusted_cert_ders` (always including `local_cert_der` for self-verification).
async fn load_trusted_peer_certs(
  cfg : LunaCastConfig,
  local_cert_der : Bytes,
) -> Array[Bytes] {
  let out : Array[Bytes] = [local_cert_der]
  for der in cfg.trusted_cert_ders {
    if !der.is_empty() {
      out.push(der)
    }
  }
  for path in cfg.trusted_cert_files {
    let raw = @fs.read_file(path).binary()
    let parsed = @driver.parse_trusted_certs(raw[:])
    for der in parsed {
      out.push(der)
    }
  }
  out
}
