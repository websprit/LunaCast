///|
test "a namespace snapshot and a delayed directory event announce the same suffix only once" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let viewer = RepairTestPeer::new(rt.relay, cert)
  rt.conns[b"watch"] = viewer.pc
  let prefix : @wire.TrackNamespace = { parts: [b"conf", b"r9"], }
  let full : @wire.TrackNamespace = { parts: [b"conf", b"r9", b"alice"], }
  let suffix : @wire.TrackNamespace = { parts: [b"alice"], }
  let s = viewer.pc.moqt
  let open = fn(sid : UInt64, rid : UInt64) raise {
    let request = @wire.encode_control_msg(
      SubscribeNamespace(request_id=rid, prefix~, params=[]),
    )
    s.on_bidi_stream_data(sid, request[:], false)
    viewer.pc.dispatch_moqt_events(
      viewer.sess,
      1U.to_uint16(),
      rt.relay,
      100000L,
      100UL,
      _ => (),
      (_, _) => (),
      _ => (),
      _ => (),
      _ => false,
      (_, _, _, _) => (),
      _ => None,
      _ => None,
      query_external_ns_suffixes=(_, _) => [suffix],
    )
  }
  let notifications = fn() raise {
    let result : Array[(UInt64, Bool)] = []
    for action in s.take_actions() {
      if action is WriteStream(sid, data, _) &&
        @wire.decode_control_msg(data[:]) is Some((msg, _)) {
        match msg {
          Namespace(suffix=got, ..) if got == suffix => result.push((sid, true))
          NamespaceDone(suffix=got) if got == suffix =>
            result.push((sid, false))
          _ => ()
        }
      }
    }
    result
  }
  open(0UL, 0UL)
  assert_eq(notifications(), [(0UL, true)])
  rt.fanout_external_ns_event(ctx, full, true, 101000L)
  assert_eq(notifications(), [])
  open(4UL, 2UL)
  assert_eq(notifications(), [(4UL, true)])
  rt.fanout_external_ns_event(ctx, full, false, 110000L)
  assert_eq(notifications(), [(0UL, false), (4UL, false)])
  rt.fanout_external_ns_event(ctx, full, false, 120000L)
  assert_eq(notifications(), [])
  rt.fanout_external_ns_event(ctx, full, true, 130000L)
  assert_eq(notifications(), [(0UL, true), (4UL, true)])
  let a = rt.relay.add_peer().unwrap()
  let b = rt.relay.add_peer().unwrap()
  let notify = fn(note) {
    ignore(send_local_namespace_event(s, viewer.pc.req_streams, note))
  }
  assert_true(rt.relay.publish_namespace(a, full, notify))
  assert_true(rt.relay.publish_namespace(b, full, notify))
  rt.fanout_external_ns_event(ctx, full, false, 140000L)
  assert_true(rt.relay.unpublish_namespace(a, full, notify))
  assert_eq(notifications(), [])
  assert_true(rt.relay.unpublish_namespace(b, full, notify))
  assert_eq(notifications(), [(0UL, false), (4UL, false)])
  assert_true(rt.relay.publish_namespace(a, full, notify))
  rt.fanout_external_ns_event(ctx, full, true, 150000L)
  assert_true(rt.relay.unpublish_namespace(a, full, notify))
  assert_eq(notifications(), [(0UL, true), (4UL, true)])
  rt.fanout_external_ns_event(ctx, full, false, 160000L)
  assert_eq(notifications(), [(0UL, false), (4UL, false)])
  // Simulate a missing event in either direction. A second worker can
  // already have consumed the delta from a shared directory.
  rt.record_sibling_ns(full, b'\x01')
  rt.reconcile_namespace_watches(ctx, 161000L)
  assert_eq(notifications(), [(0UL, true), (4UL, true)])
  rt.reconcile_namespace_watches(ctx, 162000L)
  assert_eq(notifications(), [])
  rt.remove_sibling_ns(full, b'\x01')
  rt.reconcile_namespace_watches(ctx, 163000L)
  assert_eq(notifications(), [(0UL, false), (4UL, false)])
  // One overfull watch cannot silence other streams on this connection.
  guard viewer.pc.req_streams[0].1 is SubNamespace(_, w) else {
    fail("No namespace watch")
  }
  w.key_bytes = 512 * 1024 - 1
  rt.fanout_external_ns_event(ctx, full, true, 170000L)
  assert_true(w.cancelled && w.known.is_empty() && w.key_bytes == 0)
  assert_eq(notifications(), [(4UL, true)])
  viewer.pull_dispatch(rt.relay, [viewer], 180UL, [])
  assert_eq(viewer.pc.req_streams.length(), 1)
  assert_eq(viewer.pc.req_streams[0].0, 4UL)
  // Reconciliation is incremental even when one peer has many watches.
  for i in 2..<=9 {
    open(i.to_uint64() * 4UL, i.to_uint64() * 2UL)
  }
  assert_eq(notifications().length(), 8)
  rt.reconcile_namespace_watches(ctx, 190000L)
  let first_batch = notifications()
  assert_eq(first_batch.length(), 8)
  assert_true(first_batch.all(msg => !msg.1))
  rt.reconcile_namespace_watches(ctx, 200000L)
  assert_eq(notifications(), [(36UL, false)])
  rt.reconcile_namespace_watches(ctx, 210000L)
  assert_eq(notifications(), [])
}
