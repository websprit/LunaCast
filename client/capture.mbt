///|
priv struct Capture {
  sid : UInt64
  early : Set[UInt64]
  mut track_alias : UInt64?
  mut expected : UInt64?
  mut ended : UInt64
  mut fin_pending : Bool
  mut interrupted : Bool
}

///|
/// Subscribe on a fresh, dedicated connection for a finite file capture.
/// After success this connection accepts no further local requests.
pub fn MoqtClient::subscribe_capture(
  self : MoqtClient,
  track : @wire.FullTrackName,
  rendezvous_timeout_ms~ : UInt64 = 0UL,
) -> Bool {
  let sid = self.next_bidi_sid
  guard sid == 0UL && self.subscribe_track(track, rendezvous_timeout_ms~) else {
    return false
  }
  self.capture = Some({
    sid,
    early: Set([]),
    track_alias: None,
    expected: None,
    ended: 0UL,
    fin_pending: false,
    interrupted: false,
  })
  true
}

///|
/// Whether all data streams announced by the captured subscription have ended.
pub fn MoqtClient::capture_drained(self : MoqtClient) -> Bool {
  self.capture is Some(c) &&
  c.expected is Some(n) &&
  n != 0xFFFF_FFFF_FFFF_FFFFUL &&
  c.ended >= n
}

///|
/// Whether the dedicated subscription ended without the required response
/// messages or a stream was reset. An interrupted capture can still have
/// complete objects for the caller to recover.
pub fn MoqtClient::capture_interrupted(self : MoqtClient) -> Bool {
  self.capture is Some(c) && c.interrupted
}

///|
fn MoqtClient::on_readable(self : MoqtClient, sid : UInt64) -> Unit {
  // Leave early bytes in the flow-controlled QUIC receive table. Only
  // stream IDs are retained here, bounded by our advertised stream credit.
  if (sid & 0x2UL) != 0UL &&
    self.peer_control != Some(sid) &&
    self.capture is Some(c) &&
    c.track_alias is None {
    c.early.insert(sid)
    return
  }
  let d = self.quic.read(sid)
  let fin = self.quic.finished(sid)
  if d.length() > 0 || fin {
    if (sid & 0x2UL) != 0UL {
      self.receive_uni(sid, d[:], fin)
      if self.peer_control is None && self.moqt.state() == Established {
        self.peer_control = Some(sid)
      }
    } else if fin && self.capture is Some(c) && c.sid == sid {
      // The response can end before any of the associated subgroup streams
      // arrive. Forward the message now, keeping its alias until they drain.
      c.fin_pending = true
      self.moqt.on_bidi_stream_data(sid, d[:], false)
    } else {
      self.moqt.on_bidi_stream_data(sid, d[:], fin)
    }
  }
}

///|
fn MoqtClient::consume_session_events(self : MoqtClient) -> Unit {
  self.consume_session_batch()
  guard self.capture is Some(c) else { return }
  if c.track_alias is Some(_) && !c.early.is_empty() {
    for sid in c.early {
      self.on_readable(sid)
    }
    c.early.clear()
    self.consume_session_batch()
  }
  // Without PUBLISH_DONE no further count can arrive after the FIN. Let
  // the session report the incomplete response instead of waiting forever.
  if c.fin_pending &&
    (c.expected is None || self.capture_drained() || c.interrupted) {
    c.fin_pending = false
    self.moqt.on_bidi_stream_data(c.sid, b""[:], true)
    self.consume_session_batch()
  }
}
