///|
/// MOQT `draft-23` §8.2 Authorization Token Wire Codec & Session Termination Error Codes:
/// - `DELETE (0x0)`: retire an existing registered alias
/// - `REGISTER (0x1)`: bind alias -> `(token_type, token_value)` in the session cache
/// - `USE_ALIAS (0x2)`: reference a previously registered alias
/// - `USE_VALUE (0x3)`: carry an inline `(token_type, token_value)` without caching

///|
/// Session Termination Error Codes for Authorization Token processing (§16.1).
pub let err_auth_token_cache_overflow : UInt64 = 0x13UL

///|
pub let err_duplicate_auth_token_alias : UInt64 = 0x14UL

///|
pub let err_malformed_auth_token : UInt64 = 0x16UL

///|
pub let err_unknown_auth_token_alias : UInt64 = 0x17UL

///|
pub let err_expired_auth_token : UInt64 = 0x18UL

///|
/// Authorization Token Alias Types (§8.2).
pub let auth_alias_delete : UInt64 = 0x0UL

///|
pub let auth_alias_register : UInt64 = 0x1UL

///|
pub let auth_alias_use_alias : UInt64 = 0x2UL

///|
pub let auth_alias_use_value : UInt64 = 0x3UL

///|
/// Reserved out-of-band Auth Token Type (IANA "MOQT Auth Token Type" = 0).
pub let auth_token_type_out_of_band : UInt64 = 0x0UL

///|
/// Fixed per-entry accounting overhead specified by `draft-23` §9.4.1 (`16 + len(Token Value)`).
pub let auth_token_cache_entry_overhead : UInt64 = 16UL

///|
/// Compute the exact `MAX_AUTH_TOKEN_CACHE_SIZE` footprint of a registered token (§9.4.1).
pub fn auth_token_cache_entry_size(token_value_len : Int32) -> UInt64 {
  let clamped = if token_value_len < 0 {
    0UL
  } else {
    token_value_len.to_uint64()
  }
  auth_token_cache_entry_overhead + clamped
}

///|
#derive(Eq, Debug)
pub(all) enum AuthToken {
  Delete(alias_id~ : UInt64)
  Register(alias_id~ : UInt64, token_type~ : UInt64, token_value~ : Bytes)
  UseAlias(alias_id~ : UInt64)
  UseValue(token_type~ : UInt64, token_value~ : Bytes)
}

///|
/// Encode one `AuthToken` structure into the raw value bytes carried inside
/// `param_authorization_token (0x03)` or `setup_opt_authorization_token (0x03)`.
pub fn encode_auth_token(tok : AuthToken) -> Bytes {
  let buf = Buffer(capacity=64)
  match tok {
    Delete(alias_id~) => {
      write_varint(buf, auth_alias_delete)
      write_varint(buf, alias_id)
    }
    Register(alias_id~, token_type~, token_value~) => {
      write_varint(buf, auth_alias_register)
      write_varint(buf, alias_id)
      write_varint(buf, token_type)
      buf.write_bytesview(token_value[:])
    }
    UseAlias(alias_id~) => {
      write_varint(buf, auth_alias_use_alias)
      write_varint(buf, alias_id)
    }
    UseValue(token_type~, token_value~) => {
      write_varint(buf, auth_alias_use_value)
      write_varint(buf, token_type)
      buf.write_bytesview(token_value[:])
    }
  }
  buf.to_bytes()
}

///|
/// Decode one `AuthToken` structure strictly per `draft-23` §8.2.
/// Any truncation, trailing bytes on `DELETE`/`USE_ALIAS`, or unknown Alias Type raises
/// `WireError(err_malformed_auth_token, ...)`.
pub fn decode_auth_token(raw : BytesView) -> AuthToken raise WireError {
  guard decode_varint(raw) is Some((atype, used0)) else {
    raise WireError(err_malformed_auth_token, "truncated auth token alias type")
  }
  let mut off = used0
  if atype == auth_alias_delete {
    guard decode_varint(raw[off:]) is Some((aid, u1)) else {
      raise WireError(err_malformed_auth_token, "truncated DELETE auth alias")
    }
    off += u1
    if off != raw.length() {
      raise WireError(
        err_malformed_auth_token, "trailing bytes in DELETE auth token",
      )
    }
    Delete(alias_id=aid)
  } else if atype == auth_alias_register {
    guard decode_varint(raw[off:]) is Some((aid, u1)) else {
      raise WireError(err_malformed_auth_token, "truncated REGISTER auth alias")
    }
    off += u1
    guard decode_varint(raw[off:]) is Some((ttype, u2)) else {
      raise WireError(err_malformed_auth_token, "truncated REGISTER token type")
    }
    off += u2
    Register(alias_id=aid, token_type=ttype, token_value=raw[off:].to_owned())
  } else if atype == auth_alias_use_alias {
    guard decode_varint(raw[off:]) is Some((aid, u1)) else {
      raise WireError(
        err_malformed_auth_token, "truncated USE_ALIAS auth alias",
      )
    }
    off += u1
    if off != raw.length() {
      raise WireError(
        err_malformed_auth_token, "trailing bytes in USE_ALIAS auth token",
      )
    }
    UseAlias(alias_id=aid)
  } else if atype == auth_alias_use_value {
    guard decode_varint(raw[off:]) is Some((ttype, u1)) else {
      raise WireError(
        err_malformed_auth_token, "truncated USE_VALUE token type",
      )
    }
    off += u1
    UseValue(token_type=ttype, token_value=raw[off:].to_owned())
  } else {
    raise WireError(
      err_malformed_auth_token,
      "unknown auth token alias type \{atype}",
    )
  }
}
