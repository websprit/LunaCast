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
  for key in ["max-objects", "hold-ms", "timeout-ms"] {
    let args = ["--addr=127.0.0.1:4433", "--\{key}=4294967296"]
    assert_true(parse_cli_opts(args[:]) is Err(_))
  }
}
