///|
async test "queue_get_timeout: lossless under 4000-message tight 1ms timeout race" {
  let q : @async.Queue[Int32] = @async.Queue(kind=Unbounded)
  let total = 4000
  let mut received = 0
  let mut expected_next = 0
  let mut order_ok = true
  let mut producer_done = false
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      for i in 0..<total {
        ignore(q.try_put(i) catch { _ => false })
        if i % 8 == 0 {
          @async.sleep(1)
        } else {
          @async.pause()
        }
      }
      producer_done = true
    })
    while !producer_done || received < total {
      match queue_get_timeout(q, 1) {
        Some(v) => {
          if v != expected_next {
            order_ok = false
          }
          expected_next += 1
          received += 1
        }
        None => ()
      }
    }
  })
  assert_eq(received, total)
  assert_true(order_ok)
}

///|
async test "queue_get_timeout: handles buffered fast-path, zero timeout, and closed queue" {
  let q : @async.Queue[Int32] = @async.Queue(kind=Unbounded)
  assert_eq(queue_get_timeout(q, 0), None)
  ignore(q.try_put(42) catch { _ => false })
  ignore(q.try_put(99) catch { _ => false })
  // Buffered items return immediately even with 0ms timeout.
  assert_eq(queue_get_timeout(q, 0), Some(42))
  // Closing a non-empty queue preserves buffered elements until drained, then returns None.
  q.close()
  assert_eq(queue_get_timeout(q, 5), Some(99))
  assert_eq(queue_get_timeout(q, 5), None)
}
