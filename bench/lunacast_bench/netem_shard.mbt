///|
/// One host, one publisher (part 0), and one event loop per receiver shard.
/// All participants use a fresh shared directory and the same clock. Only
/// barriers touch the filesystem. CSV formatting starts after the last frame.
priv struct NetemShard {
  part : Int32
  dir : String
  shards : Int32
  subs : Int32
  payload_size : Int32
  encrypted : Bool
  frames : Int32
}

///|
fn NetemShard::parse(args : ArrayView[String]) -> NetemShard raise {
  guard args is [part, dir, shards, subs, mbps, encrypted, frames] &&
    !dir.is_empty() &&
    (encrypted == "0" || encrypted == "1") else {
    fail(
      "netem-shard <addr> <cert_seed> <part> <dir> <shards> <subs> <mbps> <sframe:0|1> <frames>",
    )
  }
  fn bounded(s : String, low : Int32, high : Int32) -> Int32 raise {
    let n = parse_int_arg(s[:], -1)
    guard n >= low && n <= high && n.to_string() == s else {
      fail("expected an integer in \{low}..\{high}, got \{s}")
    }
    n
  }
  let total = bounded(subs, 1, 255)
  let count = bounded(shards, 1, total)
  {
    part: bounded(part, 0, count),
    dir,
    shards: count,
    subs: total,
    payload_size: bounded(mbps, 1, 100) * 2500,
    encrypted: encrypted == "1",
    frames: bounded(frames, 1, 100_000),
  }
}

///|
fn NetemShard::receivers(self : NetemShard) -> Int32 {
  shard_size(self.subs, self.shards, self.part)
}

///|
fn shard_size(subs : Int32, shards : Int32, part : Int32) -> Int32 {
  if part == 0 {
    return 0
  }
  subs / shards + (if part <= subs % shards { 1 } else { 0 })
}

///|
fn NetemShard::track(self : NetemShard, tag : Bytes) -> @wire.FullTrackName {
  {
    track_ns: { parts: [b"bench", b"netem", tag], },
    name: if self.encrypted {
      b"video-sframe"
    } else {
      b"video"
    },
  }
}

///|
async fn NetemShard::run(
  self : NetemShard,
  server : String,
  cert : Bytes,
) -> Unit {
  let cc = @env.get_env_var("NETEM_CC").unwrap_or("newreno")
  guard cc == "newreno" || cc == "bbr" else {
    fail("NETEM_CC must be newreno or bbr")
  }
  guard @env.get_env_var("NETEM_DELIVERY_MS").unwrap_or("0") == "0" else {
    fail("netem-shard requires lossless delivery")
  }
  let raw = Bytes::make(self.payload_size, b'\x7A')
  @async.with_task_group(group => {
    // A failed sibling must not leave the other processes waiting for
    // readiness or the receive deadline. Sample once per process.
    group.spawn_bg(no_wait=true, () => {
      while !@async.is_being_cancelled() {
        @async.sleep(250)
        if @fs.exists(self.dir + "/abort") {
          fail("aborting shard \{self.part} after sibling failure")
        }
      }
    })
    if self.part == 0 {
      self.publish(server, cert, cc, raw)
    } else {
      self.subscribe(server, cert, cc, raw)
    }
  })
}

///|
/// Keep servicing publisher ACKs during setup and the final drain. A single
/// deadline covers all shards, independent of the number of subscribers.
async fn NetemShard::barrier(
  self : NetemShard,
  peer : @testkit.MoqtNetClient,
  phase : String,
  timeout_ms : Int32,
) -> Unit {
  let start = @bench.monotonic_clock_start()
  for k in 1..<=self.shards {
    let marker = "\{self.dir}/\{phase}\{k}"
    while !@fs.exists(marker) {
      guard peer.is_established() else {
        fail("publisher closed during \{phase}")
      }
      guard @bench.monotonic_clock_end(start) < timeout_ms.to_double() * 1000.0 else {
        fail("timeout waiting for \{phase} on shard \{k}")
      }
      peer.pump_once(wait_ms=5)
    }
  }
}

///|
async fn NetemShard::publish(
  self : NetemShard,
  server : String,
  cert : Bytes,
  cc : String,
  raw : Bytes,
) -> Unit {
  let mode = NetemWindow::parse(
    @env.get_env_var("NETEM_WINDOW").unwrap_or("auto"),
  )
  let (sender, _) = netem_keyrings(0, self.encrypted)
  let encoder = match sender {
    Some(ring) => Some(ring.create_stream_encryptor("pub", "video", 101UL))
    None => None
  }
  let peer = @testkit.MoqtNetClient::connect(
    server,
    cert,
    high_throughput=true,
    quic_cc=cc,
  )
  defer peer.close()
  guard peer.wait_established(max_steps=400) && peer.quic_cc() == cc else {
    fail("netem-shard publisher setup failed")
  }
  let tag = @async.now().to_string()
  let track = self.track(
    Bytes::from_iter(tag.iter().map(c => c.to_int().to_byte())),
  )
  guard peer.publish_track(track, 0UL) else { fail("PUBLISH failed") }
  for _ in 0..<600 {
    if peer.pub_ok_count() > 0 || !peer.is_established() {
      break
    }
    peer.pump_once(wait_ms=8)
  }
  guard peer.pub_ok_count() > 0 else { fail("PUBLISH not acknowledged") }
  // Atomically publish the unique track tag so a late receiver cannot
  // accidentally subscribe to a track cached from a previous run.
  let path = self.dir + "/pub"
  @fs.write_file(path + ".tmp", tag, create_mode=CreateNew)
  @fs.rename(path + ".tmp", path, replace=false)
  self.barrier(peer, "ready", 45_000)
  let sent = FixedArray::make(self.frames, 0L)
  let feedback = NetemFeedback::new()
  let stalls = ShardStalls::new()
  let gate = if mode is Auto && cc != "bbr" { Span } else { mode }
  let mut end = 0L
  let clock = @bench.monotonic_clock_start()
  let start = @async.now()
  defer {
    println("start,0,0,0,\{start}")
    report_times("tx", 0, 0, sent)
    if end > 0L {
      println("end,0,0,0,\{end}")
    }
  }
  for index in 0..<self.frames {
    let wait = @bench.monotonic_clock_start()
    let mut credit = mode.credit(peer, self.payload_size)
    while peer.is_established() && !mode.ready(credit) {
      guard @bench.monotonic_clock_end(wait) < 15_000_000.0 else {
        fail("publisher stalled before frame \{index + 1}")
      }
      let tick = @bench.monotonic_clock_start()
      peer.pump_once(wait_ms=2)
      stalls.record(
        gate,
        span=credit.span,
        queue_blocked=credit.queued_bytes > credit.queue_limit,
        bytes_blocked=credit.pending_bytes > credit.byte_limit,
        @bench.monotonic_clock_end(tick) / 1000.0,
      )
      credit = mode.credit(peer, self.payload_size)
    }
    guard peer.is_established() else { fail("publisher disconnected early") }
    feedback.record(peer, mode, credit)
    let g = (index + 1).to_uint64()
    let props = mk_kf_props(g * 1800UL)
    let payload = match encoder {
      Some(enc) => enc.encrypt_frame(raw[:], g, 0UL, true)
      None => raw
    }
    sent[index] = @async.now()
    peer.send_subgroup_object(0UL, g, 0UL, props[:], payload[:])
    let next_us = (index + 1).to_double() * 20_000.0
    peer.pump_once(wait_ms=2)
    while peer.is_established() && @bench.monotonic_clock_end(clock) < next_us {
      peer.pump_once(wait_ms=2)
    }
  }
  end = @async.now()
  self.barrier(peer, "done", 8000)
  // Serialize only after the last subscriber has verified all frames.
  let stats = feedback.summary(peer, stalls~)
  @fs.write_file(
    self.dir + "/publisher.json",
    stats.stringify(),
    create_mode=CreateNew,
  )
  @fs.write_file(self.dir + "/complete", b"ok", create_mode=CreateNew)
}

///|
/// Every receipt is keyed by subscriber and group, not arrival order.
/// An invalid or replayed object is fatal and never counts as a sample.
fn shard_receive(
  times : FixedArray[Int64],
  ring : @sframe.RoomSFrameKeyring?,
  expected : Bytes,
  gid : UInt64,
  oid : UInt64,
  data : Bytes,
) -> Unit raise {
  guard gid > 0UL && gid <= times.length().to_uint64() && oid == 0UL else {
    fail("unexpected object \{gid}/\{oid}")
  }
  let index = gid.to_int() - 1
  guard times[index] == 0L else { fail("duplicate group \{gid}") }
  let raw = match ring {
    Some(rx) => rx.decrypt_frame(data[:], "pub", "video", gid, oid, true)
    None => data
  }
  guard raw == expected else { fail("payload mismatch at group \{gid}") }
  times[index] = @async.now()
}

///|
async fn NetemShard::subscribe(
  self : NetemShard,
  server : String,
  cert : Bytes,
  cc : String,
  raw : Bytes,
) -> Unit {
  let n = self.receivers()
  let rings = netem_receivers(n, self.encrypted)
  let path = self.dir + "/pub"
  @async.with_timeout(45_000, () => {
    while !@fs.exists(path) {
      @async.sleep(10)
    }
  })
  let track = self.track(@fs.read_file(path).binary())
  let times = Array::makei(n, _ => FixedArray::make(self.frames, 0L))
  defer (for i, row in times {
    report_times("rx", self.part, i, row)
  })
  let retries = Ref(0)
  let initial_restarts = Ref(0)
  let mut ready = 0
  let connecting = @async.Semaphore(2)
  // Also bound orphan receivers if the publisher process dies.
  @async.with_timeout(75_000 + self.frames * 20, () => {
    @async.with_task_group(group => {
      for i in 0..<n {
        group.spawn_bg(() => {
          let peer = {
            connecting.acquire()
            defer connecting.release()
            let client = connect_subscriber(
              server,
              cert,
              retries,
              initial_restarts,
              quic_cc=cc,
            )
            let mut accepted = false
            defer (if !accepted { client.close() })
            // A sibling worker can observe a PUBLISH announcement slightly
            // after the original worker sent PUBLISH_OK.
            guard client.subscribe_track(track, rendezvous_timeout_ms=5000UL) else {
              fail("subscriber \{i} request failed")
            }
            let setup = @bench.monotonic_clock_start()
            while client.sub_ok_count() == 0 {
              guard client.is_established() &&
                client.last_req_error() is None &&
                @bench.monotonic_clock_end(setup) < 8_000_000.0 else {
                fail("subscriber \{i} not acknowledged")
              }
              client.pump_once(wait_ms=8)
            }
            accepted = true
            client
          }
          defer peer.close()
          ready += 1
          if ready == n {
            @fs.write_file(
              "\{self.dir}/ready\{self.part}",
              b"ok",
              create_mode=CreateNew,
            )
          }
          let mut received = 0
          while received < self.frames && !@async.is_being_cancelled() {
            guard peer.is_established() else {
              let code = peer
                .close_code()
                .map(n => n.to_string())
                .unwrap_or("unknown")
              fail(
                "shard \{self.part} subscriber \{i} closed after \{received} frames (code=\{code})",
              )
            }
            peer.pump_once(wait_ms=8)
            for (g, o, data) in peer.take_received_objects() {
              shard_receive(times[i], rings[i], raw, g, o, data)
              received += 1
            }
          }
        })
      }
    })
  })
  @fs.write_file("\{self.dir}/done\{self.part}", b"ok", create_mode=CreateNew)
  @async.with_timeout(10_000, () => {
    while !@fs.exists(self.dir + "/complete") {
      @async.sleep(10)
    }
  })
}

///|
fn report_times(
  kind : String,
  part : Int32,
  index : Int32,
  times : FixedArray[Int64],
) -> Unit {
  for i, at in times {
    if at != 0L {
      println("\{kind},\{part},\{index},\{i + 1},\{at}")
    }
  }
}
