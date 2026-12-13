///|
test "a missing publisher route does not suppress the next NEW_GROUP_REQUEST" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let subscriber = relay.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"feedback"], },
    name: b"video",
  }
  ignore(
    relay.register_publisher(publisher, track, 1UL, kind=Video, track_properties=[
      IntPair(@wire.prop_dynamic_groups, 1UL),
    ]),
  )
  assert_true(relay.subscribe(subscriber, 0UL, track) is Ok(..))
  let mut attempts = 0
  for _ in 0..<2 {
    assert_true(
      relay.update_subscription(
        subscriber,
        0UL,
        [{ ptype: @wire.param_new_group_request, value: @wire.VarInt(0UL), }],
        on_upstream=action => {
          attempts += 1
          dispatch_upstream_action(
            action,
            0L,
            0UL,
            _ => None,
            relay,
            ws_peers=Map([]),
          )
        },
      ),
    )
  }
  assert_eq(attempts, 2)
}
