///|
/// Detach pending events in order. Empty polls return `None` without
/// allocating an array. Reentrant writes go into the next batch.
///
/// ```mbt test
/// test {
///   let state = MoqtSession::new(Server)
///   assert_true(state.take_events_if_any() is None)
/// }
/// ```
pub fn MoqtSession::take_events_if_any(
  self : MoqtSession,
) -> Array[SessionEvent]? {
  if self.events.is_empty() {
    return None
  }
  let batch = self.events
  self.events = []
  Some(batch)
}

///|
/// Return a detached batch, including a fresh mutable array for an empty poll.
pub fn MoqtSession::take_events(self : MoqtSession) -> Array[SessionEvent] {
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
///   let state = MoqtSession::new(Server)
///   assert_true(state.take_actions_if_any() is None)
/// }
/// ```
pub fn MoqtSession::take_actions_if_any(
  self : MoqtSession,
) -> Array[SessionAction]? {
  if self.actions.is_empty() {
    return None
  }
  let batch = self.actions
  self.actions = []
  Some(batch)
}

///|
/// Return a detached batch, including a fresh mutable array for an empty poll.
pub fn MoqtSession::take_actions(self : MoqtSession) -> Array[SessionAction] {
  match self.take_actions_if_any() {
    None => []
    Some(batch) => batch
  }
}
