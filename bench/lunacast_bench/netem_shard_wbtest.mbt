///|
test "shards balance 100 subscribers and do not count the separate publisher" {
  let expected = [0, 17, 17, 17, 17, 16, 16]
  for part, count in expected {
    let shard = NetemShard::parse([
      part.to_string(),
      "run",
      "6",
      "100",
      "10",
      "1",
      "3000",
    ])
    assert_eq(shard.receivers(), count)
    assert_eq(shard.frames, 3000)
    assert_eq(shard.payload_size, 25_000)
    assert_true(shard.encrypted)
  }
}

///|
test "invalid shard settings cannot silently shorten or downgrade a run" {
  for
    args in [
      ["0", "run", "1", "1", "10", "1"],
      ["3", "run", "2", "2", "10", "1", "1000"],
      ["1", "run", "0", "2", "10", "1", "1000"],
      ["1", "run", "3", "2", "10", "1", "1000"],
      ["1", "", "1", "1", "10", "1", "1000"],
      ["0", "run", "1", "1", "0", "1", "1000"],
      ["0", "run", "1", "1", "10", "true", "1000"],
      ["1", "run", "1", "1", "10", "1", "0"],
      ["1", "run", "1", "1", "10", "1", "4294967297"],
    ] {
    assert_true((Some(NetemShard::parse(args[:])) catch { _ => None }) is None)
  }
}

///|
test "each shard checks every payload and rejects duplicates, malformed IDs and tampering" {
  let times = FixedArray::make(2, 0L)
  let raw = b"abc"
  for
    (g, o, data) in [
      (0UL, 0UL, raw),
      (3UL, 0UL, raw),
      (1UL, 1UL, raw),
      (1UL, 0UL, b"xyz"),
    ] {
    assert_true(
      (Some(shard_receive(times, None, raw, g, o, data)) catch { _ => None })
      is None,
    )
  }
  assert_eq(times[0], 0L)
  shard_receive(times, None, raw, 2UL, 0UL, raw)
  assert_true(
    (Some(shard_receive(times, None, raw, 2UL, 0UL, raw)) catch { _ => None })
    is None,
  )
  let (tx, rx) = netem_keyrings(1, true)
  let enc = tx.unwrap().create_stream_encryptor("pub", "video", 101UL)
  let encrypted = enc.encrypt_frame(raw[:], 1UL, 0UL, true)
  assert_true(
    (Some(shard_receive(times, rx[0], raw, 1UL, 0UL, encrypted + b"x")) catch {
      _ => None
    })
    is None,
  )
  assert_eq(times[0], 0L)
  shard_receive(times, rx[0], raw, 1UL, 0UL, encrypted)
  assert_true(times[0] > 0L && times[1] > 0L)
}
