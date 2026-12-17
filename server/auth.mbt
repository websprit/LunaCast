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
/// Bound a ticket's entire acceptance window, including future-dated tickets,
/// well below the 24-hour cluster revocation lease.
let max_jwt_lifetime_sec : Int64 = 43_200L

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
  is_admin : Bool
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
/// System-reserved namespaces (`lunacast/...` and leading `.` segments) that external MOQT peers
/// MUST NEVER publish or hijack (even in open unauthenticated development mode).
pub fn is_system_reserved_namespace(ns : @wire.TrackNamespace) -> Bool {
  if ns.parts.is_empty() {
    return false
  }
  let first = ns.parts[0]
  first == b"lunacast" || (!first.is_empty() && first.unsafe_get(0) == b'.')
}

///|
fn infer_track_source_role(track_name : Bytes) -> String? {
  let name_str = @cluster.decode_utf8_strict(track_name[:]) catch {
    _ => return None
  }
  Some(@sfu.classify_track_source_role(name_str))
}

///|
fn source_role_allowed(allowed_list : Array[String], role : String) -> Bool {
  if allowed_list.is_empty() {
    return true
  }
  for item in allowed_list {
    let a = item.to_lower()
    if a == "*" ||
      a == role ||
      (a == "video" && role == "camera") ||
      (a == "audio" && role == "microphone") {
      return true
    }
  }
  false
}

///|
/// Convert a `/` separated path prefix into exact UTF-8 namespace segments (stripping leading /
/// trailing slashes and ignoring empty segments). An empty string `""` maps to `[]`.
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
/// Build a canonical claims JSON map for signing HS256 / Ed25519 MOQT prefix JWTs.
pub fn build_jwt_claims(
  issuer~ : String = "lunacast",
  audience~ : String = "lunacast-moq",
  require_e2ee~ : Bool = false,
  subject~ : String = "",
  jti~ : String = "",
  root~ : String = "",
  pub_prefixes~ : Array[String] = [],
  sub_prefixes~ : Array[String] = [],
  generation~ : Int64 = 0L,
  max_bitrate_bps~ : Int64 = 0L,
  hidden~ : Bool = false,
  recorder~ : Bool = false,
  is_admin~ : Bool = false,
  can_publish_sources~ : Array[String] = [],
  exp_sec? : Int64,
  nbf_sec? : Int64,
) -> Map[String, Json] {
  let m : Map[String, Json] = Map([])
  m["iss"] = Json::string(issuer)
  m["aud"] = Json::string(audience)
  if require_e2ee {
    m["require_e2ee"] = Json::boolean(true)
  }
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
  if is_admin {
    m["admin"] = Json::boolean(true)
  }
  if !can_publish_sources.is_empty() {
    m["can_pub_sources"] = Json::array(
      can_publish_sources.map(s => Json::string(s)),
    )
  }
  if exp_sec is Some(e) {
    m["exp"] = Json::number(e.to_double())
    // A caller supplying only expiry grants at most the last twelve hours.
    m["nbf"] = Json::number((e - max_jwt_lifetime_sec).max(0L).to_double())
  }
  if nbf_sec is Some(n) {
    m["nbf"] = Json::number(n.to_double())
  }
  m
}

///|
/// Sign a compact HS256 JWT using `secret`.
pub fn sign_hs256_jwt(
  claims : Map[String, Json],
  secret : BytesView,
) -> String raise {
  if secret.length() < 32 {
    raise Failure::Failure("HS256 requires at least 32 bytes")
  }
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
    Some(Number(n, ..)) if n >= 0.0 &&
      n <= 9007199254740991.0 &&
      n.to_int64().to_double() == n => Some(n.to_int64())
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
  priv issuer : String
  priv audience : String
  priv hs256_secret : Bytes
  priv ed25519_pub : Bytes
  priv required_root : String
  priv required_root_segs : Array[Bytes]
  priv leeway_sec : Int64
  priv revoked_jti : Map[String, Bool]
  priv min_gen_by_subject : Map[String, Int64]
  priv mut policy_unavailable : Bool
}

///|
pub fn AuthVerifier::new(
  issuer~ : String = "lunacast",
  audience~ : String = "lunacast-moq",
  hs256_secret~ : Bytes = b"",
  ed25519_pub~ : Bytes = b"",
  required_root~ : String = "",
  leeway_sec~ : Int64 = 30L,
) -> AuthVerifier {
  {
    issuer,
    audience,
    hs256_secret,
    ed25519_pub,
    required_root,
    required_root_segs: split_prefix_segments(required_root),
    policy_unavailable: false,
    leeway_sec,
    revoked_jti: Map([]),
    min_gen_by_subject: Map([]),
  }
}

///|
/// Construct an `AuthVerifier` from a JWK JSON document (`oct` -> HS256 or `OKP Ed25519` -> EdDSA).
pub fn AuthVerifier::from_jwk(
  jwk_json : StringView,
  issuer~ : String = "lunacast",
  audience~ : String = "lunacast-moq",
  required_root~ : String = "",
  leeway_sec~ : Int64 = 30L,
) -> Result[AuthVerifier, String] {
  let key = @jwk.Jwk::parse(jwk_json) catch {
    _ => return Err("invalid JWK JSON")
  }
  match key.material() {
    @jwk.Oct(key=sec) if sec.length() >= 32 =>
      Ok(
        AuthVerifier::new(
          hs256_secret=sec,
          required_root~,
          leeway_sec~,
          issuer~,
          audience~,
        ),
      )
    @jwk.Okp(curve~, x~, ..) if curve == "Ed25519" && x.length() == 32 =>
      Ok(
        AuthVerifier::new(
          ed25519_pub=x,
          required_root~,
          leeway_sec~,
          issuer~,
          audience~,
        ),
      )
    _ => Err("unsupported JWK material (expected oct >= 32B or OKP Ed25519)")
  }
}

///|
/// Returns `false` when no cryptographic key is configured (open development mode).
pub fn AuthVerifier::is_enabled(self : AuthVerifier) -> Bool {
  // Malformed key material must fail verification, never enable OpenMode.
  !self.hs256_secret.is_empty() || !self.ed25519_pub.is_empty()
}

///|
/// Immediately revoke a specific token ID (`jti`).
pub fn AuthVerifier::revoke_jti(self : AuthVerifier, jti : String) -> Unit {
  if !jti.is_empty() {
    self.revoked_jti[jti] = true
  }
}

///|
pub fn AuthVerifier::next_revocation_gen(
  self : AuthVerifier,
  subject : String,
) -> Int64 {
  let cur = self.min_gen_by_subject.get(subject).unwrap_or(1L)
  if cur < 1L {
    2L
  } else {
    cur + 1L
  }
}

///|
/// Build a canonical room-scoped revocation key `"room/<room_id>/<subject>"` so kicking `uid`
/// in one room never revokes or disconnects a same-named `uid` in another room.
fn encode_room_revocation_key(room_id : String, subject : String) -> String {
  if !room_id.is_empty() &&
    !subject.is_empty() &&
    !room_id.contains("/") &&
    !subject.contains("/") {
    "room/\{room_id}/\{subject}"
  } else {
    subject
  }
}

///|
/// Parse a canonical room-scoped revocation key `"room/<room_id>/<subject>"`.
/// Returns `None` for legacy/global bare `subject` revocation keys.
fn parse_room_revocation_key(key : String) -> (String, String)? {
  if !key.has_prefix("room/") {
    return None
  }
  let segs = split_prefix_segments(key)
  if segs.length() != 3 || segs[0] != b"room" {
    return None
  }
  let rid = @cluster.decode_utf8_strict(segs[1][:]) catch { _ => return None }
  let uid = @cluster.decode_utf8_strict(segs[2][:]) catch { _ => return None }
  if rid.is_empty() || uid.is_empty() {
    None
  } else {
    Some((rid, uid))
  }
}

///|
fn extract_room_id_from_root(root : String) -> String? {
  let segs = split_prefix_segments(root)
  if segs.length() >= 2 && segs[0] == b"room" {
    let rid = @cluster.decode_utf8_strict(segs[1][:]) catch { _ => return None }
    if !rid.is_empty() && !rid.contains("/") {
      return Some(rid)
    }
  } else if segs.length() >= 4 &&
    segs[0] == b"lunacast" &&
    segs[1] == b"v1" &&
    segs[2] == b"room" {
    let rid = @cluster.decode_utf8_strict(segs[3][:]) catch { _ => return None }
    if !rid.is_empty() && !rid.contains("/") {
      return Some(rid)
    }
  }
  None
}

///|
/// True when `root` is a broad cross-room ancestor prefix (`""`, `"room"`,
/// `"lunacast"`, `"lunacast/v1"`, or `"lunacast/v1/room"`) that can authorize
/// tracks across multiple rooms rather than a single room or unrelated namespace.
fn is_broad_room_root(root : String) -> Bool {
  let segs = split_prefix_segments(root)
  match segs.length() {
    0 => true
    1 => segs[0] == b"room" || segs[0] == b"lunacast"
    2 => segs[0] == b"lunacast" && segs[1] == b"v1"
    3 => segs[0] == b"lunacast" && segs[1] == b"v1" && segs[2] == b"room"
    _ => false
  }
}

///|
fn extract_room_id_from_ns(target_ns : @wire.TrackNamespace) -> String? {
  if target_ns.parts.length() >= 2 && target_ns.parts[0] == b"room" {
    let rid = @cluster.decode_utf8_strict(target_ns.parts[1][:]) catch {
      _ => return None
    }
    if !rid.is_empty() {
      return Some(rid)
    }
  } else if target_ns.parts.length() >= 4 &&
    target_ns.parts[0] == b"lunacast" &&
    target_ns.parts[1] == b"v1" &&
    target_ns.parts[2] == b"room" {
    let rid = @cluster.decode_utf8_strict(target_ns.parts[3][:]) catch {
      _ => return None
    }
    if !rid.is_empty() {
      return Some(rid)
    }
  }
  None
}

///|
/// Check whether `(subject, generation)` is revoked globally or inside `room_id`.
fn AuthVerifier::is_subject_revoked(
  self : AuthVerifier,
  subject : String,
  generation : Int64,
  room_id~ : String = "",
) -> Bool {
  if subject.is_empty() {
    return false
  }
  if self.min_gen_by_subject.get(subject) is Some(min_g) && generation < min_g {
    return true
  }
  if !room_id.is_empty() {
    let rkey = encode_room_revocation_key(room_id, subject)
    if rkey != subject &&
      self.min_gen_by_subject.get(rkey) is Some(rmin_g) &&
      generation < rmin_g {
      return true
    }
  }
  false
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
/// Snapshot active `(subject, min_generation)` revocations for L2 sibling restart resync.
pub fn AuthVerifier::export_subject_revocations(
  self : AuthVerifier,
) -> Array[(String, Int64)] {
  let out : Array[(String, Int64)] = []
  for sub, gen in self.min_gen_by_subject {
    if gen > 0L {
      out.push((sub, gen))
    }
  }
  out
}

///|
fn AuthVerifier::verify_single_jwt(
  self : AuthVerifier,
  raw_token : BytesView,
  now_sec : Int64,
  action : AuthAction,
  track_name : Bytes,
) -> AuthDecision {
  let tok_str = @cluster.decode_utf8_strict(raw_token) catch {
    _ => return MalformedToken("auth token is not valid UTF-8")
  }
  let hdr = @jwt.header(tok_str[:]) catch {
    _ => return MalformedToken("malformed JWT header")
  }
  let alg_name = json_str_field(hdr, "alg")
  if now_sec <= 0L {
    return MalformedToken("invalid verification clock")
  }
  let clock = @jwt.At(now_sec)
  let claims_map : Map[String, Json] = if alg_name == "HS256" &&
    self.hs256_secret.length() >= 32 {
    let sec = self.hs256_secret
    let verifier = @jwt.mac(() => {
      @hmac.Hmac::new(sec[:], () => @sha2.Hasher::new(kind=@sha2.Sha256))
    })
    @jwt.verify(
      tok_str[:],
      @jwt.HS256,
      verifier,
      issuer=self.issuer,
      audience=[self.audience],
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
      issuer=self.issuer,
      audience=[self.audience],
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

  let exp_opt = json_i64_field(claims_map, "exp")
  guard exp_opt is Some(exp) &&
    json_i64_field(claims_map, "nbf") is Some(nbf) &&
    nbf >= 0L &&
    exp > nbf &&
    exp - nbf <= max_jwt_lifetime_sec else {
    return MalformedToken("JWT requires nbf and exp within a 12-hour window")
  }
  if claims_map.contains("gen") &&
    !(json_i64_field(claims_map, "gen") is Some(1L..<=9007199254740990L)) {
    return MalformedToken("invalid JWT generation")
  }
  if claims_map.contains("rate") && json_i64_field(claims_map, "rate") is None {
    return MalformedToken("invalid JWT bitrate")
  }
  if claims_map.contains("require_e2ee") &&
    !(claims_map.get("require_e2ee") is Some(True | False)) {
    return MalformedToken("invalid JWT encryption policy")
  }
  if action is PublishTrack && json_bool_field(claims_map, "require_e2ee") {
    let name = @cluster.decode_utf8_strict(track_name[:]) catch { _ => "" }
    if !@sfu.is_sframe_track_name(name) {
      return Unauthorized("this meeting requires SFrame media tracks")
    }
  }
  let subject = json_str_field(claims_map, "uid")
  let jti = json_str_field(claims_map, "jti")
  let root = json_str_field(claims_map, "root")
  let generation = json_i64_field(claims_map, "gen").unwrap_or(0L)
  if !jti.is_empty() && self.revoked_jti.contains(jti) {
    return ExpiredToken("JWT jti revoked")
  }
  if !subject.is_empty() {
    let root_room = extract_room_id_from_root(root).unwrap_or("")
    if self.is_subject_revoked(subject, generation, room_id=root_room) {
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
    is_admin: json_bool_field(claims_map, "admin") ||
    json_bool_field(claims_map, "is_admin"),
    can_publish_sources: json_str_list_field(claims_map, "can_pub_sources"),
    exp_sec: exp_opt,
  })
}

///|
fn claims_grant_namespace(
  claims : AuthClaims,
  action : AuthAction,
  target_ns : @wire.TrackNamespace,
  track_name : Bytes,
) -> Result[Unit, String] {
  if action is (PublishTrack | PublishNamespace) {
    if target_ns.parts.is_empty() || is_system_reserved_namespace(target_ns) {
      return Err(
        "system reserved or empty namespace cannot be published externally",
      )
    }
    if claims.hidden {
      return Err("hidden participant cannot publish media tracks")
    }
    if action is PublishTrack && !track_name.is_empty() {
      match infer_track_source_role(track_name) {
        Some(role) =>
          if !source_role_allowed(claims.can_publish_sources, role) {
            return Err("track source denied by can_publish_sources capability")
          }
        None =>
          if !claims.can_publish_sources.is_empty() {
            return Err("invalid UTF-8 track name denied by can_publish_sources")
          }
      }
    }
    // In standard `room/<room_id>/<uid>` namespaces, prevent cross-participant impersonation
    // when the JWT carries a concrete participant subject (and is not a recorder/system agent).
    if action is PublishTrack && !track_name.is_empty() {
      let tn_low = (@cluster.decode_utf8_strict(track_name[:]) catch {
        _ => ""
      }).to_lower()
      if tn_low == "e2ee-ctrl" && !claims.is_admin {
        return Err("publishing e2ee-ctrl track requires admin JWT claim")
      }
    }
    if target_ns.parts.length() >= 3 &&
      target_ns.parts[0] == b"room" &&
      !claims.subject.is_empty() &&
      !claims.recorder &&
      claims.root.has_prefix("room/") {
      let expected_uid = @cluster.string_to_utf8_bytes(claims.subject)
      if target_ns.parts[2] != expected_uid {
        return Err("cannot publish under another participant's namespace")
      }
    }
  }
  let prefixes = match action {
    PublishTrack | PublishNamespace => claims.pub_prefixes
    SubscribeTrack | FetchTrack | SubscribeNamespace | TrackStatus =>
      claims.sub_prefixes
  }
  if prefixes.is_empty() {
    return Err("namespace not permitted by token grant")
  }
  let root_segs = split_prefix_segments(claims.root)
  // Allow read-only access strictly to the synthesized room MSF catalog
  // `lunacast/v1/room/<id>` / `"catalog"` whenever subscribe grants cover `room/<id>`.
  let equiv_room_ns : Array[Bytes]? = if action
    is (SubscribeTrack | FetchTrack | TrackStatus) &&
    target_ns.parts.length() == 4 &&
    target_ns.parts[0] == b"lunacast" &&
    target_ns.parts[1] == b"v1" &&
    target_ns.parts[2] == b"room" &&
    track_name == b"catalog" {
    Some([b"room", target_ns.parts[3]])
  } else {
    None
  }
  for rel in prefixes {
    if rel == "*" {
      if segments_has_prefix(root_segs, target_ns.parts) {
        return Ok(())
      }
      if equiv_room_ns is Some(rns) && segments_has_prefix(root_segs, rns) {
        return Ok(())
      }
      continue
    }
    let rel_segs = split_prefix_segments(rel)
    // Prevent accidental `root=""` + `rel="/"` or `rel=""` collapsing into a global wildcard!
    // Global root access requires explicit `"*"` when `root` is empty.
    if root_segs.is_empty() && rel_segs.is_empty() {
      continue
    }
    let grant_segs = root_segs.copy()
    for seg in rel_segs {
      grant_segs.push(seg)
    }
    if segments_has_prefix(grant_segs, target_ns.parts) {
      return Ok(())
    }
    if equiv_room_ns is Some(rns) && segments_has_prefix(grant_segs, rns) {
      return Ok(())
    }
  }
  Err("namespace not permitted by token grant")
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
  track_name~ : Bytes = b"",
) -> AuthDecision {
  if self.policy_unavailable {
    return Unauthorized("meeting authorization temporarily unavailable")
  }
  if action is (PublishTrack | PublishNamespace) &&
    (target_ns.parts.is_empty() || is_system_reserved_namespace(target_ns)) {
    return Unauthorized(
      "system reserved or empty namespace cannot be published externally",
    )
  }
  if !self.is_enabled() {
    return OpenMode
  }
  let max_tokens_checked = 8
  let mut saw_any = false
  let mut saw_expired = false
  let mut saw_malformed = false
  let mut saw_valid_but_denied = false
  let mut last_err = "missing authorization token"
  let check_list = fn(list : Array[(UInt64, Bytes)]) -> AuthClaims? {
    let mut checked = 0
    for item in list {
      if checked >= max_tokens_checked {
        break
      }
      checked += 1
      saw_any = true
      if item.0 != 0UL {
        saw_malformed = true
        last_err = "unsupported authorization token type"
        continue
      }
      match self.verify_single_jwt(item.1[:], now_sec, action, track_name) {
        Allowed(claims) => {
          if extract_room_id_from_ns(target_ns) is Some(target_room) &&
            self.is_subject_revoked(
              claims.subject,
              claims.generation,
              room_id=target_room,
            ) {
            saw_expired = true
            last_err = "JWT room subject generation revoked"
            continue
          }
          match claims_grant_namespace(claims, action, target_ns, track_name) {
            Ok(_) => return Some(claims)
            Err(deny_msg) => {
              saw_valid_but_denied = true
              last_err = deny_msg
            }
          }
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
  if !request_tokens.is_empty() {
    if check_list(request_tokens) is Some(c) {
      return Allowed(c)
    }
    // Explicit request-level token failed (expired/revoked/malformed/unauthorized):
    // do not silently fall back to session-level tokens!
  } else if check_list(session_tokens) is Some(c) {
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
  track_name~ : Bytes = b"",
) -> Bool {
  if action is (PublishTrack | PublishNamespace) &&
    (target_ns.parts.is_empty() || is_system_reserved_namespace(target_ns)) {
    ignore(
      self.moqt.respond_error(
        stream_id,
        @wire.req_err_unauthorized,
        reason=b"system reserved or empty namespace cannot be published externally",
      ),
    )
    return false
  }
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
    track_name~,
  )
  match dec {
    OpenMode => true
    Allowed(claims) => {
      if !self.admission.admit(self.peer_id, target_ns, self.moqt, stream_id) {
        return false
      }
      guard bind_request_grant(self.moqt, self.stream_grants, stream_id, claims) else {
        return false
      }
      if claims.max_bitrate_bps > 0L &&
        (
          self.max_bitrate_bps <= 0L ||
          claims.max_bitrate_bps < self.max_bitrate_bps
        ) {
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
