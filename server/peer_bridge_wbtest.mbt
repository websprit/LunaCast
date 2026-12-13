///|
/// White-box unit tests for `server/peer_bridge.mbt`, `server/l2_cascade.mbt`, and `server/worker_node.mbt`
/// pure helpers and internal state bookkeeping.

///|
test "wt_check_protocol_offer enforces strict RFC 9651 Structured Field List matching" {
  assert_true(wt_check_protocol_offer([][:]) is Omitted)
  assert_true(
    wt_check_protocol_offer(
      [@header.Header::of("wt-available-protocols", "\"moqt-23\"")][:],
    )
    is Matched,
  )
  assert_true(
    wt_check_protocol_offer(
      [
        @header.Header::of(
          "wt-available-protocols", "\"foo\";v=1, \"moqt-23\";q=1",
        ),
      ][:],
    )
    is Matched,
  )
  // Must NOT falsely match substrings like "moqt-230" or bare tokens.
  assert_true(
    wt_check_protocol_offer(
      [@header.Header::of("wt-available-protocols", "\"moqt-230\"")][:],
    )
    is Mismatch,
  )
  assert_true(
    wt_check_protocol_offer(
      [@header.Header::of("wt-available-protocols", "\"moqt-14\", \"chat\"")][:],
    )
    is Mismatch,
  )
}

///|
test "ActivePeerConn tracks and removes request streams, tracks, and prefixes accurately" {
  let relay = @relay.RelayEngine::new()
  guard relay.add_peer() is Some(pid) else { fail("add_peer failed") }
  let pc = ActivePeerConn::new(pid, ws_peers=Map([]))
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

  let cfg = LunaCastConfig::default().with_overrides(allow_unauthenticated=true)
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
