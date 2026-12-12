///|
priv enum NetemWindow {
  Auto
  Span
  Bytes
  Fixed(UInt64)
}

///|
fn NetemWindow::parse(value : String) -> NetemWindow raise {
  match value {
    "auto" => Auto
    "span" => Span
    "bytes" => Bytes
    _ => {
      let n = parse_int_arg(value[:], -1)
      guard n >= 1 && n <= 24 && n.to_string() == value else {
        fail("NETEM_WINDOW must be auto, span, bytes or 1..24")
      }
      Fixed(n.to_uint64())
    }
  }
}

///|
fn NetemWindow::credit(
  self : NetemWindow,
  peer : @testkit.MoqtNetClient,
  size : Int32,
) -> @testkit.PublishCredit {
  match self {
    Span => peer.publish_credit(size, use_bytes=false)
    Bytes => peer.publish_credit(size, use_bytes=true)
    Auto | Fixed(_) => peer.publish_credit(size)
  }
}

///|
fn NetemWindow::ready(
  self : NetemWindow,
  credit : @testkit.PublishCredit,
) -> Bool {
  match self {
    Fixed(n) => credit.span < n
    Auto | Span | Bytes => credit.ready
  }
}

///|
/// One sample at admission of each object. Don't overweight long stalls
/// by taking a sample per pump. PTO events come from the transport itself.
priv struct NetemFeedback {
  publish_lag_ms : Array[Double]
  mut worst_peer_p99_ms : Double
  mut min_limit : UInt64
  mut max_limit : UInt64
  mut max_pending : UInt64
  mut max_active : UInt64
  mut max_pending_bytes : UInt64
  mut max_queued_bytes : UInt64
  mut queue_limit_sum : Double
  mut byte_limit_sum : Double
  mut cwnd : Int64
  mut in_flight : Int64
  mut rate : Double
  mut sampled : Int32
  mut srtt : Int64
  mut count : Int32
  mut initial_pto : Int64
}

///|
fn NetemFeedback::new() -> NetemFeedback {
  {
    publish_lag_ms: [],
    worst_peer_p99_ms: 0.0,
    min_limit: 0UL,
    max_limit: 0UL,
    max_pending: 0UL,
    max_active: 0UL,
    max_pending_bytes: 0UL,
    max_queued_bytes: 0UL,
    queue_limit_sum: 0.0,
    byte_limit_sum: 0.0,
    cwnd: 0L,
    in_flight: 0L,
    rate: 0.0,
    sampled: 0,
    srtt: 0L,
    count: 0,
    initial_pto: 0L,
  }
}

///|
fn NetemFeedback::record(
  self : NetemFeedback,
  peer : @testkit.MoqtNetClient,
  mode : NetemWindow,
  credit : @testkit.PublishCredit,
) -> Unit {
  let s = peer.transport_stats()
  let limit = match mode {
    Fixed(n) => n
    Auto | Span | Bytes => credit.stream_limit
  }
  if self.count == 0 {
    self.initial_pto = s.pto_events_total
  }
  if self.count == 0 || limit < self.min_limit {
    self.min_limit = limit
  }
  if limit > self.max_limit {
    self.max_limit = limit
  }
  if credit.span > self.max_pending {
    self.max_pending = credit.span
  }
  if credit.active > self.max_active {
    self.max_active = credit.active
  }
  if credit.pending_bytes > self.max_pending_bytes {
    self.max_pending_bytes = credit.pending_bytes
  }
  if credit.queued_bytes > self.max_queued_bytes {
    self.max_queued_bytes = credit.queued_bytes
  }
  self.queue_limit_sum += credit.queue_limit.to_double()
  self.byte_limit_sum += credit.byte_limit.to_double()
  self.cwnd += s.cwnd_bytes
  self.in_flight += s.bytes_in_flight
  self.rate += s.pacing_bytes_per_us
  if s.rtt_sampled {
    self.srtt += s.smoothed_rtt_us
    self.sampled += 1
  }
  self.count += 1
}

///|
fn NetemFeedback::summary(
  self : NetemFeedback,
  peer : @testkit.MoqtNetClient,
  stalls? : ShardStalls,
) -> Json {
  let s = peer.transport_stats()
  self.report(
    min_rtt_us=if s.rtt_sampled { Some(s.min_rtt_us) } else { None },
    pto_total=s.pto_events_total,
    stalls?,
  )
}

///|
fn NetemFeedback::report(
  self : NetemFeedback,
  min_rtt_us~ : Int64?,
  pto_total~ : Int64,
  stalls? : ShardStalls,
) -> Json {
  fn mean(sum : Double) -> Json {
    if self.count == 0 {
      Json::null()
    } else {
      Json::number(sum / self.count.to_double())
    }
  }

  let fields : Map[String, Json] = {
    "samples": Json::number(self.count.to_double()),
    "window_min": Json::number(self.min_limit.to_double()),
    "window_max": Json::number(self.max_limit.to_double()),
    "pending_before_write_max": Json::number(self.max_pending.to_double()),
    "active_before_write_max": Json::number(self.max_active.to_double()),
    "pending_bytes_before_write_max": Json::number(
      self.max_pending_bytes.to_double(),
    ),
    "queued_bytes_before_write_max": Json::number(
      self.max_queued_bytes.to_double(),
    ),
    "queue_limit_mean": mean(self.queue_limit_sum),
    "byte_limit_mean": mean(self.byte_limit_sum),
    "cwnd_bytes_mean": mean(self.cwnd.to_double()),
    "in_flight_bytes_mean": mean(self.in_flight.to_double()),
    "pacing_mbps_mean": mean(self.rate * 8.0),
    "srtt_ms_mean": if self.sampled == 0 {
      Json::null()
    } else {
      Json::number(self.srtt.to_double() / self.sampled.to_double() / 1000.0)
    },
    "min_rtt_ms": if min_rtt_us is Some(us) {
      Json::number(us.to_double() / 1000.0)
    } else {
      Json::null()
    },
    "pto_events": if self.count == 0 {
      Json::null()
    } else {
      Json::number((pto_total - self.initial_pto).to_double())
    },
  }
  if stalls is Some(wait) {
    // The fanout supervisor computes lag and subscriber percentiles from
    // the joined receipt logs. The publisher only owns admission timing.
    fields["admission_wait_ms"] = wait.summary()
  } else {
    fields["publish_lag_p99_ms"] = if self.publish_lag_ms.is_empty() {
      Json::null()
    } else {
      Json::number(percentile_ms(self.publish_lag_ms, 99))
    }
    fields["worst_subscriber_p99_ms"] = Json::number(self.worst_peer_p99_ms)
  }
  Json::object(fields)
}

///|
/// Each blocked pump contributes to one bucket. Byte pressure takes
/// precedence so the stream bucket isolates avoidable idle time.
priv struct ShardStalls {
  mut queued : Double
  mut bytes : Double
  mut streams : Double
  mut span : Double
}

///|
fn ShardStalls::new() -> ShardStalls {
  { queued: 0.0, bytes: 0.0, streams: 0.0, span: 0.0, }
}

///|
fn ShardStalls::record(
  self : ShardStalls,
  mode : NetemWindow,
  span~ : UInt64,
  queue_blocked~ : Bool,
  bytes_blocked~ : Bool,
  ms : Double,
) -> Unit {
  if mode is Fixed(_) || mode is Span || span >= 24UL {
    self.span += ms
  } else if queue_blocked {
    self.queued += ms
  } else if bytes_blocked {
    self.bytes += ms
  } else {
    self.streams += ms
  }
}

///|
fn ShardStalls::summary(self : ShardStalls) -> Json {
  {
    "queued": Json::number(self.queued),
    "bytes": Json::number(self.bytes),
    "streams": Json::number(self.streams),
    "span": Json::number(self.span),
  }
}
