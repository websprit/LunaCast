///|
test "shards join groups by ID and measure the first decoded arrival" {
  // Two frames per subscriber. Part one receives two clients, part two one.
  // The second frame finishes first on client 0 of part one.
  let report = summarize_shards(
    [
      "start,0,0,0,1000\ntx,0,0,1,1005\ntx,0,0,2,1040\nend,0,0,0,1050\n", "rx,1,0,1,1120\nrx,1,0,2,1090\nrx,1,1,1,1040\nrx,1,1,2,1080\n",
      "rx,2,0,1,2000\nrx,2,0,2,2030\n",
    ],
    3,
    10,
    2,
    true,
    "bbr",
    "auto",
  )
  guard report is Object(row) && row["transport"] is Object(t) else {
    fail("invalid report")
  }
  assert_eq(row["received"], 6)
  assert_eq(row["shards"], 2)
  assert_eq(row["first_frame_p50_ms"], 90)
  assert_eq(row["e2e_p99_ms"], 990)
  assert_eq(row["scheduled_p99_ms"], 1000)
  assert_eq(row["scheduled_max_ms"], 1010)
  assert_eq(row["scheduled_over_1s"], 2)
  assert_eq(row["offered_mbps"], 8)
  assert_eq(t["worst_scheduled_subscriber_p99_ms"], 1000)
  assert_eq(t["worst_subscriber_p99_ms"], 990)
  assert_eq(t["publish_lag_p99_ms"], 5)
}

///|
test "shards reject incomplete, duplicated, misrouted and impossible records" {
  let tx = "start,0,0,0,1000\ntx,0,0,1,1010\ntx,0,0,2,1025\nend,0,0,0,1040"
  let rx = "rx,1,0,1,1111\nrx,1,0,2,1121"
  for
    invalid in [
      "rx,1,0,1,1111",
      "rx,1,0,1,1111\nrx,1,0,1,1121",
      "rx,2,0,1,1111\nrx,1,0,2,1121",
      "rx,1,1,1,1111\nrx,1,0,2,1121",
      "rx,1,0,0,1111\nrx,1,0,2,1121",
      "rx,1,0,3,1111\nrx,1,0,2,1121",
      "rx,1,0,4294967297,1111\nrx,1,0,2,1121",
      "rx,1,0,1,1009\nrx,1,0,2,1121",
      "rx,1,0,1,18446744073709552727\nrx,1,0,2,1121",
      "rx,1,0,1,1111,\nrx,1,0,2,1121",
      "rx,1,0,1,1111\n\nrx,1,0,2,1121",
      "tx,1,0,1,1111\nrx,1,0,2,1121",
      "rx,1,0,1,1111\nrx,1,0,2,+1121",
      "rx,1,0,1,1111\nrx,1,0,2,",
      rx + "\nrx,1,0,2,1121",
    ] {
    assert_true(
      (Some(summarize_shards([tx, invalid], 1, 10, 2, true, "bbr", "auto")) catch {
        _ => None
      })
      is None,
    )
  }
  for
    invalid in [
      "tx,0,0,1,1010\ntx,0,0,2,1025\nend,0,0,0,1040",
      "start,0,0,0,1000\ntx,0,0,1,1010\ntx,0,0,2,1025",
      "start,0,0,0,1000\ntx,0,0,1,1010\nend,0,0,0,1040",
      "start,0,0,0,1000\ntx,0,0,1,1010\ntx,0,0,1,1025\nend,0,0,0,1040",
      "start,0,0,0,1000\ntx,0,0,1,1030\ntx,0,0,2,1025\nend,0,0,0,1040",
      "start,0,0,0,1000\ntx,0,0,1,1010\ntx,0,0,2,1025\nend,0,0,0,1024",
      tx + "\nend,0,0,0,1040",
    ] {
    assert_true(
      (Some(summarize_shards([invalid, rx], 1, 10, 2, true, "bbr", "auto")) catch {
        _ => None
      })
      is None,
    )
  }
}

///|
test "shards retain late samples in their original 100 frame window" {
  let tx = StringBuilder()
  let rx = StringBuilder()
  let start = 1_797_053_211_206L
  tx.write_string("start,0,0,0,\{start}\n")
  for index in 0..<101 {
    let at = start + index.to_int64() * 20L
    let delay = if index == 99 {
      1500L
    } else if index == 100 {
      1000L
    } else {
      150L
    }
    tx.write_string("tx,0,0,\{index + 1},\{at}\n")
    rx.write_string("rx,1,0,\{index + 1},\{at + delay}\n")
  }
  tx.write_string("end,0,0,0,\{start + 2020L}\n")
  let report = summarize_shards(
    [tx.to_string(), rx.to_string()],
    1,
    10,
    101,
    false,
    "newreno",
    "bytes",
  )
  guard report is Object(row) &&
    row["scheduled_windows"] is Array([Object(a), Object(b)]) else {
    fail("expected two windows")
  }
  assert_eq(a["first_gid"], 1)
  assert_eq(a["last_gid"], 100)
  assert_eq(a["samples"], 100)
  assert_eq(a["scheduled_p99_ms"], 150)
  assert_eq(a["scheduled_max_ms"], 1500)
  assert_eq(a["scheduled_over_1s"], 1)
  assert_eq(b["first_gid"], 101)
  assert_eq(b["last_gid"], 101)
  assert_eq(b["samples"], 1)
  assert_eq(b["scheduled_p99_ms"], 1000)
  assert_eq(row["scheduled_p99_ms"], 1000)
  assert_eq(row["scheduled_over_1s"], 2)
  assert_eq(row["elapsed_ms"], 3480)
}

///|
test "failed fanout reports verified receipts without treating them as a pass" {
  let tx = "start,0,0,0,1000\ntx,0,0,1,1005\ntx,0,0,2,1040\nend,0,0,0,1050\n"
  let rx = "rx,1,1,2,1080\nrx,1,0,2,1090\nrx,1,0,1,1120\n"
  let missing = [tx, rx, ""]
  assert_eq(failed_receipt_count(missing, 3, 2), Some(3))
  assert_eq(failed_receipt_count([tx, "", ""], 3, 2), Some(0))
  assert_eq(failed_receipt_count([tx, rx + rx, ""], 3, 2), None)
  assert_eq(failed_receipt_count(["", rx, ""], 3, 2), None)
  assert_eq(failed_receipt_count([tx, "", rx], 3, 2), None)
  assert_eq(failed_receipt_count([tx], 3, 2), None)
  assert_true(
    (Some(summarize_shards(missing, 3, 10, 2, true, "bbr", "auto")) catch {
      _ => None
    })
    is None,
  )
}
