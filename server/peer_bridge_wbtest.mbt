///|
/// White-box unit tests for `server/peer_bridge.mbt`, `server/l2_cascade.mbt`, and `server/worker_node.mbt`
/// pure helpers and internal state bookkeeping.

///|
test "bytes_contains handles empty, prefix, middle, suffix, and oversized needles" {
  assert_true(bytes_contains(b"abc"[:], b""[:]))
  assert_true(bytes_contains(b""[:], b""[:]))
  assert_false(bytes_contains(b""[:], b"a"[:]))
  assert_true(bytes_contains(b"moqt-23"[:], b"moqt"[:]))
  assert_true(bytes_contains(b"\"h3\", \"moqt-23\""[:], b"moqt-23"[:]))
  assert_true(bytes_contains(b"abc-moqt-23"[:], b"23"[:]))
  assert_false(bytes_contains(b"moqt-22"[:], b"moqt-23"[:]))
  assert_false(bytes_contains(b"ab"[:], b"abc"[:]))
}

///|
test "wt_client_offers_moqt23 allows omitted header and validates explicit protocol lists" {
  assert_true(wt_client_offers_moqt23([][:]))
  assert_true(
    wt_client_offers_moqt23(
      [@header.Header::of("wt-available-protocols", "\"moqt-23\"")][:],
    ),
  )
  assert_true(
    wt_client_offers_moqt23(
      [@header.Header::of("wt-available-protocols", "\"foo\", \"moqt-23\"")][:],
    ),
  )
  assert_false(
    wt_client_offers_moqt23(
      [@header.Header::of("wt-available-protocols", "\"moqt-14\", \"chat\"")][:],
    ),
  )
}

///|
test "ActivePeerConn tracks and removes request streams, tracks, and prefixes accurately" {
  let relay = @relay.RelayEngine::new()
  guard relay.add_peer() is Some(pid) else { fail("add_peer failed") }
  let pc = ActivePeerConn::new(pid)
  let ns : @wire.TrackNamespace = { parts: [b"live", b"room1"], }
  let tr : @wire.FullTrackName = { track_ns: ns, name: b"video", }

  pc.req_streams.push((4UL, SubSubscribe(10UL)))
  pc.req_streams.push((8UL, PubTrack(tr, 2UL)))
  assert_true(pc.find_req_stream(4UL) is Some(SubSubscribe(10UL)))
  assert_true(pc.find_req_stream(12UL) is None)
  assert_true(pc.remove_req_stream(4UL) is Some(SubSubscribe(10UL)))
  assert_true(pc.find_req_stream(4UL) is None)
  assert_eq(pc.req_streams.length(), 1)

  pc.published_tracks.push(tr)
  pc.remove_published_track(tr)
  assert_eq(pc.published_tracks.length(), 0)

  pc.published_prefixes.push(ns)
  pc.remove_published_prefix(ns)
  assert_eq(pc.published_prefixes.length(), 0)
}

///|
test "L2 namespace body codec and WorkerRuntime sibling namespace ownership table" {
  let ns : @wire.TrackNamespace = { parts: [b"media", b"studio", b"cam1"], }
  guard encode_ns_body(ns) is Some(raw) else { fail("encode_ns_body failed") }
  assert_eq(decode_ns_body(raw[:]), Some(ns))
  assert_eq(decode_ns_body(b""[:]), None)

  let cfg = LunaCastConfig::default()
  let rt = WorkerRuntime::new(cfg)
  let pfx : @wire.TrackNamespace = { parts: [b"media", b"studio"], }
  // Recording own slot is ignored; sibling slot 2 is indexed and matched by prefix.
  rt.record_sibling_ns(pfx, b'\x00')
  assert_eq(rt.find_sibling_owner(ns), None)
  rt.record_sibling_ns(pfx, b'\x02')
  rt.record_sibling_ns(pfx, b'\x02')
  assert_eq(rt.find_sibling_owner(ns), Some(b'\x02'))
  rt.remove_sibling_ns(pfx, b'\x02')
  assert_eq(rt.find_sibling_owner(ns), None)

  rt.register_sibling_loop(b'\x02', "127.0.0.1:9102")
  assert_eq(rt.lookup_sibling_addr(b'\x02'), Some("127.0.0.1:9102"))
  rt.register_sibling_loop(b'\x02', "127.0.0.1:9202")
  assert_eq(rt.lookup_sibling_addr(b'\x02'), Some("127.0.0.1:9202"))
}
