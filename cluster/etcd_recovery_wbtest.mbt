///|
async fn with_etcd_peer(
  respond : (String, Map[String, Json]) -> (Int32, String) raise,
  run : async (String) -> Unit,
) -> Unit {
  let srv = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer srv.close()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      srv.run_forever(
        (req, body, conn) => {
          assert_eq(
            req.headers.get(@http.CaseInsensitiveString("authorization")),
            Some("Bearer fixture"),
          )
          guard body.read_all().json() is Object(obj) else {
            fail("expected JSON request")
          }
          let (status, text) = respond(req.path, obj)
          conn.send_response(
            status,
            if status == 200 {
              "OK"
            } else {
              "Unavailable"
            },
          )
          conn.write(text)
          conn.end_response()
          conn.close()
        },
        allow_failure=false,
      )
    })
    run("http://\{srv.addr}")
    group.return_immediately(())
  })
}

///|
fn etcd_ok(body : Json) -> (Int32, String) {
  (200, body.stringify())
}

///|
fn etcd_item(key : Bytes, value : Bytes) -> Json {
  {
    "key": Json::string(base64_encode(key[:])),
    "value": Json::string(base64_encode(value[:])),
  }
}

///|
async test "etcd fails over, pins the revision across pages and revokes only the node lease" {
  let data : Map[Bytes, Bytes] = Map([])
  let revoked : Array[String] = []
  let mut grants = 0
  let mut pages = 0
  let mut failed_over = 0
  let mut revision = "27"
  let mut incomplete = false
  let secret = b"directory-fixture"
  with_etcd_peer(
    (path, obj) => {
      match path {
        "/unavailable/v3/kv/range" => {
          failed_over += 1
          (503, "{}")
        }
        "/v3/lease/grant" => {
          grants += 1
          assert_eq(obj.get("TTL"), Some(Json::string("5")))
          etcd_ok({ "ID": Json::number(grants.to_double()) })
        }
        "/v3/lease/revoke" => {
          guard obj.get("ID") is Some(String(id)) else {
            fail("missing revoked ID")
          }
          revoked.push(id)
          etcd_ok({})
        }
        "/v3/kv/put" => {
          guard obj.get("key") is Some(String(k)) &&
            obj.get("value") is Some(String(v)) else {
            fail("expected put")
          }
          let key = base64_decode(k[:])
          let name = decode_utf8_strict(key[:])
          if name.has_prefix("/t/revocations/") || name.has_prefix("/t/mutes/") {
            assert_eq(obj.get("lease"), Some(Json::string("2")))
          }
          data[key] = base64_decode(v[:])
          etcd_ok({})
        }
        "/v3/kv/deleterange" => {
          guard obj.get("key") is Some(String(k)) else {
            fail("missing delete key")
          }
          data.remove(base64_decode(k[:]))
          etcd_ok({})
        }
        "/v3/kv/range" => {
          pages += 1
          guard obj.get("key") is Some(String(k)) else {
            fail("expected range cursor")
          }
          let key = base64_decode(k[:])
          if incomplete {
            return etcd_ok({ "more": true, "kvs": [] })
          }
          if key == b"/t/" {
            assert_true(obj.get("revision") is None)
            etcd_ok({
              "header": { "revision": Json::string(revision) },
              "more": true,
              "kvs": [etcd_item(b"/t/a", b"unknown")],
            })
          } else {
            assert_eq(key, b"/t/a\x00")
            assert_eq(obj.get("revision"), Some(Json::string(revision)))
            let items : Array[Json] = [
              etcd_item(b"/t/mutes/bad", b"plain"),
              etcd_item(b"/t/nodes/bad", b"plain"),
              etcd_item(b"/t/revocations/bad", b"plain"),
              etcd_item(b"/t/routes/bad", b"plain"),
              etcd_item(b"/t/mutes/y", seal_directory_value(secret[:], b"x"[:])),
              etcd_item(
                b"/t/revocations/y",
                seal_directory_value(secret[:], b"x"[:]),
              ),
              etcd_item(b"\xff", b"invalid UTF-8"),
              Json::object({ "key": "?", "value": "?" }),
            ]
            for k, v in data {
              items.push(etcd_item(k, v))
            }
            etcd_ok({ "kvs": Json::array(items) })
          }
        }
        _ => fail("unexpected etcd path \{path}")
      }
    },
    ep => {
      let w = EtcdDirectory::new(
        local_node=3,
        endpoints=[ep],
        prefix="/t",
        bearer_token="fixture",
        auth_secret=secret,
      )
      let r = EtcdDirectory::new(
        local_node=7,
        endpoints=["", "\{ep}/unavailable/", "\{ep}/"],
        prefix="/t/",
        bearer_token="fixture",
        auth_secret=secret,
      )
      let reader : &ClusterDirectory = r
      let writer : &ClusterDirectory = w
      write_remote_snapshot(writer)
      assert_eq(grants, 2)
      assert_eq(data.length(), 4)
      check_remote_snapshot(reader)
      assert_eq(pages, 2)
      assert_eq(reader.full_resync_count(), 1UL)
      assert_eq(r.last_etcd_revision, 27L)
      revision = "11"
      ignore(reader.sync(now_ms=201UL))
      assert_eq(reader.full_resync_count(), 2UL)
      incomplete = true
      ignore(reader.sync(now_ms=202UL))
      assert_false(reader.policy_snapshot_complete())
      assert_true(reader.get_node(3, now_ms=202UL) is Some(_))
      assert_eq(reader.lookup_revocation("attendee", now_ms=202UL), 8L)
      writer.remove_node(3)
      assert_eq(data.length(), 2)
      assert_eq(revoked, ["1"])
      assert_eq(w.policy_lease_id, "2")
      incomplete = false
      ignore(reader.sync(now_ms=203UL))
      assert_true(reader.get_node(3, now_ms=203UL) is None)
      assert_true(reader.policy_snapshot_complete())
      assert_true(reader.is_track_muted_in_dir(snapshot_track, now_ms=203UL))
      assert_eq(failed_over, 1)
      assert_eq(reader.full_resync_count(), 3UL)
    },
  )
}

///|
async test "etcd forgets a removed node and its lease when remote route cleanup is unavailable" {
  let mut deleted_node = false
  let mut attempted_route = false
  let mut attempted_revoke = false
  with_etcd_peer(
    (path, body) => {
      match path {
        "/v3/lease/grant" => etcd_ok({ "ID": "93" })
        "/v3/kv/deleterange" => {
          guard body.get("key") is Some(String(key)) else {
            fail("missing key")
          }
          let raw = base64_decode(key[:])
          if raw == b"/t/nodes/3" {
            deleted_node = true
            return etcd_ok({})
          }
          assert_true(deleted_node)
          assert_true(decode_utf8_strict(raw[:]).has_prefix("/t/routes/"))
          attempted_route = true
          (503, "{}")
        }
        "/v3/lease/revoke" => {
          attempted_revoke = true
          assert_eq(body.get("ID"), Some(Json::string("93")))
          (503, "{}")
        }
        _ => fail("unexpected etcd cleanup request")
      }
    },
    ep => {
      let d = EtcdDirectory::new(
        local_node=3,
        endpoints=[ep],
        prefix="/t",
        bearer_token="fixture",
      )
      assert_eq(d.ensure_lease(1000UL), "93")
      assert_true(d.store.upsert_node(lifecycle_node(3)))
      assert_true(d.store.upsert_route(lifecycle_route(3)))
      ClusterDirectory::remove_node(d, 3)
      assert_true(attempted_route && attempted_revoke)
      assert_eq(d.lease_id, "")
      assert_true(d.store.nodes.is_empty() && d.store.routes.is_empty())
    },
  )
}

///|
async test "etcd renews policy and node leases independently and replaces expired leases" {
  let mut expired = false
  let mut grants = 0
  let mut keeps = 0
  with_etcd_peer(
    (path, obj) => {
      match path {
        "/v3/lease/grant" => {
          grants += 1
          assert_eq(
            obj.get("TTL"),
            Some(Json::string(if grants == 5 { "10" } else { "1" })),
          )
          etcd_ok({ "ID": Json::string(grants.to_string()) })
        }
        "/v3/lease/keepalive" => {
          keeps += 1
          if expired {
            (503, "{}")
          } else {
            etcd_ok({ "result": { "TTL": "1" } })
          }
        }
        _ => fail("unexpected request")
      }
    },
    ep => {
      let d = EtcdDirectory::new(
        local_node=1,
        endpoints=[ep],
        bearer_token="fixture",
      )
      assert_eq(d.ensure_policy_lease(0UL, 1UL), "")
      assert_eq(d.ensure_policy_lease(800UL, 1UL), "1")
      assert_eq(d.ensure_lease(800UL, now_ms=1UL), "2")
      assert_eq(d.ensure_policy_lease(800UL, 300UL), "1")
      assert_eq(d.ensure_lease(800UL, now_ms=300UL), "2")
      assert_eq(keeps, 2)
      assert_eq(grants, 2)
      expired = true
      assert_eq(d.ensure_policy_lease(800UL, 600UL), "3")
      assert_eq(d.ensure_lease(800UL, now_ms=600UL), "4")
      assert_eq(d.ensure_lease(0UL), "5")
      assert_eq(keeps, 4)
    },
  )
}

///|
async test "etcd rejects bad snapshots and never writes a time-limited policy without a valid lease" {
  for endpoints in [[], ["", ""]] {
    let bad = try {
      ignore(EtcdDirectory::new(local_node=1, endpoints~))
      false
    } catch {
      InvalidConfig(_) => true
      e => raise e
    }
    assert_true(bad)
  }
  let mut reply = ""
  let mut writes = 0
  with_etcd_peer(
    (path, _) => {
      if path == "/v3/kv/put" {
        writes += 1
        return (200, "{}")
      }
      (200, reply)
    },
    ep => {
      let d = EtcdDirectory::new(
        local_node=1,
        endpoints=[ep],
        bearer_token="fixture",
      )
      let dir : &ClusterDirectory = d
      for bad in ["[", "[]"] {
        reply = bad
        let failed = try {
          ignore(dir.sync(now_ms=5UL))
          false
        } catch {
          WireMalformed(_) => true
          e => raise e
        }
        assert_true(failed)
        assert_false(dir.policy_snapshot_complete())
      }
      assert_eq(d.consecutive_sync_errors, 2)
      for
        bad in [
          "{}", "{\"ID\":\"0\"}", "{\"ID\":0}", "{\"ID\":\"missing\"}", "{\"ID\":1.5}",
          "{\"ID\":3,\"error\":\"refused\"}",
        ] {
        reply = bad
        let failed = try {
          ignore(
            dir.publish_track_mute(
              {
                track: snapshot_track,
                muted: true,
                revision: 0UL,
                lease_until_ms: 0UL,
              },
              ttl_ms=10UL,
              now_ms=5UL,
            ),
          )
          false
        } catch {
          WireMalformed(_) => true
          e => raise e
        }
        assert_true(failed)
        assert_false(dir.is_track_muted_in_dir(snapshot_track, now_ms=5UL))
      }
      assert_eq(writes, 0)
      reply = "{\"ID\":9007199254740993}"
      assert_eq(d.ensure_policy_lease(100UL, 10UL), "9007199254740993")
    },
  )
}
