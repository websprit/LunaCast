///|
/// Zero-Dependency AWS SigV4 S3 Uploader with Streaming Multipart Support (`archive/s3_upload.mbt`):
/// - Enforces `https://` and binary RFC 6890 SSRF checks by default (only `--allow-insecure-s3`
///   exempts loopback HTTP MinIO endpoints).
/// - Reads credentials exclusively from environment variables (`LUNACAST_S3_ACCESS_KEY` /
///   `LUNACAST_S3_SECRET_KEY`) — never CLI argv!
/// - Uses S3 Multipart Upload (`CreateMultipartUpload` -> 5 MiB `UploadPart` -> `CompleteMultipartUpload`,
///   with automatic `AbortMultipartUpload` on error) so large recordings use constant RAM.

///|
let s3_multipart_part_bytes : Int32 = 5_242_880

///|
pub(all) struct S3Config {
  endpoint : String
  bucket : String
  region : String
  access_key : String
  secret_key : String
  allow_insecure_s3 : Bool
}

///|
pub fn S3Config::from_env(
  endpoint : String,
  bucket : String,
  region~ : String = "us-east-1",
  allow_insecure_s3~ : Bool = false,
) -> Result[S3Config, String] {
  let access_key = @env.get_env_var("LUNACAST_S3_ACCESS_KEY").unwrap_or("")
  let secret_key = @env.get_env_var("LUNACAST_S3_SECRET_KEY").unwrap_or("")
  if access_key.is_empty() || secret_key.is_empty() {
    return Err(
      "LUNACAST_S3_ACCESS_KEY and LUNACAST_S3_SECRET_KEY environment variables are required for S3 upload",
    )
  }
  if bucket.is_empty() ||
    region.is_empty() ||
    has_header_ctl(bucket) ||
    has_header_ctl(region) {
    return Err("S3 bucket/region is empty or contains illegal control chars")
  }
  match validate_s3_endpoint(endpoint, allow_insecure_s3~) {
    Err(e) => Err(e)
    Ok(_) =>
      Ok({
        endpoint,
        bucket,
        region,
        access_key,
        secret_key,
        allow_insecure_s3,
      })
  }
}

///|
fn bytes_to_hex_lower(b : BytesView) -> String {
  let lut = b"0123456789abcdef"
  let sb = StringBuilder(capacity=b.length() * 2)
  for i = 0; i < b.length(); i = i + 1 {
    let v = b[i].to_int()
    sb.write_char(lut[(v >> 4) & 0xF].to_int().unsafe_to_char())
    sb.write_char(lut[v & 0xF].to_int().unsafe_to_char())
  }
  sb.to_string()
}

///|
fn sha256_hex(data : BytesView) -> String {
  let digest = @sha2.hash(data, kind=@sha2.Kind::Sha256)
  bytes_to_hex_lower(digest[:])
}

///|
fn hmac_sha256_raw(key : BytesView, msg : BytesView) -> Bytes {
  @hmac.mac(key, msg, () => @sha2.Hasher::new(kind=@sha2.Kind::Sha256))
}

///|
fn parse_s3_url(url : String) -> (Bool, String, Int32, String, String)? {
  let (is_tls, rest, def_port) = if url.has_prefix("https://") {
    (true, url[8:].to_owned(), 443)
  } else if url.has_prefix("http://") {
    (false, url[7:].to_owned(), 80)
  } else {
    return None
  }
  if rest.is_empty() {
    return None
  }
  let mut slash = rest.length()
  for i = 0; i < rest.length(); i = i + 1 {
    let c = rest.code_unit_at(i).to_int()
    if c <= 0x20 || c >= 0x7F || c == 35 || c == 92 {
      return None
    }
    if c == 47 && slash == rest.length() {
      slash = i
    }
  }
  let auth = rest[:slash].to_owned()
  let base_path = if slash < rest.length() {
    rest[slash:].to_owned()
  } else {
    ""
  }
  if auth.is_empty() || auth.contains("@") || auth.contains("?") {
    return None
  }
  if auth.has_prefix("[") {
    let mut rb = -1
    for i = 1; i < auth.length(); i = i + 1 {
      if auth.code_unit_at(i).to_int() == 93 {
        rb = i
        break
      }
    }
    if rb <= 1 {
      return None
    }
    let host = auth[1:rb].to_owned()
    guard parse_ipv6_16bytes(host) is Some(_) else { return None }
    if rb + 1 == auth.length() {
      return Some((is_tls, host, def_port, auth, base_path))
    }
    if auth.code_unit_at(rb + 1).to_int() != 58 {
      return None
    }
    guard parse_port_1_65535(auth[rb + 2:]) is Some(p) else { return None }
    Some((is_tls, host, p, auth, base_path))
  } else {
    let mut colon = -1
    for i = 0; i < auth.length(); i = i + 1 {
      if auth.code_unit_at(i).to_int() == 58 {
        if colon >= 0 {
          return None
        }
        colon = i
      }
    }
    if colon == 0 {
      return None
    }
    if colon < 0 {
      return Some((is_tls, auth, def_port, auth, base_path))
    }
    guard parse_port_1_65535(auth[colon + 1:]) is Some(p) else { return None }
    Some((is_tls, auth[:colon].to_owned(), p, auth, base_path))
  }
}

///|
fn parse_port_1_65535(s : StringView) -> Int32? {
  if s.length() == 0 || s.length() > 5 {
    return None
  }
  let mut p = 0
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return None
    }
    p = p * 10 + (c - 48)
  }
  if p >= 1 && p <= 65_535 {
    Some(p)
  } else {
    None
  }
}

///|
/// Validate S3 endpoint URL: HTTPS + public RFC 6890 host by default;
/// `allow_insecure_s3=true` exempts ONLY loopback HTTP MinIO endpoints.
pub fn validate_s3_endpoint(
  endpoint : String,
  allow_insecure_s3~ : Bool = false,
) -> Result[(Bool, String, Int32, String, String), String] {
  guard parse_s3_url(endpoint)
    is Some((is_tls, host, port, host_hdr, base_path)) else {
    return Err("malformed S3 endpoint URL (expected https://host[:port])")
  }
  if !is_tls {
    if !(allow_insecure_s3 && is_loopback_host(host)) {
      return Err(
        "S3 endpoint must use https:// (http:// is allowed ONLY on loopback with --allow-insecure-s3=true)",
      )
    }
  }
  if is_forbidden_s3_host(host) &&
    !(allow_insecure_s3 && is_loopback_host(host)) {
    return Err("S3 endpoint host '\{host}' blocked by RFC 6890 SSRF policy")
  }
  Ok((is_tls, host, port, host_hdr, base_path))
}

///|
/// Compute AWS Signature Version 4 `Authorization` header and payload hash (`x-amz-content-sha256`).
pub fn sign_s3_v4_request(
  meth : String,
  canonical_uri : String,
  canonical_query : String,
  host_header : String,
  region : String,
  access_key : String,
  secret_key : String,
  amz_date : String,
  payload : BytesView,
) -> (String, String) {
  let date_stamp = if amz_date.length() >= 8 {
    amz_date[:8].to_owned()
  } else {
    "19700101"
  }
  let payload_hash = sha256_hex(payload)
  let canonical_headers = "host:\{host_header}\nx-amz-content-sha256:\{payload_hash}\nx-amz-date:\{amz_date}\n"
  let signed_headers = "host;x-amz-content-sha256;x-amz-date"
  let canonical_req = "\{meth}\n\{canonical_uri}\n\{canonical_query}\n\{canonical_headers}\n\{signed_headers}\n\{payload_hash}"
  let scope = "\{date_stamp}/\{region}/s3/aws4_request"
  let str_to_sign = "AWS4-HMAC-SHA256\n\{amz_date}\n\{scope}\n\{sha256_hex(@utf8.encode(canonical_req[:])[:])}"

  let k_secret = @utf8.encode("AWS4\{secret_key}"[:])
  let k_date = hmac_sha256_raw(k_secret[:], @utf8.encode(date_stamp[:])[:])
  let k_region = hmac_sha256_raw(k_date[:], @utf8.encode(region[:])[:])
  let k_service = hmac_sha256_raw(k_region[:], b"s3"[:])
  let k_signing = hmac_sha256_raw(k_service[:], b"aws4_request"[:])
  let sig = bytes_to_hex_lower(
    hmac_sha256_raw(k_signing[:], @utf8.encode(str_to_sign[:])[:])[:],
  )
  let auth_hdr = "AWS4-HMAC-SHA256 Credential=\{access_key}/\{scope}, SignedHeaders=\{signed_headers}, Signature=\{sig}"
  (auth_hdr, payload_hash)
}

///|
fn format_amz_date_utc(epoch_sec : Int64) -> String {
  // Exact civil calendar conversion (Howard Hinnant algorithm) -> YYYYMMDDTHHMMSSZ.
  let sec_day = 86_400L
  let z = epoch_sec / sec_day + 719_468L
  let rem = epoch_sec % sec_day
  let era = (if z >= 0L { z } else { z - 146_096L }) / 146_097L
  let doe = z - era * 146_097L
  let yoe = (doe - doe / 1460L + doe / 36524L - doe / 146_096L) / 365L
  let y0 = yoe + era * 400L
  let doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
  let mp = (5L * doy + 2L) / 153L
  let d = doy - (153L * mp + 2L) / 5L + 1L
  let m = mp + (if mp < 10L { 3L } else { -9L })
  let y = y0 + (if m <= 2L { 1L } else { 0L })
  let hh = rem / 3600L
  let mm = rem % 3600L / 60L
  let ss = rem % 60L
  let pad2 = fn(v : Int64) -> String { if v < 10L { "0\{v}" } else { "\{v}" } }
  let pad4 = fn(v : Int64) -> String {
    if v < 10L {
      "000\{v}"
    } else if v < 100L {
      "00\{v}"
    } else if v < 1000L {
      "0\{v}"
    } else {
      "\{v}"
    }
  }
  "\{pad4(y)}\{pad2(m)}\{pad2(d)}T\{pad2(hh)}\{pad2(mm)}\{pad2(ss)}Z"
}

///|
async fn s3_http_exchange(
  cfg : S3Config,
  meth : String,
  object_key : String,
  canonical_query : String,
  payload : BytesView,
  content_type~ : String = "application/octet-stream",
) -> (Int32, String, String) {
  let (is_tls, host, port, host_hdr, base_path) = match
    validate_s3_endpoint(cfg.endpoint, allow_insecure_s3=cfg.allow_insecure_s3) {
    Ok(v) => v
    Err(e) => raise ArchiveError(e)
  }
  let resolved = @socket.Addr::resolve(host, port~, protocol=FavorV4)
  // Post-DNS binary RFC 6890 SSRF re-verification (prevents DNS rebinding to metadata/private IPs!).
  let resolved_ip = extract_addr_ip_only(resolved.to_string())
  if is_forbidden_s3_host(resolved_ip) &&
    !(cfg.allow_insecure_s3 && is_loopback_ip_literal(resolved_ip)) {
    raise ArchiveError(
      "resolved S3 IP '\{resolved_ip}' blocked by post-DNS RFC 6890 SSRF policy",
    )
  }
  if has_header_ctl(cfg.bucket) ||
    has_header_ctl(cfg.region) ||
    has_header_ctl(object_key) ||
    has_header_ctl(content_type) ||
    has_header_ctl(cfg.access_key) {
    raise ArchiveError("illegal control character in S3 request parameters")
  }
  let clean_key = if object_key.has_prefix("/") {
    object_key[1:].to_owned()
  } else {
    object_key
  }
  let clean_base = if base_path.has_suffix("/") {
    base_path[:base_path.length() - 1].to_owned()
  } else {
    base_path
  }
  let enc_base = if clean_base.is_empty() {
    ""
  } else {
    sigv4_percent_encode(clean_base, keep_slash=true)
  }
  let enc_bucket = sigv4_percent_encode(cfg.bucket)
  let enc_key = sigv4_percent_encode(clean_key, keep_slash=true)
  let uri = "\{enc_base}/\{enc_bucket}/\{enc_key}"
  let req_target = if canonical_query.is_empty() {
    uri
  } else {
    "\{uri}?\{canonical_query}"
  }
  let now_sec = @async.now() / 1_000L
  let amz_date = format_amz_date_utc(now_sec)
  let (auth_hdr, payload_hash) = sign_s3_v4_request(
    meth,
    uri,
    canonical_query,
    host_hdr,
    cfg.region,
    cfg.access_key,
    cfg.secret_key,
    amz_date,
    payload,
  )
  let req_head = "\{meth} \{req_target} HTTP/1.1\r\nHost: \{host_hdr}\r\nAuthorization: \{auth_hdr}\r\nx-amz-date: \{amz_date}\r\nx-amz-content-sha256: \{payload_hash}\r\nContent-Type: \{content_type}\r\nContent-Length: \{payload.length()}\r\nConnection: close\r\n\r\n"

  let resp_opt = @async.with_timeout_opt(30_000, () => {
    let tcp = @socket.Tcp::connect(resolved)
    defer tcp.close()
    if is_tls {
      let tls_conn = @tls.Tls::client(tcp, host~)
      defer tls_conn.close()
      tls_conn.write(@utf8.encode(req_head[:]))
      if payload.length() > 0 {
        tls_conn.write(payload.to_owned())
      }
      read_bounded_http_response(tls_conn)
    } else {
      tcp.write(@utf8.encode(req_head[:]))
      if payload.length() > 0 {
        tcp.write(payload.to_owned())
      }
      read_bounded_http_response(tcp)
    }
  })
  guard resp_opt is Some(resp_bytes) else {
    raise ArchiveError("S3 HTTP request timed out after 30s")
  }
  parse_http_status_etag_body(resp_bytes[:])
}

///|
fn find_crlfcrlf_bytes(b : BytesView) -> Int32 {
  for i = 0; i + 3 < b.length(); i = i + 1 {
    if b[i] == b'\r' &&
      b[i + 1] == b'\n' &&
      b[i + 2] == b'\r' &&
      b[i + 3] == b'\n' {
      return i
    }
  }
  -1
}

///|
fn parse_content_length_and_chunked(head : String) -> (Int32, Bool) {
  let mut clen = -1
  let mut chunked = false
  for line_v in head.split("\r\n") {
    let low = line_v.to_owned().to_lower()
    if low.has_prefix("content-length:") {
      let trimmed = low[15:].trim()
      let mut acc = 0
      let mut ok = trimmed.length() > 0 && trimmed.length() <= 9
      for ch in trimmed {
        let c = ch.to_int()
        if c >= 48 && c <= 57 {
          acc = acc * 10 + (c - 48)
          if acc > 65_536 {
            acc = 65_536
          }
        } else {
          ok = false
          break
        }
      }
      if ok {
        clen = acc
      }
    } else if low.has_prefix("transfer-encoding:") && low.contains("chunked") {
      chunked = true
    }
  }
  (clen, chunked)
}

///|
// HTTP chunks are measured in octets. Reassemble before decoding XML so
// even a multi-byte UTF-8 code point split at a chunk boundary survives.
fn dechunk_http_body(raw : BytesView) -> Bytes? {
  let out = Buffer(capacity=raw.length())
  let mut off = 0
  while off < raw.length() {
    guard raw[off:].find(b"\r\n") is Some(eol) else { return None }
    let line = raw[off:off + eol]
    let digits = line.find(b";").unwrap_or(eol)
    if digits == 0 {
      return None
    }
    let mut sz = 0
    for i in 0..<digits {
      let c = line[i].to_int()
      let v = if c >= 48 && c <= 57 {
        c - 48
      } else if c >= 97 && c <= 102 {
        c - 87
      } else if c >= 65 && c <= 70 {
        c - 55
      } else {
        return None
      }
      if sz > raw.length() / 16 {
        return None
      }
      sz = sz * 16 + v
    }
    off += eol + 2
    if sz == 0 {
      let trailers = raw[off:]
      guard trailers.has_prefix(b"\r\n") ||
        trailers.find(b"\r\n\r\n") is Some(_) else {
        return None
      }
      return Some(out.to_bytes())
    }
    if sz > raw.length() - off - 2 || !raw[off + sz:].has_prefix(b"\r\n") {
      return None
    }
    out.write_bytesview(raw[off:off + sz])
    off += sz + 2
  }
  None
}

///|
fn s3_http_status(head : String) -> Int32 {
  guard head.has_prefix("HTTP/1.1 ") || head.has_prefix("HTTP/1.0 ") else {
    return 0
  }
  if head.length() < 12 {
    return 0
  }
  let mut code = 0
  for i in 9..<12 {
    let digit = head.code_unit_at(i).to_int() - 48
    if digit < 0 || digit > 9 {
      return 0
    }
    code = code * 10 + digit
  }
  code
}

///|
async fn[R : @io.Reader] read_bounded_http_response(r : R) -> Bytes {
  let out = Buffer(capacity=1024)
  let scratch = FixedArray::make(4096, b'\x00')
  while out.length() < 65_536 {
    let n = r.read(scratch, offset=0, max_len=4096) catch { _ => 0 }
    if n <= 0 {
      break
    }
    let take = if out.length() + n > 65_536 { 65_536 - out.length() } else { n }
    out.write_bytesview(scratch.unsafe_reinterpret_as_bytes()[0:take])
    let cur = out.to_bytes()
    let sep = find_crlfcrlf_bytes(cur[:])
    if sep >= 0 {
      let head_str = @utf8.decode(cur[0:sep]) catch { _ => "" }
      // AbortMultipartUpload returns a bodyless 204 even on keep-alive.
      // Do not wait for the connection to close or for the 30s deadline.
      if s3_http_status(head_str) == 204 {
        return cur
      }
      let (clen, chunked) = parse_content_length_and_chunked(head_str)
      let body_len = cur.length() - (sep + 4)
      if !chunked && clen >= 0 && body_len >= clen {
        return cur
      }
      if chunked &&
        cur.has_suffix(b"\r\n\r\n") &&
        dechunk_http_body(cur[sep + 4:]) is Some(_) {
        return cur
      }
    }
  }
  out.to_bytes()
}

///|
fn parse_http_status_etag_body(raw : BytesView) -> (Int32, String, String) {
  let sep = find_crlfcrlf_bytes(raw)
  let head_bytes = if sep >= 0 { raw[:sep] } else { raw }
  let head = @utf8.decode(head_bytes) catch { _ => "" }
  let raw_body = if sep >= 0 { raw[sep + 4:] } else { b""[:] }
  let (_, is_chunked) = parse_content_length_and_chunked(head)
  let body = if is_chunked {
    guard dechunk_http_body(raw_body) is Some(bytes) else { return (0, "", "") }
    @utf8.decode(bytes[:]) catch {
      _ => ""
    }
  } else {
    @utf8.decode(raw_body) catch {
      _ => ""
    }
  }
  let status = s3_http_status(head)
  let mut etag = ""
  for line in head.split("\r\n") {
    if line.to_owned().to_lower().has_prefix("etag:") {
      etag = line[5:].trim().to_owned()
    }
  }
  (status, etag, body)
}

///|
fn extract_xml_tag(xml : String, tag : String) -> String? {
  let open = "<\{tag}>"
  let close = "</\{tag}>"
  let mut start = -1
  for i = 0; i + open.length() <= xml.length(); i = i + 1 {
    if xml[i:i + open.length()] == open[:] {
      start = i + open.length()
      break
    }
  }
  if start < 0 {
    return None
  }
  for j = start; j + close.length() <= xml.length(); j = j + 1 {
    if xml[j:j + close.length()] == close[:] {
      return Some(xml[start:j].to_owned())
    }
  }
  None
}

///|
/// Upload a small byte buffer to S3 via single SigV4 `PUT`.
pub async fn s3_put_object(
  cfg : S3Config,
  object_key : String,
  data : BytesView,
  content_type~ : String = "application/octet-stream",
) -> Unit {
  let (status, _, body) = s3_http_exchange(
    cfg,
    "PUT",
    object_key,
    "",
    data,
    content_type~,
  )
  if status < 200 || status >= 300 {
    raise ArchiveError("S3 PutObject failed (HTTP \{status}): \{body}")
  }
}

///|
/// Stream a local file to S3 using single `PUT` (<= `part_bytes`) or S3 Multipart Upload
/// (`> part_bytes`, default 5 MiB per part), releasing each chunk immediately after upload.
pub async fn s3_upload_file_multipart(
  cfg : S3Config,
  local_path : String,
  object_key : String,
  part_bytes~ : Int32 = s3_multipart_part_bytes,
) -> Int32 {
  let eff_part = if part_bytes < 1024 { 1024 } else { part_bytes }
  let file = @fs.open(local_path, mode=ReadOnly)
  defer file.close()

  let read_part = async fn() -> Bytes {
    let buf = Buffer(capacity=if eff_part > 65_536 { 65_536 } else { eff_part })
    let scratch = FixedArray::make(16_384, b'\x00')
    while buf.length() < eff_part {
      let want = eff_part - buf.length()
      let step = if want < 16_384 { want } else { 16_384 }
      let n = file.read(scratch, offset=0, max_len=step)
      if n <= 0 {
        break
      }
      buf.write_bytesview(scratch.unsafe_reinterpret_as_bytes()[0:n])
    }
    buf.to_bytes()
  }

  let first = read_part()
  let second = read_part()
  if second.is_empty() {
    s3_put_object(cfg, object_key, first[:])
    return 1
  }

  // Initiate S3 Multipart Upload (`POST /bucket/key?uploads=`).
  let (st_init, _, body_init) = s3_http_exchange(
    cfg,
    "POST",
    object_key,
    "uploads=",
    b""[:],
    content_type="application/octet-stream",
  )
  if st_init < 200 || st_init >= 300 {
    raise ArchiveError(
      "S3 CreateMultipartUpload failed (HTTP \{st_init}): \{body_init}",
    )
  }
  guard extract_xml_tag(body_init, "UploadId") is Some(upload_id) else {
    raise ArchiveError("S3 CreateMultipartUpload response missing <UploadId>")
  }

  let enc_upload_id = sigv4_percent_encode(upload_id)
  errdefer @async.protect_from_cancel(() => {
    ignore(
      Some(
        s3_http_exchange(
          cfg,
          "DELETE",
          object_key,
          "uploadId=\{enc_upload_id}",
          b""[:],
        ),
      ) catch {
        _ => None
      },
    )
  })

  let parts_etags : Array[(Int32, String)] = []
  let mut part_num = 1
  let mut cur : Bytes = first
  let mut next_opt : Bytes? = Some(second)

  while !cur.is_empty() {
    let q = "partNumber=\{part_num}&uploadId=\{enc_upload_id}"
    let (st_p, etag, body_p) = s3_http_exchange(
      cfg,
      "PUT",
      object_key,
      q,
      cur[:],
    )
    if st_p < 200 || st_p >= 300 {
      raise ArchiveError(
        "S3 UploadPart #\{part_num} failed (HTTP \{st_p}): \{body_p}",
      )
    }
    let clean_etag = if etag.is_empty() {
      "\"\{sha256_hex(cur[:])}\""
    } else {
      etag
    }
    parts_etags.push((part_num, clean_etag))
    part_num += 1
    match next_opt {
      Some(nxt) => {
        cur = nxt
        next_opt = None
      }
      None => cur = read_part()
    }
  }

  // Complete Multipart Upload
  let xml_sb = StringBuilder(capacity=128 + parts_etags.length() * 64)
  xml_sb.write_string("<CompleteMultipartUpload>")
  for item in parts_etags {
    xml_sb.write_string(
      "<Part><PartNumber>\{item.0}</PartNumber><ETag>\{xml_escape_text(item.1)}</ETag></Part>",
    )
  }
  xml_sb.write_string("</CompleteMultipartUpload>")
  let comp_bytes = @utf8.encode(xml_sb.to_string()[:])
  let (st_c, _, body_c) = s3_http_exchange(
    cfg,
    "POST",
    object_key,
    "uploadId=\{enc_upload_id}",
    comp_bytes[:],
    content_type="application/xml",
  )
  // S3 can stream whitespace after 200 OK and report a failure in the
  // completion document. Keep the abort handler active in that case.
  if st_c < 200 ||
    st_c >= 300 ||
    body_c.contains("<Error>") ||
    body_c.contains("<Error ") {
    raise ArchiveError(
      "S3 CompleteMultipartUpload failed (HTTP \{st_c}): \{body_c}",
    )
  }
  parts_etags.length()
}
