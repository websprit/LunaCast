///|
/// Example 5.6.1 of draft-ietf-moq-msf-02.
let example_catalog : String =
  #|{
  #|  "version": "draft-02",
  #|  "generatedAt": 1746104606044,
  #|  "tracks": [
  #|    {
  #|      "name": "1080p-video",
  #|      "namespace": "conference.example.com/conference123/alice",
  #|      "packaging": "loc",
  #|      "isLive": true,
  #|      "targetLatency": 2000,
  #|      "role": "video",
  #|      "renderGroup": 1,
  #|      "codec":"av01.0.08M.10.0.110.09",
  #|      "width":1920,
  #|      "height":1080,
  #|      "framerate":30,
  #|      "bitrate":1500000
  #|    },
  #|    {
  #|      "name": "audio",
  #|      "namespace": "conference.example.com/conference123/alice",
  #|      "packaging": "loc",
  #|      "isLive": true,
  #|      "targetLatency": 2000,
  #|      "role": "audio",
  #|      "renderGroup": 1,
  #|      "codec":"opus",
  #|      "samplerate":48000,
  #|      "channelConfig":"2",
  #|      "bitrate":32000
  #|    }
  #|  ]
  #|}

///|
fn expect_invalid(raw : String) -> Bool {
  try {
    ignore(@msf.decode_catalog(raw))
    false
  } catch {
    _ => true
  }
}

///|
fn independent(raw : String) -> @msf.MsfCatalog raise {
  match @msf.decode_catalog(raw) {
    Independent(c) => c
    Delta(_) => fail("expected an independent catalog")
  }
}

///|
test "draft-02 example catalog parses, maps names to bytes and round-trips" {
  let cat = independent(example_catalog)
  assert_eq(cat.tracks().length(), 2)
  assert_eq(cat.generated_at_ms(), Some(1746104606044L))
  let v = cat.tracks()[0]
  assert_eq(v.name(), "1080p-video")
  assert_eq(v.get_number("framerate"), Some(30.0))
  let ft = v.to_wire_track({ parts: [b"ignored"], })
  assert_eq(ft.track_ns.parts, [
    b"conference.example.com", b"conference123", b"alice",
  ])
  assert_eq(ft.name, b"1080p-video")
  // Unknown fields survive; re-encoding parses to the same catalog.
  let again = independent(@msf.encode_catalog(cat))
  assert_eq(again, cat)
}

///|
test "catalog validation follows draft-02 rules" {
  // Unsupported or non-string version.
  assert_true(
    expect_invalid(
      example_catalog.replace(old="\"draft-02\"", new="\"draft-03\""),
    ),
  )
  assert_true(
    expect_invalid(example_catalog.replace(old="\"draft-02\"", new="2")),
  )
  // isLive is required on every track.
  assert_true(
    expect_invalid(example_catalog.replace_all(old="\"isLive\": true,", new="")),
  )
  // A LOC video track requires framerate.
  assert_true(
    expect_invalid(example_catalog.replace(old="\"framerate\":30,", new="")),
  )
  // Empty namespace field / trailing slash.
  assert_true(
    expect_invalid(
      example_catalog.replace(
        old="conference123/alice",
        new="conference123//alice",
      ),
    ),
  )
  assert_true(
    expect_invalid(
      example_catalog.replace(
        old="conference123/alice",
        new="conference123/alice/",
      ),
    ),
  )
  // Duplicate Full Track Name.
  assert_true(
    expect_invalid(
      example_catalog.replace(
        old="\"name\": \"audio\"",
        new="\"name\": \"1080p-video\"",
      ),
    ),
  )
  // depends must resolve.
  assert_true(
    expect_invalid(
      example_catalog.replace(
        old="\"codec\":\"opus\",",
        new="\"codec\":\"opus\",\"depends\":[\"missing\"],",
      ),
    ),
  )
  assert_false(
    expect_invalid(
      example_catalog.replace(
        old="\"codec\":\"opus\",",
        new="\"codec\":\"opus\",\"depends\":[\"1080p-video\", 1],",
      ),
    ),
  )
  // Fractional framerate is kept, not truncated.
  let c = independent(
    example_catalog.replace(old="\"framerate\":30", new="\"framerate\":29.97"),
  )
  assert_eq(c.tracks()[0].get_number("framerate"), Some(29.97))
  // Fractional bitrate is rejected (integer field).
  assert_true(
    expect_invalid(
      example_catalog.replace(old="\"bitrate\":32000", new="\"bitrate\":320.5"),
    ),
  )
  // NUL in a name is rejected.
  assert_true(
    expect_invalid(
      example_catalog.replace(old="\"audio\",", new="\"au\\u0000dio\","),
    ),
  )
}

///|
test "delta update example 5.6.4 applies add, clone and update in order" {
  let base_raw =
    #|{"version":"draft-02","generatedAt":1,"tracks":[
    #| {"name":"video-1080","namespace":"example.com/custom","packaging":"loc","isLive":true,
    #|  "role":"video","codec":"av01","bitrate":3000000,"framerate":30,"width":1920,"height":1080,"renderGroup":1}]}
  let base = independent(base_raw)
  let delta_raw =
    #|{"generatedAt": 1746104606044, "deltaUpdate": [
    #|  {"op": "update", "tracks": [{"parentName": "video-1080", "bitrate": 4000000}]},
    #|  {"op": "add", "tracks": [{"name": "slides", "packaging": "loc", "isLive": true, "role": "video",
    #|     "codec": "av01.0.08M.10.0.110.09", "width": 1920, "height": 1080, "framerate": 15,
    #|     "bitrate": 750000, "renderGroup": 1}]},
    #|  {"op": "clone", "tracks": [{"parentName": "video-1080", "parentNamespace": "example.com/custom",
    #|     "name": "video-720", "width": 1280, "height": 720, "bitrate": 600000}]}
    #|]}
  let delta = match @msf.decode_catalog(delta_raw) {
    Delta(d) => d
    Independent(_) => fail("expected a delta")
  }
  let out = @msf.apply_delta(base, delta, catalog_ns="example.com/custom")
  let names = out.tracks().map(fn(t) { t.name() })
  assert_eq(names, ["video-1080", "slides", "video-720"])
  assert_eq(out.tracks()[0].get_number("bitrate"), Some(4000000.0))
  assert_eq(out.tracks()[2].track_ns(), Some("example.com/custom"))
  assert_eq(out.tracks()[2].get_number("framerate"), Some(30.0))
  assert_eq(out.generated_at_ms(), Some(1746104606044L))
  // Illogical operations are rejected.
  let add_again = @msf.decode_catalog(
    "{\"generatedAt\":2,\"deltaUpdate\":[{\"op\":\"add\",\"tracks\":[{\"name\":\"slides\",\"packaging\":\"loc\",\"isLive\":true}]}]}",
  )
  match add_again {
    Delta(d) => {
      let failed = try {
        ignore(@msf.apply_delta(out, d))
        false
      } catch {
        _ => true
      }
      assert_true(failed)
    }
    _ => fail("expected a delta")
  }
  // Remove entries hold only name/namespace; deltas carry no other root fields.
  assert_true(
    expect_invalid(
      "{\"generatedAt\":2,\"deltaUpdate\":[{\"op\":\"remove\",\"tracks\":[{\"name\":\"slides\",\"isLive\":true}]}]}",
    ),
  )
  assert_true(
    expect_invalid(
      "{\"version\":\"draft-02\",\"generatedAt\":2,\"deltaUpdate\":[{\"op\":\"remove\",\"tracks\":[{\"name\":\"slides\"}]}]}",
    ),
  )
  assert_true(expect_invalid("{\"generatedAt\":2,\"deltaUpdate\":[]}"))
}

///|
test "room aggregator emits minimal deltas and rejects cross-publisher conflicts" {
  let room = @msf.room_catalog_track(b"r1")
  assert_eq(room.track_ns.parts, [b"lunacast", b"v1", b"room", b"r1"])
  assert_eq(room.name, b"catalog")
  let agg = @msf.CatalogAggregator::new()
  let v = @msf.MsfTrack::video(
    "cam",
    codec="avc1.64001f",
    bitrate=1_000_000L,
    framerate=29.97,
    track_ns="r1/alice",
    render_group=1L,
  )
  let a = @msf.MsfTrack::audio(
    "mic",
    codec="opus",
    bitrate=32_000L,
    samplerate=48_000L,
    channel_config="1",
    track_ns="r1/alice",
    render_group=1L,
  )
  match agg.upsert_publisher("alice", [v, a], 10L) {
    Some({ ops: [Add(ts)], .. }) => assert_eq(ts.length(), 2)
    _ => fail("expected one add operation")
  }
  assert_eq(agg.upsert_publisher("alice", [v, a], 11L), None)
  // Changed bitrate => update with only the changed field.
  let v2 = @msf.MsfTrack::video(
    "cam",
    codec="avc1.64001f",
    bitrate=2_000_000L,
    framerate=29.97,
    track_ns="r1/alice",
    render_group=1L,
  )
  match agg.upsert_publisher("alice", [v2, a], 12L) {
    Some({ ops: [Update([m])], .. }) => {
      assert_eq(m.get("bitrate"), Some(Json::number(2_000_000.0)))
      assert_eq(m.get("codec"), None)
    }
    _ => fail("expected one update")
  }
  // Another publisher may not claim the same Full Track Name.
  let conflict = try {
    ignore(agg.upsert_publisher("bob", [v2], 13L))
    false
  } catch {
    _ => true
  }
  assert_true(conflict)
  let snap = agg.snapshot(14L)
  assert_eq(snap.tracks().length(), 2)
  // The snapshot is a valid independent catalog.
  assert_eq(independent(@msf.encode_catalog(snap)), snap)
  match agg.remove_publisher("alice", 15L) {
    Some({ ops: [Remove(rs)], .. }) => assert_eq(rs.length(), 2)
    _ => fail("expected remove")
  }
}

///|
test "regression: multi-publisher same-named video+depends snapshots cleanly and Remove stays namespace-scoped" {
  let agg = @msf.CatalogAggregator::new()
  let alice_json =
    #|{
    #|  "version": "draft-02",
    #|  "tracks": [
    #|    {"name": "video", "namespace": "room/alice", "packaging": "loc", "isLive": true, "role": "video", "codec": "avc1.64001f", "bitrate": 500000, "framerate": 30},
    #|    {"name": "hd", "namespace": "room/alice", "packaging": "loc", "isLive": true, "role": "video", "codec": "avc1.64001f", "bitrate": 1500000, "framerate": 30, "depends": ["video"]}
    #|  ]
    #|}
  let bob_json =
    #|{
    #|  "version": "draft-02",
    #|  "tracks": [
    #|    {"name": "video", "namespace": "room/bob", "packaging": "loc", "isLive": true, "role": "video", "codec": "avc1.64001f", "bitrate": 500000, "framerate": 30},
    #|    {"name": "hd", "namespace": "room/bob", "packaging": "loc", "isLive": true, "role": "video", "codec": "avc1.64001f", "bitrate": 1500000, "framerate": 30, "depends": ["video"]}
    #|  ]
    #|}
  let alice_cat = independent(alice_json)
  let bob_cat = independent(bob_json)
  ignore(agg.upsert_publisher("alice", alice_cat.tracks(), 100L))
  ignore(agg.upsert_publisher("bob", bob_cat.tracks(), 101L))
  let snap = agg.snapshot(102L)
  assert_eq(snap.tracks().length(), 4)
  assert_eq(independent(@msf.encode_catalog(snap)).tracks().length(), 4)

  // Removing `room/charlie` "video" via delta MUST NOT remove `room/alice` or `room/bob` "video".
  let bad_rm_json =
    #|{
    #|  "generatedAt": 103,
    #|  "deltaUpdate": [{"op": "remove", "tracks": [{"name": "video", "namespace": "room/charlie"}]}]
    #|}
  let delta_doc = match @msf.decode_catalog(bad_rm_json) {
    Delta(d) => d
    Independent(_) => fail("expected delta")
  }
  let missing_rm = try {
    ignore(@msf.apply_delta(snap, delta_doc))
    false
  } catch {
    _ => true
  }
  assert_true(missing_rm)

  // Self-dependency MUST be rejected.
  let self_dep_json =
    #|{
    #|  "version": "draft-02",
    #|  "tracks": [{"name": "v", "namespace": "r", "packaging": "loc", "isLive": true, "depends": ["v"]}]
    #|}
  assert_true(expect_invalid(self_dep_json))
}

///|
test "MSF GZIP compression (0x78), scoped parentNamespace, and strict schema validation" {
  let cat = independent(example_catalog)
  let gz_bytes = @msf.encode_catalog_bytes(Independent(cat), gzip=true)
  assert_true(
    gz_bytes.length() > 2 && gz_bytes[0] == b'\x1F' && gz_bytes[1] == b'\x8B',
  )
  let prop_bytes = @msf.encode_compression_property(@msf.msf_compression_gzip)
  assert_eq(
    @msf.compression_from_properties(prop_bytes[:]),
    @msf.msf_compression_gzip,
  )
  let decoded = @msf.decode_catalog_bytes(
    gz_bytes[:],
    compression=@msf.msf_compression_gzip,
  )
  match decoded {
    Independent(c2) => assert_eq(c2.tracks().length(), cat.tracks().length())
    Delta(_) => fail("expected independent catalog")
  }
  // Decompression bomb cap rejects payloads expanding beyond max_decompressed_bytes.
  let bomb_rejected = try {
    ignore(
      @msf.decode_catalog_bytes(
        gz_bytes[:],
        compression=@msf.msf_compression_gzip,
        max_decompressed_bytes=64,
      ),
    )
    false
  } catch {
    _ => true
  }
  assert_true(bomb_rejected)

  // Schema checks: isComplete=false, isLive+trackDuration, non-eventtimeline+eventType, secure-objects without cipherSuite.
  assert_true(
    expect_invalid(
      "{\"version\":\"draft-02\",\"isComplete\":false,\"tracks\":[]}",
    ),
  )
  assert_true(
    expect_invalid(
      "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"v\",\"packaging\":\"loc\",\"isLive\":true,\"trackDuration\":1000}]}",
    ),
  )
  assert_true(
    expect_invalid(
      "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"v\",\"packaging\":\"loc\",\"isLive\":true,\"eventType\":\"x\"}]}",
    ),
  )
  assert_true(
    expect_invalid(
      "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"v\",\"packaging\":\"loc\",\"isLive\":true,\"encryptionScheme\":\"moq-secure-objects\"}]}",
    ),
  )

  // Scoped clone: omitting parentNamespace MUST NOT cross-match a track in another namespace!
  let multi_ns = independent(
    "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"v\",\"namespace\":\"room/alice\",\"packaging\":\"loc\",\"isLive\":true}]}",
  )
  let bad_clone = match
    @msf.decode_catalog(
      "{\"generatedAt\":9,\"deltaUpdate\":[{\"op\":\"clone\",\"tracks\":[{\"parentName\":\"v\",\"name\":\"v_low\"}]}]}",
    ) {
    Delta(d) => d
    Independent(_) => fail("expected delta")
  }
  let cross_ns_rejected = try {
    ignore(@msf.apply_delta(multi_ns, bad_clone, catalog_ns="room/bob"))
    false
  } catch {
    _ => true
  }
  assert_true(cross_ns_rejected)

  // `isComplete: true` forbids subsequent `add`; `isLive: false -> true` is rejected;
  // `compression_from_properties` inspects `IMMUTABLE_PROPERTIES (0x0B)`.
  let comp_cat = independent(
    "{\"version\":\"draft-02\",\"isComplete\":true,\"tracks\":[{\"name\":\"vod\",\"packaging\":\"loc\",\"isLive\":false}]}",
  )
  let add_delta = match
    @msf.decode_catalog(
      "{\"generatedAt\":10,\"deltaUpdate\":[{\"op\":\"add\",\"tracks\":[{\"name\":\"v2\",\"packaging\":\"loc\",\"isLive\":false}]}]}",
    ) {
    Delta(d) => d
    Independent(_) => fail("expected delta")
  }
  assert_true(
    try {
      ignore(@msf.apply_delta(comp_cat, add_delta))
      false
    } catch {
      _ => true
    },
  )
  let vod_cat = independent(
    "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"vod\",\"packaging\":\"loc\",\"isLive\":false}]}",
  )
  let flip_live = match
    @msf.decode_catalog(
      "{\"generatedAt\":11,\"deltaUpdate\":[{\"op\":\"update\",\"tracks\":[{\"parentName\":\"vod\",\"isLive\":true}]}]}",
    ) {
    Delta(d) => d
    Independent(_) => fail("expected delta")
  }
  assert_true(
    try {
      ignore(@msf.apply_delta(vod_cat, flip_live))
      false
    } catch {
      _ => true
    },
  )
  let inner_comp = try! @msf.encode_compression_property(
    @msf.msf_compression_gzip,
  )
  let outer_imm = Buffer(capacity=16)
  try! @wire.encode_kvps(outer_imm, [
    BytesPair(@wire.prop_immutable_properties, inner_comp),
  ])
  assert_eq(
    try! @msf.compression_from_properties(outer_imm.to_bytes()[:]),
    @msf.msf_compression_gzip,
  )
}

///|
test "SFrame encryptionScheme tracks serialize and enforce cipherSuite presence" {
  let vt = @msf.MsfTrack::video(
    "video-720p-sframe",
    codec="avc1.42001f",
    bitrate=1_200_000L,
    framerate=24.0,
    track_ns="room/r1/alice",
    width=1280L,
    height=720L,
    alt_group=101L,
    encryption_scheme=@msf.msf_encryption_sframe,
    cipher_suite="AES_128_GCM_SHA256_128",
  )
  let at = @msf.MsfTrack::audio(
    "audio-sframe",
    codec="opus",
    bitrate=48_000L,
    samplerate=48_000L,
    channel_config="1",
    track_ns="room/r1/alice",
    encryption_scheme=@msf.msf_encryption_sframe,
    cipher_suite="AES_128_GCM_SHA256_128",
  )
  let cat = @msf.MsfCatalog::new([vt, at])
  let encoded = @msf.encode_catalog(cat)
  assert_true(encoded.contains("\"encryptionScheme\":\"sframe\""))
  assert_true(encoded.contains("\"cipherSuite\":\"AES_128_GCM_SHA256_128\""))
  assert_eq(independent(encoded), cat)

  // Missing or empty cipherSuite when encryptionScheme is "sframe" MUST fail validation.
  assert_true(
    expect_invalid(
      "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"audio-sframe\",\"packaging\":\"loc\",\"isLive\":true,\"role\":\"audio\",\"codec\":\"opus\",\"bitrate\":48000,\"samplerate\":48000,\"channelConfig\":\"1\",\"encryptionScheme\":\"sframe\"}]}",
    ),
  )
  assert_true(
    expect_invalid(
      "{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"audio-sframe\",\"packaging\":\"loc\",\"isLive\":true,\"role\":\"audio\",\"codec\":\"opus\",\"bitrate\":48000,\"samplerate\":48000,\"channelConfig\":\"1\",\"encryptionScheme\":\"sframe\",\"cipherSuite\":\"   \"}]}",
    ),
  )
}
