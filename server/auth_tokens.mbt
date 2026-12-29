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
