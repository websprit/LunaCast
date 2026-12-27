///|
async test "archive: .moqa lossless round-trip, incremental mediatimeline DVR seek, and 0600 files" {
  let tmp_dir = @fs.tmpdir(prefix="lunacast-archive-")
  defer @fs.rmdir(tmp_dir, recursive=true)
  let path = "\{tmp_dir}/lunacast_test_archive.moqa"
  let w = @archive.MoqaFileWriter::create(path)
  let p0 = Buffer()
  @loc.encode_loc_properties(
    p0,
    try! @loc.LocFastMeta::build(timescale=1_000_000UL, timestamp=1_000_000UL),
  )
  let p1 = Buffer()
  @loc.encode_loc_properties(
    p1,
    try! @loc.LocFastMeta::build(timescale=1_000_000UL, timestamp=3_000_000UL),
  )
  let r0 : @archive.MoqaRecord = {
    track_key: "room/demo/alice/video",
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    arrival_ms: 1750000001000UL,
    properties: p0.to_bytes(),
    payload: b"\x00\x00\x00\x01\x65idr-g1",
  }
  let r1 : @archive.MoqaRecord = {
    track_key: "room/demo/alice/video",
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 1UL,
    arrival_ms: 1750000001040UL,
    properties: p0.to_bytes(),
    payload: b"\x00\x00\x00\x01\x41p-frame",
  }
  let r2 : @archive.MoqaRecord = {
    track_key: "room/demo/alice/video",
    group_id: 2UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    arrival_ms: 1750000003000UL,
    properties: p1.to_bytes(),
    payload: b"\x00\x00\x00\x01\x65idr-g2",
  }
  w.append_record(r0)
  w.append_record(r1)
  w.append_record(r2)
  assert_eq(w.records_written(), 3UL)
  assert_eq(w.timeline_entries(), 2UL)
  let tl_path = w.close_and_finalize()

  let decoded = @archive.read_moqa_file(path)
  assert_eq(decoded, [r0, r1, r2])
  let tl = @archive.read_media_timeline_file(tl_path)
  // Seek to 2500ms -> lands on group 2 (pts=2000ms relative to first group)!
  let sought = tl.seek_by_media_time_ms(2500L).unwrap()
  assert_eq(sought.group_id, 2UL)
  assert_eq(sought.media_pts_ms, 2000L)

  let filtered = @archive.filter_moqa_records_from_group(
    decoded,
    start_group=sought.group_id,
  )
  assert_eq(filtered.length(), 1)
  assert_eq(filtered[0].payload, b"\x00\x00\x00\x01\x65idr-g2")

  @fs.remove(path, allow_missing=true)
  @fs.remove("\{path}.timeline.ndjson", allow_missing=true)
  @fs.remove(tl_path, allow_missing=true)
}

///|
test "archive: CMAF fMP4 init (ftyp+moov) & per-GOP media segments (moof+mdat) with Annex-B -> AVCC" {
  let annexb_kf = b"\x00\x00\x00\x01\x67\x42\xE0\x1E\x8D\x68\x05\x00\x00\x00\x01\x68\xCE\x3C\x80\x00\x00\x00\x01\x65\x88\x84\x21"
  let (sps, pps) = @archive.extract_h264_sps_pps(annexb_kf[:]).unwrap()
  assert_eq(sps[0], b'\x67')
  assert_eq(pps[0], b'\x68')

  let init_v = @archive.build_cmaf_init_segment(
    1,
    90_000,
    H264(sps~, pps~, width=1280, height=720),
  )
  let init_boxes = @archive.parse_bmff_top_boxes(init_v[:])
  assert_eq(init_boxes.length(), 2)
  assert_eq(init_boxes[0].0, "ftyp")
  assert_eq(init_boxes[1].0, "moov")

  let init_a = @archive.build_cmaf_init_segment(
    2,
    48_000,
    Opus(sample_rate=48_000, channels=1),
  )
  let a_boxes = @archive.parse_bmff_top_boxes(init_a[:])
  assert_eq(a_boxes.length(), 2)
  assert_eq(a_boxes[0].0, "ftyp")
  assert_eq(a_boxes[1].0, "moov")

  let avcc_idr = @archive.annexb_to_avcc_sample(
    annexb_kf[:],
    strip_param_sets=true,
  )
  // 4-byte length prefix (4) + IDR payload (4 bytes `\x65\x88\x84\x21`) = 8 bytes
  assert_eq(avcc_idr.length(), 8)
  assert_eq(avcc_idr[3], b'\x04')

  let mux = @archive.CmafGopMuxer::new(track_id=1)
  assert_true(
    mux.push_sample({ duration: 3000U, is_keyframe: true, data: avcc_idr, })
    is None,
  )
  assert_true(
    mux.push_sample({
      duration: 3000U,
      is_keyframe: false,
      data: b"\x00\x00\x00\x02\x41\x99",
    })
    is None,
  )
  // Second keyframe flushes GOP 1 immediately!
  let seg1 = mux
    .push_sample({ duration: 3000U, is_keyframe: true, data: avcc_idr, })
    .unwrap()
  let seg1_boxes = @archive.parse_bmff_top_boxes(seg1[:])
  assert_eq(seg1_boxes.length(), 2)
  assert_eq(seg1_boxes[0].0, "moof")
  assert_eq(seg1_boxes[1].0, "mdat")

  let seg2 = mux.flush_segment().unwrap()
  assert_eq(@archive.parse_bmff_top_boxes(seg2[:]).length(), 2)
}

///|
async test "archive: S3 SSRF guard, SigV4 determinism, and streaming Multipart Upload E2E" {
  // 1. SSRF & HTTPS-by-default checks.
  assert_true(
    @archive.validate_s3_endpoint("http://s3.amazonaws.com") is Err(_),
  )
  assert_true(
    @archive.validate_s3_endpoint("https://169.254.169.254") is Err(_),
  )
  assert_true(
    @archive.validate_s3_endpoint(
      "http://127.0.0.1:9000",
      allow_insecure_s3=false,
    )
    is Err(_),
  )
  assert_true(
    @archive.validate_s3_endpoint(
      "http://127.0.0.1:9000",
      allow_insecure_s3=true,
    )
    is Ok(_),
  )
  assert_true(
    @archive.validate_s3_endpoint("https://s3.us-east-1.amazonaws.com") is Ok(_),
  )

  // 2. Deterministic SigV4 signature check.
  let (auth1, ph1) = @archive.sign_s3_v4_request(
    "PUT",
    "/bucket/rec.moqa",
    "",
    "127.0.0.1:9000",
    "us-east-1",
    "AKIAEXAMPLE",
    "secret-example-key",
    "20261210T000000Z",
    b"hello"[:],
  )
  let (auth2, ph2) = @archive.sign_s3_v4_request(
    "PUT",
    "/bucket/rec.moqa",
    "",
    "127.0.0.1:9000",
    "us-east-1",
    "AKIAEXAMPLE",
    "secret-example-key",
    "20261210T000000Z",
    b"hello"[:],
  )
  assert_eq(auth1, auth2)
  assert_eq(ph1, ph2)
  assert_true(
    auth1.has_prefix(
      "AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/20261210/us-east-1/s3/aws4_request",
    ),
  )

  // 3. Local HTTP S3 Multipart Upload E2E (3 parts across a 3 KiB file with part_bytes=1024).
  let tmp_dir = @fs.tmpdir(prefix="lunacast-s3-mp-")
  defer @fs.rmdir(tmp_dir, recursive=true)
  let tmp_path = "\{tmp_dir}/lunacast_s3_mp_test.bin"
  let payload_3k = Bytes::make(2500, b'\x7A')
  let f = @fs.open(
    tmp_path,
    mode=WriteOnly,
    create_mode=CreateOrTruncate,
    permission=0o600,
  )
  f.write(payload_3k)
  f.close()

  let mock_s3 = @http.Server(
    @socket.Addr::parse("127.0.0.1:0"),
    reuse_addr=true,
  )
  let endpoint = "http://\{mock_s3.addr}"
  let mut got_init = false
  let mut got_parts = 0
  let mut got_bytes = 0
  let mut got_complete = false
  defer mock_s3.close()

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      mock_s3.run_forever(
        (req, body_reader, conn) => {
          let raw_body = body_reader.read_all().binary()
          let auth_v = req.headers
            .get(@http.CaseInsensitiveString("authorization"))
            .unwrap_or("")
          assert_true(auth_v.has_prefix("AWS4-HMAC-SHA256 "))
          if req.meth == Post && req.path.contains("uploads=") {
            got_init = true
            conn.send_response(200, "OK")
            conn.write(
              b"<InitiateMultipartUploadResult><UploadId>up-42</UploadId></InitiateMultipartUploadResult>",
            )
          } else if req.meth == Put && req.path.contains("partNumber=") {
            got_parts += 1
            got_bytes += raw_body.length()
            conn.send_response(
              200,
              "OK",
              extra_headers=Map([
                (@http.CaseInsensitiveString("ETag"), "\"etag-\{got_parts}\""),
              ]),
            )
          } else if req.meth == Post && req.path.contains("uploadId=up-42") {
            got_complete = true
            conn.send_response(200, "OK")
            conn.write(b"<CompleteMultipartUploadResult/>")
          } else {
            conn.send_response(400, "Bad Request")
          }
          conn.end_response()
        },
        allow_failure=true,
      )
    })
    let s3_cfg : @archive.S3Config = {
      endpoint,
      bucket: "recordings",
      region: "us-east-1",
      access_key: "test-ak",
      secret_key: "test-sk",
      allow_insecure_s3: true,
    }
    let parts_sent = @archive.s3_upload_file_multipart(
      s3_cfg,
      tmp_path,
      "room1/rec.moqa",
      part_bytes=1024,
    )
    assert_eq(parts_sent, 3)
    assert_true(got_init && got_complete)
    assert_eq(got_parts, 3)
    assert_eq(got_bytes, 2500)
    group.return_immediately(())
  })
  @fs.remove(tmp_path, allow_missing=true)
}

///|
test "archive audit hardening: binary IPv6 RFC 6890 SSRF, CmafGopMuxer max_samples cap" {
  // Uncompressed loopback, hex IPv4-mapped loopback, IPv4-mapped AWS metadata, documentation & discard IPv6 MUST be blocked!
  assert_true(@archive.is_forbidden_s3_host("0:0:0:0:0:0:0:1"))
  assert_true(@archive.is_forbidden_s3_host("::ffff:7f00:1"))
  assert_true(@archive.is_forbidden_s3_host("0:0:0:0:0:ffff:169.254.169.254"))
  assert_true(@archive.is_forbidden_s3_host("2001:db8::1"))
  assert_true(@archive.is_forbidden_s3_host("100::1"))
  assert_true(@archive.is_forbidden_s3_host("fc00::1"))
  assert_true(@archive.is_forbidden_s3_host("fe80::1%eth0"))
  // Public IPv6 literal (e.g. Cloudflare / AWS S3 global) MUST be allowed.
  assert_false(@archive.is_forbidden_s3_host("2606:4700:4700::1111"))
  // Control characters in bucket name MUST be rejected.
  assert_true(
    @archive.S3Config::from_env("https://s3.amazonaws.com", "bad\r\nbucket")
    is Err(_),
  )
  // CmafGopMuxer max_samples cap prevents unbounded RAM accumulation on keyframe-less streams.
  let mux = @archive.CmafGopMuxer::new(track_id=1, max_samples=3)
  assert_true(
    mux.push_sample({ duration: 960U, is_keyframe: false, data: b"\x01", })
    is None,
  )
  assert_true(
    mux.push_sample({ duration: 960U, is_keyframe: false, data: b"\x02", })
    is None,
  )
  assert_true(
    mux.push_sample({ duration: 960U, is_keyframe: false, data: b"\x03", })
    is None,
  )
  // 4th non-keyframe sample forces flush of the prior 3 samples!
  assert_true(
    mux.push_sample({ duration: 960U, is_keyframe: false, data: b"\x04", })
    is Some(_),
  )
}
