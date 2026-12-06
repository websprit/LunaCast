///|
/// CLI configuration, environment-variable secret ingestion, hex codecs, and multi-worker /
/// multi-node topology descriptors for the unified `lunacast` single-binary server.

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
pub(all) struct LunaCastConfig {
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
  mesh_sni : String
  loop_listen_tcp : String
  sibling_loops : Array[(Byte, String)]
  supervisor_ctrl_tcp : String
  proxy_return_udp : String
  admin_http : String
  admin_token : String
  drain_grace_ms : Int32
  cluster_kind : DirectoryKind
  cluster_endpoints : Array[String]
  gossip_listen_udp : String
  redis_username : String
  redis_password : String
  cluster_secret : Bytes
  cert_seed : Bytes
  /// PEM/DER public certificate files of trusted cluster mesh peers (NEVER private keys/seeds).
  trusted_cert_files : Array[String]
  /// In-memory DER public certificates of trusted cluster mesh peers (used by tests & API callers).
  trusted_cert_ders : Array[Bytes]
  allowed_origins : Array[String]
  require_origin : Bool
  high_throughput : Bool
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
      Some(slot) if slot >= 0 && slot <= 255 =>
        out.push((slot.to_byte(), entry[at_pos + 1:].to_owned()))
      _ => return Err("invalid worker slot in --sibling-loops entry '\{entry}'")
    }
  }
  Ok(out)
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
    mesh_sni: "localhost",
    loop_listen_tcp: "127.0.0.1:0",
    sibling_loops: [],
    supervisor_ctrl_tcp: "",
    proxy_return_udp: "",
    admin_http: "",
    admin_token: admin_tok,
    drain_grace_ms: 3000,
    cluster_kind: StandaloneDir,
    cluster_endpoints: [],
    gossip_listen_udp: "127.0.0.1:0",
    redis_username: "",
    redis_password: "",
    cluster_secret: secret,
    cert_seed,
    trusted_cert_files: [],
    trusted_cert_ders: [],
    allowed_origins: [],
    require_origin: false,
    high_throughput: false,
  }
}

///|
/// Parse command-line flags (`--key=value`) and environment secrets (`LUNACAST_*`) into
/// `LunaCastConfig`. Sensitive values (`LUNACAST_CLUSTER_SECRET`, `LUNACAST_CERT_SEED`,
/// `LUNACAST_ADMIN_TOKEN`, `LUNACAST_REDIS_PASSWORD`) are read from environment variables first
/// so multi-process supervisors never leak credentials into process `argv` (`ps aux`).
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
  let mut admin_token = base.admin_token
  let mut drain_grace_ms = base.drain_grace_ms
  let mut cluster_kind = base.cluster_kind
  let mut cluster_endpoints = base.cluster_endpoints
  let mut gossip_listen_udp = base.gossip_listen_udp
  let mut redis_username = base.redis_username
  let mut redis_password = base.redis_password
  let mut cluster_secret = base.cluster_secret
  let mut cert_seed = base.cert_seed
  let mut trusted_cert_files = base.trusted_cert_files
  let mut allowed_origins = base.allowed_origins
  let mut require_origin = base.require_origin
  let mut require_origin_explicit = false
  let mut high_throughput = base.high_throughput

  // 1. Ingest sensitive configuration from environment variables (never exposed in argv).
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
    admin_token = env_tok
  }
  if @env.get_env_var("LUNACAST_REDIS_PASSWORD") is Some(env_rp) &&
    !env_rp.is_empty() {
    redis_password = env_rp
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
      "node-id" =>
        match parse_u32_simple(val) {
          Some(v) =>
            if v >= 1 && v <= 65_535 {
              node_id = v.to_uint16()
            } else {
              return Err("--node-id must be in 1..65535")
            }
          None => return Err("invalid --node-id=\{val}")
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
      "mesh-sni" => mesh_sni = val.to_owned()
      "loop-listen" => loop_listen_tcp = val.to_owned()
      "sibling-loops" =>
        match parse_sibling_loops(val) {
          Ok(parsed) => sibling_loops = parsed
          Err(msg) => return Err(msg)
        }
      "supervisor-ctrl" => supervisor_ctrl_tcp = val.to_owned()
      "proxy-return" => proxy_return_udp = val.to_owned()
      "admin-http" => admin_http = val.to_owned()
      "admin-token" => admin_token = val.to_owned()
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
      "redis-password" => redis_password = val.to_owned()
      "cluster-secret" =>
        match decode_hex_bytes(val) {
          Some(b) =>
            if b.length() >= 16 {
              cluster_secret = b
            } else {
              return Err("--cluster-secret must decode to >= 16 bytes")
            }
          None => return Err("invalid hex in --cluster-secret")
        }
      "cert-seed" =>
        match decode_hex_bytes(val) {
          Some(b) =>
            if b.length() == 32 {
              cert_seed = b
            } else {
              return Err("--cert-seed must decode to 32 bytes (64 hex chars)")
            }
          None => return Err("invalid hex in --cert-seed")
        }
      "trusted-cert-files" => trusted_cert_files = split_csv(val)
      "allowed-origins" => allowed_origins = split_csv(val)
      "require-origin" => {
        require_origin = val == "true" || val == "1"
        require_origin_explicit = true
      }
      _ => return Err("unknown flag: --\{key}")
    }
  }

  if !require_origin_explicit && !allowed_origins.is_empty() {
    require_origin = true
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
    mesh_sni,
    loop_listen_tcp,
    sibling_loops,
    supervisor_ctrl_tcp,
    proxy_return_udp,
    admin_http,
    admin_token,
    drain_grace_ms,
    cluster_kind,
    cluster_endpoints,
    gossip_listen_udp,
    redis_username,
    redis_password,
    cluster_secret,
    cert_seed,
    trusted_cert_files,
    trusted_cert_ders: [],
    allowed_origins,
    require_origin,
    high_throughput,
  })
}

///|
pub let version_string : String = "lunacast 0.1.0 (draft-ietf-moq-transport-23)"

///|
pub fn cli_usage_text() -> String {
  "Usage: lunacast [OPTIONS]\n\n" +
  "Core options:\n" +
  "  --role=standalone|worker|router   Server role (default: standalone)\n" +
  "  --dispatch=pure|ebpf              Packet dispatch mode (default: pure)\n" +
  "  --node-id=<1..65535>              Cluster node ID (default: 1)\n" +
  "  --workers=<1..256>                Worker count in standalone mode (default: 1)\n" +
  "  --listen=<ip:port>                Client QUIC/WebTransport UDP bind address\n" +
  "  --public-uri=<uri>                Advertised public URI for GOAWAY migration\n" +
  "  --mesh-listen=<ip:port>           Inter-node mTLS Raw QUIC UDP bind address\n" +
  "  --admin-http=<ip:port>            Authenticated HTTP admin/metrics bind address\n" +
  "  --cluster=standalone|etcd|redis|gossip\n" +
  "  --cluster-endpoints=<ep1,ep2,...> Directory endpoints or gossip seed peers\n" +
  "  --allowed-origins=<o1,o2,...>     WebTransport Origin allowlist\n" +
  "  --high-throughput                 Enable benchmark QUIC flow-control profile\n" +
  "  -h, --help                        Print this help message and exit\n" +
  "  -V, --version                     Print version string and exit"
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
/// Derive a domain-separated 32-byte MAC key authenticating loopback UDP proxy envelopes.
pub fn proxy_auth_key_from_cluster_secret(secret : BytesView) -> Bytes {
  @cluster.derive_subkey(secret, b"lunacast-proxy-v1"[:])
}
