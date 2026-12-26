///|
/// The owner and the receiving worker use the same filter, expiry, mute
/// and track-property handling. Only the public connection may open a
/// proxy to a publisher. A sibling request never starts another pull.
priv struct FetchQuery {
  request_id : UInt64
  track : @wire.FullTrackName
  params : Array[@wire.MessageParam]
}

///|
priv enum FetchReply {
  Cached(
    params~ : Array[@wire.MessageParam],
    track_properties~ : Array[@wire.KeyValuePair],
    stream~ : Bytes,
    objects~ : Int32,
  )
  Proxy(@relay.PeerId)
  Refused(UInt64, Bytes)
}

///|
fn FetchQuery::read_cache(
  self : FetchQuery,
  relay : @relay.RelayEngine,
  peer : @relay.PeerId,
  now_ms : UInt64,
) -> FetchReply {
  let (filter, desc, inc_props, bad) = parse_fetch_params(self.params)
  if bad {
    return Refused(@wire.req_err_invalid_filter, b"range filters not enabled")
  }
  let buf = Buffer(capacity=1024)
  match
    relay.handle_fetch(
      peer,
      self.request_id,
      self.track,
      filter,
      descending=desc,
      now_ms~,
      params=self.params,
      buf,
    ) {
    @relay.ServedFromCache(track_id~, objects_written~) => {
      let params : Array[@wire.MessageParam] = []
      if relay.query_track_status(self.track) is Some(Some((lg, lo))) {
        params.push({
          ptype: @wire.param_largest_object,
          value: @wire.Loc({ group: lg, object: lo, }),
        })
      }
      let track_properties = if inc_props {
        relay.track_properties(track_id)
      } else {
        []
      }
      Cached(
        params~,
        track_properties~,
        stream=buf.to_bytes(),
        objects=objects_written,
      )
    }
    @relay.CacheMiss(upstream_peer~, ..) => Proxy(upstream_peer)
    @relay.Error(code~, reason~) =>
      Refused(code, @cluster.string_to_utf8_bytes(reason))
  }
}

///|
fn ActivePeerConn::reply_fetch(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  sid : UInt64,
  request_id : UInt64,
  result : FetchReply,
  repair : VideoRepair?,
  now_ms : UInt64,
) -> Unit {
  match result {
    Cached(params~, track_properties~, stream~, objects~) =>
      if repair is Some(target) && objects == 1 {
        target.trace("cache", request_id, stream.length())
        self.reply_repair(sess, target, sid, request_id, params, stream, now_ms)
      } else if self.moqt.respond_ok(sid, params~, track_properties~, fin=true) {
        // A cancelled or retired request must not create a data stream.
        let (fsid, _) = self.open_app_uni_stream(sess)
        sess.write(fsid, stream, fin=true)
      }
    Refused(code, reason) => ignore(self.moqt.respond_error(sid, code, reason~))
    Proxy(_) =>
      ignore(
        self.moqt.respond_error(
          sid,
          @wire.req_err_invalid_range,
          reason=b"empty cache",
        ),
      )
  }
}

///|
fn ActivePeerConn::handle_fetch(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  sid : UInt64,
  query : FetchQuery,
  now_us : Int64,
  now_ms : UInt64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  on_sibling_fetch : (FetchQuery, (FetchReply, Int64) -> Unit) -> Bool,
) -> Unit {
  if self.stopped_bidi.contains(sid) {
    self.moqt.on_stop_sending(sid)
    return
  }
  let { request_id, track, params, } = query
  guard self.check_request_auth(
    sid,
    FetchTrack,
    track.track_ns,
    track_name=track.name,
  ) else {
    return
  }
  let (filter, desc, inc_props, bad_filter) = parse_fetch_params(params)
  if bad_filter {
    ignore(
      self.moqt.respond_error(
        sid,
        @wire.req_err_invalid_filter,
        reason=b"range filters not enabled",
      ),
    )
    return
  }
  let repair = self.video_repair(relay, track, params, filter)
  if repair is Some(_) && !self.admit_repair(sess, now_ms) {
    ignore(self.moqt.respond_error(sid, @wire.req_err_excessive_load))
    return
  }
  // A single-object repair can use the subscriber's copy immediately.
  // Independent requests need the owner's full window, even if a previous
  // live subscription populated part of the receiving worker's cache.
  let local_result = if repair is Some(_) {
    let cached = query.read_cache(relay, self.peer_id, now_ms)
    if cached is Cached(objects=1, ..) {
      self.reply_fetch(sess, sid, request_id, cached, repair, now_ms)
      return
    }
    Some(cached)
  } else {
    None
  }
  if on_sibling_fetch(query, (reply, at_us) => {
      guard !self.closed && sess.is_active() && !self.stopped_bidi.contains(sid) else {
        return
      }
      let at_ms = (at_us / 1000L).reinterpret_as_uint64()
      if !self.repair_grant_live(sid, track) || relay.is_track_muted(track) {
        ignore(self.moqt.respond_error(sid, @wire.req_err_unauthorized))
      } else if repair is Some(_) && at_ms >= now_ms + repair_timeout_ms {
        ignore(self.moqt.respond_error(sid, @wire.req_err_timeout))
      } else if repair is Some(t) &&
        relay.video_repair_source(self.peer_id, track, t.group_id, t.object_id) !=
        Some((t.tid, t.publisher, t.sub_req)) {
        ignore(self.moqt.respond_error(sid, @wire.req_err_invalid_range))
      } else {
        self.reply_fetch(sess, sid, request_id, reply, repair, at_ms)
      }
      self.flush_moqt(sess, at_us)
    }) {
    return
  }
  let result = match local_result {
    Some(v) => v
    None => query.read_cache(relay, self.peer_id, now_ms)
  }
  if result is Proxy(upstream) &&
    find_conn_by_peer(upstream) is Some((up_conn, up_sess)) &&
    open_upstream_fetch_proxy(
      self.peer_id,
      sid,
      request_id,
      track,
      params,
      desc,
      inc_props,
      up_conn,
      up_sess,
      now_us,
      now_ms,
      repair,
    ) {
    return
  }
  self.reply_fetch(sess, sid, request_id, result, repair, now_ms)
}
