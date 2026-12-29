///|
test "catalog templates use the same six-element array as media timeline documents" {
  let text =
    #|{"version":"draft-02","tracks":[{"name":"v","isLive":true,"packaging":"loc","template":[0,30,[1,2],[1,0],100,30]}]}
  guard decode_catalog(text) is Independent(cat) else {
    fail("expected template catalog")
  }
  assert_eq(decode_catalog(encode_catalog(cat)), Independent(cat))
  let fields = cat.tracks()[0].fields()
  let template = fields["template"]
  let timeline = decode_media_timeline(template.stringify())
  assert_eq(
    timeline.seek_by_media_time_ms(60L),
    Some({
      media_pts_ms: 60L,
      group_id: 3UL,
      object_id: 2UL,
      wallclock_ms: 160L,
    }),
  )
  for
    invalid in [
      Json::string(template.stringify()),
      Json::array([]),
      @json.parse("[0,0,[0,1],[1,0],0,0]"),
    ] {
    fields["template"] = invalid
    expect_msf_error("template", () => ignore(MsfTrack::from_fields(fields)))
    assert_true(
      validate_delta({ generated_at_ms: 1L, ops: [Add([{ fields, }])], })
      is Err(_),
    )
  }
}

///|
test "validator accumulates malformed catalog, duplicate identity, group and role errors" {
  let empty : MsfTrack = { fields: Map([]), }
  let event : MsfTrack = {
    fields: Map([
      ("name", Json::string("event")),
      ("packaging", Json::string("eventtimeline")),
      ("eventType", Json::string("")),
    ]),
  }
  let tracks = [empty, event, event]
  let cat : MsfCatalog = { root: Map([]), tracks, }
  guard validate_catalog(cat) is Err(errors) else {
    fail("invalid catalog accepted")
  }
  assert_true(errors.contains("catalog version must be `draft-02`"))
  assert_true(errors.contains("track has an empty name"))
  assert_true(errors.contains("duplicate track identity `event`"))
  assert_eq(errors.length(), 5)
  let groups : Array[MsfTrack] = []
  for
    (name, group) in [
      ("a", Json::string("x")),
      ("b", Json::number(1.5)),
      ("c", Json::number(1.0)),
    ] {
    groups.push({
      fields: Map([
        ("name", Json::string(name)),
        ("altGroup", group),
        ("encryptionScheme", Json::string("custom")),
      ]),
    })
  }
  assert_eq(check_alt_group_encryption(groups).length(), 2)
}

///|
test "updates check supplied encryption metadata while full tracks require the complete declaration" {
  let parent = ("parentName", Json::string("camera"))
  let bad : MsfDelta = {
    generated_at_ms: 1L,
    ops: [
      Update([
        Map([
          parent,
          ("cipherSuite", Json::string("unknown")),
          ("keyId", Json::string("")),
        ]),
        Map([parent, ("encryptionScheme", Json::string("sframe"))]),
        Map([
          parent,
          ("encryptionScheme", Json::string("moq-secure-objects")),
          ("keyId", Json::string(" ")),
        ]),
      ]),
    ],
  }
  guard validate_delta(bad) is Err(errors) else {
    fail("invalid encryption metadata accepted")
  }
  assert_eq(errors.length(), 5)
  let patch : MsfDelta = {
    generated_at_ms: 2L,
    ops: [Update([Map([parent, ("keyId", Json::string("rotation-2"))])])],
  }
  assert_true(validate_delta(patch) is Ok(_))
  for scheme in ["sframe", "moq-secure-objects"] {
    let diagnostics : Array[String] = []
    validate_encryption_fields(
      Map([("encryptionScheme", Json::string(scheme))]),
      "v",
      false,
      false,
      diagnostics,
    )
    assert_eq(diagnostics.length(), 0)
  }
}
