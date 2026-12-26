///|
/// Detach pending events in order. Empty polls return `None` without
/// allocating an array. Reentrant writes go into the next batch.
///
/// ```mbt test
/// test {
///   let state = H3WebTransportServer::new()
///   assert_true(state.take_events_if_any() is None)
/// }
/// ```
pub fn H3WebTransportServer::take_events_if_any(
  self : H3WebTransportServer,
) -> Array[WtEvent]? {
  if self.events.is_empty() {
    return None
  }
  let batch = self.events
  self.events = []
  Some(batch)
}

///|
/// Return a detached batch, including a fresh mutable array for an empty poll.
pub fn H3WebTransportServer::take_events(
  self : H3WebTransportServer,
) -> Array[WtEvent] {
  match self.take_events_if_any() {
    None => []
    Some(batch) => batch
  }
}

///|
/// Detach pending actions in order. Empty polls return `None` without
/// allocating an array. Reentrant writes go into the next batch.
///
/// ```mbt test
/// test {
///   let state = H3WebTransportServer::new()
///   assert_true(state.take_actions_if_any() is None)
/// }
/// ```
pub fn H3WebTransportServer::take_actions_if_any(
  self : H3WebTransportServer,
) -> Array[WtAction]? {
  if self.actions.is_empty() {
    return None
  }
  let batch = self.actions
  self.actions = []
  Some(batch)
}

///|
/// Return a detached batch, including a fresh mutable array for an empty poll.
pub fn H3WebTransportServer::take_actions(
  self : H3WebTransportServer,
) -> Array[WtAction] {
  match self.take_actions_if_any() {
    None => []
    Some(batch) => batch
  }
}
