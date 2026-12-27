///|
fn capture_object(
  group : UInt64,
  id~ : UInt64 = 0UL,
  payload~ : Bytes = b"",
  properties~ : Bytes = b"",
) -> @client.ReceivedObject {
  {
    track: None,
    track_alias: 1UL,
    group_id: group,
    subgroup_id: 0UL,
    object_id: id,
    properties,
    payload,
  }
}

///|
test "a zero publisher wait does not disable the receive timeout" {
  let args = ["--addr=127.0.0.1:4433", "--timeout-ms=4500"]
  assert_true(parse_cli_opts(args[:]) is Ok({ rendezvous_ms: None, .. }))
  assert_true(
    parse_cli_opts((args + ["--rendezvous-ms=0"])[:])
    is Ok({ rendezvous_ms: Some(0UL), timeout_ms: 4500, .. }),
  )
  assert_true(
    parse_cli_opts((args + ["--rendezvous-ms=30000"])[:])
    is Ok({ rendezvous_ms: Some(30000UL), .. }),
  )
  assert_true(parse_cli_opts((args + ["--rendezvous-ms=30001"])[:]) is Err(_))
}

///|
test "a short prefix cannot be satisfied by later numbered CLI data" {
  let order = SubscriptionOrder::new(sequence=true)
  let first = capture_object(1UL)
  let second = capture_object(2UL)
  let third = capture_object(3UL)
  assert_true(order.take([third, second], remaining=Some(2)).is_empty())
  assert_eq(order.take([first], remaining=Some(2)), [first, second])
  let gap = SubscriptionOrder::new(sequence=true)
  assert_eq(gap.take([first, third], remaining=Some(2)), [first])
  let failed = try {
    ignore(gap.take([], remaining=Some(1), finished=true))
    false
  } catch {
    e => e.to_string().contains("missing data group 2")
  }
  assert_true(failed)
  let duplicate = SubscriptionOrder::new(sequence=true)
  let rejected = try {
    ignore(duplicate.take([first, first], remaining=Some(2)))
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}

///|
test "only CLI data with one object per group declares a contiguous sequence" {
  guard parse_cli_opts(["--addr=localhost:4433", "--framing=line"][:])
    is Ok(opts) else {
    fail("CLI options")
  }
  assert_true(opts.publication_props().contains(cli_data_sequence))
  assert_true(opts.publication_props().contains(@wire.lunacast_data_track))
  assert_true(
    opts
    .publication_props()
    .contains(IntPair(@wire.prop_max_cache_duration, 5000UL)),
  )
  opts.framing = @client.AnnexB
  assert_false(opts.publication_props().contains(cli_data_sequence))
  opts.media_kind = @client.Video
  assert_true(opts.publication_props().is_empty())
  guard parse_cli_opts(["--addr=localhost:4433", "--data-replay-ms=0"][:])
    is Ok(none) else {
    fail("no-cache")
  }
  assert_true(
    none
    .publication_props()
    .contains(IntPair(@wire.prop_max_cache_duration, 0UL)),
  )
  assert_true(
    parse_cli_opts(["--addr=localhost:4433", "--data-replay-ms=60001"][:])
    is Err(_),
  )
}

///|
test "finite file capture orders a fragmented middle frame across receive batches" {
  let order = SubscriptionOrder::new()
  let first = capture_object(1UL, payload=Bytes::make(15, b'A'))
  let middle = capture_object(2UL, payload=Bytes::make(4096, b'B'))
  let last = capture_object(3UL, payload=Bytes::make(17, b'C'))
  let output = order.take([first], remaining=Some(3))
  output.append(order.take([last], remaining=Some(3 - output.length())))
  output.append(order.take([middle], remaining=Some(3 - output.length())))
  assert_eq(output.map(o => o.payload.length()), [15, 4096, 17])
}

///|
test "finite capture flushes partial groups on EOF or timeout after idle polls" {
  let order = SubscriptionOrder::new()
  let a = capture_object(7UL, id=1UL)
  let b = capture_object(7UL, id=5UL)
  let c = capture_object(13UL)
  assert_true(order.take([c, b], remaining=Some(4)).is_empty())
  for _ in 0..<16 {
    assert_true(order.take([], remaining=Some(4)).is_empty())
  }
  assert_eq(order.take([a], remaining=Some(4), finished=true), [a, b, c])
  assert_true(order.take([], remaining=Some(1), finished=true).is_empty())
}

///|
test "an empty final poll drains the file and a full batch respects the limit" {
  let a = capture_object(1UL)
  let b = capture_object(2UL)
  let c = capture_object(3UL)
  let order = SubscriptionOrder::new()
  assert_true(order.take([b], remaining=Some(3)).is_empty())
  assert_eq(order.take([], remaining=Some(3), finished=true), [b])
  let other = SubscriptionOrder::new()
  assert_true(other.take([c], remaining=Some(2)).is_empty())
  assert_eq(other.take([b, a], remaining=Some(2)), [a, b])
  assert_true(other.pending.is_empty())
}

///|
test "stdout and open-ended subscriptions emit every batch immediately" {
  let order = SubscriptionOrder::new()
  let a = capture_object(1UL)
  let b = capture_object(2UL)
  let c = capture_object(3UL)
  assert_eq(order.take([c, a], remaining=None), [a, c])
  assert_eq(order.take([b], remaining=None), [b])
  assert_true(order.pending.is_empty())
}

///|
test "the capture window advances in order and rejects older late arrivals" {
  let order = SubscriptionOrder::new()
  let batch = Array::makei(33, i => capture_object((33 - i).to_uint64()))
  assert_eq(order.take(batch, remaining=Some(100)), [capture_object(1UL)])
  assert_eq(order.pending.length(), 32)
  assert_eq(order.take([capture_object(34UL)], remaining=Some(99)), [
    capture_object(2UL),
  ])
  assert_eq(order.pending.length(), 32)
  let rejected = try {
    ignore(order.take([capture_object(1UL)], remaining=Some(98)))
    false
  } catch {
    Failure::Failure(message) =>
      message.contains("older than the reorder window")
    _ => false
  }
  assert_true(rejected)
}

///|
test "file capture bounds retained payload and property bytes even for a large limit" {
  let order = SubscriptionOrder::new()
  let frame = Bytes::make(4 * 1024 * 1024, b'X')
  let a = capture_object(1UL, payload=frame)
  let b = capture_object(2UL, payload=frame)
  let c = capture_object(3UL, properties=b"\x01")
  assert_true(order.take([b, a], remaining=Some(1_000_000)).is_empty())
  assert_eq(order.take([c], remaining=Some(1_000_000)), [a])
  assert_eq(order.take([], remaining=Some(999_999), finished=true), [b, c])
}

///|
test "an exhausted file limit never falls back to open-ended output" {
  let order = SubscriptionOrder::new()
  assert_true(order.take([capture_object(4UL)], remaining=Some(0)).is_empty())
  assert_eq(order.take([capture_object(5UL)], remaining=None), [
    capture_object(5UL),
  ])
}

///|
test "oversized capture flags cannot silently disable limits" {
  for key in ["max-objects", "hold-ms", "timeout-ms", "rendezvous-ms"] {
    let args = ["--addr=127.0.0.1:4433", "--\{key}=4294967296"]
    assert_true(parse_cli_opts(args[:]) is Err(_))
  }
}
