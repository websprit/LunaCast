///|
async test "revocation store: kick survives a complete worker restart and never lowers a room floor" {
  let tmp = @fs.tmpdir(prefix="lunacast-revocations-")
  defer @fs.rmdir(tmp, recursive=true)
  let path = tmp + "/revocations"
  @fs.write_file(
    path,
    "lunacast-revocations-v1\n",
    create_mode=CreateNew,
    permission=0o600,
  )
  let cfg = LunaCastConfig::default().with_overrides(
    auth_jwt_secret=b"12345678901234567890123456789012",
    revocation_file=path,
  )
  let first = WorkerRuntime::new(cfg)
  let dir = @cluster.StandaloneDirectory::new()
  first.restore_security_state(dir, 1UL)
  let (_, err) = first.kick_and_disconnect_cluster_subject(
    dir, "room/r1/alice", 7L, 10000L,
  )
  assert_true(err is None)
  persist_revocation(path, "room/r1/alice", 2L)
  let second = WorkerRuntime::new(cfg)
  second.restore_security_state(@cluster.StandaloneDirectory::new(), 1UL)
  assert_true(second.auth.is_subject_revoked("alice", 6L, room_id="r1"))
  assert_false(second.auth.is_subject_revoked("alice", 7L, room_id="r1"))
  assert_false(second.auth.is_subject_revoked("alice", 1L, room_id="r2"))
  assert_eq(
    build_child_non_secret_env(cfg).get("LUNACAST_REVOCATION_FILE"),
    Some(path),
  )
  guard parse_cli_args(["--revocation-file=\{path}"][:]) is Ok(parsed) else {
    fail("revocation file option rejected")
  }
  assert_eq(parsed.revocation_file, path)
}

///|
async test "revocation store: invalid, truncated and missing files prevent startup, failed writes never report success" {
  let tmp = @fs.tmpdir(prefix="lunacast-revocations-")
  defer @fs.rmdir(tmp, recursive=true)
  let path = tmp + "/revocations"
  @fs.write_file(path, "", create_mode=CreateNew, permission=0o600)
  let cfg = LunaCastConfig::default().with_overrides(
    auth_jwt_secret=b"12345678901234567890123456789012",
    revocation_file=path,
  )
  let rt = WorkerRuntime::new(cfg)
  let dir = @cluster.StandaloneDirectory::new()
  for
    bad in [
      "", "wrong\n", "lunacast-revocations-v1\nbad\n", "lunacast-revocations-v1\npartial",
      "lunacast-revocations-v1\n2 616c696365 0000000000000000000000000000000000000000000000000000000000000000\n",
    ] {
    @fs.write_file(path, bad)
    let loaded = Some(rt.restore_security_state(dir, 1UL)) catch { _ => None }
    assert_true(loaded is None)
  }
  @fs.remove(path)
  assert_true(
    (Some(rt.restore_security_state(dir, 1UL)) catch { _ => None }) is None,
  )
  let (_, err) = rt.kick_and_disconnect_cluster_subject(
    dir, "room/r1/alice", 2L, 10000L,
  )
  assert_true(err is Some(_))
  assert_true(rt.auth.is_subject_revoked("alice", 1L, room_id="r1"))
}

///|
async test "remote meeting policy loss blocks grants, recovery retries the failed journal write" {
  let tmp = @fs.tmpdir(prefix="lunacast-revocations-")
  defer @fs.rmdir(tmp, recursive=true)
  let path = tmp + "/revocations"
  let cfg = LunaCastConfig::default().with_overrides(
    cluster_kind=RedisDir,
    auto_room_catalog=true,
    auth_jwt_secret=b"12345678901234567890123456789012",
    revocation_file=path,
  )
  let rt = WorkerRuntime::new(cfg)
  rt.remember_remote_revocation({
    subject: "room/r1/alice",
    revoke_below_gen: 3L,
    revision: 1UL,
    lease_until_ms: 1000UL,
  })
  assert_true(
    (Some(rt.flush_pending_revocations()) catch { _ => None }) is None,
  )
  assert_eq(rt.pending_revocations.length(), 1)
  rt.set_directory_ready(false)
  let ns : @wire.TrackNamespace = { parts: [b"room", b"r1"], }
  let token = sign_hs256_jwt(
    build_jwt_claims(
      subject="bob",
      root="room/r1",
      sub_prefixes=[""],
      exp_sec=1500L,
    ),
    cfg.auth_jwt_secret[:],
  )
  let tokens = [(0UL, @cluster.string_to_utf8_bytes(token))]
  assert_true(
    rt.auth.authorize(SubscribeTrack, ns, tokens, [], now_sec=1200L)
    is Unauthorized(_),
  )
  @fs.write_file(
    path,
    "lunacast-revocations-v1\n",
    create_mode=CreateNew,
    permission=0o600,
  )
  rt.flush_pending_revocations()
  assert_true(rt.pending_revocations.is_empty())
  rt.set_directory_ready(true)
  assert_true(
    rt.auth.authorize(SubscribeTrack, ns, tokens, [], now_sec=1200L)
    is Allowed(_),
  )
  let restored = AuthVerifier::new()
  restored.restore_revocations(path)
  assert_true(restored.is_subject_revoked("alice", 2L, room_id="r1"))
  // A non-attesting directory cannot stand in for configured Redis.
  assert_true(
    (Some(rt.restore_security_state(@cluster.StandaloneDirectory::new(), 1UL)) catch {
      _ => None
    })
    is None,
  )
}
