///|
/// Integer milliseconds on a shared host. The column bounds also ensure
/// that malformed large IDs cannot wrap into a valid receiver or group.
fn shard_decimal(field : StringView, limit : Int64) -> Int64 raise {
  guard !field.is_empty() else { fail("empty shard field") }
  let mut value = 0L
  for c in field {
    guard c >= '0' && c <= '9' else { fail("invalid shard field") }
    value = value * 10L + (c.to_int() - 48).to_int64()
    guard value <= limit else { fail("shard value out of range") }
  }
  value
}

///|
fn shard_row(
  line : StringView,
  part : Int32,
  peers : Int32,
  frames : Int32,
) -> (StringView, Int32, Int32, Int64) raise {
  let fields = line.strip_suffix("\r").unwrap_or(line).split(",").to_array()
  guard fields[:] is [kind, shard, index, gid, timestamp] &&
    shard_decimal(shard, 255L) == part.to_int64() else {
    fail("malformed row or incorrect shard in part \{part}")
  }
  let peer = shard_decimal(index, (peers - 1).to_int64()).to_int()
  let group = shard_decimal(gid, frames.to_int64()).to_int()
  let at = shard_decimal(timestamp, 999_999_999_999_999L)
  guard at > 0L else { fail("missing shard timestamp") }
  (kind, peer, group, at)
}

///|
/// Count exact millisecond values. Repeated latencies share a bucket so
/// long runs don't need several full copies of every subscriber's samples.
priv struct ShardDelays {
  counts : Map[Int64, Int32]
  mut total : Int32
  mut over_1s : Int32
  mut largest : Int64
}

///|
fn ShardDelays::new() -> ShardDelays {
  { counts: {}, total: 0, over_1s: 0, largest: 0L, }
}

///|
fn ShardDelays::record(self : ShardDelays, ms : Int64) -> Unit {
  self.counts[ms] = self.counts.get(ms).unwrap_or(0) + 1
  self.total += 1
  if ms >= 1000L {
    self.over_1s += 1
  }
  if ms > self.largest {
    self.largest = ms
  }
}

///|
/// Match percentile_ms (zero-based floor index) without overflowing
/// Int32 on 255 subscribers x 100,000 frames.
fn ShardDelays::percentile(self : ShardDelays, pct : Int32) -> Double {
  let values = self.counts.keys().to_array()
  values.sort()
  let rank = ((self.total - 1).to_int64() * pct.to_int64() / 100L).to_int()
  let mut seen = 0
  for ms in values {
    seen += self.counts[ms]
    if seen > rank {
      return ms.to_double()
    }
  }
  abort("unpopulated latency histogram")
}

///|
fn shard_publisher(
  report : String,
  frames : Int32,
) -> (Int64, Array[Int64], Int64) raise {
  let mut start = 0L
  let mut end = 0L
  let mut previous = 0L
  let sent = []
  for line in report.strip_suffix("\n").unwrap_or(report[:]).split("\n") {
    let (kind, _, gid, at) = shard_row(line, 0, 1, frames)
    guard at >= previous && end == 0L else {
      fail("invalid publisher timeline")
    }
    match kind {
      "start" if start == 0L && gid == 0 => start = at
      "tx" if start > 0L && gid == sent.length() + 1 => sent.push(at)
      "end" if gid == 0 && sent.length() == frames && at > start => end = at
      _ => fail("invalid publisher row")
    }
    previous = at
  }
  guard end > 0L else { fail("incomplete publisher report") }
  (start, sent, end)
}

///|
/// Receiver output is grouped by subscriber and group ID. QUIC streams
/// can complete in any order, including a later group arriving first.
fn read_shard_rows(
  report : String,
  part : Int32,
  peers : Int32,
  sent : Array[Int64],
) -> (Array[FixedArray[Int64]], Int32) raise {
  let frames = sent.length()
  let rows = Array::makei(peers, _ => FixedArray::make(frames, 0L))
  guard !report.is_empty() else { return (rows, 0) }
  let mut received = 0
  for line in report.strip_suffix("\n").unwrap_or(report[:]).split("\n") {
    let (kind, index, gid, at) = shard_row(line, part, peers, frames)
    guard kind == "rx" &&
      gid > 0 &&
      at >= sent[gid - 1] &&
      rows[index][gid - 1] == 0L else {
      fail(
        "invalid or duplicate receipt in shard \{part} peer \{index} group \{gid}",
      )
    }
    rows[index][gid - 1] = at
    received += 1
  }
  (rows, received)
}

///|
/// Only for diagnostics on a failed run. Count verified, unique receipts
/// against a complete publisher timeline. Never infer delivery from fanout.
fn failed_receipt_count(
  reports : Array[String],
  subs : Int32,
  frames : Int32,
) -> Int32? {
  let shards = reports.length() - 1
  guard shards > 0 && shards <= subs else { return None }
  try {
    let (_, sent, _) = shard_publisher(reports[0], frames)
    let mut total = 0
    for part in 1..<=shards {
      let peers = shard_size(subs, shards, part)
      let (_, count) = read_shard_rows(reports[part], part, peers, sent)
      total += count
    }
    Some(total)
  } catch {
    _ => None
  }
}

///|
fn summarize_shards(
  reports : Array[String],
  subs : Int32,
  mbps : Int32,
  frames : Int32,
  sframe : Bool,
  cc : String,
  window : String,
) -> Json raise {
  let shards = reports.length() - 1
  guard shards > 0 &&
    shards <= subs &&
    subs <= 255 &&
    frames >= 1 &&
    frames <= 100_000 &&
    mbps >= 1 &&
    mbps <= 100 &&
    (cc == "newreno" || cc == "bbr") else {
    fail("invalid shard configuration")
  }
  ignore(NetemWindow::parse(window))
  let (start, sent, end) = shard_publisher(reports[0], frames)
  let lag = ShardDelays::new()
  for i, at in sent {
    let delay = at - start - i.to_int64() * 20L
    // The sender's monotonic clock and millisecond wall clock are sampled
    // separately, which can put a write one tick ahead of its schedule.
    guard delay >= -1L else { fail("write before scheduled frame") }
    lag.record(if delay < 0L { 0L } else { delay })
  }
  let first = ShardDelays::new()
  let e2e = ShardDelays::new()
  let scheduled = ShardDelays::new()
  let windows = Array::makei((frames + 99) / 100, _ => ShardDelays::new())
  let mut worst = 0.0
  let mut worst_scheduled = 0.0
  let mut last = end
  for part in 1..<=shards {
    let peers = shard_size(subs, shards, part)
    let (rows, received) = read_shard_rows(reports[part], part, peers, sent)
    guard received == peers * frames else {
      fail("shard \{part} has \{received} receipts, expected \{peers * frames}")
    }
    for times in rows {
      let post = []
      let planned = []
      let mut earliest = times[0]
      for i, at in times {
        let delay = at - sent[i]
        let total = at - start - i.to_int64() * 20L
        guard total >= 0L else { fail("receipt before scheduled frame") }
        if at < earliest {
          earliest = at
        }
        if at > last {
          last = at
        }
        e2e.record(delay)
        scheduled.record(total)
        windows[i / 100].record(total)
        post.push(delay.to_double())
        planned.push(total.to_double())
      }
      first.record(earliest - start)
      let p99 = percentile_ms(post, 99)
      let scheduled_p99 = percentile_ms(planned, 99)
      if p99 > worst {
        worst = p99
      }
      if scheduled_p99 > worst_scheduled {
        worst_scheduled = scheduled_p99
      }
    }
  }
  let blocks : Array[Json] = []
  for i, block in windows {
    let lower = i * 100
    let upper = if lower + 100 > frames { frames } else { lower + 100 }
    blocks.push({
      "first_gid": Json::number((lower + 1).to_double()),
      "last_gid": Json::number(upper.to_double()),
      "samples": Json::number(block.total.to_double()),
      "scheduled_p99_ms": Json::number(block.percentile(99)),
      "scheduled_max_ms": Json::number(block.largest.to_double()),
      "scheduled_over_1s": Json::number(block.over_1s.to_double()),
    })
  }
  let published = (end - start).to_double()
  let expected = subs * frames
  // The supervisor only accepts successful processes. Each receiver
  // authenticates and verifies every payload before recording its time.
  {
    "shards": Json::number(shards.to_double()),
    "subs": Json::number(subs.to_double()),
    "bitrate_mbps": Json::number(mbps.to_double()),
    "sframe": Json::boolean(sframe),
    "frames": Json::number(frames.to_double()),
    "received": Json::number(scheduled.total.to_double()),
    "expected": Json::number(expected.to_double()),
    "delivery_pct": Json::number(
      scheduled.total.to_double() * 100.0 / expected.to_double(),
    ),
    "auth_errors": 0,
    "closed_early": 0,
    "first_frame_p50_ms": Json::number(first.percentile(50)),
    "first_frame_p95_ms": Json::number(first.percentile(95)),
    "e2e_p50_ms": Json::number(e2e.percentile(50)),
    "e2e_p95_ms": Json::number(e2e.percentile(95)),
    "e2e_p99_ms": Json::number(e2e.percentile(99)),
    "publish_ms": Json::number(published),
    "offered_mbps": Json::number(
      mbps.to_double() * frames.to_double() * 20.0 / published,
    ),
    "delivery_timeout_ms": 0,
    "quic_cc": Json::string(cc),
    "window_mode": Json::string(window),
    "scheduled_p99_ms": Json::number(scheduled.percentile(99)),
    "scheduled_max_ms": Json::number(scheduled.largest.to_double()),
    "scheduled_over_1s": Json::number(scheduled.over_1s.to_double()),
    "scheduled_windows": Json::array(blocks),
    "transport": {
      "samples": Json::number(sent.length().to_double()),
      "publish_lag_p99_ms": Json::number(lag.percentile(99)),
      "worst_subscriber_p99_ms": Json::number(worst),
      "worst_scheduled_subscriber_p99_ms": Json::number(worst_scheduled),
    },
    "elapsed_ms": Json::number((last - start).to_double()),
  }
}
