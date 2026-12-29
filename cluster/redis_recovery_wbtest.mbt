///|
async fn with_redis_peer(
  reply : (Array[Bytes]) -> Bytes? raise,
  run : async (String) -> Unit,
) -> Unit {
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      listener.run_forever(
        (conn, _) => {
          while !@async.is_being_cancelled() {
            let request = read_resp_val_reader(conn) catch {
              IoFailure(_) => break
              e => raise e
            }
            guard request is Arr(items) else { fail("expected RESP array") }
            let args : Array[Bytes] = []
            for item in items {
              guard item is Bulk(Some(arg)) else {
                fail("expected bulk argument")
              }
              args.push(arg)
            }
            guard reply(args) is Some(data) else { break }
            conn.write(data)
          }
        },
        allow_failure=false,
      )
    })
    run(listener.addr.to_string())
    group.return_immediately(())
  })
}

///|
async fn read_redis_test_value(data : Bytes) -> RespVal {
  let reader = @io.MemoryReader(w => w.write(data))
  defer reader.close()
  read_resp_val_reader(reader)
}

///|
async test "RESP rejects truncation, unknown tags, excessive depth and lengths" {
  assert_true(read_redis_test_value(b"$-1\r\n") is Bulk(None))
  assert_true(read_redis_test_value(b"*-1\r\n") is Arr([]))
  for
    data in [
      b"$2\r\nab", b"$2\r\nabXX", b"+OK\n", b"+OK\rX", b"*1\r\n*1\r\n*1\r\n*1\r\n*1\r\n+OK\r\n",
      b"?\r\n",
    ] {
    let bad = try {
      ignore(read_redis_test_value(data))
      false
    } catch {
      WireMalformed(_) => true
      e => raise e
    }
    assert_true(bad)
  }
  for
    data in [b"$65537\r\n", b"*20001\r\n", Bytes::make(65_537, b'a') + b"\r\n"] {
    let large = try {
      ignore(read_redis_test_value(data))
      false
    } catch {
      CapacityExceeded(_) => true
      e => raise e
    }
    assert_true(large)
  }
  for data in [b"", b"\r\n", b"+OK"] {
    let eof = try {
      ignore(read_redis_test_value(data))
      false
    } catch {
      IoFailure(_) => true
      e => raise e
    }
    assert_true(eof, msg="unterminated status accepted")
  }
}

///|
async test "RESP preserves data after fragmented headers and bulk values spanning read buffers" {
  let status = b"+" + Bytes::make(4094, b's') + b"\r\n"
  assert_true(read_redis_test_value(status) is OkScalar)
  let body = Bytes::make(65_536, b'x')
  let data = b"*2\r\n$65536\r\n" + body + b"\r\n:1\r\n"
  guard read_redis_test_value(data) is Arr([Bulk(Some(value)), OkScalar]) else {
    fail("incomplete batch")
  }
  assert_eq(value, body)
}

///|
async test "concurrent Redis close lets the in-flight exchange finish and releases the socket" {
  let mut client : RedisDirectory? = None
  let mut calls = 0
  with_redis_peer(
    _ => {
      calls += 1
      if calls == 1 && client is Some(active) {
        active.close()
        assert_true(active.conn is Some(_))
      }
      Some(b"*2\r\n$1\r\n0\r\n*0\r\n")
    },
    endpoint => {
      let d = RedisDirectory::new(local_node=1, endpoint~)
      client = Some(d)
      defer d.close()
      let dir : &ClusterDirectory = d
      assert_eq(dir.sync(now_ms=1UL), [])
      assert_true(d.conn is None)
      assert_eq(dir.sync(now_ms=2UL), [])
      assert_true(d.conn is Some(_))
      assert_eq(calls, 2)
    },
  )
}

///|
test "Redis validates IPv6 authorities and canonical port syntax" {
  let d = RedisDirectory::new(local_node=1, endpoint="rediss://[::1]:6380")
  assert_true(d.use_tls)
  assert_eq(d.host, "::1")
  assert_eq(d.port, 6380)
  for
    ep in [
      "[::1]:0", "[::1]:65536", "[host]:1", "a:b:1", "host:01", "redis://user@host:6379",
    ] {
    assert_true(
      (Some(parse_redis_endpoint(ep)) catch {
        InvalidConfig(_) => None
        e => raise e
      })
      is None,
    )
  }
}

///|
async test "Redis separates rejected AUTH and server errors from a retryable dropped connection" {
  let mut auths = 0
  let mut scans = 0
  with_redis_peer(
    args => {
      match args {
        [b"AUTH", b"test", b"reject"] => Some(b"-ERR credentials\r\n")
        [b"AUTH", b"test", b"ok"] => {
          auths += 1
          Some(b"+OK\r\n")
        }
        [b"SCAN", ..] => {
          scans += 1
          match scans {
            1 => None
            2 => Some(b"*2\r\n$1\r\n0\r\n*0\r\n")
            _ => Some(b"-ERR unavailable\r\n")
          }
        }
        _ => fail("unexpected Redis command")
      }
    },
    endpoint => {
      let denied = RedisDirectory::new(
        local_node=1,
        endpoint~,
        username="test",
        password="reject",
      )
      defer denied.close()
      let rejected = try {
        ignore(ClusterDirectory::sync(denied, now_ms=1UL))
        false
      } catch {
        AuthFailed(msg) => msg.contains("credentials")
        e => raise e
      }
      assert_true(rejected)
      assert_true(denied.conn is None)
      assert_false(ClusterDirectory::policy_snapshot_complete(denied))
      let d = RedisDirectory::new(
        local_node=1,
        endpoint~,
        username="test",
        password="ok",
      )
      defer d.close()
      assert_eq(ClusterDirectory::sync(d, now_ms=2UL), [])
      assert_eq(auths, 2)
      assert_eq(scans, 2)
      assert_true(ClusterDirectory::policy_snapshot_complete(d))
      assert_eq(ClusterDirectory::full_resync_count(d), 1UL)
      let unavailable = try {
        ignore(ClusterDirectory::sync(d, now_ms=3UL))
        false
      } catch {
        IoFailure(msg) => msg.contains("unavailable")
        e => raise e
      }
      assert_true(unavailable)
      assert_eq(scans, 3)
      assert_false(ClusterDirectory::policy_snapshot_complete(d))
    },
  )
}

///|
async test "Redis does not replay a command after oversized replies" {
  let mut calls = 0
  with_redis_peer(
    _ => {
      calls += 1
      Some(b"*20001\r\n")
    },
    endpoint => {
      let d = RedisDirectory::new(local_node=1, endpoint~)
      defer d.close()
      let cap = try {
        ignore(ClusterDirectory::sync(d, now_ms=1UL))
        false
      } catch {
        CapacityExceeded(_) => true
        e => raise e
      }
      assert_true(cap)
      assert_eq(calls, 1)
      assert_true(d.conn is None)
      assert_false(ClusterDirectory::policy_snapshot_complete(d))
    },
  )
}

///|
async test "Redis bounds reconnection attempts and fails a plain peer on a TLS endpoint" {
  let mut calls = 0
  with_redis_peer(
    _ => {
      calls += 1
      None
    },
    endpoint => {
      let d = RedisDirectory::new(local_node=1, endpoint~)
      defer d.close()
      let dropped = try {
        ignore(ClusterDirectory::sync(d, now_ms=1UL))
        false
      } catch {
        IoFailure(m) => m.contains("after reconnect")
        e => raise e
      }
      assert_true(dropped)
      assert_eq(calls, 2)
    },
  )
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      let (conn, _) = listener.accept()
      defer conn.close()
      ignore(conn.read_some())
      conn.write(b"-ERR plain peer\r\n")
    })
    let d = RedisDirectory::new(
      local_node=1,
      endpoint="rediss://\{listener.addr}",
    )
    defer d.close()
    let rejected = try {
      ignore(ClusterDirectory::sync(d, now_ms=1UL))
      false
    } catch {
      IoFailure(m) => m.contains("TLS handshake")
      e => raise e
    }
    assert_true(rejected)
    assert_true(d.conn is None)
  })
}
