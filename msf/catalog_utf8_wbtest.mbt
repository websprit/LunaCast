///|
test "catalog Unicode track names round-trip in plain and compressed payloads" {
  let name = "Café/会场/🎥"
  let wire = b"Caf\xc3\xa9/\xe4\xbc\x9a\xe5\x9c\xba/\xf0\x9f\x8e\xa5"
  assert_eq(encode_utf8_string(name), wire)
  assert_eq(decode_utf8_strict(wire[:]), name)
  let doc = decode_catalog(
    (
      #|{"version":"draft-02","tracks":[{"name":"Café会场🎥","packaging":"loc","isLive":true}]}
    ),
  )
  for gzip in [false, true] {
    let data = encode_catalog_bytes(doc, gzip~)
    let mode = if gzip { msf_compression_gzip } else { msf_compression_none }
    assert_eq(decode_catalog_bytes(data[:], compression=mode), doc)
  }
}

///|
test "catalog rejects truncated, overlong, surrogate and out-of-range scalars" {
  for
    bad in [
      b"\x80", b"\xff", b"\xc3", b"\xc3\x01", b"\xc0\x80", b"\xe4\xbc", b"\xe4\x01\x80",
      b"\xe0\x80\xaf", b"\xed\xa0\x80", b"\xf0\x9f\x8e", b"\xf0\x9f\x8e\x7f", b"\xf0\x80\x80\xaf",
      b"\xf4\x90\x80\x80",
    ] {
    let rejected = try {
      ignore(decode_utf8_strict(bad[:]))
      false
    } catch {
      MsfError(reason) => reason.contains("UTF-8")
    }
    assert_true(rejected)
  }
}
