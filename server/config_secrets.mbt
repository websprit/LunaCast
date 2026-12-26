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
  let mut local_l2_secret = self.local_l2_secret
  let mut etcd_token = self.etcd_token
  let mut cert_seed = self.cert_seed
  let mut admin_token = self.admin_token
  let mut metrics_token = self.metrics_token
  let mut redis_password = self.redis_password
  let mut auth_jwt_secret = self.auth_jwt_secret
  let mut auth_jwt_ed25519_pub = self.auth_jwt_ed25519_pub
  let mut webhook_secret = self.webhook_secret
  let mut cid_subkey = self.cid_subkey
  let mut public_cert_subseed = self.public_cert_subseed
  let mut mesh_cert_subseed = self.mesh_cert_subseed
  let mut mesh_leaf_cert_der = self.mesh_leaf_cert_der
  let mut mesh_ca_cert_der = self.mesh_ca_cert_der
  if self.secrets_from_stdin {
    let stdin_opt = @async.with_timeout_opt(3000, () => @stdio.stdin.read_all()) catch {
      _ => None
    }
    guard stdin_opt is Some(data) else {
      return Err("timed out reading supervisor secrets from stdin pipe")
    }
    let text = data.text() catch {
      _ => return Err("malformed UTF-8 in supervisor stdin secret pipe")
    }
    for raw_line in text.split("\n") {
      let line = trim_ascii_whitespace(raw_line.to_owned())
      if line.is_empty() {
        continue
      }
      let mut eq = -1
      let mut idx = 0
      for ch in line {
        if ch == '=' {
          eq = idx
          break
        }
        idx += 1
      }
      if eq <= 0 {
        continue
      }
      let k = line[0:eq].to_owned()
      let v = line[eq + 1:]
      match k {
        "CLUSTER_SECRET_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) if b.length() >= 16 => cluster_secret = b
            _ => return Err("invalid stdin CLUSTER_SECRET_HEX")
          }
        "CID_SUBKEY_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) if b.length() >= 16 => cid_subkey = b
            _ => return Err("invalid stdin CID_SUBKEY_HEX")
          }
        "LOCAL_L2_SECRET_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) if b.length() >= 16 => local_l2_secret = b
            _ => return Err("invalid stdin LOCAL_L2_SECRET_HEX")
          }
        "PUBLIC_CERT_SUBSEED_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) if b.length() == 32 => public_cert_subseed = b
            _ => return Err("invalid stdin PUBLIC_CERT_SUBSEED_HEX")
          }
        "MESH_CERT_SUBSEED_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) if b.length() == 32 => mesh_cert_subseed = b
            _ => return Err("invalid stdin MESH_CERT_SUBSEED_HEX")
          }
        "MESH_LEAF_CERT_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) if !b.is_empty() => mesh_leaf_cert_der = b
            _ => return Err("invalid stdin MESH_LEAF_CERT_HEX")
          }
        "MESH_CA_CERT_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) if !b.is_empty() => mesh_ca_cert_der = b
            _ => return Err("invalid stdin MESH_CA_CERT_HEX")
          }
        "ADMIN_TOKEN_HEX" =>
          match decode_hex_bytes(v) {
            Some(b) =>
              match
                (Some(@cluster.decode_utf8_strict(b[:])) catch { _ => None }) {
                Some(s) if s.length() >= 16 => admin_token = s
                _ => return Err("invalid stdin ADMIN_TOKEN_HEX")
              }
            None => return Err("invalid stdin ADMIN_TOKEN_HEX")
          }
        "METRICS_TOKEN_HEX" => {
          guard decode_hex_bytes(v) is Some(b) else {
            return Err("invalid stdin METRICS_TOKEN_HEX")
          }
          metrics_token = @cluster.decode_utf8_strict(b[:]) catch {
            _ => return Err("invalid stdin METRICS_TOKEN_HEX")
          }
        }
        "REDIS_PASSWORD_HEX" =>
          if decode_hex_bytes(v) is Some(b) {
            if (Some(@cluster.decode_utf8_strict(b[:])) catch { _ => None })
              is Some(s) {
              redis_password = s
            }
          }
        "ETCD_TOKEN_HEX" =>
          if decode_hex_bytes(v) is Some(b) {
            if (Some(@cluster.decode_utf8_strict(b[:])) catch { _ => None })
              is Some(s) {
              etcd_token = s
            }
          }
        "WEBHOOK_SECRET_HEX" =>
          if decode_hex_bytes(v) is Some(b) {
            webhook_secret = b
          }
        "AUTH_JWT_SECRET_HEX" =>
          if decode_hex_bytes(v) is Some(b) && b.length() >= 32 {
            auth_jwt_secret = b
          } else {
            return Err("invalid stdin AUTH_JWT_SECRET_HEX")
          }
        _ => ()
      }
    }
  }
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
  if !self.metrics_token_file.is_empty() {
    match read_trimmed_secret_file(self.metrics_token_file) {
      Ok(tok) => metrics_token = tok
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
        if jb.length() < 32 {
          return Err(
            "auth_jwt_secret_file (\{self.auth_jwt_secret_file}) must be >= 32 bytes",
          )
        }
        auth_jwt_secret = jb
      }
      Err(msg) => return Err(msg)
    }
  }
  if !self.auth_jwt_ed25519_pub_file.is_empty() {
    match read_trimmed_secret_file(self.auth_jwt_ed25519_pub_file) {
      Ok(hex_s) =>
        match decode_hex_bytes(hex_s[:]) {
          Some(b) if b.length() == 32 => auth_jwt_ed25519_pub = b
          _ =>
            return Err(
              "auth_jwt_ed25519_pub_file (\{self.auth_jwt_ed25519_pub_file}) must contain 64 hex chars (32 bytes)",
            )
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
    local_l2_secret,
    etcd_token,
    cert_seed,
    admin_token,
    metrics_token,
    redis_password,
    auth_jwt_secret,
    auth_jwt_ed25519_pub,
    webhook_secret,
    cid_subkey,
    public_cert_subseed,
    mesh_cert_subseed,
    mesh_leaf_cert_der,
    mesh_ca_cert_der,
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
  "  --server-mode=sfu|relay           Runtime mode: full SFU or pure MoQ Relay (default: sfu)\n" +
  "  --quic-engine=moonquic|msquic|quiche|picoquic  Public listener (default: moonquic)\n" +
  "  --quic-cc=newreno|bbr             Override engine default (msquic rejects newreno)\n" +
  "  --log-format=text|json            Control-plane log output format (default: text)\n" +
  "  --wt-max-sessions=<1..16>         WebTransport concurrent sessions & flow-control credits (default: 1)\n" +
  "  --agent-dispatch-webhook=<url>    HMAC-signed AI Agent room dispatch webhook URL\n" +
  "  --dispatch=pure|ebpf              Packet dispatch mode (default: pure)\n" +
  "  --node-id=<1..65535|auto>         Cluster node ID or 'auto' from hostname\n" +
  "  --node-id-from-hostname           Derive node ID from POD_NAME / HOSTNAME\n" +
  "  --workers=<1..256>                Worker count in standalone mode (default: 1)\n" +
  "  --listen=<ip:port>                Client QUIC/WebTransport UDP bind address\n" +
  "  --public-uri=<uri>                Advertised public URI for GOAWAY migration\n" +
  "  --mesh-listen=<ip:port>           Inter-node mTLS Raw QUIC UDP bind address\n" +
  "  --admin-http=<ip:port>            Authenticated HTTP admin/metrics bind address\n" +
  "  --metrics-token-file=<path>       Dedicated read-only /metrics credential (>= 32 chars)\n" +
  "  --revocation-file=<path>          Private initialized revocation journal\n" +
  "  --auth-issuer=<id>                Required JWT issuer (default: lunacast)\n" +
  "  --auth-audience=<id>              Required JWT audience (default: lunacast-moq)\n" +
  "  --ws-listen=<ip:port>             Dedicated WebSocket QMUX-v1 bind address\n" +
  "  --enable-debug-http=true|false    Toggle DX /announced & /fetch endpoints (default: false)\n" +
  "  --allow-unauthenticated=true|false Allow startup without JWT keys (dev only, default: false)\n" +
  "  --auto-room-catalog=true|false    Auto-synthesize room MSF catalog on PUBLISH\n" +
  "  --auth-required-root=<prefix>     Enforce scoped JWT root confinement prefix\n" +
  "  --cluster=standalone|etcd|redis|gossip\n" +
  "  --cluster-endpoints=<ep1,ep2,...> Directory endpoints or gossip seed peers\n" +
  "  --cascade-link-cost=<1..100000>   Route cost advertised by this node (default: 100)\n" +
  "  --cascade-reannounce=true|false   Enable Mid-Tier Edge->Mid->Origin tree re-announcement\n" +
  "  --cascade-reannounce-holddown-ms=<100..60000> Withdrawal holddown hysteresis ms (default: 2000)\n" +
  "  --max-rooms-per-node=<1..65535>   Max active rooms per worker (default: 256)\n" +
  "  --max-client-connections=<N>      Public peers per worker (meeting default: 256)\n" +
  "  --max-ingress-bps=<N>             Input bits/s per peer (meeting default: 12000000)\n" +
  "  --max-participants-per-room=<N>   Max active participants per room (default: 256)\n" +
  "  --max-publish-ops-per-track=<N>   Per-track object rate cap (meeting default: 120/s)\n" +
  "  --node-cache-mib=<MiB>            Share a node group cache cap across workers (0 = 64 MiB per worker)\n" +
  "  --max-catalog-bytes=<bytes>       Max serialized room MSF catalog size (default: 262144)\n" +
  "  --admin-rate-limit-rpm=<N>        Admin HTTP write rate limit req/min (default: 120)\n" +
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
  mesh_ca_cert_der~ : Bytes = b"",
) -> Array[Bytes] {
  let out : Array[Bytes] = [local_cert_der]
  if !mesh_ca_cert_der.is_empty() {
    out.push(mesh_ca_cert_der)
  }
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
