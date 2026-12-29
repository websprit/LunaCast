///|
fn expect_msf_error(
  reason : String,
  f : () -> Unit raise MsfError,
) -> Unit raise {
  f() catch {
    MsfError(detail) => {
      assert_true(detail.contains(reason), msg=detail)
      return
    }
  }
  fail("missing expected error for \{reason}")
}

///|
test "catalog structures reject wrong JSON types and incomplete track metadata" {
  for
    (raw, reason) in [
      ("[]", "root"),
      ("{\"version\":\"draft-02\",\"tracks\":[1]}", "entries"),
      ("{\"version\":\"draft-02\",\"tracks\":{}}", "array"),
      (
        "{\"version\":\"draft-02\",\"tracks\":[],\"isComplete\":0}", "isComplete",
      ),
    ] {
    expect_msf_error(reason, () => ignore(decode_catalog(raw)))
  }
  let base : Map[String, Json] = Map([
    ("name", Json::string("v")),
    ("isLive", Json::boolean(true)),
    ("packaging", Json::string("loc")),
  ])
  let invalid : Array[(String, Json, String)] = [
    ("name", Json::boolean(true), "string"),
    ("name", Json::string(""), "empty"),
    ("framerate", Json::number(-1.0), "non-negative"),
    ("framerate", Json::boolean(false), "number"),
    ("isLive", Json::number(0.0), "boolean"),
    ("namespace", Json::boolean(true), "string"),
    ("depends", Json::array([Json::number(1.5)]), "integer"),
    ("depends", Json::array([Json::boolean(true)]), "strings"),
    ("depends", Json::boolean(false), "array"),
    ("parentName", Json::string("a"), "parent"),
    ("role", Json::string("audiodescription"), "codec"),
    ("role", Json::string("signlanguage"), "codec"),
  ]
  for (k, v, reason) in invalid {
    let m = base.copy()
    m[k] = v
    expect_msf_error(reason, () => ignore(MsfTrack::from_fields(m)))
  }
  base["targetLatency"] = Json::number(20.0)
  base["buffers"] = Json::array([])
  expect_msf_error("mutually exclusive", () => {
    ignore(MsfTrack::from_fields(base))
  })
  base.remove("buffers")
  base.remove("packaging")
  expect_msf_error("packaging", () => ignore(MsfTrack::from_fields(base)))
}

///|
test "render group dependencies can reference another namespace and initialization data survives encoding" {
  expect_msf_error("empty", () => ignore(namespace_from_string("")))
  let ns = Array::make(32, "n").join("/")
  assert_eq(namespace_from_string(ns).parts.length(), 32)
  expect_msf_error("32", () => ignore(namespace_from_string(ns + "/n")))
  let raw =
    #|{"version":"draft-02","tracks":[
    #|{"name":"video","namespace":"a","isLive":true,"packaging":"loc","renderGroup":1},
    #|{"name":"pts","namespace":"b","isLive":true,"packaging":"mediatimeline","depends":[1]}],
    #|"initDataList":[{"name":"init"}]}
  guard decode_catalog(raw) is Independent(cat) else {
    fail("expected independent catalog")
  }
  assert_eq(cat.generated_at_ms(), None)
  assert_eq(decode_catalog(encode_catalog(cat)), Independent(cat))
}

///|
test "delta operations require their own fields and cannot rename an update" {
  expect_msf_error("generatedAt", () => {
    ignore(decode_catalog("{\"deltaUpdate\":[]}"))
  })
  expect_msf_error("array", () => {
    ignore(decode_catalog("{\"generatedAt\":1,\"deltaUpdate\":0}"))
  })
  for
    (op, track, reason) in [
      ("remove", "{}", "name"),
      ("clone", "{}", "parentName"),
      ("update", "{}", "parentName"),
      ("update", "{\"parentName\":\"p\",\"name\":\"x\"}", "rename"),
      ("rename", "{}", "unknown"),
    ] {
    let text = "{\"generatedAt\":2,\"deltaUpdate\":[{\"op\":\"\{op}\",\"tracks\":[\{track}]}]}"
    expect_msf_error(reason, () => ignore(decode_catalog(text)))
  }
}

///|
test "invalid delta leaves the base catalog and its generation intact" {
  let track = MsfTrack::video("v", codec="vp9", bitrate=8000L, framerate=25.0)
  let cat = MsfCatalog::new([track], generated_at_ms=5L)
  let complete = MsfCatalog::new([track], is_complete=true)
  let parent = ("parentName", Json::string("v"))
  let clone : MsfDelta = {
    generated_at_ms: 6L,
    ops: [Clone([Map([parent, ("name", Json::string("v"))])])],
  }
  expect_msf_error("isComplete", () => ignore(apply_delta(complete, clone)))
  expect_msf_error("already declared", () => ignore(apply_delta(cat, clone)))
  let missing : MsfDelta = {
    generated_at_ms: 6L,
    ops: [Update([Map([("parentName", Json::string("absent"))])])],
  }
  expect_msf_error("unknown track", () => ignore(apply_delta(cat, missing)))
  let zero : MsfDelta = {
    generated_at_ms: 6L,
    ops: [Update([Map([parent, ("width", Json::number(0.0))])])],
  }
  expect_msf_error("width", () => ignore(apply_delta(cat, zero)))
  expect_msf_error("operation", () => {
    ignore(apply_delta(cat, { generated_at_ms: 6L, ops: [], }))
  })
  assert_eq(cat.generated_at_ms(), Some(5L))
  assert_eq(cat.tracks()[0].get_number("width"), None)
}

///|
test "aggregator replaces tracks with removed fields and drops empty publishers silently" {
  let a = CatalogAggregator::new()
  let full = MsfTrack::video(
    "v",
    codec="vp9",
    bitrate=8000L,
    framerate=25.0,
    width=640L,
  )
  let lean = MsfTrack::video("v", codec="vp9", bitrate=8000L, framerate=25.0)
  assert_true(a.upsert_publisher("p", [full], 1L) is Some(_))
  let initial = a.snapshot(1L)
  guard a.upsert_publisher("p", [lean], 2L) is Some(d) else {
    fail("missing replacement")
  }
  assert_eq(d.ops, [Remove([full.track_ref()]), Add([lean])])
  assert_eq(apply_delta(initial, d).tracks(), a.snapshot(2L).tracks())
  assert_true(a.upsert_publisher("p", [], 3L) is Some({ ops: [Remove(_)], .. }))
  assert_eq(a.remove_publisher("p", 4L), None)
  assert_eq(a.snapshot(4L).tracks().length(), 0)
}
