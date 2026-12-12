///|
test "media rate: full millisecond precision under different pump cadences" {
  for bps in [1L, 4000L, 8001L, 64_000L, 350_003L, 2_000_000L] {
    for step in [1, 2, 13, 16, 20, 100] {
      let bucket = MediaRateLimiter::new()
      bucket.refill(bps, 0UL)
      let burst = if bps / 32L > 4096L { bps / 32L } else { 4096L }
      assert_eq(bucket.bytes, burst)
      bucket.charge(burst.to_int())
      let mut sent = 0L
      for t = step; t <= 16_000; t = t + step {
        bucket.refill(bps, t.to_uint64())
        let due = bps * t.to_int64() / 8000L - sent
        assert_eq(bucket.bytes, due)
        assert_eq(bucket.can_send(), due > 0L)
        if bucket.can_send() {
          bucket.charge(due.to_int())
          sent += due
        }
      }
    }
  }
}

///|
test "media rate: zero timestamp, backward clock and oversize object debt" {
  let bucket = MediaRateLimiter::new()
  bucket.refill(4000L, 0UL)
  bucket.charge(4097)
  bucket.refill(4000L, 0UL)
  assert_false(bucket.can_send())
  bucket.refill(4000L, 3UL)
  bucket.refill(4000L, 1UL)
  bucket.refill(4000L, 3UL)
  assert_false(bucket.can_send())
  bucket.refill(4000L, 4UL)
  assert_eq(bucket.bytes, 1L)
  bucket.charge(9001)
  bucket.refill(4000L, 18_005UL)
  assert_false(bucket.can_send())
  bucket.refill(4000L, 18_006UL)
  assert_eq(bucket.bytes, 1L)
}

///|
test "media rate: tightened claims clamp bursts, idle time cannot bank fractions" {
  let bucket = MediaRateLimiter::new()
  bucket.refill(0L, 1UL)
  bucket.charge(10_000_000)
  assert_true(bucket.can_send())
  bucket.refill(2_000_000L, 2UL)
  assert_eq(bucket.bytes, 62_500L)
  bucket.refill(4000L, 2UL)
  assert_eq(bucket.bytes, 4096L)
  bucket.charge(1)
  bucket.refill(4000L, 5UL)
  assert_eq(bucket.bytes, 4096L)
  bucket.charge(4096)
  bucket.refill(4000L, 6UL)
  assert_false(bucket.can_send())
  bucket.refill(4000L, 7UL)
  assert_true(bucket.can_send())
}

///|
test "media rate: extreme rates and long idle times saturate without wrap" {
  let bucket = MediaRateLimiter::new()
  let max_rate = 0x7FFF_FFFF_FFFF_FFFFL
  bucket.refill(max_rate, 1UL)
  bucket.charge(1)
  bucket.refill(max_rate, 8000UL)
  assert_eq(bucket.bytes, max_rate / 32L)
  bucket.charge(4096)
  bucket.refill(max_rate, 0xFFFF_FFFF_FFFF_FFFFUL)
  assert_eq(bucket.bytes, max_rate / 32L)
}
