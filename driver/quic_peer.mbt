///|
/// The public listener backend is selected once at startup.
#derive(Eq, Debug)
pub(all) enum QuicEngine {
  MoonQuic
  MsQuic
  Quiche
  PicoQuic
}

///|
pub fn QuicEngine::name(self : QuicEngine) -> String {
  match self {
    MoonQuic => "moonquic"
    MsQuic => "msquic"
    Quiche => "quiche"
    PicoQuic => "picoquic"
  }
}

///|
pub fn QuicEngine::parse(value : String) -> QuicEngine raise {
  match value.to_lower() {
    "moonquic" => MoonQuic
    "msquic" => MsQuic
    "quiche" => Quiche
    "picoquic" => PicoQuic
    _ =>
      raise Failure::Failure(
        "--quic-engine must be moonquic, msquic, quiche or picoquic",
      )
  }
}

///|
pub(all) enum PeerEvent {
  Connected
  Readable(UInt64, Bytes, Bool)
  Reset(UInt64, UInt64)
  Stopped(UInt64, UInt64)
  Datagram(Bytes)
  Closed(UInt64)
}

///|
priv struct PluginPeer {
  plugin : Plugin
  conn : UInt64
  alpn : String
  bbr : Bool
  mut active : Bool
  mut next_uni : UInt64
  events : Array[PeerEvent]
}

///|
priv enum PeerBackend {
  Moon(@conn.Session[@socket.Addr])
  Foreign(PluginPeer)
}

///|
/// Opaque per-connection state. cid is a listener-local lookup key, never a
/// promise that the backend exposes the connection's on-wire destination CID.
pub struct QuicPeer {
  cid : Bytes
  priv backend : PeerBackend
}

///|
pub fn QuicPeer::from_moon(sess : @conn.Session[@socket.Addr]) -> QuicPeer {
  { cid: sess.cid, backend: Moon(sess), }
}

///|
pub fn QuicPeer::alpn(self : QuicPeer) -> String? {
  match self.backend {
    Moon(s) => s.alpn()
    Foreign(p) => Some(p.alpn)
  }
}

///|
pub fn QuicPeer::is_active(self : QuicPeer) -> Bool {
  match self.backend {
    Moon(s) => s.phase == @conn.Phase::Active
    Foreign(p) => p.active && p.plugin.raw != 0UL
  }
}

///|
pub fn QuicPeer::take_events(self : QuicPeer) -> Array[PeerEvent] {
  let events = []
  self.drain_events_into(events)
  events
}

///|
/// Replace a reusable batch with newly available events in transport order.
/// The caller owns the buffer and can clear it after processing the payloads.
///
/// ```mbt nocheck
/// let batch : Array[@driver.PeerEvent] = []
/// peer.drain_events_into(batch)
/// ```
pub fn QuicPeer::drain_events_into(
  self : QuicPeer,
  result : Array[PeerEvent],
) -> Unit {
  result.clear()
  match self.backend {
    Moon(s) =>
      for event in s.take_events() {
        match event {
          Connected => result.push(Connected)
          Readable(sid) => {
            // A reset earlier in this event batch may have released it.
            guard s.streams.contains(sid) else { continue }
            let data = s.read(sid)
            result.push(Readable(sid, data, s.finished(sid)))
          }
          Reset(sid, code) => {
            if prepare_uni_reset(s.streams, s.sender, sid) {
              s.release(sid)
            }
            result.push(Reset(sid, code))
          }
          Stopped(sid, code) => result.push(Stopped(sid, code))
          Closed(code) => result.push(Closed(code))
          Datagram =>
            for dg in s.take_datagrams() {
              result.push(Datagram(dg))
            }
        }
      }
    Foreign(p) => {
      result.append(p.events)
      p.events.clear()
    }
  }
}

///|
/// Cumulative peer credit for streams numbered 1, 5, 9, ... . Plugin
/// backends retain the previous conservative bound until their ABI
/// exposes the transport's evolving MAX_STREAMS_BIDI.
pub fn QuicPeer::max_server_bidi(self : QuicPeer) -> UInt64 {
  match self.backend {
    Moon(s) => s.max_server_bidi()
    Foreign(_) => 64UL
  }
}

///|
pub fn QuicPeer::open_uni(self : QuicPeer) -> UInt64 {
  match self.backend {
    Moon(s) => s.open_uni()
    Foreign(p) => {
      let id = p.next_uni
      p.next_uni += 4UL
      id
    }
  }
}

///|
fn PluginPeer::send(
  self : PluginPeer,
  op : Int32,
  sid : UInt64,
  code : UInt64,
  data : Bytes,
) -> Bool {
  self.active &&
  self.plugin.raw != 0UL &&
  plugin_send(self.plugin.raw, op, self.conn, sid, code, data) >= 0
}

///|
/// Optional local benchmark hook for MoonQUIC STREAM scheduling.
/// Reports stream, offset, byte count, FIN and repeated transmission.
/// Plugin engines do not expose equivalent packet metadata.
pub fn QuicPeer::observe_streams(
  self : QuicPeer,
  observer : ((UInt64, UInt64, Int32, Bool, Bool) -> Unit)?,
) -> Unit {
  if self.backend is Moon(s) {
    s.set_stream_observer(observer)
  }
}

///|
/// Rank an already written stream for MoonQUIC's next send opportunity.
/// Higher ranks go first. Plugin engines retain their native scheduling.
pub fn QuicPeer::set_stream_priority(
  self : QuicPeer,
  sid : UInt64,
  rank : Int32,
) -> Unit {
  if self.backend is Moon(s) {
    s.set_stream_priority(sid, rank)
  }
}

///|
pub fn QuicPeer::write(
  self : QuicPeer,
  sid : UInt64,
  data : Bytes,
  fin~ : Bool = false,
) -> Unit {
  match self.backend {
    Moon(s) => s.write(sid, data, fin~)
    Foreign(p) =>
      // A rejected reliable write cannot be silently skipped. End this
      // connection, so one overloaded client cannot corrupt a MOQT stream.
      if !p.send(1, sid, if fin { 1UL } else { 0UL }, data) {
        self.close(1UL, b"stream send failed", 0L)
      }
  }
}

///|
pub fn QuicPeer::stop(self : QuicPeer, sid : UInt64, code : UInt64) -> Unit {
  match self.backend {
    Moon(s) => s.stop(sid, code)
    Foreign(p) => ignore(p.send(3, sid, code, b""))
  }
}

///|
pub fn QuicPeer::reset(self : QuicPeer, sid : UInt64, code : UInt64) -> Unit {
  match self.backend {
    Moon(s) =>
      // A rejected CONNECT may have no response bytes. MoonQUIC's normal
      // abandon path needs a send buffer, which a never-written reply lacks.
      // As in its STOP_SENDING handler, retire this send side exactly once.
      if (sid & 3UL) == 0UL &&
        s.streams.contains(sid) &&
        !s.sender.sched.opened(sid) {
        s.sender.sched.opened.insert(sid)
        s.sender.queue_control(
          ResetStream(id=sid, error_code=code, final_size=0UL),
        )
      } else {
        s.reset(sid, code)
      }
    Foreign(p) => ignore(p.send(2, sid, code, b""))
  }
}

///|
pub fn QuicPeer::release(self : QuicPeer, sid : UInt64) -> Unit {
  // Other engines own stream lifecycle through their completion callbacks.
  if self.backend is Moon(s) {
    s.release(sid)
  }
}

///|
pub fn QuicPeer::send_datagram(self : QuicPeer, data : Bytes) -> Bool {
  match self.backend {
    Moon(s) => s.send_datagram(data)
    Foreign(p) => p.send(4, 0UL, 0UL, data)
  }
}

///|
pub fn QuicPeer::buffered(self : QuicPeer, sid : UInt64) -> UInt64 {
  match self.backend {
    Moon(s) => s.buffered(sid)
    Foreign(p) =>
      if self.is_active() {
        plugin_buffered(p.plugin.raw, p.conn, sid)
      } else {
        0UL
      }
  }
}

///|
pub fn QuicPeer::close(
  self : QuicPeer,
  code : UInt64,
  reason : Bytes,
  now_us : Int64,
  application~ : Bool = false,
) -> Unit {
  match self.backend {
    Moon(s) => s.close(code, reason, now_us, application~)
    Foreign(p) => {
      ignore(p.send(5, 0UL, code, reason))
      p.active = false
    }
  }
}

///|
pub fn QuicPeer::keepalive(self : QuicPeer, now_us : Int64) -> Bool {
  match self.backend {
    Moon(s) => maybe_queue_session_keepalive(s, now_us)
    Foreign(_) => true // Scheduled in the plugin's transport timer.
  }
}

///|
/// Backend telemetry. Zero means unavailable for optional counters.
pub struct QuicSample {
  pacing_rate_bps : Int64
  cwnd_bytes : Int64
  in_flight_bytes : Int64
  rtt_us : Int64
  pto_count : Int32
  bbr : Bool
}

///|
pub fn QuicPeer::sample(self : QuicPeer) -> QuicSample {
  match self.backend {
    Moon(s) =>
      {
        pacing_rate_bps: (s.sender.pacing_rate() * 8_000_000.0).to_int64(),
        cwnd_bytes: s.sender.window(),
        in_flight_bytes: s.sender.recovery.in_flight(),
        rtt_us: s.sender.recovery.rtt().smoothed(),
        pto_count: s.sender.recovery.pto_count(),
        bbr: s.sender.congestion is Bbr,
      }
    Foreign(p) => {
      let stat = fn(key) {
        if self.is_active() {
          plugin_stat(p.plugin.raw, p.conn, key).reinterpret_as_int64()
        } else {
          0L
        }
      }
      {
        pacing_rate_bps: stat(4),
        cwnd_bytes: stat(2),
        in_flight_bytes: stat(3),
        rtt_us: stat(1),
        pto_count: stat(5).to_int(),
        bbr: p.bbr,
      }
    }
  }
}

///|
/// When a track is busy, solicit an ACK from an idle session and
/// return its last authenticated receive time. Backends without comparable
/// packet timestamps keep their own transport timeout.
///
/// ```mbt nocheck
/// let last_rx_us = peer.probe_activity(now_us)
/// ```
pub fn QuicPeer::probe_activity(self : QuicPeer, now_us : Int64) -> Int64? {
  match self.backend {
    Moon(s) if s.phase == Active => {
      ignore(maybe_queue_session_keepalive(s, now_us, interval_us=250_000L))
      Some(s.last_rx)
    }
    _ => None
  }
}
