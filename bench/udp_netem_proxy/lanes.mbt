///|
priv struct ClientLane {
  client_addr : @socket.Addr
  incoming : @async.Queue[(Bytes, Int64)]
  uplink : Link?
  live : Ref[Bool]
  owner : @async.Task[Unit]
}

///|
priv struct ProxyReply {
  dst : @socket.Addr
  bytes : Bytes
  link : Link?
  live : Ref[Bool]
}

///|
priv struct LanePool {
  cfg : NetemCfg
  upstream_addr : @socket.Addr
  rng : Ref[UInt64]
  replies : @async.Queue[ProxyReply]
  lanes : Array[ClientLane]
  capacity : Int32
}

///|
fn LanePool::new(
  cfg : NetemCfg,
  upstream_addr : @socket.Addr,
  capacity~ : Int32 = 256,
) -> LanePool {
  {
    cfg,
    upstream_addr,
    rng: Ref(cfg.seed),
    // Bound delayed replies even during rapid eviction and recreation.
    replies: @async.Queue(
      kind=if cfg.window is None { Unbounded } else { Blocking(1024) },
    ),
    lanes: [],
    capacity,
  }
}

///|
/// Delays belong to the same task group as the lane, so retirement cancels
/// both directions including timers that have not fired yet.
fn[T] enqueue_after(
  tasks : @async.TaskGroup[Unit],
  queue : @async.Queue[T],
  data : T,
  due : Int64,
  link : Link?,
  size : Int32,
) -> Unit {
  let delay_ms = match link {
    None => due.to_int()
    Some(path) => ((due - path.now_us()).max(0L) + 999L).div(1000L).to_int()
  }
  let deliver = () => {
    let accepted = queue.try_put(data) catch { _ => false }
    if !accepted && link is Some(path) {
      path.release(size)
    }
  }
  if delay_ms <= 0 {
    deliver()
  } else {
    tasks.spawn_bg(no_wait=true, () => {
      @async.sleep(delay_ms)
      deliver()
    })
  }
}

///|
async fn LanePool::run_lane(
  self : LanePool,
  dst : @socket.Addr,
  incoming : @async.Queue[(Bytes, Int64)],
  uplink : Link?,
  downlink : Link?,
  live : Ref[Bool],
) -> Unit {
  defer {
    live.val = false
  }
  let up = @socket.UdpClient(self.upstream_addr)
  // The owning coroutine closes the socket only after all I/O has stopped.
  defer up.close()
  @async.with_task_group(tasks => {
    let ready : @async.Queue[Bytes] = @async.Queue(kind=Unbounded)
    tasks.spawn_bg(no_wait=true, () => {
      while !@async.is_being_cancelled() {
        let packet = ready.get()
        if uplink is Some(path) {
          path.release(packet.length())
        }
        up.send(packet)
      }
    })
    tasks.spawn_bg(no_wait=true, () => {
      let buf = FixedArray::make(65536, b'\x00')
      while !@async.is_being_cancelled() {
        let n = up.recv(buf)
        if n > 0 && self.offer(downlink, n) is Some(due) {
          enqueue_after(
            tasks,
            self.replies,
            { dst, bytes: Bytes::from_array(buf[:n]), link: downlink, live, },
            due,
            downlink,
            n,
          )
        }
      }
    })
    while !@async.is_being_cancelled() {
      let (bytes, due) = incoming.get()
      enqueue_after(tasks, ready, bytes, due, uplink, bytes.length())
    }
  })
}

///|
/// The front of the array is the least recently used client. Wait for its
/// owner to finish before allocating a replacement socket.
async fn LanePool::get_lane(
  self : LanePool,
  group : @async.TaskGroup[Unit],
  addr : @socket.Addr,
) -> ClientLane {
  for i = self.lanes.length() - 1; i >= 0; i = i - 1 {
    let lane = self.lanes[i]
    if !lane.live.val {
      ignore(self.lanes.remove(i))
    } else if @driver.addr_eq(lane.client_addr, addr) {
      if i != self.lanes.length() - 1 {
        ignore(self.lanes.remove(i))
        self.lanes.push(lane)
      }
      return lane
    }
  }
  if self.lanes.length() >= self.capacity {
    let old = self.lanes.remove(0)
    old.live.val = false
    old.owner.cancel()
    old.owner.wait() catch {
      _ => ()
    }
  }
  let incoming : @async.Queue[(Bytes, Int64)] = @async.Queue(kind=Unbounded)
  let (uplink, downlink) = match self.cfg.window {
    None => (None, None)
    Some(window) => {
      // Only lane creation advances this RNG in periodic profiles.
      let origin = @bench.monotonic_clock_start()
      let up = Link::new(window, origin, splitmix64(self.rng))
      let down = Link::new(window, origin, splitmix64(self.rng))
      (Some(up), Some(down))
    }
  }
  let live = Ref(true)
  let owner = group.spawn(no_wait=true, allow_failure=true, () => {
    self.run_lane(addr, incoming, uplink, downlink, live)
  })
  let lane : ClientLane = { client_addr: addr, incoming, uplink, live, owner, }
  self.lanes.push(lane)
  lane
}
