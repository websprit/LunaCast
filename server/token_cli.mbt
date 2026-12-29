///|
/// Built-in JWT Token Minting Subcommand (`lunacast token` — `server/token_cli.mbt`):
/// - Mints standards-compliant HS256 or EdDSA (Ed25519) room/namespace JWTs directly from the
///   single `lunacast` binary without requiring Node/Python/OpenSSL scripts
/// - Enforces the repository-wide secret hygiene redline: signing keys are read ONLY from
///   environment variables (`LUNACAST_AUTH_JWT_SECRET`, `LUNACAST_AUTH_JWT_SECRET_HEX`,
///   `LUNACAST_AUTH_ED25519_SEED_HEX`) or `--secret-file=<path>`, NEVER from plaintext CLI flags!

///|
pub fn token_cli_usage_text() -> String {
  "Usage: lunacast token --sub=<uid> (--room=<room_id> | --root=<prefix>) [OPTIONS]\n\n" +
  "Options:\n" +
  "  --sub=<uid>                   Participant / subject identifier (required)\n" +
  "  --room=<room_id>              Room ID (sets root='room/<room_id>', pub=['<uid>'], sub=[''])\n" +
  "  --root=<prefix>               Custom namespace root prefix (overrides --room)\n" +
  "  --pub=<p1,p2,...>             Override relative publish prefixes\n" +
  "  --sub-prefixes=<p1,p2,...>    Override relative subscribe prefixes\n" +
  "  --can-publish=true|false      Grant publish permission in --room mode (default: true)\n" +
  "  --can-subscribe=true|false    Grant subscribe permission in --room mode (default: true)\n" +
  "  --sources=<camera,mic,screen> Restrict allowed publish sources (default: unrestricted)\n" +
  "  --max-bitrate-bps=<bps>       Per-subscriber/publisher rate cap in bps (0 = uncapped)\n" +
  "  --issuer=<id>                 Expected JWT issuer (default: lunacast)\n" +
  "  --audience=<id>               JWT audience (default: lunacast-moq)\n" +
  "  --require-e2ee=true|false     Allow only SFrame-labelled media publications\n" +
  "  --ttl-sec=<seconds>           Token validity lifetime in seconds (default: 3600, max: 43200)\n" +
  "  --gen=<generation>            Monotonic revocation generation >= 1 (default: 1)\n" +
  "  --jti=<id>                    Optional unique token ID\n" +
  "  --hidden=true|false           Hidden observer flag (cannot publish; omitted from roster)\n" +
  "  --recorder=true|false         Active compliance recorder flag\n" +
  "  --admin=true|false            Room administrator flag (permits e2ee-ctrl epoch publish)\n" +
  "  --alg=HS256|EdDSA             Signing algorithm (default: HS256)\n" +
  "  --secret-file=<path>          Read HS256 secret (>=32B) or EdDSA 32B hex seed from file\n" +
  "  --print-ed25519-pub           Print 64-char hex Ed25519 public key derived from seed and exit\n" +
  "  --json                        Emit JSON envelope (with derived Ed25519 public key hex if EdDSA)\n" +
  "  -h, --help                    Print this help message\n\n" +
  "Environment secrets (plaintext CLI secret flags are strictly forbidden):\n" +
  "  LUNACAST_AUTH_JWT_SECRET          Raw UTF-8 HS256 secret (>= 32 bytes)\n" +
  "  LUNACAST_AUTH_JWT_SECRET_HEX      Hex-encoded HS256 secret (>= 32 bytes)\n" +
  "  LUNACAST_AUTH_ED25519_SEED_HEX    64-char hex Ed25519 private seed (32 bytes)"
}

///|
fn parse_u64_decimal(s : StringView) -> UInt64? {
  if s.is_empty() {
    return None
  }
  let mut acc = 0UL
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return None
    }
    let d = (c - 48).to_uint64()
    if acc > (0xFFFF_FFFF_FFFF_FFFFUL - d) / 10UL {
      return None
    }
    acc = acc * 10UL + d
  }
  Some(acc)
}

///|
fn split_csv_nonempty(s : StringView) -> Array[String] {
  let out : Array[String] = []
  let cur = StringBuilder(capacity=16)
  for ch in s {
    if ch == ',' {
      let item = trim_ascii_whitespace(cur.to_string()).to_owned()
      cur.reset()
      if !item.is_empty() {
        out.push(item)
      }
    } else {
      cur.write_char(ch)
    }
  }
  let tail = trim_ascii_whitespace(cur.to_string()).to_owned()
  if !tail.is_empty() {
    out.push(tail)
  }
  out
}

///|
/// Pure Sans-I/O token minting helper for CLI flags + pre-resolved secret bytes (`hs256_secret`
/// for `HS256` or 32-byte `ed25519_seed` for `EdDSA`). Returns `(compact_jwt, metadata_json)`.
pub fn mint_room_jwt_from_args(
  args : ArrayView[String],
  now_sec~ : Int64,
  hs256_secret~ : Bytes = b"",
  ed25519_seed~ : Bytes = b"",
) -> Result[(String, Json, Bool), String] {
  let mut subject = ""
  let mut issuer = "lunacast"
  let mut audience = "lunacast-moq"
  let mut require_e2ee = false
  let mut room_id = ""
  let mut custom_root = ""
  let mut has_custom_pub = false
  let mut custom_pub : Array[String] = []
  let mut has_custom_sub = false
  let mut custom_sub : Array[String] = []
  let mut can_publish = true
  let mut can_publish_explicit = false
  let mut can_subscribe = true
  let mut sources : Array[String] = []
  let mut max_bitrate_bps = 0L
  let mut ttl_sec = 3_600L
  let mut generation = 1L
  let mut jti = ""
  let mut hidden = false
  let mut recorder = false
  let mut is_admin = false
  let mut alg = "HS256"
  let mut json_out = false

  for arg in args {
    if arg == "--json" {
      json_out = true
      continue
    }
    if !arg.has_prefix("--") {
      return Err("unrecognized positional argument: \{arg}")
    }
    let mut eq_idx = -1
    let mut k = 0
    for ch in arg {
      if ch == '=' {
        eq_idx = k
        break
      }
      k += 1
    }
    if eq_idx <= 2 {
      return Err("expected --flag=value syntax, got: \{arg}")
    }
    let key = arg[2:eq_idx].to_owned()
    let val = arg[eq_idx + 1:]
    if key == "secret" ||
      key == "jwt-secret" ||
      key == "auth-jwt-secret" ||
      key == "ed25519-seed" {
      return Err(
        "plaintext secret CLI flag '--\{key}' is forbidden; use LUNACAST_AUTH_JWT_SECRET or --secret-file",
      )
    }
    match key {
      "sub" | "uid" => subject = val.to_owned()
      "issuer" => issuer = val.to_owned()
      "audience" => audience = val.to_owned()
      "require-e2ee" =>
        match val.to_owned() {
          "true" | "1" => require_e2ee = true
          "false" | "0" => require_e2ee = false
          _ => return Err("--require-e2ee must be true or false")
        }
      "room" => room_id = val.to_owned()
      "root" => custom_root = val.to_owned()
      "pub" => {
        has_custom_pub = true
        custom_pub = split_csv_nonempty(val)
      }
      "sub-prefixes" => {
        has_custom_sub = true
        custom_sub = split_csv_nonempty(val)
      }
      "can-publish" => {
        can_publish = val == "true" || val == "1"
        can_publish_explicit = true
      }
      "can-subscribe" => can_subscribe = val == "true" || val == "1"
      "sources" => sources = split_csv_nonempty(val)
      "max-bitrate-bps" =>
        match parse_u64_decimal(val) {
          Some(v) if v <= 9_007_199_254_740_991UL =>
            max_bitrate_bps = v.reinterpret_as_int64()
          _ => return Err("invalid --max-bitrate-bps=\{val}")
        }
      "ttl-sec" =>
        match parse_u64_decimal(val) {
          Some(v) if v >= 1UL &&
            v <= max_jwt_lifetime_sec.reinterpret_as_uint64() =>
            ttl_sec = v.reinterpret_as_int64()
          _ => return Err("--ttl-sec must be in 1..43200")
        }
      "gen" =>
        match parse_u64_decimal(val) {
          Some(v) if v >= 1UL && v <= 9_007_199_254_740_990UL =>
            generation = v.reinterpret_as_int64()
          _ => return Err("--gen must be in 1..9007199254740990")
        }
      "jti" => jti = val.to_owned()
      "hidden" => hidden = val == "true" || val == "1"
      "recorder" => recorder = val == "true" || val == "1"
      "admin" | "is-admin" => is_admin = val == "true" || val == "1"
      "alg" =>
        if val == "HS256" || val == "hs256" {
          alg = "HS256"
        } else if val == "EdDSA" || val == "eddsa" || val == "Ed25519" {
          alg = "EdDSA"
        } else {
          return Err("unsupported --alg=\{val} (expected HS256|EdDSA)")
        }
      "secret-file" => ()
      _ => return Err("unknown token flag: --\{key}")
    }
  }

  if issuer.is_empty() || audience.is_empty() {
    return Err("JWT issuer and audience are required")
  }
  if subject.is_empty() {
    return Err("--sub=<uid> is required")
  }
  if subject == "*" ||
    subject == "." ||
    subject == ".." ||
    subject.has_prefix(".") {
    return Err("--sub must not be '*', '.', '..', or start with '.'")
  }
  for ch in subject {
    if ch == '/' || ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
      return Err("--sub must not contain '/' or whitespace")
    }
  }
  if room_id.is_empty() && custom_root.is_empty() {
    return Err("either --room=<room_id> or --root=<prefix> is required")
  }
  if room_id == "*" ||
    room_id == "." ||
    room_id == ".." ||
    room_id.has_prefix(".") {
    return Err("--room must not be '*', '.', '..', or start with '.'")
  }
  for ch in room_id {
    if ch == '/' || ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
      return Err("--room must not contain '/' or whitespace")
    }
  }
  if hidden && can_publish && !has_custom_pub {
    can_publish = false
  }
  // In custom `--root` mode, default to read-only unless `--pub` or `--can-publish=true` is explicit.
  if !custom_root.is_empty() && !has_custom_pub && !can_publish_explicit {
    can_publish = false
  }
  let root = if !custom_root.is_empty() {
    custom_root
  } else {
    "room/\{room_id}"
  }
  let pub_prefixes = if has_custom_pub {
    custom_pub
  } else if can_publish {
    if !room_id.is_empty() && custom_root.is_empty() {
      [subject]
    } else {
      [""]
    }
  } else {
    []
  }
  let sub_prefixes = if has_custom_sub {
    custom_sub
  } else if can_subscribe {
    [""]
  } else {
    []
  }
  let exp_sec = now_sec + ttl_sec
  let claims = build_jwt_claims(
    issuer~,
    audience~,
    require_e2ee~,
    subject~,
    jti~,
    root~,
    pub_prefixes~,
    sub_prefixes~,
    generation~,
    max_bitrate_bps~,
    hidden~,
    recorder~,
    is_admin~,
    can_publish_sources=sources,
    exp_sec~,
    nbf_sec=now_sec,
  )
  let (token_str, pub_hex) = if alg == "HS256" {
    let signed = sign_hs256_jwt(claims, hs256_secret[:]) catch {
      _ =>
        return Err(
          "HS256 signing requires LUNACAST_AUTH_JWT_SECRET (>= 32 bytes) or --secret-file",
        )
    }
    (signed, "")
  } else {
    if ed25519_seed.length() != 32 {
      return Err(
        "EdDSA signing requires 32-byte seed via LUNACAST_AUTH_ED25519_SEED_HEX or --secret-file",
      )
    }
    let pk = ed25519_public_key_from_seed(ed25519_seed[:])
    (sign_ed25519_jwt(claims, ed25519_seed[:]), encode_hex_bytes(pk[:]))
  }
  let meta : Map[String, Json] = Map([
    ("token", Json::string(token_str)),
    ("alg", Json::string(alg)),
    ("sub", Json::string(subject)),
    ("root", Json::string(root)),
    ("exp", Json::number(exp_sec.to_double())),
    ("gen", Json::number(generation.to_double())),
  ])
  if !pub_hex.is_empty() {
    meta["ed25519_public_key_hex"] = Json::string(pub_hex)
  }
  Ok((token_str, Json::object(meta), json_out))
}

///|
/// Execute the `lunacast token [OPTIONS]` CLI subcommand, reading signing key material from
/// environment variables or `--secret-file`.
pub async fn run_token_subcommand(
  args : ArrayView[String],
) -> Result[String, String] {
  token_from_env(args, @env.get_env_var)
}

///|
async fn token_from_env(
  args : ArrayView[String],
  read_env : (String) -> String?,
) -> Result[String, String] {
  for a in args {
    if a == "-h" || a == "--help" {
      return Ok(token_cli_usage_text())
    }
  }
  let mut secret_file = ""
  let mut want_eddsa = false
  let mut print_ed_pub = false
  for a in args {
    if a.has_prefix("--secret-file=") {
      secret_file = a[14:].to_owned()
    } else if a == "--alg=EdDSA" || a == "--alg=eddsa" || a == "--alg=Ed25519" {
      want_eddsa = true
    } else if a == "--print-ed25519-pub" {
      print_ed_pub = true
      want_eddsa = true
    }
  }
  let mut hs_secret = b""
  let mut ed_seed = b""
  if read_env("LUNACAST_AUTH_JWT_SECRET") is Some(s) && !s.is_empty() {
    hs_secret = @cluster.string_to_utf8_bytes(s)
  }
  if read_env("LUNACAST_AUTH_JWT_SECRET_HEX") is Some(hx) && !hx.is_empty() {
    match decode_hex_bytes(hx[:]) {
      Some(b) => hs_secret = b
      None => return Err("LUNACAST_AUTH_JWT_SECRET_HEX is not valid hex")
    }
  }
  for
    env_name in [
      "LUNACAST_AUTH_ED25519_SEED_HEX", "LUNACAST_AUTH_JWT_ED25519_SEED", "LUNACAST_AUTH_JWT_ED25519_SEED_HEX",
    ] {
    if read_env(env_name) is Some(ehx) && !ehx.is_empty() {
      match decode_hex_bytes(ehx[:]) {
        Some(b) if b.length() == 32 => ed_seed = b
        _ => return Err("\{env_name} must be 64 hex chars (32 bytes)")
      }
    }
  }
  if !secret_file.is_empty() {
    match read_trimmed_secret_file(secret_file) {
      Ok(txt) =>
        if want_eddsa {
          match decode_hex_bytes(txt[:]) {
            Some(b) if b.length() == 32 => ed_seed = b
            _ =>
              return Err(
                "EdDSA --secret-file must contain 64 hex chars (32-byte seed)",
              )
          }
        } else {
          hs_secret = @cluster.string_to_utf8_bytes(txt)
        }
      Err(msg) => return Err(msg)
    }
  }
  if print_ed_pub {
    if ed_seed.length() != 32 {
      return Err(
        "--print-ed25519-pub requires 32-byte seed via LUNACAST_AUTH_ED25519_SEED_HEX or --secret-file",
      )
    }
    let pk = ed25519_public_key_from_seed(ed_seed[:])
    return Ok(encode_hex_bytes(pk[:]))
  }
  let now_sec = @async.now() / 1000L
  match
    mint_room_jwt_from_args(
      args,
      now_sec~,
      hs256_secret=hs_secret,
      ed25519_seed=ed_seed,
    ) {
    Ok((tok, meta_json, as_json)) =>
      if as_json {
        Ok(meta_json.stringify())
      } else {
        Ok(tok)
      }
    Err(msg) => Err(msg)
  }
}
