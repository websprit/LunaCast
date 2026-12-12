///|
/// Wait for one datagram, then share a single millisecond across the rest
/// of the burst. The packet cap also bounds work when the socket stays hot.
/// A successful UDP read can yield after consuming bytes. Deliver inside
/// the timeout scope so a timer winning that race cannot discard the read.
async fn recv_batch(
  wait_ms : Int32,
  next_tx : Int64?,
  now_us : () -> Int64,
  recv : async () -> Int32,
  deliver : (Int32, Int64) -> Unit,
) -> Unit {
  let wait = recv_wait_ms(wait_ms, next_tx, now_us())
  let mut first_at = -1L
  ignore(
    @async.with_timeout_opt(wait, () => {
      let n = recv()
      if n > 0 {
        first_at = now_us()
        deliver(n, first_at)
      }
    }) catch {
      _ => None
    },
  )
  guard first_at >= 0L else { return }
  let limit = first_at + 1000L
  let stop = match next_tx {
    Some(at) if at < limit => at
    _ => limit
  }
  guard now_us() < stop else { return }
  ignore(
    @async.with_timeout_opt(1, () => {
      for _ in 1..<16 {
        if @async.is_being_cancelled() || now_us() >= stop {
          break
        }
        let n = recv()
        if n <= 0 {
          break
        }
        deliver(n, now_us())
      }
    }) catch {
      _ => None
    },
  )
}
