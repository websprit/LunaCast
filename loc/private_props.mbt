///|
/// `draft-ietf-moq-loc-05` Private Properties (`0x0A`) & `moq-secure-objects` Immutable KID (`0x02`
/// inside MOQT `IMMUTABLE_PROPERTIES 0x0B`).
///
/// Layout inside encrypted MOQT Object Payload when Private Properties are used:
///   `[ varint(0x0A) | varint(private_props_len) | private_props_kvp | media_payload ]`
/// Relays never inspect the encrypted payload; authorized end subscribers decrypt, split
/// `private_props_kvp` and `media_payload`, and reconstruct full `LocFastMeta` + `LocConfigRefs`.

///|
/// MOQ Secure Object Key ID property (even integer property carried inside `0x0B` Immutable Properties).
pub let prop_secure_object_kid : UInt64 = 0x02UL

///|
/// LOC-05 Private Properties container header tag (`0x0A`).
pub let prop_private_properties : UInt64 = 0x0AUL

///|
/// Encode `[Private Properties (0x0A) || Media Payload]` as the plaintext input for E2EE.
pub fn encode_private_loc_payload(
  private_props_kvp : BytesView,
  media_payload : BytesView,
) -> Bytes {
  let buf = Buffer(
    capacity=10 + private_props_kvp.length() + media_payload.length(),
  )
  @wire.write_varint(buf, prop_private_properties)
  @wire.write_varint(buf, private_props_kvp.length().to_uint64())
  buf.write_bytesview(private_props_kvp)
  buf.write_bytesview(media_payload)
  buf.to_bytes()
}

///|
/// Decoded result of a LOC Private Properties plaintext block.
pub(all) struct PrivateLocPayload {
  meta : LocFastMeta
  configs : LocConfigRefs
  private_props_raw : BytesView
  media_payload : BytesView
}

///|
/// Decode `[varint(0x0A) | varint(len) | private_props_kvp | media_payload]` and parse all
/// encrypted LOC properties (`AudioLevel`, `Timestamp`, `Timescale`, `VideoFrameMarking`, configs).
pub fn decode_private_loc_payload(
  plaintext : BytesView,
) -> PrivateLocPayload raise LocError {
  guard @wire.decode_varint(plaintext) is Some((tag, len1)) else {
    raise LocError("truncated LOC Private Properties tag")
  }
  if tag != prop_private_properties {
    raise LocError("expected LOC Private Properties tag 0x0A")
  }
  let after_tag = plaintext[len1:plaintext.length()]
  guard @wire.decode_varint(after_tag) is Some((prop_len_u64, len2)) else {
    raise LocError("truncated LOC Private Properties length")
  }
  let off2 = len1 + len2
  let rem = plaintext.length() - off2
  if prop_len_u64 > rem.to_uint64() {
    raise LocError("LOC Private Properties length exceeds decrypted payload")
  }
  let prop_len = prop_len_u64.to_int()
  let priv_raw = plaintext[off2:off2 + prop_len]
  let media = plaintext[off2 + prop_len:plaintext.length()]
  let meta = parse_loc_properties(priv_raw)
  let configs = extract_loc_configs(priv_raw)
  { meta, configs, private_props_raw: priv_raw, media_payload: media, }
}

///|
/// Encode MOQT `IMMUTABLE_PROPERTIES (0x0B)` containing `SecureObjectKID (0x02)` plus any
/// optional caller-supplied immutable KVPs (`extra_kvps`).
/// Returns `(outer_object_property_bytes, inner_immutable_bytes_for_aad)`.
pub fn encode_secure_object_immutable_props(
  kid : UInt64,
  extra_kvps~ : Array[@wire.KeyValuePair] = [],
) -> (Bytes, Bytes) raise LocError {
  let kvps : Array[@wire.KeyValuePair] = Array(capacity=1 + extra_kvps.length())
  kvps.push(IntPair(prop_secure_object_kid, kid))
  for kv in extra_kvps {
    let k = kv.key()
    if k == prop_immutable_properties || k == prop_secure_object_kid {
      raise LocError(
        "extra_kvps cannot nest IMMUTABLE_PROPERTIES (0x0B) or duplicate KID (0x02)",
      )
    }
    kvps.push(kv)
  }
  let inner = Buffer(capacity=16)
  @wire.encode_kvps(inner, kvps) catch {
    @wire.WireError(_, why) => raise LocError(why)
  }
  let inner_bytes = inner.to_bytes()
  let outer = Buffer(capacity=inner_bytes.length() + 4)
  @wire.encode_kvps(outer, [BytesPair(prop_immutable_properties, inner_bytes)]) catch {
    @wire.WireError(_, why) => raise LocError(why)
  }
  (outer.to_bytes(), inner_bytes)
}

///|
/// Zero-copy extract the raw inner bytes of `IMMUTABLE_PROPERTIES (0x0B)` from MOQT Object Properties.
/// Strictly rejects duplicate `0x0B`, nested `0x0B`, or malformed KVPs (`draft-23` §10.7).
pub fn extract_immutable_properties(raw_obj_props : BytesView) -> BytesView? {
  let mut found : BytesView? = None
  let mut valid = true
  @wire.each_kvp(raw_obj_props, @wire.err_malformed_message, fn(
    k,
    _,
    bv,
  ) raise @wire.WireError {
    if k == prop_immutable_properties {
      if found is Some(_) {
        valid = false
      } else {
        // Verify inner KVPs are well-formed and contain no nested 0x0B.
        @wire.each_kvp(bv, @wire.err_malformed_message, fn(ik, _, _) {
          if ik == prop_immutable_properties {
            valid = false
          }
        })
        found = Some(bv)
      }
    }
  }) catch {
    _ => return None
  }
  if valid {
    found
  } else {
    None
  }
}

///|
/// Zero-copy extract `SecureObjectKID (0x02)` from an object's `IMMUTABLE_PROPERTIES (0x0B)` block.
pub fn extract_secure_object_kid(raw_obj_props : BytesView) -> UInt64? {
  guard extract_immutable_properties(raw_obj_props) is Some(inner) else {
    return None
  }
  let mut found : UInt64? = None
  @wire.each_kvp(inner, @wire.err_malformed_message, fn(k, v, _) {
    if k == prop_secure_object_kid && found is None {
      found = Some(v)
    }
  }) catch {
    _ => return None
  }
  found
}
