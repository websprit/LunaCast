///|
async test "server command returns status and diagnostics before binding invalid configurations" {
  for
    (args, code, expected) in [
      (["--version"], 0, @server.version_string),
      (["-h"], 0, "--role=standalone|worker|router"),
      (["token", "--help"], 0, "Usage: lunacast token"),
      (["token", "--unknown"], 1, "token error"),
      (["--role=unknown"], 1, "invalid --role"),
      (
        ["--cluster-secret-file=moon.mod/does-not-exist"],
        1,
        "Secret file error",
      ),
      (
        ["--admin-http=0.0.0.0:1234", "--allow-insecure-transport=false"],
        1,
        "Security policy error",
      ),
      (["--role=router"], 1, "requires --worker-addrs"),
    ] {
    let messages = []
    let exit = run_lunacast(["lunacast", ..args], line => messages.push(line), _ => {
      fail("unexpected startup")
    })
    assert_eq(exit, code)
    assert_eq(messages.length(), 1)
    assert_true(messages[0].contains(expected), msg=expected)
  }
  assert_eq(format_pids([][:]), "")
  assert_eq(format_pids([12, 34, 56][:]), "12,34,56")
}

///|
async fn role_ready(
  options : Array[String],
  exe~ : String = "lunacast",
) -> String {
  @async.with_timeout(8000, () => {
    @async.with_task_group(group => {
      let lines = []
      let args = [
        exe, "--allow-unauthenticated", "--listen=127.0.0.1:0", "--node-id=8", "--loop-listen=127.0.0.1:0",
        "--drain-grace-ms=0", ..options,
      ]
      group.spawn_bg(no_wait=true, () => {
        let code = run_lunacast(args, line => lines.push(line), line => {
          lines.push(line)
        })
        if lines.is_empty() {
          fail("role terminated early with status \{code}")
        }
      })
      while lines.is_empty() {
        @async.sleep(1)
      }
      lines[0]
    })
  })
}

///|
async test "server command announces bound ephemeral addresses for standalone worker and router" {
  let single = role_ready([
    "--role=standalone", "--admin-http=127.0.0.1:0", "--mesh-listen=127.0.0.1:0",
  ])
  assert_true(
    single.has_prefix("LUNACAST_READY mode=single node=8 listen=127.0.0.1:"),
    msg=single,
  )
  assert_true(single.contains(" mesh=127.0.0.1:"))
  assert_true(single.contains(" admin=127.0.0.1:"))
  assert_true(single.contains(" cert_sha256="))
  assert_false(single.contains("127.0.0.1:0 "))
  let minimal = role_ready(["--role=standalone", "--server-mode=relay"])
  assert_true(minimal.contains(" mesh=off admin=off "))
  let worker = role_ready(["--role=worker", "--worker-slot=0"])
  assert_true(
    worker.has_prefix("LUNACAST_WORKER_READY node=8 slot=0 quic=127.0.0.1:"),
    msg=worker,
  )
  assert_true(worker.contains(" mesh=off admin=off "))
  let routed_worker = role_ready([
    "--role=worker", "--admin-http=127.0.0.1:0", "--mesh-listen=127.0.0.1:0",
  ])
  assert_true(routed_worker.contains(" mesh=127.0.0.1:"))
  assert_true(routed_worker.contains(" admin=127.0.0.1:"))
  let router = role_ready([
    "--role=router", "--worker-addrs=127.0.0.1:46001,127.0.0.1:46002",
  ])
  assert_true(
    router.has_prefix("LUNACAST_ROUTER_READY node=8 listen=127.0.0.1:"),
    msg=router,
  )
  assert_true(router.contains(" return=127.0.0.1:"))
  assert_true(router.has_suffix(" workers=2"))
}

///|
async test "multiprocess startup propagates a missing worker executable before announcing readiness" {
  let messages = []
  @async.with_timeout(8000, () => {
    let failed = try {
      ignore(
        run_lunacast(
          [
            "moon.mod/missing-worker", "--role=standalone", "--workers=2", "--dispatch=pure",
            "--listen=127.0.0.1:0", "--drain-grace-ms=0", "--allow-unauthenticated",
          ],
          s => messages.push(s),
          s => messages.push(s),
        ),
      )
      false
    } catch {
      _ => true
    }
    assert_true(failed)
    assert_true(messages.is_empty())
  })
}

///|
/// The coverage runner provides a freshly built executable for the child
/// workers. The normal MoonBit test executable cannot act as a worker.
async test "multiprocess readiness includes two child PIDs and the bound public address" {
  guard @env.get_env_var("LUNACAST_TEST_WORKER_BIN") is Some(exe) else {
    return
  }
  let line = role_ready(
    ["--workers=2", "--dispatch=pure", "--server-mode=relay"],
    exe~,
  )
  assert_true(
    line.has_prefix(
      "LUNACAST_READY mode=multiprocess node=8 workers=2 listen=127.0.0.1:",
    ),
    msg=line,
  )
  assert_false(line.contains("127.0.0.1:0 "))
  guard line.split_once(" worker_pids=") is Some((_, tail)) &&
    tail.split_once(" ") is Some((workers, rest)) &&
    workers.split_once(",") is Some((a, b)) else {
    fail("invalid worker list")
  }
  assert_true(!a.is_empty() && !b.is_empty() && a != b && !b.contains(","))
  assert_true(rest.contains(" cert_sha256="))
}
