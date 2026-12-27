///|
/// Every configured file is mandatory, even if a default or an environment
/// variable already supplied a usable value.
async test "missing, empty and non-UTF8 files never fall back to in-memory credentials" {
  let tmp = @fs.tmpdir(prefix="lunacast-required-")
  defer @fs.rmdir(tmp, recursive=true)
  let path = tmp + "/key"
  let token = "placeholder-credential-for-testing"
  let bytes = @cluster.string_to_utf8_bytes(token)
  let defaults = LunaCastConfig::default()
  let base = {
    ..defaults,
    admin_token: token,
    metrics_token: token,
    redis_password: token,
    etcd_token: token,
    auth_jwt_secret: bytes,
    auth_jwt_ed25519_pub: bytes[:32].to_owned(),
    webhook_secret: bytes,
  }
  let configs = [
    { ..base, cluster_secret_file: path, },
    { ..base, cert_seed_file: path, },
    { ..base, admin_token_file: path, },
    { ..base, metrics_token_file: path, },
    { ..base, etcd_token_file: path, },
    { ..base, redis_password_file: path, },
    { ..base, auth_jwt_secret_file: path, },
    { ..base, auth_jwt_ed25519_pub_file: path, },
    { ..base, webhook_secret_file: path, },
  ]
  for
    data in [
      None,
      Some(b""),
      Some(b" \t\r\n"),
      Some(b"placeholder-credential-for-testing\xff"),
    ] {
    if data is Some(content) {
      @fs.write_file(path, content, permission=0o600)
    }
    for cfg in configs {
      guard cfg.resolve_secret_files() is Err(message) else {
        fail("invalid credential file accepted")
      }
      assert_true(message.contains(path))
      assert_false(message.contains(token))
    }
  }
}

///|
async test "secret files trim surrounding whitespace and reject short and malformed values" {
  let tmp = @fs.tmpdir(prefix="lunacast-trim-")
  defer @fs.rmdir(tmp, recursive=true)
  let path = tmp + "/value"
  let base = LunaCastConfig::default()
  let cfg = {
    ..base,
    admin_token_file: path,
    metrics_token_file: path,
    redis_password_file: path,
    etcd_token_file: path,
    auth_jwt_secret_file: path,
    webhook_secret_file: path,
  }
  let token = "first part = second part 1234567"
  @fs.write_file(path, "\t \{token}\r\n", permission=0o600)
  guard cfg.resolve_secret_files() is Ok(loaded) else {
    fail("valid text credential refused")
  }
  assert_eq(loaded.admin_token, token)
  assert_eq(loaded.metrics_token, token)
  assert_eq(loaded.redis_password, token)
  assert_eq(loaded.etcd_token, token)
  assert_eq(loaded.auth_jwt_secret, @cluster.string_to_utf8_bytes(token))
  assert_eq(loaded.webhook_secret, loaded.auth_jwt_secret)
  @fs.write_file(path, " 123456789012345\n")
  for
    invalid in [
      { ..base, admin_token_file: path, },
      { ..base, webhook_secret_file: path, },
      { ..base, auth_jwt_secret_file: path, },
    ] {
    guard invalid.resolve_secret_files() is Err(message) else {
      fail("short credential accepted")
    }
    assert_false(message.contains("123456789012345"))
  }
}

///|
async test "hex credentials validate format and decoded byte count before use" {
  let tmp = @fs.tmpdir(prefix="lunacast-hex-")
  defer @fs.rmdir(tmp, recursive=true)
  let path = tmp + "/key"
  let base = LunaCastConfig::default()
  let cluster = { ..base, cluster_secret_file: path, }
  let seed = { ..base, cert_seed_file: path, }
  let pubkey = { ..base, auth_jwt_ed25519_pub_file: path, }
  let half = "00112233445566778899aAbBcCdDeEfF"
  for invalid in ["00112233445566778899aabbccddee", half + "g0", half + "a"] {
    @fs.write_file(path, invalid, permission=0o600)
    for cfg in [cluster, seed, pubkey] {
      guard cfg.resolve_secret_files() is Err(message) else {
        fail("malformed hex file accepted")
      }
      assert_false(message.contains(invalid))
    }
  }
  @fs.write_file(path, "\{half}\n")
  guard cluster.resolve_secret_files() is Ok(resolved) else {
    fail("16 byte cluster secret refused")
  }
  assert_eq(resolved.cluster_secret.length(), 16)
  for invalid in [half, half + half + "aa"] {
    @fs.write_file(path, invalid)
    assert_true(seed.resolve_secret_files() is Err(_))
    assert_true(pubkey.resolve_secret_files() is Err(_))
  }
  @fs.write_file(path, " \{half}\{half}\r\n")
  let cfg = {
    ..cluster,
    cert_seed_file: path,
    auth_jwt_ed25519_pub_file: path,
  }
  guard cfg.resolve_secret_files() is Ok(loaded) else {
    fail("32 byte hex file refused")
  }
  assert_eq(loaded.cert_seed.length(), 32)
  assert_eq(loaded.auth_jwt_ed25519_pub, loaded.cert_seed)
  assert_eq(loaded.cluster_secret, loaded.cert_seed)
}

///|
async test "worker credential streams fail closed without quoting malformed values" {
  let defaults = LunaCastConfig::default()
  let cfg = {
    ..defaults,
    redis_password: "old",
    etcd_token: "old",
    webhook_secret: b"cached-key-00001",
  }
  for
    input in [
      "", " \r\n", "unrecognized-secret", "BAD_KEY=unrecognized-secret", "REDIS_PASSWORD_HEX=not-hex",
      "REDIS_PASSWORD_HEX=ff", "ETCD_TOKEN_HEX=not-hex", "ETCD_TOKEN_HEX=ff", "WEBHOOK_SECRET_HEX=1234",
      "WEBHOOK_SECRET_HEX=not-hex", "ETCD_TOKEN_HEX=4142\nETCD_TOKEN_HEX=4344", "METRICS_TOKEN_HEX=4142",
    ] {
    guard cfg.resolve_secret_inputs(Some(input)) is Err(message) else {
      fail("invalid supervisor input accepted")
    }
    assert_false(message.contains("unrecognized-secret"))
    assert_false(message.contains("not-hex"))
    assert_false(message.contains("4142"))
  }
}

///|
async test "supervisor credentials round trip and restrict admin material to worker zero" {
  let defaults = LunaCastConfig::default()
  let leaf = b"fixture leaf"
  let ca = b"fixture ca"
  let l2_key = Bytes::make(32, b'\x42')
  let cid = Bytes::make(32, b'\x43')
  let public_seed = Bytes::make(32, b'\x44')
  let mesh = Bytes::make(32, b'\x45')
  let cfg = {
    ..defaults,
    redis_password: "test redis password",
    etcd_token: "test etcd token",
    admin_token: "test admin token 16",
    metrics_token: "metrics-only-token-0123456789abcdef",
    auth_jwt_secret: Bytes::make(32, b'\x46'),
    webhook_secret: Bytes::make(16, b'\x47'),
  }
  for slot in [0, 1] {
    let worker = { ..defaults, role: Worker, worker_slot: slot.to_byte(), }
    let data = build_child_stdin_secrets(
      cfg, l2_key, cid, public_seed, mesh, leaf, ca, slot,
    )
    let text = @cluster.decode_utf8_strict(data[:])
    guard worker.resolve_secret_inputs(Some(text)) is Ok(child) else {
      fail("supervisor output could not be read")
    }
    assert_eq(child.auth_jwt_secret, cfg.auth_jwt_secret)
    assert_eq(child.local_l2_secret, l2_key)
    assert_eq(child.public_cert_subseed, public_seed)
    assert_eq(child.mesh_cert_subseed, mesh)
    assert_eq(child.mesh_leaf_cert_der, leaf)
    assert_eq(child.mesh_ca_cert_der, ca)
    if slot == 0 {
      assert_eq(child.admin_token, cfg.admin_token)
      assert_eq(child.metrics_token, cfg.metrics_token)
      assert_eq(child.cluster_secret, cfg.cluster_secret)
      assert_eq(child.redis_password, cfg.redis_password)
      assert_eq(child.etcd_token, cfg.etcd_token)
      assert_eq(child.webhook_secret, cfg.webhook_secret)
    } else {
      assert_eq(child.cid_subkey, cid)
      assert_eq(child.admin_token, worker.admin_token)
      assert_eq(child.cluster_secret, worker.cluster_secret)
      assert_eq(child.metrics_token, "")
      assert_eq(child.etcd_token, "")
      assert_eq(child.redis_password, "")
      assert_eq(child.webhook_secret, b"")
    }
    let partial = text.split_once("\n").unwrap().1.to_owned()
    assert_true(worker.resolve_secret_inputs(Some(partial)) is Err(_))
    let cut = text.split_once("LOCAL_L2_SECRET_HEX=").unwrap().0.to_owned()
    assert_true(worker.resolve_secret_inputs(Some(cut)) is Err(_))
    assert_true(
      worker.resolve_secret_inputs(Some(text[:text.length() - 1].to_owned()))
      is Err(_),
    )
  }
}
