///|
/// Validated configuration domain types, hex helpers, and domain-separated KDFs (`server/config.mbt`).
/// CLI flag parsing, environment secret ingestion, and file secret loading live in `config_parse.mbt`.

///|
#derive(Eq, Debug)
pub(all) enum ServerRole {
  Standalone
  Router
  Worker
}

///|
#derive(Eq, Debug)
pub(all) enum DispatchMode {
  Pure
  Ebpf
}

///|
#derive(Eq, Debug)
pub(all) enum DirectoryKind {
  StandaloneDir
  EtcdDir
  RedisDir
  GossipDir
}

///|
#derive(Eq, Debug)
pub(all) enum ServerMode {
  Sfu
  Relay
}

///|
#derive(Eq, Debug)
pub(all) enum LogFormat {
  Text
  Json
}

///|
/// Validated server configuration keeping runtime secrets (`cluster_secret`, `cert_seed`,
/// `admin_token`, `redis_password`, `auth_jwt_secret`, `webhook_secret`) strictly private.
struct LunaCastConfig {
  role : ServerRole
  dispatch : DispatchMode
  ebpf_fallback_pure : Bool
  node_id : UInt16
  workers : Int32
  worker_slot : Byte
  listen_udp : String
  worker_addrs : Array[String]
  public_uri : String
  mesh_listen_udp : String
  mesh_advertise : String
  mesh_sni : String
  loop_listen_tcp : String
  sibling_loops : Array[(Byte, String)]
  supervisor_ctrl_tcp : String
  proxy_return_udp : String
  admin_http : String
  ws_listen_tcp : String
  tls_cert_file : String
  tls_key_file : String
  enable_debug_http : Bool
  admin_token : String
  admin_token_file : String
  metrics_token : String
  metrics_token_file : String
  drain_grace_ms : Int32
  imquic_legacy_goaway : Bool
  cluster_kind : DirectoryKind
  cluster_endpoints : Array[String]
  gossip_listen_udp : String
  redis_username : String
  redis_password : String
  redis_password_file : String
  cluster_secret : Bytes
  cluster_secret_file : String
  local_l2_secret : Bytes
  etcd_token : String
  etcd_token_file : String
  cert_seed : Bytes
  cert_seed_file : String
  /// PEM/DER public certificate files of trusted cluster mesh peers (NEVER private keys/seeds).
  trusted_cert_files : Array[String]
  /// In-memory DER public certificates of trusted cluster mesh peers (used by tests & API callers).
  trusted_cert_ders : Array[Bytes]
  allowed_origins : Array[String]
  require_origin : Bool
  high_throughput : Bool
  quic_cc : @driver.QuicCongestion?
  quic_engine : @driver.QuicEngine
  auth_jwt_secret : Bytes
  auth_jwt_secret_file : String
  auth_jwt_ed25519_pub : Bytes
  auth_jwt_ed25519_pub_file : String
  auth_required_root : String
  auth_issuer : String
  auth_audience : String
  revocation_file : String
  allow_unauthenticated : Bool
  webhook_secret : Bytes
  webhook_secret_file : String
  allow_private_webhooks : Bool
  allow_insecure_transport : Bool
  auto_room_catalog : Bool
  gossip_room_catalog : Bool
  cid_subkey : Bytes
  public_cert_subseed : Bytes
  mesh_cert_subseed : Bytes
  secrets_from_stdin : Bool
  ebpf_sock_name : String
  mesh_leaf_cert_der : Bytes
  mesh_ca_cert_der : Bytes
  cascade_link_cost : UInt32
  cascade_reannounce : Bool
  cascade_reannounce_holddown_ms : Int32
  max_rooms_per_node : Int32
  max_client_connections : Int32
  max_ingress_bps : Int32
  max_participants_per_room : Int32
  max_publish_ops_per_track : Int32
  max_catalog_bytes : Int32
  node_cache_mib : Int32
  admin_rate_limit_rpm : Int32
  server_mode : ServerMode
  log_format : LogFormat
  wt_max_sessions : UInt64
  agent_dispatch_webhook : String
}

///|
pub fn LunaCastConfig::server_mode(self : LunaCastConfig) -> ServerMode {
  self.server_mode
}

///|
pub fn LunaCastConfig::log_format(self : LunaCastConfig) -> LogFormat {
  self.log_format
}

///|
pub fn LunaCastConfig::wt_max_sessions(self : LunaCastConfig) -> UInt64 {
  self.wt_max_sessions
}

///|
pub fn LunaCastConfig::agent_dispatch_webhook(self : LunaCastConfig) -> String {
  self.agent_dispatch_webhook
}

///|
pub fn LunaCastConfig::role(self : LunaCastConfig) -> ServerRole {
  self.role
}

///|
pub fn LunaCastConfig::dispatch(self : LunaCastConfig) -> DispatchMode {
  self.dispatch
}

///|
pub fn LunaCastConfig::node_id(self : LunaCastConfig) -> UInt16 {
  self.node_id
}

///|
pub fn LunaCastConfig::workers(self : LunaCastConfig) -> Int32 {
  self.workers
}

///|
pub fn LunaCastConfig::worker_slot(self : LunaCastConfig) -> Byte {
  self.worker_slot
}

///|
pub fn LunaCastConfig::listen_udp(self : LunaCastConfig) -> String {
  self.listen_udp
}

///|
pub fn LunaCastConfig::worker_addrs(self : LunaCastConfig) -> Array[String] {
  self.worker_addrs.copy()
}

///|
pub fn LunaCastConfig::allowed_origins(self : LunaCastConfig) -> Array[String] {
  self.allowed_origins.copy()
}

///|
pub fn LunaCastConfig::require_origin(self : LunaCastConfig) -> Bool {
  self.require_origin
}

///|
pub fn LunaCastConfig::cluster_kind(self : LunaCastConfig) -> DirectoryKind {
  self.cluster_kind
}

///|
pub fn LunaCastConfig::cluster_endpoints(
  self : LunaCastConfig,
) -> Array[String] {
  self.cluster_endpoints.copy()
}

///|
pub fn LunaCastConfig::high_throughput(self : LunaCastConfig) -> Bool {
  self.high_throughput
}

///|
/// Backward-compatible MoonQUIC controller. Use quic_cc_name() for the
/// effective controller across engines, including native Cubic defaults.
pub fn LunaCastConfig::quic_cc(self : LunaCastConfig) -> @driver.QuicCongestion {
  self.quic_cc.unwrap_or(NewReno)
}

///|
pub fn LunaCastConfig::quic_engine(self : LunaCastConfig) -> @driver.QuicEngine {
  self.quic_engine
}

///|
pub fn LunaCastConfig::quic_cc_name(self : LunaCastConfig) -> String {
  match self.quic_cc {
    Some(cc) => cc.name()
    None =>
      match self.quic_engine {
        MsQuic | Quiche => "cubic"
        _ => "newreno"
      }
  }
}

///|
pub fn LunaCastConfig::allow_unauthenticated(self : LunaCastConfig) -> Bool {
  self.allow_unauthenticated
}

///|
pub fn LunaCastConfig::enable_debug_http(self : LunaCastConfig) -> Bool {
  self.enable_debug_http
}

///|
fn LunaCastConfig::validate_meeting_entry(
  self : LunaCastConfig,
) -> Result[Unit, String] {
  let external_ws = !self.ws_listen_tcp.is_empty() &&
    !is_loopback_bind_addr(self.ws_listen_tcp)
  let external_room = self.server_mode == Sfu &&
    self.auto_room_catalog &&
    (external_ws || !is_loopback_bind_addr(self.listen_udp))
  if external_room || external_ws {
    if !self.require_origin || self.allowed_origins.is_empty() {
      return Err(
        "public browser listeners require --allowed-origins and --require-origin=true",
      )
    }
    for origin in self.allowed_origins {
      if origin.contains("*") ||
        !(parse_origin_strict(origin[:]) is Some(("https", _, _))) {
        return Err("public browser listeners require explicit HTTPS origins")
      }
    }
  }
  if external_room {
    if self.auth_jwt_secret.is_empty() && self.auth_jwt_ed25519_pub.is_empty() {
      return Err("public SFU meetings require authentication")
    }
    if self.revocation_file.is_empty() {
      return Err("public meetings require a persistent --revocation-file")
    }
  }
  Ok(())
}

///|
fn validate_ws_tls(
  listen : String,
  cert : String,
  key : String,
  tls_available : Bool,
) -> Result[Unit, String] {
  if cert.is_empty() != key.is_empty() {
    return Err(
      "--tls-cert-file and --tls-key-file must both be provided together",
    )
  }
  if !listen.is_empty() && !cert.is_empty() && !tls_available {
    return Err(
      "Native WSS requires server TLS, which is unavailable on this platform",
    )
  }
  Ok(())
}

///|
/// Enforce fail-closed runtime authentication invariants before starting any worker.
pub fn LunaCastConfig::validate_runtime_security(
  self : LunaCastConfig,
) -> Result[Unit, String] {
  if self.gossip_room_catalog &&
    (
      self.cluster_kind != GossipDir ||
      self.role != Standalone ||
      self.server_mode != Sfu ||
      !self.auto_room_catalog ||
      self.workers != 1 ||
      self.mesh_listen_udp.is_empty() ||
      self.cluster_endpoints.is_empty()
    ) {
    return Err(
      "--gossip-room-catalog requires a single-worker standalone SFU with --auto-room-catalog, --cluster=gossip, --cluster-endpoints and --mesh-listen",
    )
  }
  if validate_ws_tls(
      self.ws_listen_tcp,
      self.tls_cert_file,
      self.tls_key_file,
      wss_accept is Some(_),
    )
    is Err(message) {
    return Err(message)
  }
  let non_zero_worker_no_admin = self.role == Worker &&
    self.worker_slot != b'\x00' &&
    self.admin_http.is_empty()
  if !non_zero_worker_no_admin && self.admin_token.length() < 16 {
    return Err("admin_token must be >= 16 bytes")
  }
  if (!self.metrics_token_file.is_empty() || !self.metrics_token.is_empty()) &&
    (self.metrics_token.length() < 32 || self.metrics_token == self.admin_token) {
    return Err(
      "metrics token must be at least 32 characters and distinct from the admin token",
    )
  }
  if self.auth_issuer.is_empty() || self.auth_audience.is_empty() {
    return Err("JWT issuer and audience are required")
  }
  if !self.auth_jwt_secret.is_empty() && self.auth_jwt_secret.length() < 32 {
    return Err("auth_jwt_secret must be >= 32 bytes when enabled")
  }
  if !self.auth_jwt_ed25519_pub.is_empty() &&
    self.auth_jwt_ed25519_pub.length() != 32 {
    return Err("auth_jwt_ed25519_pub must be 32 bytes when enabled")
  }
  if !self.allow_insecure_transport {
    if !self.admin_http.is_empty() && !is_loopback_bind_addr(self.admin_http) {
      return Err(
        "--admin-http (\{self.admin_http}) is plaintext HTTP and must bind to loopback (127.0.0.1 / [::1]); use a TLS reverse proxy or pass --allow-insecure-transport=true on isolated networks",
      )
    }
    if !self.ws_listen_tcp.is_empty() &&
      !is_loopback_bind_addr(self.ws_listen_tcp) &&
      (self.tls_cert_file.is_empty() || self.tls_key_file.is_empty()) {
      return Err(
        "--ws-listen (\{self.ws_listen_tcp}) on a non-loopback address requires --tls-cert-file and --tls-key-file for WSS TLS (or --allow-insecure-transport=true for local testing)",
      )
    }
    if self.role != Router && self.validate_meeting_entry() is Err(message) {
      return Err(message)
    }
    for ep in self.cluster_endpoints {
      if self.cluster_kind == EtcdDir {
        let tls = ep.has_prefix("https://")
        if !tls && !ep.has_prefix("http://") {
          return Err(
            "etcd endpoints require an explicit https:// or loopback http:// scheme",
          )
        }
        let authority = if tls { ep[8:] } else { ep[7:] }
        guard parse_host_port_strict(authority) is Some((host, _)) else {
          return Err("invalid etcd endpoint authority")
        }
        if !tls && !is_loopback_destination(host) {
          return Err("non-loopback etcd endpoints require https://")
        }
      } else if self.cluster_kind == RedisDir {
        let parsed = Some(@cluster.parse_redis_endpoint(ep)) catch { _ => None }
        guard parsed is Some((tls, host, _)) else {
          return Err("invalid Redis host:port")
        }
        if !tls && !is_loopback_destination(host) {
          return Err("non-loopback Redis endpoints require rediss://")
        }
      }
    }
  }
  if self.role == Router {
    return Ok(())
  }
  if !self.agent_dispatch_webhook.is_empty() &&
    self.worker_slot == b'\x00' &&
    !self.webhook_key_permitted(self.agent_dispatch_webhook) {
    return Err(
      "agent dispatch requires a dedicated webhook signing key of at least 32 bytes",
    )
  }
  if validate_agent_dispatch_webhook_syntax(
      self.agent_dispatch_webhook,
      self.allow_private_webhooks,
    )
    is Err(ad_err) {
    return Err(ad_err)
  }
  let has_auth_key = self.auth_jwt_secret.length() >= 32 ||
    self.auth_jwt_ed25519_pub.length() == 32
  if !has_auth_key {
    if !self.auth_required_root.is_empty() {
      return Err(
        "--auth-required-root requires LUNACAST_AUTH_JWT_SECRET / --auth-jwt-secret-file or LUNACAST_AUTH_JWT_ED25519_PUB",
      )
    }
    if !self.allow_unauthenticated {
      return Err(
        "authentication is fail-closed by default: configure LUNACAST_AUTH_JWT_SECRET / --auth-jwt-secret-file / LUNACAST_AUTH_JWT_ED25519_PUB, or explicitly pass --allow-unauthenticated=true for local development",
      )
    }
  }
  Ok(())
}

///|
fn hex_nibble(c : Int32) -> Int32 {
  if c >= 48 && c <= 57 {
    c - 48
  } else if c >= 97 && c <= 102 {
    c - 87
  } else if c >= 65 && c <= 70 {
    c - 55
  } else {
    -1
  }
}

///|
pub fn encode_hex_bytes(b : BytesView) -> String {
  let hex = b"0123456789abcdef"
  let sb = StringBuilder(capacity=b.length() * 2)
  for i = 0; i < b.length(); i = i + 1 {
    let v = b.unsafe_get(i).to_int()
    sb.write_char(hex.unsafe_get(v >> 4).to_int().unsafe_to_char())
    sb.write_char(hex.unsafe_get(v & 0x0F).to_int().unsafe_to_char())
  }
  sb.to_string()
}

///|
pub fn decode_hex_bytes(hex : StringView) -> Bytes? {
  if hex.length() == 0 || hex.length() % 2 != 0 {
    return None
  }
  let n = hex.length() / 2
  let buf = Buffer(capacity=n)
  let chars : Array[Int32] = Array(capacity=hex.length())
  for ch in hex {
    chars.push(ch.to_int())
  }
  if chars.length() != hex.length() {
    return None
  }
  for i = 0; i < n; i = i + 1 {
    let hi = hex_nibble(chars[i * 2])
    let lo = hex_nibble(chars[i * 2 + 1])
    if hi < 0 || lo < 0 {
      return None
    }
    buf.write_byte(((hi << 4) | lo).to_byte())
  }
  Some(buf.to_bytes())
}

///|
pub fn LunaCastConfig::default() -> LunaCastConfig raise {
  let secret = @driver.crypto_rand(32)
  let cert_seed = @driver.crypto_rand(32)
  let admin_tok = encode_hex_bytes(@driver.crypto_rand(16)[:])
  {
    role: Standalone,
    dispatch: Pure,
    ebpf_fallback_pure: false,
    node_id: 1,
    workers: 1,
    worker_slot: b'\x00',
    listen_udp: "127.0.0.1:4433",
    worker_addrs: [],
    public_uri: "",
    mesh_listen_udp: "",
    mesh_advertise: "",
    mesh_sni: "localhost",
    loop_listen_tcp: "127.0.0.1:0",
    sibling_loops: [],
    supervisor_ctrl_tcp: "",
    proxy_return_udp: "",
    admin_http: "",
    ws_listen_tcp: "",
    tls_cert_file: "",
    tls_key_file: "",
    enable_debug_http: false,
    admin_token: admin_tok,
    admin_token_file: "",
    metrics_token: "",
    metrics_token_file: "",
    drain_grace_ms: 3000,
    imquic_legacy_goaway: false,
    cluster_kind: StandaloneDir,
    cluster_endpoints: [],
    gossip_listen_udp: "127.0.0.1:0",
    redis_username: "",
    redis_password: "",
    redis_password_file: "",
    cluster_secret: secret,
    cluster_secret_file: "",
    local_l2_secret: b"",
    etcd_token: "",
    etcd_token_file: "",
    cert_seed,
    cert_seed_file: "",
    trusted_cert_files: [],
    trusted_cert_ders: [],
    allowed_origins: [],
    require_origin: false,
    high_throughput: false,
    quic_cc: None,
    quic_engine: MoonQuic,
    auth_jwt_secret: b"",
    auth_jwt_secret_file: "",
    auth_jwt_ed25519_pub: b"",
    auth_jwt_ed25519_pub_file: "",
    auth_required_root: "",
    auth_issuer: "lunacast",
    auth_audience: "lunacast-moq",
    revocation_file: "",
    allow_unauthenticated: false,
    webhook_secret: b"",
    webhook_secret_file: "",
    allow_private_webhooks: false,
    allow_insecure_transport: false,
    auto_room_catalog: false,
    gossip_room_catalog: false,
    cid_subkey: b"",
    public_cert_subseed: b"",
    mesh_cert_subseed: b"",
    secrets_from_stdin: false,
    ebpf_sock_name: "",
    mesh_leaf_cert_der: b"",
    mesh_ca_cert_der: b"",
    cascade_link_cost: @cluster.default_route_link_cost,
    cascade_reannounce: false,
    cascade_reannounce_holddown_ms: 2_000,
    max_rooms_per_node: 256,
    max_client_connections: 0,
    max_ingress_bps: 0,
    max_participants_per_room: 256,
    max_publish_ops_per_track: 0,
    max_catalog_bytes: 262_144,
    node_cache_mib: 0,
    admin_rate_limit_rpm: 120,
    server_mode: Sfu,
    log_format: Text,
    wt_max_sessions: 1UL,
    agent_dispatch_webhook: "",
  }
}

///|
/// Construct a modified `LunaCastConfig` while enforcing all domain invariants (`node_id >= 1`,
/// `workers` in `1..256`, `drain_grace_ms` in `0..300_000`, `cluster_secret >= 16 B`,
/// `cert_seed == 32 B`, `auth_jwt_secret` empty or `>= 32 B`, and defensive array copies).
pub fn LunaCastConfig::with_overrides(
  self : LunaCastConfig,
  role? : ServerRole,
  dispatch? : DispatchMode,
  ebpf_fallback_pure? : Bool,
  node_id? : UInt16,
  workers? : Int32,
  worker_slot? : Byte,
  listen_udp? : String,
  worker_addrs? : Array[String],
  public_uri? : String,
  mesh_listen_udp? : String,
  mesh_advertise? : String,
  mesh_sni? : String,
  loop_listen_tcp? : String,
  sibling_loops? : Array[(Byte, String)],
  supervisor_ctrl_tcp? : String,
  proxy_return_udp? : String,
  admin_http? : String,
  ws_listen_tcp? : String,
  tls_cert_file? : String,
  tls_key_file? : String,
  enable_debug_http? : Bool,
  admin_token? : String,
  drain_grace_ms? : Int32,
  imquic_legacy_goaway? : Bool,
  cluster_kind? : DirectoryKind,
  cluster_endpoints? : Array[String],
  gossip_listen_udp? : String,
  redis_username? : String,
  redis_password? : String,
  cluster_secret? : Bytes,
  cert_seed? : Bytes,
  trusted_cert_files? : Array[String],
  trusted_cert_ders? : Array[Bytes],
  allowed_origins? : Array[String],
  require_origin? : Bool,
  high_throughput? : Bool,
  quic_cc? : @driver.QuicCongestion,
  quic_engine? : @driver.QuicEngine,
  auth_jwt_secret? : Bytes,
  auth_jwt_ed25519_pub? : Bytes,
  auth_required_root? : String,
  auth_issuer? : String,
  auth_audience? : String,
  revocation_file? : String,
  allow_unauthenticated? : Bool,
  webhook_secret? : Bytes,
  allow_private_webhooks? : Bool,
  allow_insecure_transport? : Bool,
  auto_room_catalog? : Bool,
  gossip_room_catalog? : Bool,
  cascade_link_cost? : UInt32,
  cascade_reannounce? : Bool,
  cascade_reannounce_holddown_ms? : Int32,
  max_rooms_per_node? : Int32,
  max_client_connections? : Int32,
  max_ingress_bps? : Int32,
  max_participants_per_room? : Int32,
  max_publish_ops_per_track? : Int32,
  max_catalog_bytes? : Int32,
  node_cache_mib? : Int32,
  admin_rate_limit_rpm? : Int32,
  server_mode? : ServerMode,
  log_format? : LogFormat,
  wt_max_sessions? : UInt64,
  agent_dispatch_webhook? : String,
) -> LunaCastConfig raise {
  let nid = node_id.unwrap_or(self.node_id)
  if nid == 0 {
    raise Failure::Failure("node_id must be in 1..65535")
  }
  let w = workers.unwrap_or(self.workers)
  if w < 1 || w > 256 {
    raise Failure::Failure("workers must be in 1..256")
  }
  let dg = drain_grace_ms.unwrap_or(self.drain_grace_ms)
  if dg < 0 || dg > 300_000 {
    raise Failure::Failure("drain_grace_ms must be in 0..300000")
  }
  let lc = cascade_link_cost.unwrap_or(self.cascade_link_cost)
  if lc == 0U || lc > 100_000U {
    raise Failure::Failure("cascade_link_cost must be in 1..100000")
  }
  let cr = cascade_reannounce.unwrap_or(self.cascade_reannounce)
  let ch = cascade_reannounce_holddown_ms.unwrap_or(
    self.cascade_reannounce_holddown_ms,
  )
  if ch < 100 || ch > 60_000 {
    raise Failure::Failure(
      "cascade_reannounce_holddown_ms must be in 100..60000",
    )
  }
  let mr = max_rooms_per_node.unwrap_or(self.max_rooms_per_node)
  let clients = max_client_connections.unwrap_or(self.max_client_connections)
  let ingress = max_ingress_bps.unwrap_or(self.max_ingress_bps)
  if clients < 0 || clients > 65_535 || ingress < 0 {
    raise Failure::Failure("invalid client or ingress limit")
  }
  if mr < 1 || mr > 65_535 {
    raise Failure::Failure("max_rooms_per_node must be in 1..65535")
  }
  let mp = max_participants_per_room.unwrap_or(self.max_participants_per_room)
  if mp < 1 || mp > 65_535 {
    raise Failure::Failure("max_participants_per_room must be in 1..65535")
  }
  let mpo = max_publish_ops_per_track.unwrap_or(self.max_publish_ops_per_track)
  if mpo < 0 || mpo > 1_000_000 {
    raise Failure::Failure("max_publish_ops_per_track must be in 0..1000000")
  }
  let node_cache = node_cache_mib.unwrap_or(self.node_cache_mib)
  if node_cache < 0 || node_cache > 1_048_576 {
    raise Failure::Failure("node_cache_mib must be in 0..1048576")
  }
  let mcb = max_catalog_bytes.unwrap_or(self.max_catalog_bytes)
  if mcb < 4_096 || mcb > 16_777_216 {
    raise Failure::Failure("max_catalog_bytes must be in 4096..16777216")
  }
  let arl = admin_rate_limit_rpm.unwrap_or(self.admin_rate_limit_rpm)
  if arl < 0 || arl > 100_000 {
    raise Failure::Failure("admin_rate_limit_rpm must be in 0..100000")
  }
  let wtms = wt_max_sessions.unwrap_or(self.wt_max_sessions)
  if wtms < 1UL || wtms > 16UL {
    raise Failure::Failure("wt_max_sessions must be in 1..16")
  }
  let cs = cluster_secret.unwrap_or(self.cluster_secret)
  if cs.length() < 16 {
    raise Failure::Failure("cluster_secret must be >= 16 bytes")
  }
  let seed = cert_seed.unwrap_or(self.cert_seed)
  if seed.length() != 32 {
    raise Failure::Failure("cert_seed must be 32 bytes")
  }
  let jwt_sec = auth_jwt_secret.unwrap_or(self.auth_jwt_secret)
  if !jwt_sec.is_empty() && jwt_sec.length() < 32 {
    raise Failure::Failure("auth_jwt_secret must be >= 32 bytes when enabled")
  }
  let jwt_ed = auth_jwt_ed25519_pub.unwrap_or(self.auth_jwt_ed25519_pub)
  if !jwt_ed.is_empty() && jwt_ed.length() != 32 {
    raise Failure::Failure("auth_jwt_ed25519_pub must be 32 bytes when enabled")
  }
  let adm_tok = admin_token.unwrap_or(self.admin_token)
  if adm_tok.length() < 16 {
    raise Failure::Failure("admin_token must be >= 16 bytes")
  }
  let next_origins = match allowed_origins {
    Some(arr) => arr.copy()
    None => self.allowed_origins.copy()
  }
  let next_req_origin = match require_origin {
    Some(ro) => ro
    None =>
      if allowed_origins is Some(_) && !next_origins.is_empty() {
        true
      } else {
        self.require_origin
      }
  }
  {
    role: role.unwrap_or(self.role),
    dispatch: dispatch.unwrap_or(self.dispatch),
    ebpf_fallback_pure: ebpf_fallback_pure.unwrap_or(self.ebpf_fallback_pure),
    node_id: nid,
    workers: w,
    worker_slot: worker_slot.unwrap_or(self.worker_slot),
    listen_udp: listen_udp.unwrap_or(self.listen_udp),
    worker_addrs: match worker_addrs {
      Some(a) => a.copy()
      None => self.worker_addrs.copy()
    },
    public_uri: public_uri.unwrap_or(self.public_uri),
    mesh_listen_udp: mesh_listen_udp.unwrap_or(self.mesh_listen_udp),
    mesh_advertise: mesh_advertise.unwrap_or(self.mesh_advertise),
    mesh_sni: mesh_sni.unwrap_or(self.mesh_sni),
    loop_listen_tcp: loop_listen_tcp.unwrap_or(self.loop_listen_tcp),
    sibling_loops: match sibling_loops {
      Some(a) => a.copy()
      None => self.sibling_loops.copy()
    },
    supervisor_ctrl_tcp: supervisor_ctrl_tcp.unwrap_or(self.supervisor_ctrl_tcp),
    proxy_return_udp: proxy_return_udp.unwrap_or(self.proxy_return_udp),
    admin_http: admin_http.unwrap_or(self.admin_http),
    ws_listen_tcp: ws_listen_tcp.unwrap_or(self.ws_listen_tcp),
    tls_cert_file: tls_cert_file.unwrap_or(self.tls_cert_file),
    tls_key_file: tls_key_file.unwrap_or(self.tls_key_file),
    enable_debug_http: enable_debug_http.unwrap_or(self.enable_debug_http),
    admin_token: adm_tok,
    admin_token_file: self.admin_token_file,
    metrics_token: self.metrics_token,
    metrics_token_file: self.metrics_token_file,
    drain_grace_ms: dg,
    imquic_legacy_goaway: imquic_legacy_goaway.unwrap_or(
      self.imquic_legacy_goaway,
    ),
    cluster_kind: cluster_kind.unwrap_or(self.cluster_kind),
    cluster_endpoints: match cluster_endpoints {
      Some(a) => a.copy()
      None => self.cluster_endpoints.copy()
    },
    gossip_listen_udp: gossip_listen_udp.unwrap_or(self.gossip_listen_udp),
    redis_username: redis_username.unwrap_or(self.redis_username),
    redis_password: redis_password.unwrap_or(self.redis_password),
    redis_password_file: self.redis_password_file,
    cluster_secret: cs,
    cluster_secret_file: self.cluster_secret_file,
    local_l2_secret: self.local_l2_secret,
    etcd_token: self.etcd_token,
    etcd_token_file: self.etcd_token_file,
    cert_seed: seed,
    cert_seed_file: self.cert_seed_file,
    trusted_cert_files: match trusted_cert_files {
      Some(a) => a.copy()
      None => self.trusted_cert_files.copy()
    },
    trusted_cert_ders: match trusted_cert_ders {
      Some(a) => a.copy()
      None => self.trusted_cert_ders.copy()
    },
    allowed_origins: next_origins,
    require_origin: next_req_origin,
    high_throughput: high_throughput.unwrap_or(self.high_throughput),
    quic_cc: if quic_cc is Some(_) {
      quic_cc
    } else {
      self.quic_cc
    },
    quic_engine: quic_engine.unwrap_or(self.quic_engine),
    auth_jwt_secret: jwt_sec,
    auth_jwt_secret_file: self.auth_jwt_secret_file,
    auth_jwt_ed25519_pub: jwt_ed,
    auth_jwt_ed25519_pub_file: self.auth_jwt_ed25519_pub_file,
    auth_required_root: auth_required_root.unwrap_or(self.auth_required_root),
    auth_issuer: auth_issuer.unwrap_or(self.auth_issuer),
    auth_audience: auth_audience.unwrap_or(self.auth_audience),
    revocation_file: revocation_file.unwrap_or(self.revocation_file),
    allow_unauthenticated: allow_unauthenticated.unwrap_or(
      self.allow_unauthenticated,
    ),
    webhook_secret: webhook_secret.unwrap_or(self.webhook_secret),
    webhook_secret_file: self.webhook_secret_file,
    allow_private_webhooks: allow_private_webhooks.unwrap_or(
      self.allow_private_webhooks,
    ),
    allow_insecure_transport: allow_insecure_transport.unwrap_or(
      self.allow_insecure_transport,
    ),
    auto_room_catalog: auto_room_catalog.unwrap_or(self.auto_room_catalog),
    gossip_room_catalog: gossip_room_catalog.unwrap_or(self.gossip_room_catalog),
    cid_subkey: self.cid_subkey,
    public_cert_subseed: self.public_cert_subseed,
    mesh_cert_subseed: self.mesh_cert_subseed,
    secrets_from_stdin: self.secrets_from_stdin,
    ebpf_sock_name: self.ebpf_sock_name,
    mesh_leaf_cert_der: self.mesh_leaf_cert_der,
    mesh_ca_cert_der: self.mesh_ca_cert_der,
    cascade_link_cost: lc,
    cascade_reannounce: cr,
    cascade_reannounce_holddown_ms: ch,
    max_rooms_per_node: mr,
    max_client_connections: clients,
    max_ingress_bps: ingress,
    max_participants_per_room: mp,
    max_publish_ops_per_track: mpo,
    max_catalog_bytes: mcb,
    node_cache_mib: node_cache,
    admin_rate_limit_rpm: arl,
    server_mode: server_mode.unwrap_or(self.server_mode),
    log_format: log_format.unwrap_or(self.log_format),
    wt_max_sessions: wtms,
    agent_dispatch_webhook: agent_dispatch_webhook.unwrap_or(
      self.agent_dispatch_webhook,
    ),
  }
}

///|
/// Derive a domain-separated 64-bit `CidSecret` from `cluster_secret` via HMAC-SHA256 KDF.
pub fn cid_secret_from_cluster_secret(
  secret : BytesView,
  config_rotation~ : Byte = b'\x01',
) -> @cid.CidSecret {
  let sub = @cluster.derive_subkey(secret, b"lunacast-cid-v1"[:])
  let mut k = 0UL
  for i = 0; i < 8; i = i + 1 {
    k = (k << 8) | sub.unsafe_get(i).to_uint64()
  }
  @cid.CidSecret::new(k, config_rotation~)
}

///|
/// Return the effective `CidSecret` for a worker: uses pre-derived `cid_subkey` when spawned as
/// a least-privilege non-0 worker (so non-0 workers never hold raw `cluster_secret`), otherwise
/// derives from `cluster_secret`.
fn effective_cid_secret(
  cfg : LunaCastConfig,
  config_rotation~ : Byte = b'\x01',
) -> @cid.CidSecret {
  if cfg.cid_subkey.length() >= 8 {
    let mut k = 0UL
    for i = 0; i < 8; i = i + 1 {
      k = (k << 8) | cfg.cid_subkey.unsafe_get(i).to_uint64()
    }
    @cid.CidSecret::new(k, config_rotation~)
  } else {
    cid_secret_from_cluster_secret(cfg.cluster_secret[:], config_rotation~)
  }
}

///|
/// Derive a domain-separated 32-byte MAC key authenticating loopback UDP proxy envelopes.
pub fn proxy_auth_key_from_cluster_secret(secret : BytesView) -> Bytes {
  @cluster.derive_subkey(secret, b"lunacast-proxy-v1"[:])
}

///|
/// Return the effective secret for intra-node L2 Loopback TCP handshakes:
/// uses ephemeral per-boot `local_l2_secret` when spawned by Supervisor, or a domain-separated
/// subkey of `cluster_secret` in manual worker tests (never reusing raw `cluster_secret`).
fn effective_l2_secret(cfg : LunaCastConfig) -> Bytes {
  if cfg.local_l2_secret.length() >= 16 {
    cfg.local_l2_secret
  } else {
    @cluster.derive_subkey(cfg.cluster_secret[:], b"lunacast-l2-loop-v1"[:])
  }
}

///|
/// Return the effective MAC key for intra-node loopback UDP proxy envelopes:
/// uses ephemeral per-boot `local_l2_secret` when spawned by Supervisor.
fn effective_proxy_auth_key(cfg : LunaCastConfig) -> Bytes {
  if cfg.local_l2_secret.length() >= 16 {
    proxy_auth_key_from_cluster_secret(cfg.local_l2_secret[:])
  } else {
    proxy_auth_key_from_cluster_secret(cfg.cluster_secret[:])
  }
}

///|
/// Derive the effective Webhook HMAC-SHA256 signing key (never exposing raw `cluster_secret`).
pub fn webhook_signing_key(cfg : LunaCastConfig) -> Bytes {
  if !cfg.webhook_secret.is_empty() {
    cfg.webhook_secret
  } else {
    @cluster.derive_subkey(cfg.cluster_secret[:], b"lunacast-webhook-v1"[:])
  }
}
