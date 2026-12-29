///|
async test "QMUX blocked writes reserve bytes before handoff and preserve FIFO through the close frame" {
  let tx = WsTxQueue::new(capacity=1)
  let first : WsTxItem = {
    wire: b"data",
    ack_psid: 8UL,
    ack_bytes: 4,
    terminal: false,
  }
  let last : WsTxItem = {
    wire: b"close",
    ack_psid: 0UL,
    ack_bytes: 0,
    terminal: true,
  }
  assert_true(tx.push(first))
  assert_eq(tx.pending_bytes, 4L)
  @async.with_task_group(group => {
    let sender = group.spawn(() => tx.push(last))
    for _ in 0..<100 {
      if tx.pending_bytes == 9L {
        break
      }
      @async.pause()
    }
    @async.pause()
    assert_eq(tx.pending_bytes, 9L)
    // Drain both frames before the blocked producer can run again.
    guard tx.frames.try_get() is Some(a) && tx.frames.try_get() is Some(b) else {
      fail("lost queued frame")
    }
    assert_eq(a.ack_psid, 8UL)
    assert_eq(a.wire, b"data")
    assert_eq(b.wire, b"close")
    assert_true(b.terminal)
    tx.pending_bytes -= a.wire.length().to_int64() + b.wire.length().to_int64()
    assert_true(sender.wait())
  })
  assert_eq(tx.pending_bytes, 0L)
}

///|
async test "QMUX blocked enqueue rolls back only the refused bytes on timeout or shutdown" {
  let item : WsTxItem = {
    wire: b"data",
    ack_psid: 8UL,
    ack_bytes: 4,
    terminal: false,
  }
  let tx = WsTxQueue::new(capacity=1)
  assert_true(tx.push(item))
  assert_false(tx.push(item, timeout_ms=10))
  assert_eq(tx.pending_bytes, 4L)
  @async.with_task_group(group => {
    let sender = group.spawn(() => tx.push(item))
    for _ in 0..<100 {
      if tx.pending_bytes == 8L {
        break
      }
      @async.pause()
    }
    assert_eq(tx.pending_bytes, 8L)
    tx.frames.close()
    assert_false(sender.wait())
  })
  assert_false(tx.push(item))
  assert_eq(tx.pending_bytes, 4L)
  assert_true(tx.frames.try_get() is Some({ wire: b"data", .. }))
}
