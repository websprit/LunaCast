///|
/// Deterministic MSF `draft-02` conformance, validator & 500-step randomized delta state-machine
/// equivalence test suite (runs identically on both Native and Wasm-GC targets).

///|
fn msf_splitmix64(state : Ref[UInt64]) -> UInt64 {
  state.val = state.val + 0x9E37_79B9_7F4A_7C15UL
  let mut z = state.val
  z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL
  z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL
  z ^ (z >> 31)
}

///|
test "msf_validator_rules_and_security_invariants" {
  // 1. Mixed cleartext + SFrame inside the same altGroup MUST be rejected.
  let clear = @msf.MsfTrack::video(
    "v-clear",
    codec="avc1.420028",
    bitrate=800_000L,
    framerate=30.0,
    width=1280L,
    height=720L,
    alt_group=1L,
  )
  let sframe = @msf.MsfTrack::video(
    "v-sframe",
    codec="avc1.420028",
    bitrate=1_500_000L,
    framerate=30.0,
    width=1920L,
    height=1080L,
    alt_group=1L,
    encryption_scheme="sframe",
    cipher_suite="AES_128_GCM_SHA256_128",
  )
  let mixed_cat = try! @msf.MsfCatalog::new([clear, sframe])
  assert_true(@msf.validate_catalog(mixed_cat) is Err(_))
  // Wire decoding MUST reject the mixed catalog as well.
  let mixed_json = @msf.encode_catalog(mixed_cat)
  assert_true(
    (Some(@msf.decode_catalog(mixed_json)) catch { _ => None }) is None,
  )
  let alice_clear = @msf.MsfTrack::video(
    "v1",
    track_ns="room/r1/alice",
    codec="avc1.420028",
    bitrate=800_000L,
    framerate=30.0,
    alt_group=1L,
  )
  let bob_sframe = @msf.MsfTrack::video(
    "v1-sf",
    track_ns="room/r1/bob",
    codec="avc1.420028",
    bitrate=800_000L,
    framerate=30.0,
    alt_group=1L,
    encryption_scheme="sframe",
    cipher_suite="AES_128_GCM_SHA256_128",
  )
  assert_true(
    @msf.validate_catalog(try! @msf.MsfCatalog::new([alice_clear, bob_sframe]))
    is Ok(_),
  )
  let bob_sframe_256 = @msf.MsfTrack::video(
    "v2-sf",
    track_ns="room/r1/bob",
    codec="avc1.420028",
    bitrate=1_500_000L,
    framerate=30.0,
    alt_group=1L,
    encryption_scheme="sframe",
    cipher_suite="AES_256_GCM_SHA512_128",
  )
  assert_true(
    @msf.validate_catalog(
      try! @msf.MsfCatalog::new([bob_sframe, bob_sframe_256]),
    )
    is Err(_),
  )

  // 2. All 8 official RFC 9605 + RFC 10079 SFrame cipher suites MUST pass; unknown names fail.
  let valid_suites = [
    "AES_128_CTR_HMAC_SHA256_80", "AES_128_CTR_HMAC_SHA256_64", "AES_128_CTR_HMAC_SHA256_32",
    "AES_128_GCM_SHA256_128", "AES_256_GCM_SHA512_128", "AES_256_CTR_HMAC_SHA512_80",
    "AES_256_CTR_HMAC_SHA512_64", "AES_256_CTR_HMAC_SHA512_32",
  ]
  for suite_name in valid_suites {
    let tr = @msf.MsfTrack::video(
      "v-ok",
      codec="avc1.420028",
      bitrate=1_000_000L,
      framerate=30.0,
      width=1280L,
      height=720L,
      encryption_scheme="sframe",
      cipher_suite=suite_name,
    )
    let cat = try! @msf.MsfCatalog::new([tr])
    assert_true(@msf.validate_catalog(cat) is Ok(_))
  }
  let bad_suite = @msf.MsfTrack::video(
    "v-bad-suite",
    codec="avc1.420028",
    bitrate=1_000_000L,
    framerate=30.0,
    encryption_scheme="sframe",
    cipher_suite="CHACHA20_UNKNOWN_999",
  )
  let bad_suite_cat = try! @msf.MsfCatalog::new([bad_suite])
  assert_true(@msf.validate_catalog(bad_suite_cat) is Err(_))

  // 3. Non-positive width/height/samplerate and empty LOC codec MUST be rejected.
  let zero_w_fields : Map[String, Json] = Map([
    ("name", Json::string("bad-dim")),
    ("packaging", Json::string("loc")),
    ("isLive", Json::boolean(true)),
    ("role", Json::string("video")),
    ("codec", Json::string("avc1.420028")),
    ("bitrate", Json::number(500_000.0)),
    ("framerate", Json::number(24.0)),
    ("width", Json::number(0.0)),
  ])
  let zero_w = try! @msf.MsfTrack::from_fields(zero_w_fields)
  let zero_w_cat = try! @msf.MsfCatalog::new([zero_w])
  assert_true(@msf.validate_catalog(zero_w_cat) is Err(_))

  let empty_codec_fields : Map[String, Json] = Map([
    ("name", Json::string("empty-codec")),
    ("packaging", Json::string("loc")),
    ("isLive", Json::boolean(true)),
    ("role", Json::string("audio")),
    ("codec", Json::string("   ")),
    ("bitrate", Json::number(48_000.0)),
    ("samplerate", Json::number(48_000.0)),
    ("channelConfig", Json::string("1")),
  ])
  let empty_codec = try! @msf.MsfTrack::from_fields(empty_codec_fields)
  let empty_codec_cat = try! @msf.MsfCatalog::new([empty_codec])
  assert_true(@msf.validate_catalog(empty_codec_cat) is Err(_))

  // 4. Delta validation: empty ops, empty remove name, missing clone/update parentName/name.
  assert_true(@msf.validate_delta({ generated_at_ms: 1L, ops: [], }) is Err(_))
  assert_true(
    @msf.validate_delta({
      generated_at_ms: 2L,
      ops: [@msf.DeltaOp::Remove([{ track_ns: None, name: "", }])],
    })
    is Err(_),
  )
  assert_true(
    @msf.validate_delta({
      generated_at_ms: 3L,
      ops: [@msf.DeltaOp::Clone([Map([("name", Json::string("c1"))])])],
    })
    is Err(_),
  )
  assert_true(
    @msf.validate_delta({
      generated_at_ms: 4L,
      ops: [@msf.DeltaOp::Clone([Map([("parentName", Json::string("p1"))])])],
    })
    is Err(_),
  )
  assert_true(
    @msf.validate_delta({
      generated_at_ms: 5L,
      ops: [@msf.DeltaOp::Update([Map([("bitrate", Json::number(1000.0))])])],
    })
    is Err(_),
  )
}

///|
test "msf_delta_state_machine_500_step_equivalence" {
  let rng = Ref(0x1029_3847_56AB_CDEFUL)
  let ref_tracks : Map[String, @msf.MsfTrack] = Map([])
  let track_names : Array[String] = []
  let mut next_id = 1
  let mut live_cat = try! @msf.MsfCatalog::new([], generated_at_ms=1000L)

  for step = 0; step < 500; step = step + 1 {
    let ts = 1000L + (step + 1).to_int64() * 50L
    let choice = (msf_splitmix64(rng) % 4UL).to_int()
    let delta : @msf.MsfDelta = if track_names.is_empty() ||
      (choice == 0 && track_names.length() < 24) {
      // ADD a fresh video or audio track (encrypted on altGroup=2, cleartext on altGroup=1)
      let name = "tr-\{next_id}"
      next_id += 1
      let is_audio = (msf_splitmix64(rng) & 1UL) == 1UL
      let encrypted = (msf_splitmix64(rng) & 2UL) != 0UL
      let tr = if is_audio {
        if encrypted {
          @msf.MsfTrack::audio(
            name,
            track_ns="room/fuzz/u\{next_id % 5}",
            codec="opus",
            bitrate=48_000L,
            samplerate=48_000L,
            channel_config="1",
            encryption_scheme="sframe",
            cipher_suite="AES_128_GCM_SHA256_128",
          )
        } else {
          @msf.MsfTrack::audio(
            name,
            track_ns="room/fuzz/u\{next_id % 5}",
            codec="opus",
            bitrate=48_000L,
            samplerate=48_000L,
            channel_config="1",
          )
        }
      } else if encrypted {
        @msf.MsfTrack::video(
          name,
          track_ns="room/fuzz/u\{next_id % 5}",
          codec="avc1.420028",
          bitrate=500_000L +
            (msf_splitmix64(rng) % 1_500_000UL).reinterpret_as_int64(),
          framerate=30.0,
          width=1280L,
          height=720L,
          alt_group=2L,
          encryption_scheme="sframe",
          cipher_suite="AES_256_GCM_SHA512_128",
        )
      } else {
        @msf.MsfTrack::video(
          name,
          track_ns="room/fuzz/u\{next_id % 5}",
          codec="avc1.420028",
          bitrate=500_000L +
            (msf_splitmix64(rng) % 1_500_000UL).reinterpret_as_int64(),
          framerate=30.0,
          width=1280L,
          height=720L,
          alt_group=1L,
        )
      }
      ref_tracks[name] = tr
      track_names.push(name)
      { generated_at_ms: ts, ops: [@msf.DeltaOp::Add([tr])], }
    } else if choice == 1 {
      // REMOVE an existing track
      let idx = (msf_splitmix64(rng) % track_names.length().to_uint64()).to_int()
      let name = track_names.remove(idx)
      let old_tr = ref_tracks.get(name).unwrap()
      ref_tracks.remove(name)
      {
        generated_at_ms: ts,
        ops: [@msf.DeltaOp::Remove([old_tr.track_ref()])],
      }
    } else if choice == 2 && track_names.length() < 24 {
      // CLONE an existing track with a new bitrate and fresh name
      let idx = (msf_splitmix64(rng) % track_names.length().to_uint64()).to_int()
      let parent_name = track_names[idx]
      let parent = ref_tracks.get(parent_name).unwrap()
      let child_name = "tr-\{next_id}"
      next_id += 1
      let new_br = 200_000L +
        (msf_splitmix64(rng) % 2_000_000UL).reinterpret_as_int64()
      let clone_patch : Map[String, Json] = Map([
        ("parentName", Json::string(parent_name)),
        ("name", Json::string(child_name)),
        ("bitrate", Json::number(new_br.to_double())),
      ])
      if parent.track_ns() is Some(pns) {
        clone_patch["parentNamespace"] = Json::string(pns)
      }
      let ref_fields = parent.fields()
      ref_fields["name"] = Json::string(child_name)
      ref_fields["bitrate"] = Json::number(new_br.to_double())
      let expected_child = try! @msf.MsfTrack::from_fields(ref_fields)
      ref_tracks[child_name] = expected_child
      track_names.push(child_name)
      { generated_at_ms: ts, ops: [@msf.DeltaOp::Clone([clone_patch])], }
    } else {
      // UPDATE bitrate of an existing track
      let idx = (msf_splitmix64(rng) % track_names.length().to_uint64()).to_int()
      let target_name = track_names[idx]
      let prev = ref_tracks.get(target_name).unwrap()
      let new_br = 128_000L +
        (msf_splitmix64(rng) % 3_000_000UL).reinterpret_as_int64()
      let upd_patch : Map[String, Json] = Map([
        ("parentName", Json::string(target_name)),
        ("bitrate", Json::number(new_br.to_double())),
      ])
      if prev.track_ns() is Some(pns) {
        upd_patch["parentNamespace"] = Json::string(pns)
      }
      let ref_fields = prev.fields()
      ref_fields["bitrate"] = Json::number(new_br.to_double())
      ref_tracks[target_name] = try! @msf.MsfTrack::from_fields(ref_fields)
      { generated_at_ms: ts, ops: [@msf.DeltaOp::Update([upd_patch])], }
    }

    // Roundtrip the delta over JSON wire format before applying it!
    let wire_delta = @msf.encode_delta(delta)
    let decoded_delta = match (try! @msf.decode_catalog(wire_delta)) {
      @msf.Delta(d) => d
      @msf.Independent(_) => fail("expected delta document")
    }
    live_cat = try! @msf.apply_delta(live_cat, decoded_delta)
    assert_true(@msf.validate_catalog(live_cat) is Ok(_))

    // Every 25 steps and on the final step, verify full wire snapshot roundtrip & reference equality.
    if step % 25 == 24 || step == 499 {
      let snap_json = @msf.encode_catalog(live_cat)
      let decoded_snap = match (try! @msf.decode_catalog(snap_json)) {
        @msf.Independent(c) => c
        @msf.Delta(_) => fail("expected independent catalog")
      }
      assert_eq(decoded_snap.tracks().length(), ref_tracks.length())
      for tr in decoded_snap.tracks() {
        assert_eq(ref_tracks.get(tr.name()), Some(tr))
      }
    }
  }
}

///|
test "msf_validator_moq_secure_objects_and_trackBaseKey_guardrail" {
  // 1. Valid moq-secure-objects track without inline trackBaseKey passes default validation.
  let ok_tr = try! @msf.MsfTrack::from_fields(
    Map([
      ("name", Json::string("v-hd")),
      ("packaging", Json::string("loc")),
      ("isLive", Json::boolean(true)),
      ("role", Json::string("video")),
      ("codec", Json::string("avc1.42e01e")),
      ("bitrate", Json::number(1500000.0)),
      ("framerate", Json::number(30.0)),
      ("altGroup", Json::number(1.0)),
      ("encryptionScheme", Json::string("moq-secure-objects")),
      ("cipherSuite", Json::string("aes-128-gcm-sha256")),
      ("keyId", Json::string("kid-epoch-1")),
    ]),
  )
  let ok_cat = try! @msf.MsfCatalog::new([ok_tr])
  assert_true(@msf.validate_catalog(ok_cat) is Ok(_))

  // 2. Uppercase SFrame cipherSuite MUST be rejected on moq-secure-objects.
  let bad_case = try! @msf.MsfTrack::from_fields(
    Map([
      ("name", Json::string("v-bad-suite")),
      ("packaging", Json::string("loc")),
      ("isLive", Json::boolean(true)),
      ("role", Json::string("video")),
      ("codec", Json::string("avc1.42e01e")),
      ("bitrate", Json::number(1500000.0)),
      ("framerate", Json::number(30.0)),
      ("encryptionScheme", Json::string("moq-secure-objects")),
      ("cipherSuite", Json::string("AES_128_GCM_SHA256_128")),
    ]),
  )
  assert_true(
    @msf.validate_catalog(try! @msf.MsfCatalog::new([bad_case])) is Err(_),
  )

  // 3. Plaintext Catalog with `trackBaseKey` MUST fail by default (fail-closed key leak prevention),
  //    and ONLY pass when `allow_inline_track_base_key=true` (encrypted Catalog).
  let inline_key_tr = try! @msf.MsfTrack::from_fields(
    Map([
      ("name", Json::string("v-inline-key")),
      ("packaging", Json::string("loc")),
      ("isLive", Json::boolean(true)),
      ("role", Json::string("video")),
      ("codec", Json::string("avc1.42e01e")),
      ("bitrate", Json::number(1500000.0)),
      ("framerate", Json::number(30.0)),
      ("encryptionScheme", Json::string("moq-secure-objects")),
      ("cipherSuite", Json::string("aes-256-gcm-sha512")),
      ("keyId", Json::string("k1")),
      ("trackBaseKey", Json::string("WlpZWlpZWlpZWlpZWlpZWg==")),
    ]),
  )
  let key_cat = try! @msf.MsfCatalog::new([inline_key_tr])
  assert_true(@msf.validate_catalog(key_cat) is Err(_))
  assert_true(
    @msf.validate_catalog(key_cat, allow_inline_track_base_key=true) is Ok(_),
  )

  // 4. Mixing `sframe` and `moq-secure-objects` inside the same (namespace, altGroup) MUST fail.
  let sframe_tr = try! @msf.MsfTrack::from_fields(
    Map([
      ("name", Json::string("v-ld")),
      ("packaging", Json::string("loc")),
      ("isLive", Json::boolean(true)),
      ("role", Json::string("video")),
      ("codec", Json::string("avc1.42e01e")),
      ("bitrate", Json::number(500000.0)),
      ("framerate", Json::number(30.0)),
      ("altGroup", Json::number(1.0)),
      ("encryptionScheme", Json::string("sframe")),
      ("cipherSuite", Json::string("AES_128_GCM_SHA256_128")),
    ]),
  )
  assert_true(
    @msf.validate_catalog(try! @msf.MsfCatalog::new([ok_tr, sframe_tr]))
    is Err(_),
  )

  // 5. Delta Clone / Update smuggling `trackBaseKey` in plaintext mode MUST also be rejected!
  let smug_upd : @msf.MsfDelta = {
    generated_at_ms: 10L,
    ops: [
      @msf.DeltaOp::Update([
        Map([
          ("parentName", Json::string("v-hd")),
          ("trackBaseKey", Json::string("WlpZWlpZWlpZWlpZWlpZWg==")),
        ]),
      ]),
    ],
  }
  assert_true(@msf.validate_delta(smug_upd) is Err(_))
  assert_true(
    @msf.validate_delta(smug_upd, allow_inline_track_base_key=true) is Ok(_),
  )

  // 6. eventtimeline without role still requires `eventType`; mediatimeline requires non-empty `depends`.
  let bad_ev_res : Result[@msf.MsfTrack, @msf.MsfError] = Ok(
    @msf.MsfTrack::from_fields(
      Map([
        ("name", Json::string("telemetry")),
        ("packaging", Json::string("eventtimeline")),
        ("isLive", Json::boolean(true)),
      ]),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(bad_ev_res is Err(_))
  let bad_mtl = try! @msf.MsfTrack::from_fields(
    Map([
      ("name", Json::string("mtl")),
      ("packaging", Json::string("mediatimeline")),
      ("isLive", Json::boolean(true)),
    ]),
  )
  assert_true(
    @msf.validate_catalog(try! @msf.MsfCatalog::new([bad_mtl])) is Err(_),
  )
}
