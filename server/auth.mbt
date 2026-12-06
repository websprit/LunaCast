///|
/// Segment-Wise Prefix Read/Write JWT Authenticator for MOQT `draft-23` & SFU Rooms:
/// - Inspired by `moq-auth` (`root`, `pub`, `sub` prefix grants) + LiveKit room capability claims
/// - Powered by `moonbitstack/mooncred/jwt` & `mooncrypt` (supports both HS256 and EdDSA/Ed25519)
/// - Performs strict **segment-wise** namespace matching (never raw string `has_prefix`, blocking
///   `"room/a"` -> `"room/admin"` prefix-confusion attacks)
/// - Supports Scoped Keys (`required_root`), per-subject revocation generations (`gen` / `jti`),
///   and per-connection bitrate limits (`rate`) wired into `PeerPacer` / SFU allocators

///|
#derive(Eq, Debug)
pub(all) enum AuthAction {
  PublishTrack
  PublishNamespace
  SubscribeTrack
  FetchTrack
  SubscribeNamespace
  TrackStatus
}

///|
/// Verified claims extracted from a MOQT Authorization Token JWT.
#derive(Eq, Debug)
pub(all) struct AuthClaims {
  subject : String
  jti : String
  root : String
  pub_prefixes : Array[String]
  sub_prefixes : Array[String]
  generation : Int64
  max_bitrate_bps : Int64
  hidden : Bool
  recorder : Bool
  can_publish_sources : Array[String]
  exp_sec : Int64?
}

///|
#derive(Eq, Debug)
pub(all) enum AuthDecision {
  Allowed(AuthClaims)
  OpenMode
  Unauthorized(String)
  MalformedToken(String)
  ExpiredToken(String)
}

///|
/// Convert a `/` separated path prefix into exact UTF-8 namespace segments (stripping leading /
/// trailing slashes and ignoring empty segments). An empty string `""` maps to `[]` (wildcard root).
pub fn split_prefix_segments(path : String) -> Array[Bytes] {
  let out : Array[Bytes] = []
  let len = path.length()
  let mut start = 0
  for i = 0; i <= len; i = i + 1 {
    let is_sep = i == len || path.code_unit_at(i).to_int() == 47
    if is_sep {
      if i > start {
        out.push(@cluster.string_to_utf8_bytes(path[start:i].to_owned()))
      }
      start = i + 1
    }
  }
  out
}

///|
/// Strict segment-wise prefix test: `prefix` matches `target` iff `prefix.length() <= target.length()`
/// and every segment matches byte-for-byte.
pub fn segments_has_prefix(
  prefix : Array[Bytes],
  target : Array[Bytes],
) -> Bool {
  if prefix.length() > target.length() {
    return false
  }
  for i = 0; i < prefix.length(); i = i + 1 {
    if prefix[i] != target[i] {
      return false
    }
  }
  true
}

///|
fn combine_prefix_segments(root : String, rel : String) -> Array[Bytes] {
  let base = split_prefix_segments(root)
  for seg in split_prefix_segments(rel) {
    base.push(seg)
  }
  base
}

///|
/// Build a canonical claims JSON map for signing HS256 / Ed25519 MOQT prefix JWTs.
pub fn build_jwt_claims(
  subject~ : String = "",
  jti~ : String = "",
  root~ : String = "",
  pub_prefixes~ : Array[String] = [],
  sub_prefixes~ : Array[String] = [],
  generation~ : Int64 = 0L,
  max_bitrate_bps~ : Int64 = 0L,
  hidden~ : Bool = false,
  recorder~ : Bool = false,
  can_publish_sources~ : Array[String] = [],
  exp_sec? : Int64,
  nbf_sec? : Int64,
) -> Map[String, Json] {
  let m : Map[String, Json] = Map([])
  if !subject.is_empty() {
    m["uid"] = Json::string(subject)
  }
  if !jti.is_empty() {
    m["jti"] = Json::string(jti)
  }
  if !root.is_empty() {
    m["root"] = Json::string(root)
  }
  if !pub_prefixes.is_empty() {
    m["pub"] = Json::array(pub_prefixes.map(s => Json::string(s)))
  }
  if !sub_prefixes.is_empty() {
    m["sub"] = Json::array(sub_prefixes.map(s => Json::string(s)))
  }
  if generation > 0L {
    m["gen"] = Json::number(generation.to_double())
  }
  if max_bitrate_bps > 0L {
    m["rate"] = Json::number(max_bitrate_bps.to_double())
  }
  if hidden {
    m["hidden"] = Json::boolean(true)
  }
  if recorder {
    m["recorder"] = Json::boolean(true)
  }
  if !can_publish_sources.is_empty() {
    m["can_pub_sources"] = Json::array(
      can_publish_sources.map(s => Json::string(s)),
    )
  }
  if exp_sec is Some(e) {
    m["exp"] = Json::number(e.to_double())
  }
  if nbf_sec is Some(n) {
    m["nbf"] = Json::number(n.to_double())
  }
  m
}

///|
/// Sign a compact HS256 JWT using `secret`.
pub fn sign_hs256_jwt(claims : Map[String, Json], secret : BytesView) -> String {
  let sec = secret.to_owned()
  let signer = @jwt.mac(() => {
    @hmac.Hmac::new(sec[:], () => @sha2.Hasher::new(kind=@sha2.Sha256))
  })
  @jwt.sign(claims, @jwt.HS256, signer)
}

///|
/// Sign a compact EdDSA (Ed25519) JWT using a 32-byte Ed25519 seed.
pub fn sign_ed25519_jwt(
  claims : Map[String, Json],
  ed25519_seed : BytesView,
) -> String {
  let sk = @ed25519.PrivateKey::of_secret(ed25519_seed)
  @jwt.sign(claims, @jwt.EdDSA, sk)
}

///|
/// Derive the 32-byte Ed25519 public key corresponding to `ed25519_seed`.
pub fn ed25519_public_key_from_seed(ed25519_seed : BytesView) -> Bytes {
  @ed25519.PrivateKey::of_secret(ed25519_seed).public().bytes()
}

///|
fn json_str_field(m : Map[String, Json], key : String) -> String {
  match m.get(key) {
    Some(String(s)) => s
    _ => ""
  }
}

///|
fn json_i64_field(m : Map[String, Json], key : String) -> Int64? {
  match m.get(key) {
    Some(Number(n, ..)) => Some(n.to_int64())
    _ => None
  }
}

///|
fn json_bool_field(m : Map[String, Json], key : String) -> Bool {
  match m.get(key) {
    Some(True) => true
    _ => false
  }
}

///|
fn json_str_list_field(m : Map[String, Json], key : String) -> Array[String] {
  let out : Array[String] = []
  match m.get(key) {
    Some(String(s)) => out.push(s)
    Some(Array(arr)) =>
      for item in arr {
        if item is String(s) {
          out.push(s)
        }
      }
    _ => ()
  }
  out
}

///|
/// Stateful MOQT Authorization Token verifier supporting HS256, EdDSA (Ed25519 / JWK),
/// Scoped Key root confinement, and instant subject/JTI revocation generations.
pub struct AuthVerifier {
  priv hs256_secret : Bytes
  priv ed25519_pub : Bytes
  priv required_root : String
  priv required_root_segs : Array[Bytes]
  priv leeway_sec : Int64
  priv revoked_jti : Map[String, Bool]
  priv min_gen_by_subject : Map[String, Int64]
}

///|
pub fn AuthVerifier::new(
  hs256_secret~ : Bytes = b"",
  ed25519_pub~ : Bytes = b"",
  required_root~ : String = "",
  leeway_sec~ : Int64 = 30L,
) -> AuthVerifier {
  {
    hs256_secret,
    ed25519_pub,
    required_root,
    required_root_segs: split_prefix_segments(required_root),
    leeway_sec,
    revoked_jti: Map([]),
    min_gen_by_subject: Map([]),
  }
}

///|
/// Construct an `AuthVerifier` from a JWK JSON document (`oct` -> HS256 or `OKP Ed25519` -> EdDSA).
pub fn AuthVerifier::from_jwk(
  jwk_json : StringView,
  required_root~ : String = "",
  leeway_sec~ : Int64 = 30L,
) -> Result[AuthVerifier, String] {
  let key = @jwk.Jwk::parse(jwk_json) catch {
    _ => return Err("invalid JWK JSON")
  }
  match key.material() {
    @jwk.Oct(key=sec) if sec.length() >= 16 =>
      Ok(AuthVerifier::new(hs256_secret=sec, required_root~, leeway_sec~))
    @jwk.Okp(curve~, x~, ..) if curve == "Ed25519" && x.length() == 32 =>
      Ok(AuthVerifier::new(ed25519_pub=x, required_root~, leeway_sec~))
    _ => Err("unsupported JWK material (expected oct >= 16B or OKP Ed25519)")
  }
}

///|
/// Returns `false` when no cryptographic key is configured (open development mode).
pub fn AuthVerifier::is_enabled(self : AuthVerifier) -> Bool {
  !self.hs256_secret.is_empty() || self.ed25519_pub.length() == 32
}

///|
/// Immediately revoke a specific token ID (`jti`).
pub fn AuthVerifier::revoke_jti(self : AuthVerifier, jti : String) -> Unit {
  if !jti.is_empty() {
    self.revoked_jti[jti] = true
  }
}

///|
/// Immediately revoke all tokens for `subject` whose `gen < min_generation` (e.g. on Room Kick).
pub fn AuthVerifier::revoke_subject_below(
  self : AuthVerifier,
  subject : String,
  min_generation : Int64,
) -> Unit {
  if subject.is_empty() {
    return
  }
  let cur = self.min_gen_by_subject.get(subject).unwrap_or(0L)
  if min_generation > cur {
    self.min_gen_by_subject[subject] = min_generation
  }
}

///|
fn AuthVerifier::verify_single_jwt(
  self : AuthVerifier,
  raw_token : BytesView,
  now_sec : Int64,
) -> AuthDecision {
  let tok_str = @cluster.decode_utf8_strict(raw_token) catch {
    _ => return MalformedToken("auth token is not valid UTF-8")
  }
  let hdr = @jwt.header(tok_str[:]) catch {
    _ => return MalformedToken("malformed JWT header")
  }
  let alg_name = json_str_field(hdr, "alg")
  let clock = if now_sec > 0L { @jwt.At(now_sec) } else { @jwt.Ignored }
  let claims_map : Map[String, Json] = if alg_name == "HS256" &&
    !self.hs256_secret.is_empty() {
    let sec = self.hs256_secret
    let verifier = @jwt.mac(() => {
      @hmac.Hmac::new(sec[:], () => @sha2.Hasher::new(kind=@sha2.Sha256))
    })
    @jwt.verify(
      tok_str[:],
      @jwt.HS256,
      verifier,
      now=clock,
      leeway=self.leeway_sec,
      expiry=true,
    ) catch {
      @jwt.Expired(..) => return ExpiredToken("JWT expired")
      @jwt.TooEarly(..) => return Unauthorized("JWT not yet valid")
      @jwt.Signature => return MalformedToken("invalid HS256 JWT signature")
      _ => return MalformedToken("HS256 JWT verification failed")
    }
  } else if alg_name == "EdDSA" && self.ed25519_pub.length() == 32 {
    let pk = @ed25519.PublicKey::new(self.ed25519_pub[:]) catch {
      _ => return MalformedToken("invalid server Ed25519 public key")
    }
    @jwt.verify(
      tok_str[:],
      @jwt.EdDSA,
      pk,
      now=clock,
      leeway=self.leeway_sec,
      expiry=true,
    ) catch {
      @jwt.Expired(..) => return ExpiredToken("JWT expired")
      @jwt.TooEarly(..) => return Unauthorized("JWT not yet valid")
      @jwt.Signature => return MalformedToken("invalid EdDSA JWT signature")
      _ => return MalformedToken("EdDSA JWT verification failed")
    }
  } else {
    return MalformedToken("unsupported or unconfigured JWT alg: \{alg_name}")
  }

  let subject = json_str_field(claims_map, "uid")
  let jti = json_str_field(claims_map, "jti")
  let root = json_str_field(claims_map, "root")
  let generation = json_i64_field(claims_map, "gen").unwrap_or(0L)
  if !jti.is_empty() && self.revoked_jti.contains(jti) {
    return ExpiredToken("JWT jti revoked")
  }
  if !subject.is_empty() {
    if self.min_gen_by_subject.get(subject) is Some(min_g) && generation < min_g {
      return ExpiredToken("JWT subject generation revoked")
    }
  }
  // Scoped Key confinement: if server pins `required_root`, JWT `root` MUST stay inside it!
  if !self.required_root.is_empty() {
    let jwt_root_segs = split_prefix_segments(root)
    if !segments_has_prefix(self.required_root_segs, jwt_root_segs) {
      return Unauthorized("JWT root escapes configured required_root scope")
    }
  }
  Allowed({
    subject,
    jti,
    root,
    pub_prefixes: json_str_list_field(claims_map, "pub"),
    sub_prefixes: json_str_list_field(claims_map, "sub"),
    generation,
    max_bitrate_bps: json_i64_field(claims_map, "rate").unwrap_or(0L),
    hidden: json_bool_field(claims_map, "hidden"),
    recorder: json_bool_field(claims_map, "recorder"),
    can_publish_sources: json_str_list_field(claims_map, "can_pub_sources"),
    exp_sec: json_i64_field(claims_map, "exp"),
  })
}

///|
fn claims_grant_namespace(
  claims : AuthClaims,
  action : AuthAction,
  target_ns : @wire.TrackNamespace,
) -> Bool {
  let prefixes = match action {
    PublishTrack | PublishNamespace => claims.pub_prefixes
    SubscribeTrack | FetchTrack | SubscribeNamespace | TrackStatus =>
      claims.sub_prefixes
  }
  if prefixes.is_empty() {
    return false
  }
  for rel in prefixes {
    let grant_segs = combine_prefix_segments(claims.root, rel)
    if segments_has_prefix(grant_segs, target_ns.parts) {
      return true
    }
  }
  false
}

///|
/// Authorize `action` on `target_ns` using request-level tokens first, falling back to
/// session-level `SETUP` tokens. Multiple tokens act as a union of valid grants (§8.2).
pub fn AuthVerifier::authorize(
  self : AuthVerifier,
  action : AuthAction,
  target_ns : @wire.TrackNamespace,
  request_tokens : Array[(UInt64, Bytes)],
  session_tokens : Array[(UInt64, Bytes)],
  now_sec~ : Int64 = 0L,
) -> AuthDecision {
  if !self.is_enabled() {
    return OpenMode
  }
  let mut saw_any = false
  let mut saw_expired = false
  let mut saw_malformed = false
  let mut saw_valid_but_denied = false
  let mut last_err = "missing authorization token"
  let check_list = fn(list : Array[(UInt64, Bytes)]) -> AuthClaims? {
    for item in list {
      saw_any = true
      match self.verify_single_jwt(item.1[:], now_sec) {
        Allowed(claims) =>
          if claims_grant_namespace(claims, action, target_ns) {
            return Some(claims)
          } else {
            saw_valid_but_denied = true
            last_err = "namespace not permitted by token grant"
          }
        ExpiredToken(msg) => {
          saw_expired = true
          last_err = msg
        }
        MalformedToken(msg) => {
          saw_malformed = true
          last_err = msg
        }
        Unauthorized(msg) => {
          saw_valid_but_denied = true
          last_err = msg
        }
        OpenMode => ()
      }
    }
    None
  }
  if check_list(request_tokens) is Some(c) {
    return Allowed(c)
  }
  if check_list(session_tokens) is Some(c) {
    return Allowed(c)
  }
  if !saw_any {
    Unauthorized("missing authorization token")
  } else if saw_valid_but_denied {
    Unauthorized(last_err)
  } else if saw_expired {
    ExpiredToken(last_err)
  } else if saw_malformed {
    MalformedToken(last_err)
  } else {
    Unauthorized(last_err)
  }
}

///|
/// Map an `AuthDecision` failure onto its exact `draft-23` §16.2 Request Error code.
pub fn auth_decision_error(dec : AuthDecision) -> (UInt64, Bytes)? {
  match dec {
    Allowed(_) | OpenMode => None
    Unauthorized(msg) =>
      Some((@wire.req_err_unauthorized, @cluster.string_to_utf8_bytes(msg)))
    MalformedToken(msg) =>
      Some(
        (@wire.req_err_malformed_auth_token, @cluster.string_to_utf8_bytes(msg)),
      )
    ExpiredToken(msg) =>
      Some(
        (@wire.req_err_expired_auth_token, @cluster.string_to_utf8_bytes(msg)),
      )
  }
}

///|
/// Enforce MOQT Authorization Token verification for one incoming client request stream.
/// Skipped for internal mTLS mesh connections (`self.is_mesh == true`) and open mode.
fn ActivePeerConn::check_request_auth(
  self : ActivePeerConn,
  stream_id : UInt64,
  action : AuthAction,
  target_ns : @wire.TrackNamespace,
) -> Bool {
  if self.is_mesh || !self.auth.is_enabled() {
    return true
  }
  let now_sec = @async.now() / 1000L
  let dec = self.auth.authorize(
    action,
    target_ns,
    self.moqt.stream_auth_tokens(stream_id),
    self.moqt.session_auth_tokens(),
    now_sec~,
  )
  match dec {
    OpenMode => true
    Allowed(claims) => {
      self.last_claims = Some(claims)
      if claims.max_bitrate_bps > 0L {
        self.max_bitrate_bps = claims.max_bitrate_bps
      }
      true
    }
    _ => {
      if auth_decision_error(dec) is Some((code, reason)) {
        ignore(self.moqt.respond_error(stream_id, code, reason~))
      }
      false
    }
  }
}
