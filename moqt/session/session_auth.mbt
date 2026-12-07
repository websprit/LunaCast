///|
/// MOQT `draft-23` §8.2 & §9.4.1 Authorization Token Alias Cache State Machine:
/// - Tracks registered peer aliases with exact `16 + len(token_value)` byte accounting
/// - Enforces `ROLE_VIOLATION` on `DELETE`/`USE_ALIAS` in `SETUP` (§9.4.2)
/// - Downgrades overflowing `REGISTER` inside `SETUP` to `USE_VALUE` without closing (§9.4.2)
/// - Enforces `AUTH_TOKEN_CACHE_OVERFLOW (0x13)`, `DUPLICATE_AUTH_TOKEN_ALIAS (0x14)`,
///   `MALFORMED_AUTH_TOKEN (0x16)`, and `UNKNOWN_AUTH_TOKEN_ALIAS (0x17)` on request messages
/// - Rejects duplicate `(token_type, token_value)` resolutions within the same message (§8.2)

///|
let max_auth_tokens_per_msg : Int32 = 8

///|
fn resolved_tokens_contain(
  list : Array[(UInt64, Bytes)],
  ttype : UInt64,
  tval : Bytes,
) -> Bool {
  for item in list {
    if item.0 == ttype && item.1 == tval {
      return true
    }
  }
  false
}

///|
/// Process all `AUTHORIZATION_TOKEN (0x03)` Setup Options received from peer (§9.4.2).
fn MoqtSession::process_setup_auth_tokens(
  self : MoqtSession,
  opts : Array[@wire.KeyValuePair],
) -> Unit raise @wire.WireError {
  self.session_auth_tokens.clear()
  let mut tok_count = 0
  for kv in opts {
    if kv is BytesPair(k, raw) && k == @wire.setup_opt_authorization_token {
      tok_count += 1
      if tok_count > max_auth_tokens_per_msg {
        raise @wire.WireError(
          @wire.err_malformed_auth_token, "too many AUTHORIZATION_TOKEN options in SETUP",
        )
      }
      let tok = @wire.decode_auth_token(raw[:])
      match tok {
        Delete(..) | UseAlias(..) =>
          raise @wire.WireError(
            @wire.err_role_violation, "DELETE/USE_ALIAS auth token not allowed in SETUP",
          )
        Register(alias_id~, token_type~, token_value~) => {
          if self.auth_token_cache.contains(alias_id) {
            raise @wire.WireError(
              @wire.err_duplicate_auth_token_alias,
              "duplicate auth token alias \{alias_id} in SETUP",
            )
          }
          if resolved_tokens_contain(
              self.session_auth_tokens,
              token_type,
              token_value,
            ) {
            raise @wire.WireError(
              @wire.err_malformed_auth_token, "duplicate resolved auth token in SETUP",
            )
          }
          let entry_sz = @wire.auth_token_cache_entry_size(token_value.length())
          // §9.4.2: REGISTER exceeding MAX_AUTH_TOKEN_CACHE_SIZE inside SETUP MUST NOT
          // fail with AUTH_TOKEN_CACHE_OVERFLOW; treat as USE_VALUE instead!
          if self.auth_token_cache_bytes <= self.max_auth_token_cache_size &&
            entry_sz <=
            self.max_auth_token_cache_size - self.auth_token_cache_bytes {
            self.auth_token_cache[alias_id] = (token_type, token_value)
            self.auth_token_cache_bytes += entry_sz
          }
          self.session_auth_tokens.push((token_type, token_value))
        }
        UseValue(token_type~, token_value~) => {
          if resolved_tokens_contain(
              self.session_auth_tokens,
              token_type,
              token_value,
            ) {
            raise @wire.WireError(
              @wire.err_malformed_auth_token, "duplicate resolved auth token in SETUP",
            )
          }
          self.session_auth_tokens.push((token_type, token_value))
        }
      }
    }
  }
}

///|
/// Process all `AUTHORIZATION_TOKEN (0x03)` parameters on a request or `REQUEST_UPDATE` (§8.2).
/// Mutations (`REGISTER` / `DELETE`) commit immediately even if application authorization later
/// rejects the request, preserving cache consistency for pipelined `USE_ALIAS` messages.
fn MoqtSession::process_message_auth_tokens(
  self : MoqtSession,
  params : Array[@wire.MessageParam],
) -> Array[(UInt64, Bytes)] raise @wire.WireError {
  let resolved : Array[(UInt64, Bytes)] = []
  let mut tok_count = 0
  for p in params {
    if p.ptype == @wire.param_authorization_token {
      tok_count += 1
      if tok_count > max_auth_tokens_per_msg {
        raise @wire.WireError(
          @wire.err_malformed_auth_token, "too many AUTHORIZATION_TOKEN parameters in message",
        )
      }
      let raw = match p.value {
        @wire.LenBytes(b) => b
        _ =>
          raise @wire.WireError(
            @wire.err_malformed_auth_token, "AUTHORIZATION_TOKEN must be length-prefixed bytes",
          )
      }
      let tok = @wire.decode_auth_token(raw[:])
      match tok {
        Delete(alias_id~) =>
          match self.auth_token_cache.get(alias_id) {
            Some((old_type, old_val)) => {
              self.auth_token_cache.remove(alias_id)
              // Purge deleted alias token from session_auth_tokens so revoked aliases cannot remain cached.
              let mut si = 0
              while si < self.session_auth_tokens.length() {
                if self.session_auth_tokens[si].0 == old_type &&
                  self.session_auth_tokens[si].1 == old_val {
                  ignore(self.session_auth_tokens.remove(si))
                } else {
                  si += 1
                }
              }
              let sz = @wire.auth_token_cache_entry_size(old_val.length())
              if self.auth_token_cache_bytes >= sz {
                self.auth_token_cache_bytes -= sz
              } else {
                self.auth_token_cache_bytes = 0UL
              }
            }
            None =>
              raise @wire.WireError(
                @wire.err_unknown_auth_token_alias,
                "DELETE references unknown auth token alias \{alias_id}",
              )
          }
        Register(alias_id~, token_type~, token_value~) => {
          if self.auth_token_cache.contains(alias_id) {
            raise @wire.WireError(
              @wire.err_duplicate_auth_token_alias,
              "duplicate auth token alias \{alias_id}",
            )
          }
          let entry_sz = @wire.auth_token_cache_entry_size(token_value.length())
          if entry_sz > self.max_auth_token_cache_size ||
            self.auth_token_cache_bytes >
            self.max_auth_token_cache_size - entry_sz {
            raise @wire.WireError(
              @wire.err_auth_token_cache_overflow, "MAX_AUTH_TOKEN_CACHE_SIZE exceeded",
            )
          }
          if resolved_tokens_contain(resolved, token_type, token_value) {
            raise @wire.WireError(
              @wire.err_malformed_auth_token, "duplicate resolved auth token in message",
            )
          }
          self.auth_token_cache[alias_id] = (token_type, token_value)
          self.auth_token_cache_bytes += entry_sz
          resolved.push((token_type, token_value))
        }
        UseAlias(alias_id~) =>
          match self.auth_token_cache.get(alias_id) {
            Some((ttype, tval)) => {
              if resolved_tokens_contain(resolved, ttype, tval) {
                raise @wire.WireError(
                  @wire.err_malformed_auth_token, "duplicate resolved auth token in message",
                )
              }
              resolved.push((ttype, tval))
            }
            None =>
              raise @wire.WireError(
                @wire.err_unknown_auth_token_alias,
                "USE_ALIAS references unknown auth token alias \{alias_id}",
              )
          }
        UseValue(token_type~, token_value~) => {
          if resolved_tokens_contain(resolved, token_type, token_value) {
            raise @wire.WireError(
              @wire.err_malformed_auth_token, "duplicate resolved auth token in message",
            )
          }
          resolved.push((token_type, token_value))
        }
      }
    }
  }
  resolved
}

///|
/// Return the resolved `(token_type, token_value)` tokens supplied during peer `SETUP`.
pub fn MoqtSession::session_auth_tokens(
  self : MoqtSession,
) -> Array[(UInt64, Bytes)] {
  self.session_auth_tokens.copy()
}

///|
/// Return the resolved `(token_type, token_value)` tokens from the most recent request /
/// `REQUEST_UPDATE` received on `stream_id` (empty if the request carried no tokens).
pub fn MoqtSession::stream_auth_tokens(
  self : MoqtSession,
  stream_id : UInt64,
) -> Array[(UInt64, Bytes)] {
  match self.lanes.get(stream_id) {
    Some(lane) => lane.last_auth_tokens.copy()
    None => []
  }
}

///|
/// Current accounted byte occupancy of registered peer Authorization Token aliases (§9.4.1).
pub fn MoqtSession::auth_token_cache_bytes(self : MoqtSession) -> UInt64 {
  self.auth_token_cache_bytes
}

///|
/// Peer's advertised `MAX_AUTH_TOKEN_CACHE_SIZE` from `SETUP` (0 if omitted).
pub fn MoqtSession::peer_max_auth_token_cache_size(
  self : MoqtSession,
) -> UInt64 {
  self.peer_max_auth_token_cache_size
}

///|
/// Immediately release peer `rx_alias` and `fetch_targets` when rejecting an incoming request
/// (especially `PUBLISH`) so rejected aliases cannot ingest media before peer FIN arrives.
fn MoqtSession::release_rejected_lane_rx(
  self : MoqtSession,
  lane : ReqLane,
) -> Unit {
  if lane.rx_alias is Some(a) {
    self.release_rx_alias(a)
    lane.rx_alias = None
  }
  for id in lane.fetch_ids {
    self.fetch_targets.remove(id)
  }
  lane.fetch_ids.clear()
}
