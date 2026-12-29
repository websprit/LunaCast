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
