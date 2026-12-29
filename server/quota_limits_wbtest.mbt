///|
test "admin window expiring at exactly one minute accepts the next write" {
  let limiter = AdminRateLimiter::new(1)
  assert_eq(limiter.allow("first", 0UL), (true, 0))
  assert_eq(limiter.allow("first", 59999UL), (false, 1))
  assert_eq(limiter.allow("first", 60000UL), (true, 0))
  let max = 0xFFFF_FFFF_FFFF_FFFFUL
  assert_eq(limiter.allow("late", max - 500UL), (true, 0))
  assert_eq(limiter.allow("late", max), (false, 60))
  for i in 0..<=max_admin_rate_limit_keys {
    assert_eq(limiter.allow("test\{i}", 1UL), (true, 0))
  }
  assert_eq(limiter.buckets.length(), max_admin_rate_limit_keys)
  assert_eq(limiter.allow("test\{max_admin_rate_limit_keys}", 2UL), (false, 60))
}

///|
test "opening one more track at capacity cannot refill every publisher's rate budget" {
  let limiter = TrackRateLimiter::new(1)
  let disabled = TrackRateLimiter::new(0)
  let keys = Array::makei(max_track_rate_limit_keys, i => {
    @cluster.string_to_utf8_bytes("camera-\{i}")
  })
  for key in keys {
    assert_true(limiter.allow(key, 1000UL))
    assert_true(disabled.allow(key, 1000UL))
  }
  assert_true(disabled.buckets.is_empty())
  assert_true(limiter.allow(b"new", 1200UL))
  assert_false(limiter.allow(b"new", 1201UL))
  assert_eq(limiter.buckets.length(), max_track_rate_limit_keys)
  let survivors = keys.filter(k => limiter.buckets.contains(k))
  assert_eq(survivors.length(), max_track_rate_limit_keys - 1)
  for key in survivors {
    assert_false(limiter.allow(key, 1300UL))
    assert_true(limiter.allow(key, 2000UL))
  }
}

///|
test "SFU room quota permits an existing participant's second track and rejects a new member" {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      server_mode=Sfu,
      auto_room_catalog=true,
      max_participants_per_room=1,
      log_format=Json,
      allow_unauthenticated=true,
    ),
  )
  assert_true(
    rt.rooms.auto_register_published_track(
      "test",
      "other",
      "video",
      @sfu.ParticipantCapabilities::standard(),
      1UL,
    )
    is Some(_),
  )
  let same : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"test", b"other"], },
    name: b"audio",
  }
  assert_true(rt.check_sfu_publish_quota(same) is None)
  assert_true(
    rt.check_sfu_publish_quota({ ..same, track_ns: { parts: [b"live"], }, })
    is None,
  )
  guard rt.check_publish_admission(repair_test_track, 0UL, [], 10000L)
    is Some((code, reason)) else {
    fail("over-quota publication was admitted")
  }
  assert_eq(code, @wire.req_err_excessive_load)
  assert_true(
    @cluster.decode_utf8_strict(reason[:]).contains("participant quota"),
  )
  assert_eq(rt.rooms.participant_count("test"), 1)
}
