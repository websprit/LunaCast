///|
/// Lossless bounded-wait receive from an `@async.Queue[X]`.
///
/// Why this helper is mandatory instead of `@async.with_timeout_opt(ms, () => q.get())`:
/// in `moonbitlang/async`, `Queue::try_put` hands items directly to the head
/// reader via `reader.value = Some(data)` without placing them back into
/// `self.buffer`. When `with_timeout_opt`'s timer fires right as `try_put` wakes
/// that reader, `Queue::get` returns the delivered value (swallowing the
/// cancellation so the item is not dropped), but `with_timeout_opt` has already
/// called `group.return_immediately(None)` and discards the closure's return
/// value, silently losing the message.
///
/// Capturing the received element into an outer `mut` binding ensures that even
/// when the timer wins the race, `with_task_group` waits for the cancelled
/// `q.get()` child to complete `got = Some(v)` before returning, guaranteeing
/// zero message loss while still propagating external task cancellations.
async fn[X] queue_get_timeout(q : @async.Queue[X], ms : Int32) -> X? {
  let fast = q.try_get() catch { _ => return None }
  if fast is Some(x) {
    return Some(x)
  }
  if ms <= 0 {
    return None
  }
  let mut got : X? = None
  ignore(
    @async.with_timeout_opt(ms, () => got = Some(q.get())) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    },
  )
  got
}
