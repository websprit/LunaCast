// ---------------------------------------------------------------------------
// Stream classification & Extended CONNECT parsing
// ---------------------------------------------------------------------------

///|
fn H3WebTransportServer::classify_uni_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  view : BytesView,
  fin : Bool,
  now_ms : Int64,
) -> Unit {
  let (stype, tlen) = match @quic.decode(view) {
    Some(v) => v
    None => {
      if fin {
        if view.length() > 0 {
          self.fail_conn(h3_frame_error, "truncated unidirectional stream type")
        }
        self.retire_stream(sid)
      } else if view.length() > max_varint_pair_bytes {
        self.stream_set(sid, Ignored)
        self.push_action(StopSending(sid, h3_frame_error))
      } else {
        self.stream_set(sid, PendingUniHeader(view.to_owned()))
      }
      return
    }
  }

  if stype == uni_type_control {
    if self.control_seen {
      self.fail_conn(
        h3_stream_creation_error, "duplicate HTTP/3 control stream",
      )
      return
    }
    self.control_seen = true
    self.stream_set(sid, UniControl)
    self.feed_control_bytes(view[tlen:], fin)
  } else if stype == uni_type_push {
    self.fail_conn(
      h3_stream_creation_error, "client opened forbidden HTTP/3 push stream",
    )
  } else if stype == uni_type_qpack_encoder {
    if self.qpack_enc_seen {
      self.fail_conn(h3_stream_creation_error, "duplicate QPACK encoder stream")
      return
    }
    self.qpack_enc_seen = true
    self.stream_set(sid, UniQpackEncoder)
    self.feed_qpack_encoder_bytes(view[tlen:], fin)
  } else if stype == uni_type_qpack_decoder {
    if self.qpack_dec_seen {
      self.fail_conn(h3_stream_creation_error, "duplicate QPACK decoder stream")
      return
    }
    self.qpack_dec_seen = true
    self.stream_set(sid, UniQpackDecoder)
    if view[tlen:].length() > 0 {
      self.fail_conn(
        h3_qpack_decoder_stream_error, "unexpected instructions on QPACK decoder stream with zero dynamic table",
      )
    } else if fin {
      self.fail_conn(
        h3_closed_critical_stream, "peer closed QPACK decoder stream",
      )
    }
  } else if stype == uni_type_webtransport {
    let (session_id, slen) = match @quic.decode(view[tlen:]) {
      Some(v) => v
      None => {
        if fin {
          self.retire_stream(sid)
          self.fail_conn(
            h3_frame_error, "truncated WebTransport uni stream session_id",
          )
        } else if view.length() > max_varint_pair_bytes {
          self.stream_set(sid, Ignored)
          self.push_action(StopSending(sid, h3_frame_error))
        } else {
          self.stream_set(sid, PendingUniHeader(view.to_owned()))
        }
        return
      }
    }
    if !is_valid_wt_session_id(session_id) {
      self.fail_conn(
        h3_id_error, "WebTransport uni stream references non-client-bidi session_id",
      )
      return
    }
    let rest = view[tlen + slen:]
    if self.active_sessions.contains(session_id) {
      self.push_event(UniStreamOpened(session_id, sid))
      if rest.length() > 0 || fin {
        self.push_event(ClientUniData(session_id, sid, rest, fin))
        self.replenish_wt_credits(session_id, rest.length(), fin, false)
      }
      if fin {
        self.retire_stream(sid)
      } else {
        self.stream_set(sid, WtClientUni(session_id))
      }
    } else if self.buffer_early_stream(
        sid, session_id, false, rest, fin, now_ms,
      ) {
      self.stream_set(sid, EarlyBuffered)
    } else if fin {
      self.retire_stream(sid)
    } else {
      self.stream_set(sid, Ignored)
    }
  } else if fin {
    self.retire_stream(sid)
  } else {
    self.stream_set(sid, Ignored)
    self.push_action(StopSending(sid, h3_stream_creation_error))
  }
}

///|
fn H3WebTransportServer::classify_bidi_stream(
  self : H3WebTransportServer,
  sid : UInt64,
  view : BytesView,
  fin : Bool,
  now_ms : Int64,
) -> Unit {
  let (first_varint, vlen) = match @quic.decode(view) {
    Some(v) => v
    None => {
      if fin {
        if view.length() > 0 {
          self.fail_conn(
            h3_frame_error, "truncated bidirectional stream header",
          )
        }
        self.retire_stream(sid)
      } else if view.length() > max_varint_pair_bytes {
        self.reset_bidi_stream(sid, h3_frame_error, false)
      } else {
        self.stream_set(sid, PendingBidiHeader(view.to_owned()))
      }
      return
    }
  }

  if first_varint == bidi_frame_webtransport_stream {
    let (session_id, slen) = match @quic.decode(view[vlen:]) {
      Some(v) => v
      None => {
        if fin {
          self.retire_stream(sid)
          self.fail_conn(
            h3_frame_error, "truncated WebTransport bidi stream session_id",
          )
        } else if view.length() > max_varint_pair_bytes {
          self.reset_bidi_stream(sid, h3_frame_error, false)
        } else {
          self.stream_set(sid, PendingBidiHeader(view.to_owned()))
        }
        return
      }
    }
    if !is_valid_wt_session_id(session_id) {
      self.fail_conn(
        h3_id_error, "WebTransport bidi stream references non-client-bidi session_id",
      )
      return
    }
    let rest = view[vlen + slen:]
    if self.active_sessions.contains(session_id) {
      self.push_event(BidiStreamOpened(session_id, sid))
      if rest.length() > 0 || fin {
        self.push_event(ClientBidiData(session_id, sid, rest, fin))
        self.replenish_wt_credits(session_id, rest.length(), false, fin)
      }
      if fin {
        self.stream_set(sid, WtBidiReadClosed(session_id))
      } else {
        self.stream_set(sid, WtClientBidi(session_id))
      }
    } else if self.buffer_early_stream(sid, session_id, true, rest, fin, now_ms) {
      self.stream_set(sid, EarlyBuffered)
    } else if fin {
      self.retire_stream(sid)
    } else {
      self.stream_set(sid, Ignored)
    }
  } else {
    self.parse_http_request_head(sid, view, fin)
  }
}

///|
fn H3WebTransportServer::parse_http_request_head(
  self : H3WebTransportServer,
  sid : UInt64,
  view : BytesView,
  fin : Bool,
) -> Unit {
  let mut off = 0
  let n = view.length()
  while off < n {
    let cur = view[off:]
    let (ftype, flen, hlen) = match decode_varint_pair(cur) {
      Some(v) => v
      None => break
    }
    if is_forbidden_on_request_stream(ftype) ||
      ftype == bidi_frame_webtransport_stream {
      self.fail_conn(
        h3_frame_unexpected,
        "forbidden frame 0x\{u64_to_hex(ftype)} on HTTP/3 request stream",
      )
      return
    }
    if ftype == h3_frame_data {
      self.fail_conn(
        h3_frame_unexpected, "DATA frame before HEADERS on HTTP/3 request stream",
      )
      return
    }
    if flen > max_header_section_bytes.to_uint64() {
      self.reject_http_stream(sid, "431", fin)
      return
    }
    let total = hlen + flen.to_int()
    if cur.length() < total {
      break
    }
    let payload_view = cur[hlen:total]
    off += total

    if ftype == h3_frame_headers {
      let fields = @qpack.decode(payload_view.to_owned()) catch {
        e => {
          self.fail_conn(h3_qpack_decompression_failed, e.detail())
          return
        }
      }
      // Strict RFC 9114 §4.3 / RFC 9220 §3 pseudo-header & field-name validation.
      let mut meth : String? = None
      let mut scheme : String? = None
      let mut authority : String? = None
      let mut path : String? = None
      let mut protocol : String? = None
      let mut origin = ""
      let mut saw_origin = false
      let mut draft02 = false
      let mut saw_regular = false
      let regular : Array[@header.Header] = []
      for h in fields {
        let (name, value) = h.ascii()
        if name.length() == 0 || has_uppercase_ascii(name) {
          self.reset_bidi_stream(sid, h3_message_error, fin)
          return
        }
        for vch in value {
          let vc = vch.to_int()
          if vc == 0 || vc == 10 || vc == 13 {
            self.reset_bidi_stream(sid, h3_message_error, fin)
            return
          }
        }
        if name.has_prefix(":") {
          if saw_regular {
            self.reset_bidi_stream(sid, h3_message_error, fin)
            return
          }
          match name {
            ":method" =>
              if meth is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                meth = Some(value)
              }
            ":scheme" =>
              if scheme is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                scheme = Some(value)
              }
            ":authority" =>
              if authority is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                authority = Some(value)
              }
            ":path" =>
              if path is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                path = Some(value)
              }
            ":protocol" =>
              if protocol is Some(_) {
                self.reset_bidi_stream(sid, h3_message_error, fin)
                return
              } else {
                protocol = Some(value)
              }
            _ => {
              // Unknown pseudo-header is malformed per RFC 9114 §4.3.
              self.reset_bidi_stream(sid, h3_message_error, fin)
              return
            }
          }
        } else {
          saw_regular = true
          // RFC 9114 §4.2: connection-specific header fields are forbidden in HTTP/3.
          if name == "connection" ||
            name == "transfer-encoding" ||
            name == "upgrade" ||
            name == "keep-alive" ||
            name == "proxy-connection" ||
            (name == "te" && value != "trailers") {
            self.reset_bidi_stream(sid, h3_message_error, fin)
            return
          }
          if name == "origin" {
            if saw_origin {
              self.reset_bidi_stream(sid, h3_message_error, fin)
              return
            }
            saw_origin = true
            origin = value
          } else if name == "sec-webtransport-http3-draft02" {
            draft02 = true
          }
          regular.push(h)
        }
      }
      let m = match meth {
        Some(v) => v
        None => {
          self.reset_bidi_stream(sid, h3_message_error, fin)
          return
        }
      }
      // RFC 9220 §3: `:protocol` is ONLY permitted on CONNECT requests.
      if m != "CONNECT" && protocol is Some(_) {
        self.reset_bidi_stream(sid, h3_message_error, fin)
        return
      }
      let proto = protocol.unwrap_or("")
      if m == "CONNECT" &&
        (proto == "webtransport-h3" || proto == "webtransport") {
        // RFC 9114 §4.3.1 / RFC 9220 §3: Extended CONNECT MUST include :scheme, :authority, :path.
        guard scheme is Some(sc) &&
          authority is Some(au) &&
          path is Some(pa) &&
          sc != "" &&
          au != "" &&
          pa != "" else {
          self.reset_bidi_stream(sid, h3_message_error, fin)
          return
        }
        if sc != "https" {
          self.reject_http_stream(sid, "400", fin)
          return
        }
        if self.pending_connects.length() >= self.max_pending_connects {
          self.reset_bidi_stream(sid, h3_request_rejected, fin)
          return
        }
        let req : SessionRequest = {
          session_id: sid,
          protocol: proto,
          path: pa,
          authority: au,
          origin,
          draft02,
          headers: regular,
        }
        let rest = if off < n { view[off:].to_owned() } else { b"" }
        self.pending_connects[sid] = {
          req,
          has_origin: saw_origin,
          rest_bytes: rest,
          fin,
          emitted: false,
        }
        self.stream_set(sid, WtConnectPending(sid))
        if self.control_got_settings {
          self.dispatch_pending_connect(sid)
        } else {
          // draft-17 §7.1: hold CONNECT until client SETTINGS arrive.
          self.awaiting_settings_order.push(sid)
        }
      } else {
        self.reject_http_stream(sid, "405", fin)
      }
      return
    }
    // Unknown / GREASE frame before HEADERS: skip zero-copy without `to_owned()`.
  }

  let rem = view[off:]
  if fin {
    if rem.length() > 0 {
      self.fail_conn(
        h3_frame_error, "HTTP/3 request stream ended inside an incomplete frame",
      )
    }
    self.retire_stream(sid)
  } else if rem.length() > max_header_section_bytes + max_varint_pair_bytes {
    self.reject_http_stream(sid, "431", false)
  } else {
    let already_head = self.stream_get(sid) is Some(HttpRequestHead(_))
    if !already_head && self.request_head_count >= self.max_request_heads {
      self.reset_bidi_stream(sid, h3_request_rejected, false)
      return
    }
    self.stream_set(sid, HttpRequestHead(rem.to_owned()))
  }
}

// ---------------------------------------------------------------------------
// Active CONNECT Capsule stream (RFC 9297 + draft-17 §6)
// ---------------------------------------------------------------------------

///|
fn H3WebTransportServer::feed_connect_capsule_stream(
  self : H3WebTransportServer,
  st : ConnectStreamState,
  data : BytesView,
  fin : Bool,
) -> Unit {
  if !self.active_sessions.contains(st.session_id) {
    return
  }
  let mut cursor = data
  while cursor.length() > 0 || st.hdr_buf.length() > 0 {
    if st.data_remaining > 0UL {
      if cursor.length() == 0 {
        break
      }
      let avail = cursor.length().to_uint64()
      let take = if avail < st.data_remaining {
        avail.to_int()
      } else {
        st.data_remaining.to_int()
      }
      let chunk = cursor[0:take]
      cursor = cursor[take:]
      st.data_remaining -= take.to_uint64()
      if !self.feed_capsule_bytes(st, chunk) {
        // draft-17 §6: any additional data after WT_CLOSE_SESSION MUST reset with H3_MESSAGE_ERROR!
        if cursor.length() > 0 &&
          self.stream_get(st.session_id) is Some(WtConnectClosedAfterCapsule) {
          self.reset_bidi_stream(st.session_id, h3_message_error, fin)
        }
        return
      }
      continue
    }
    if st.skip_remaining > 0UL {
      if cursor.length() == 0 {
        break
      }
      let avail = cursor.length().to_uint64()
      let take = if avail < st.skip_remaining {
        avail.to_int()
      } else {
        st.skip_remaining.to_int()
      }
      cursor = cursor[take:]
      st.skip_remaining -= take.to_uint64()
      continue
    }

    if st.hdr_buf.length() == 0 {
      if cursor.length() == 0 {
        break
      }
      match decode_varint_pair(cursor) {
        Some((ftype, flen, hlen)) => {
          cursor = cursor[hlen:]
          if is_forbidden_on_request_stream(ftype) ||
            ftype == bidi_frame_webtransport_stream {
            self.fail_conn(
              h3_frame_unexpected,
              "forbidden frame 0x\{u64_to_hex(ftype)} on WebTransport CONNECT stream",
            )
            return
          }
          if ftype == h3_frame_data {
            st.data_remaining = flen
          } else {
            st.skip_remaining = flen
          }
        }
        None => {
          if cursor.length() > max_varint_pair_bytes {
            self.fail_conn(
              h3_frame_error, "malformed CONNECT stream frame header",
            )
            return
          }
          st.hdr_buf = cursor.to_owned()
          cursor = b""[:]
          break
        }
      }
    } else {
      let combined = concat_bytes(st.hdr_buf, cursor)
      match decode_varint_pair(combined[:]) {
        Some((ftype, flen, hlen)) => {
          st.hdr_buf = b""
          cursor = combined[hlen:]
          if is_forbidden_on_request_stream(ftype) ||
            ftype == bidi_frame_webtransport_stream {
            self.fail_conn(
              h3_frame_unexpected,
              "forbidden frame 0x\{u64_to_hex(ftype)} on WebTransport CONNECT stream",
            )
            return
          }
          if ftype == h3_frame_data {
            st.data_remaining = flen
          } else {
            st.skip_remaining = flen
          }
        }
        None => {
          if combined.length() > max_varint_pair_bytes {
            self.fail_conn(
              h3_frame_error, "malformed CONNECT stream frame header",
            )
            return
          }
          st.hdr_buf = combined
          cursor = b""[:]
          break
        }
      }
    }
  }

  if fin && self.active_sessions.contains(st.session_id) {
    if st.hdr_buf.length() > 0 ||
      st.data_remaining > 0UL ||
      st.skip_remaining > 0UL ||
      st.capsule_skip_remaining > 0UL ||
      st.capsule_buf.length() > 0 {
      self.active_sessions.remove(st.session_id)
      self.teardown_session_children(st.session_id)
      self.retire_stream(st.session_id)
      self.fail_conn(
        h3_frame_error, "WebTransport CONNECT stream ended mid-frame or mid-capsule",
      )
      return
    }
    // draft-17 §6: clean CONNECT FIN closes our send side too and emits code=0, reason="".
    self.terminate_active_session(st.session_id, 0U, "", send_fin=true)
  }
}

///|
/// Parse RFC 9297 Capsule stream (`Varint(type) + Varint(length) + value`).
/// Returns `false` if the session terminated during processing.
fn H3WebTransportServer::feed_capsule_bytes(
  self : H3WebTransportServer,
  st : ConnectStreamState,
  chunk : BytesView,
) -> Bool {
  let mut cursor = chunk
  if st.capsule_skip_remaining > 0UL {
    let avail = cursor.length().to_uint64()
    if avail <= st.capsule_skip_remaining {
      st.capsule_skip_remaining -= avail
      return true
    }
    let skip_n = st.capsule_skip_remaining.to_int()
    st.capsule_skip_remaining = 0UL
    cursor = cursor[skip_n:]
  }
  if st.capsule_buf.length() + cursor.length() > max_capsule_bytes * 2 {
    self.terminate_active_session(
      st.session_id,
      0U,
      "capsule buffer exceeded",
      reset_code=h3_excessive_load,
    )
    return false
  }
  st.capsule_buf = concat_bytes(st.capsule_buf, cursor)
  let mut off = 0
  let n = st.capsule_buf.length()
  while off < n {
    let view = st.capsule_buf[off:]
    let (ctype, clen, hlen) = match decode_varint_pair(view) {
      Some(v) => v
      None => break
    }
    if clen > max_capsule_bytes.to_uint64() {
      if ctype != capsule_close_wt_session && ctype != capsule_drain_wt_session {
        // RFC 9297 §3.2: stream-skip unknown oversized capsules instead of killing the session.
        let body_in_buf = (view.length() - hlen).to_uint64()
        if body_in_buf >= clen {
          off += hlen + clen.to_int()
          continue
        } else {
          st.capsule_skip_remaining = clen - body_in_buf
          st.capsule_buf = b""
          return true
        }
      }
      self.terminate_active_session(
        st.session_id,
        0U,
        "capsule too large",
        reset_code=h3_excessive_load,
      )
      return false
    }
    let total = hlen + clen.to_int()
    if view.length() < total {
      break
    }
    let payload = view[hlen:total]
    off += total

    if ctype == capsule_close_wt_session {
      if payload.length() < 4 {
        self.terminate_active_session(
          st.session_id,
          0U,
          "WT_CLOSE_SESSION capsule shorter than 4 bytes",
          reset_code=h3_message_error,
        )
        return false
      }
      let reason_raw = payload[4:]
      // draft-17 §6: reason > 1024B or invalid UTF-8 MUST reset CONNECT with H3_MESSAGE_ERROR.
      if reason_raw.length() > MAX_CLOSE_REASON_BYTES {
        self.terminate_active_session(
          st.session_id,
          0U,
          "close reason exceeds 1024 bytes",
          reset_code=h3_message_error,
        )
        return false
      }
      let msg = match utf8_decode_strict(reason_raw) {
        Some(s) => s
        None => {
          self.terminate_active_session(
            st.session_id,
            0U,
            "close reason invalid UTF-8",
            reset_code=h3_message_error,
          )
          return false
        }
      }
      let code = (payload[0].to_uint() << 24) |
        (payload[1].to_uint() << 16) |
        (payload[2].to_uint() << 8) |
        payload[3].to_uint()
      let trailing = off < n
      st.capsule_buf = b""
      if trailing {
        // draft-17 §6: extra bytes after WT_CLOSE_SESSION MUST reset with H3_MESSAGE_ERROR.
        self.terminate_active_session(
          st.session_id,
          code,
          msg,
          reset_code=h3_message_error,
        )
      } else {
        self.terminate_active_session(
          st.session_id,
          code,
          msg,
          send_fin=true,
          keep_closed_after_capsule=true,
        )
      }
      return false
    } else if ctype == capsule_drain_wt_session {
      if payload.length() != 0 {
        self.terminate_active_session(
          st.session_id,
          0U,
          "WT_DRAIN_SESSION capsule must have empty payload",
          reset_code=h3_message_error,
        )
        return false
      }
      self.push_event(SessionDraining(st.session_id))
    } else if ctype == capsule_wt_max_stream_data_forbidden ||
      ctype == capsule_wt_stream_data_blocked_forbidden {
      // draft-17 §5.2: obsolete stream-level WT flow-control capsules are forbidden.
      self.active_sessions.remove(st.session_id)
      self.teardown_session_children(st.session_id)
      self.retire_stream(st.session_id)
      self.fail_conn(
        h3_frame_error, "forbidden WebTransport stream-level flow-control capsule",
      )
      return false
    } else if ctype == capsule_wt_max_data ||
      ctype == capsule_wt_max_streams_bidi ||
      ctype == capsule_wt_max_streams_uni ||
      ctype == capsule_wt_data_blocked ||
      ctype == capsule_wt_streams_blocked_bidi ||
      ctype == capsule_wt_streams_blocked_uni {
      match @quic.decode(payload) {
        Some((val, vlen)) if vlen == payload.length() => {
          if (
              ctype == capsule_wt_max_streams_bidi ||
              ctype == capsule_wt_max_streams_uni ||
              ctype == capsule_wt_streams_blocked_bidi ||
              ctype == capsule_wt_streams_blocked_uni
            ) &&
            val > MAX_WT_STREAMS {
            self.terminate_active_session(
              st.session_id,
              0U,
              "WT_MAX_STREAMS/WT_STREAMS_BLOCKED exceeds 2^60",
              reset_code=wt_flow_control_error,
            )
            return false
          }
          if ctype == capsule_wt_max_data {
            if val < st.peer_max_data {
              self.terminate_active_session(
                st.session_id,
                0U,
                "WT_MAX_DATA decreased",
                reset_code=wt_flow_control_error,
              )
              return false
            }
            st.peer_max_data = val
            self.push_event(SessionMaxData(st.session_id, val))
          } else if ctype == capsule_wt_max_streams_bidi {
            if val < st.peer_max_streams_bidi {
              self.terminate_active_session(
                st.session_id,
                0U,
                "WT_MAX_STREAMS(bidi) decreased",
                reset_code=wt_flow_control_error,
              )
              return false
            }
            st.peer_max_streams_bidi = val
            self.push_event(SessionMaxStreams(st.session_id, true, val))
          } else if ctype == capsule_wt_max_streams_uni {
            if val < st.peer_max_streams_uni {
              self.terminate_active_session(
                st.session_id,
                0U,
                "WT_MAX_STREAMS(uni) decreased",
                reset_code=wt_flow_control_error,
              )
              return false
            }
            st.peer_max_streams_uni = val
            self.push_event(SessionMaxStreams(st.session_id, false, val))
          } else {
            self.push_event(SessionFlowBlocked(st.session_id, ctype, val))
            self.on_wt_peer_blocked(st, ctype)
          }
        }
        _ => {
          self.terminate_active_session(
            st.session_id,
            0U,
            "malformed WebTransport flow-control capsule payload",
            reset_code=h3_message_error,
          )
          return false
        }
      }
    }
    // draft-17 §5.1 / RFC 9297: ignore unknown capsules.
  }
  if off > 0 {
    st.capsule_buf = st.capsule_buf[off:].to_owned()
  }
  true
}
