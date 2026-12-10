///|
/// Structured MSF Catalog & Delta validator (`draft-ietf-moq-msf-02` + RFC 9605/10079 SFrame
/// security invariants). Returns all actionable violations without aborting on the first error.

///|
fn valid_sframe_cipher_suite(name : String) -> Bool {
  match name {
    "AES_128_CTR_HMAC_SHA256_80"
    | "AES_128_CTR_HMAC_SHA256_64"
    | "AES_128_CTR_HMAC_SHA256_32"
    | "AES_128_GCM_SHA256_128"
    | "AES_256_GCM_SHA512_128"
    | "AES_256_CTR_HMAC_SHA512_80"
    | "AES_256_CTR_HMAC_SHA512_64"
    | "AES_256_CTR_HMAC_SHA512_32" => true
    _ => false
  }
}

///|
fn valid_secure_objects_cipher_suite(name : String) -> Bool {
  match name {
    "aes-128-gcm-sha256"
    | "aes-256-gcm-sha512"
    | "aes-128-ctr-hmac-sha256-80" => true
    _ => false
  }
}

///|
fn is_positive_whole_number(n : Double) -> Bool {
  !n.is_nan() && !n.is_inf() && n > 0.0 && n == n.floor()
}

///|
fn is_whole_number(n : Double) -> Bool {
  !n.is_nan() && !n.is_inf() && n == n.floor()
}

///|
fn non_empty_string_field(m : Map[String, Json], key : String) -> Bool {
  match m.get(key) {
    Some(String(s)) => !s.trim().is_empty()
    _ => false
  }
}

///|
fn validate_encryption_fields(
  fields : Map[String, Json],
  label : String,
  allow_inline_track_base_key : Bool,
  require_scheme_fields : Bool,
  errors : Array[String],
) -> Unit {
  // Security guardrail: plaintext Catalogs/Deltas MUST NOT leak raw `trackBaseKey` key material.
  if fields.contains("trackBaseKey") && !allow_inline_track_base_key {
    errors.push(
      "track `\{label}` MUST NOT include plaintext `trackBaseKey` in an unencrypted Catalog",
    )
  }
  match fields.get("encryptionScheme") {
    Some(String("sframe")) =>
      match fields.get("cipherSuite") {
        Some(String(s)) if valid_sframe_cipher_suite(s) => ()
        Some(String(s)) =>
          errors.push(
            "track `\{label}` has unsupported SFrame cipherSuite `\{s}`",
          )
        None if !require_scheme_fields => ()
        _ =>
          errors.push(
            "track `\{label}` requires RFC 9605/10079 cipherSuite for SFrame encryption",
          )
      }
    Some(String("moq-secure-objects")) => {
      match fields.get("cipherSuite") {
        Some(String(s)) if valid_secure_objects_cipher_suite(s) => ()
        Some(String(s)) =>
          errors.push(
            "track `\{label}` has unsupported moq-secure-objects cipherSuite `\{s}`",
          )
        None if !require_scheme_fields => ()
        _ =>
          errors.push(
            "track `\{label}` requires a valid lowercase cipherSuite for moq-secure-objects",
          )
      }
      match fields.get("keyId") {
        Some(String(k)) if !k.trim().is_empty() => ()
        Some(_) =>
          errors.push("track `\{label}` has empty or non-string `keyId`")
        None =>
          if require_scheme_fields {
            errors.push("track `\{label}` has empty or non-string `keyId`")
          }
      }
    }
    _ =>
      // Even in partial Update/Clone patches without encryptionScheme, reject empty/bogus cipherSuite or keyId.
      if !require_scheme_fields {
        if fields.get("cipherSuite") is Some(String(cs)) &&
          !valid_sframe_cipher_suite(cs) &&
          !valid_secure_objects_cipher_suite(cs) {
          errors.push("track `\{label}` has unsupported cipherSuite `\{cs}`")
        }
        if fields.get("keyId") is Some(kv) {
          match kv {
            String(k) if !k.trim().is_empty() => ()
            _ => errors.push("track `\{label}` has empty or non-string `keyId`")
          }
        }
      }
  }
}

///|
fn track_validation_errors(
  track : MsfTrack,
  allow_inline_track_base_key~ : Bool = false,
) -> Array[String] {
  let errors : Array[String] = []
  let fields = track.fields
  let name = track.name()
  if name.is_empty() {
    errors.push("track has an empty name")
  }
  validate_encryption_fields(
    fields, name, allow_inline_track_base_key, true, errors,
  )
  match fields.get("packaging") {
    Some(String("loc")) =>
      match fields.get("role") {
        Some(String("video"))
        | Some(String("audio"))
        | Some(String("audiodescription"))
        | Some(String("signlanguage")) =>
          if !non_empty_string_field(fields, "codec") {
            errors.push(
              "LOC media track `\{name}` requires a non-empty `codec`",
            )
          }
        _ => ()
      }
    Some(String("eventtimeline")) =>
      if !non_empty_string_field(fields, "eventType") {
        errors.push(
          "eventtimeline track `\{name}` requires a non-empty `eventType`",
        )
      }
    Some(String("mediatimeline")) =>
      match fields.get("depends") {
        Some(Array(deps)) if !deps.is_empty() => ()
        _ =>
          errors.push(
            "mediatimeline track `\{name}` requires a non-empty `depends` array",
          )
      }
    _ => ()
  }
  if fields.get("template") is Some(tpl_json) {
    let tpl_res : Result[MediaTimeline, MsfError] = Ok(
      decode_media_timeline(tpl_json.stringify()),
    ) catch {
      e => Err(e)
    }
    if !(tpl_res is Ok(Template(_))) {
      errors.push(
        "track `\{name}` has invalid 6-tuple media timeline `template`",
      )
    }
  }
  for key in ["width", "height", "samplerate"] {
    match fields.get(key) {
      Some(Number(n, ..)) if is_positive_whole_number(n) => ()
      Some(_) =>
        errors.push("track `\{name}` has non-positive integer `\{key}`")
      None => ()
    }
  }
  errors
}

///|
fn check_unique_tracks(tracks : Array[MsfTrack]) -> Array[String] {
  let errors : Array[String] = []
  for i = 0; i < tracks.length(); i = i + 1 {
    let ref_i = tracks[i].track_ref()
    for j = i + 1; j < tracks.length(); j = j + 1 {
      if ref_i == tracks[j].track_ref() {
        errors.push("duplicate track identity `\{ref_i.name}`")
        break
      }
    }
  }
  errors
}

///|
fn check_alt_group_encryption(tracks : Array[MsfTrack]) -> Array[String] {
  let errors : Array[String] = []
  let modes : Map[String, String] = Map([])
  for track in tracks {
    match track.fields.get("altGroup") {
      Some(Number(group, ..)) =>
        if !is_whole_number(group) {
          errors.push("track `\{track.name()}` has non-integer `altGroup`")
        } else {
          let gid = group.to_int64()
          let ns_scope = track.track_ns().unwrap_or("")
          let scope_key = "\{ns_scope}#\{gid}"
          let mode_sig = match track.get_string("encryptionScheme") {
            Some("sframe") => {
              let cs = track.get_string("cipherSuite").unwrap_or("")
              "sframe:\{cs}"
            }
            Some("moq-secure-objects") => {
              let cs = track.get_string("cipherSuite").unwrap_or("")
              "moq-secure-objects:\{cs}"
            }
            Some(other) => other
            None => "cleartext"
          }
          match modes.get(scope_key) {
            Some(prev) if prev != mode_sig =>
              errors.push(
                "altGroup \{gid} mixes incompatible encryption/cipherSuite modes (`\{prev}` vs `\{mode_sig}`)",
              )
            _ => modes[scope_key] = mode_sig
          }
        }
      Some(_) =>
        errors.push("track `\{track.name()}` has non-numeric `altGroup`")
      None => ()
    }
  }
  errors
}

///|
/// Validate an independent MSF Catalog and return all actionable violations.
/// Set `allow_inline_track_base_key=true` ONLY when validating an end-to-end encrypted Catalog.
pub fn validate_catalog(
  cat : MsfCatalog,
  allow_inline_track_base_key~ : Bool = false,
) -> Result[Unit, Array[String]] {
  let errors : Array[String] = []
  match cat.root.get("version") {
    Some(String(v)) if v == msf_version => ()
    _ => errors.push("catalog version must be `draft-02`")
  }
  for err in check_unique_tracks(cat.tracks) {
    errors.push(err)
  }
  for track in cat.tracks {
    for err in track_validation_errors(track, allow_inline_track_base_key~) {
      errors.push(err)
    }
  }
  for err in check_alt_group_encryption(cat.tracks) {
    errors.push(err)
  }
  if errors.is_empty() {
    Ok(())
  } else {
    Err(errors)
  }
}

///|
/// Validate a delta update before applying it to an MSF Catalog.
pub fn validate_delta(
  delta : MsfDelta,
  allow_inline_track_base_key~ : Bool = false,
) -> Result[Unit, Array[String]] {
  let errors : Array[String] = []
  if delta.ops.is_empty() {
    errors.push("deltaUpdate must contain at least one operation")
  }
  for op in delta.ops {
    match op {
      Add(tracks) =>
        for track in tracks {
          for
            err in track_validation_errors(track, allow_inline_track_base_key~) {
            errors.push(err)
          }
        }
      Remove(refs) =>
        for tr_ref in refs {
          if tr_ref.name.is_empty() {
            errors.push("remove operation contains an empty track name")
          }
        }
      Clone(entries) =>
        for entry in entries {
          if !non_empty_string_field(entry, "parentName") {
            errors.push("clone operation requires non-empty `parentName`")
          }
          if !non_empty_string_field(entry, "name") {
            errors.push("clone operation requires non-empty `name`")
          }
          validate_encryption_fields(
            entry,
            "clone",
            allow_inline_track_base_key,
            entry.contains("encryptionScheme"),
            errors,
          )
        }
      Update(entries) =>
        for entry in entries {
          if !non_empty_string_field(entry, "parentName") {
            errors.push("update operation requires non-empty `parentName`")
          }
          validate_encryption_fields(
            entry,
            "update",
            allow_inline_track_base_key,
            entry.contains("encryptionScheme"),
            errors,
          )
        }
    }
  }
  if errors.is_empty() {
    Ok(())
  } else {
    Err(errors)
  }
}
