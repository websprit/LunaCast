///|
async fn upload_failure(f : async () -> Unit, expected : String) -> Unit {
  f() catch {
    @archive.ArchiveError(why) => {
      assert_true(why.contains(expected), msg=why)
      return
    }
    e => raise e
  }
  fail("expected a failure in \{expected}")
}

///|
async test "S3 uploads use the escaped prefix and abort only after a multipart id was assigned" {
  let dir = @fs.tmpdir(prefix="lunacast-s3-cleanup-")
  defer @fs.rmdir(dir, recursive=true)
  let path = "\{dir}/record"
  let endpoint = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer endpoint.close()
  let config : @archive.S3Config = {
    endpoint: "http://\{endpoint.addr}/tenant/",
    bucket: "records",
    region: "us-east-1",
    access_key: "fixture",
    secret_key: "fixture-secret",
    allow_insecure_s3: true,
  }
  let mut mode = "single"
  let log : Array[String] = []
  let mut last_xml = ""
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      endpoint.run_forever((req, reader, conn) => {
        let body = reader.read_all()
        log.push(req.path)
        if req.meth == Delete {
          conn.send_response(204, "No Content")
        } else if mode == "single" {
          conn.send_response(200, "OK")
        } else if mode == "denied" {
          conn.send_response(403, "Forbidden")
        } else if req.meth == Post && req.path.contains("uploads=") {
          conn.send_response(200, "OK")
          if mode == "missing" {
            conn.write(b"<Empty/>")
          } else {
            conn.write(b"<UploadId>id/+=</UploadId>")
          }
        } else if req.meth == Put {
          if mode == "part" {
            conn.send_response(503, "Unavailable")
          } else {
            conn.send_response(
              200,
              "OK",
              extra_headers=Map([
                (@http.CaseInsensitiveString("ETag"), "\"a&b\""),
              ]),
            )
          }
        } else {
          last_xml = body.text()
          if mode == "embedded" {
            conn.send_response(200, "OK")
            conn.write(
              b" \n<?xml version=\"1.0\"?><Error><Code>InternalError</Code></Error>",
            )
          } else {
            conn.send_response(409, "Conflict")
          }
        }
        conn.end_response()
      })
    })
    let key = "/camera/a+b 1.moqa"
    let target = "/tenant/records/camera/a%2Bb%201.moqa"
    let run = async fn() {
      @archive.s3_upload_file_multipart(config, path, key, part_bytes=1024)
    }
    @fs.write_file(path, b"")
    assert_eq(run(), 1)
    assert_eq(log, [target])
    mode = "denied"
    upload_failure(() => ignore(run()), "PutObject failed (HTTP 403)")
    @fs.write_file(path, Bytes::make(1025, b'a'))
    let init = "\{target}?uploads="
    let id = "uploadId=id%2F%2B%3D"
    let part1 = "\{target}?partNumber=1&\{id}"
    let part2 = "\{target}?partNumber=2&\{id}"
    let final_path = "\{target}?\{id}"
    for
      (what, expected, paths) in [
        ("denied", "CreateMultipartUpload failed", [init]),
        ("missing", "missing <UploadId>", [init]),
        ("part", "UploadPart #1 failed", [init, part1, final_path]),
        (
          "conflict",
          "CompleteMultipartUpload failed",
          [init, part1, part2, final_path, final_path],
        ),
        (
          "embedded",
          "InternalError",
          [init, part1, part2, final_path, final_path],
        ),
      ] {
      mode = what
      log.clear()
      upload_failure(() => ignore(run()), expected)
      assert_eq(log, paths)
    }
    assert_true(
      last_xml.contains("<PartNumber>2</PartNumber><ETag>\"a&amp;b\"</ETag>"),
    )
    log.clear()
    upload_failure(
      () => @archive.s3_put_object(config, "bad\nkey", b""[:]),
      "control",
    )
    upload_failure(
      () => {
        @archive.s3_put_object(config, key, b""[:], content_type="bad\rvalue")
      },
      "control",
    )
    upload_failure(
      () => {
        @archive.s3_put_object(
          { ..config, allow_insecure_s3: false, },
          key,
          b""[:],
        )
      },
      "https",
    )
    assert_true(log.is_empty())
    group.return_immediately(())
  })
}
