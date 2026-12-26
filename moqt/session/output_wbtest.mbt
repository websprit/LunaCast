///|
test "empty polls and callback writes keep output batches independent" {
  let state = MoqtSession::new(Server)
  state.take_events().clear()
  state.take_actions().push(ReleaseStream(0UL))
  assert_true(state.take_events_if_any() is None)
  assert_true(state.take_actions_if_any() is None)
  let event = fn(i : UInt64) -> SessionEvent {
    RequestClosed(stream_id=i, complete=true)
  }
  for id in [1UL, 2UL] {
    state.events.push(event(id))
    state.actions.push(ReleaseStream(id))
  }
  let events = state.take_events_if_any().unwrap()
  let actions = state.take_actions_if_any().unwrap()
  for i, item in events {
    let id = i.to_uint64() + 1UL
    assert_true(item == event(id))
    assert_true(actions[i] == ReleaseStream(id))
    state.events.push(event(id + 2UL))
    state.actions.push(ReleaseStream(id + 2UL))
  }
  assert_eq(events.length(), 2)
  assert_eq(actions.length(), 2)
  assert_true(state.take_events() == [event(3UL), event(4UL)])
  assert_true(state.take_actions() == [ReleaseStream(3UL), ReleaseStream(4UL)])
  assert_true(state.take_events_if_any() is None)
  assert_true(state.take_actions_if_any() is None)
}
