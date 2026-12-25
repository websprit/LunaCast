///|
async test "RSS probe keeps polling after a control-only receive batch" {
  let mut rounds = 0
  let delivered = count_rss_deliveries(1, () => rounds += 1, _ => {
    if rounds == 2 {
      [(1UL, 0UL, b"live-quic-rss")]
    } else {
      []
    }
  })
  assert_eq(delivered, 1)
  assert_eq(rounds, 2)
}

///|
async test "RSS probe counts distinct matching subscribers and bounds retries" {
  let polls = [0, 0, 0]
  let probe = (1UL, 0UL, b"live-quic-rss")
  let delivered = count_rss_deliveries(3, () => (), i => {
    polls[i] += 1
    match i {
      0 => [probe, probe]
      1 if polls[i] == 3 => [probe]
      _ =>
        [
          (2UL, 0UL, b"live-quic-rss"),
          (1UL, 1UL, b"live-quic-rss"),
          (1UL, 0UL, b"other"),
        ]
    }
  })
  assert_eq(delivered, 2)
  assert_eq(polls[0], 1)
  assert_eq(polls[1], 3)
  assert_true(polls[2] >= 3 && polls[2] <= 32)
}
