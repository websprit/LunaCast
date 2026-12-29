///|
fn proxy_hmac_tag16(
  auth_key : BytesView,
  dir_tag : BytesView,
  hdr : BytesView,
  pkt : BytesView,
) -> Bytes {
  let kbuf = FixedArray::make(64, b'\x00')
  if auth_key.length() > 64 {
    let kh = @sha2.hash(auth_key, kind=@sha2.Kind::Sha256)
    for i = 0; i < 32; i = i + 1 {
      kbuf[i] = kh[i]
    }
  } else {
    for i = 0; i < auth_key.length(); i = i + 1 {
      kbuf[i] = auth_key[i]
    }
  }
  // Authenticate direction domain tag, ENTIRE address header, AND ENTIRE inner UDP payload.
  let inner = Buffer(
    capacity=64 + dir_tag.length() + 1 + hdr.length() + pkt.length() + 4,
  )
  for i = 0; i < 64; i = i + 1 {
    inner.write_byte((kbuf[i].to_int() ^ 0x36).to_byte())
  }
  inner.write_bytesview(dir_tag)
  inner.write_byte(b'\x00')
  inner.write_bytesview(hdr)
  let plen = pkt.length()
  inner.write_byte(((plen >> 24) & 0xFF).to_byte())
  inner.write_byte(((plen >> 16) & 0xFF).to_byte())
  inner.write_byte(((plen >> 8) & 0xFF).to_byte())
  inner.write_byte((plen & 0xFF).to_byte())
  inner.write_bytesview(pkt)
  let h1 = @sha2.hash(inner.to_bytes()[:], kind=@sha2.Kind::Sha256)
  let outer = Buffer(capacity=96)
  for i = 0; i < 64; i = i + 1 {
    outer.write_byte((kbuf[i].to_int() ^ 0x5C).to_byte())
  }
  outer.write_bytesview(h1[:])
  @sha2.hash(outer.to_bytes()[:], kind=@sha2.Kind::Sha256)[0:16].to_owned()
}

///|
fn ct_eq16(a : BytesView, b : BytesView) -> Bool {
  if a.length() != 16 || b.length() != 16 {
    return false
  }
  let mut diff = 0
  for i = 0; i < 16; i = i + 1 {
    diff = diff | (a.unsafe_get(i).to_int() ^ b.unsafe_get(i).to_int())
  }
  diff == 0
}

///|
/// Compact IPv4 / variable IPv6 transparent UDP proxy envelope used between `PureCidRouter`
/// (`--dispatch=pure`) and local Worker UDP sockets. When `auth_key` is non-empty, appends a
/// 16-byte constant-time verified full-payload HMAC-SHA256 tag (`kind = 0x14 / 0x16`).
pub fn encode_udp_proxy_envelope(
  peer : @socket.Addr,
  pkt : BytesView,
  auth_key~ : BytesView = b""[:],
  dir_tag~ : BytesView = b"r2w"[:],
) -> Bytes {
  let authed = auth_key.length() > 0
  if !peer.is_ipv6() {
    let ip = peer.ip()
    let port = peer.port()
    let hdr_len = if authed { 26 } else { 10 }
    let hdr_arr = FixedArray::make(10, b'\x00')
    hdr_arr[0] = b'\x4C' // 'L'
    hdr_arr[1] = b'\x55' // 'U'
    hdr_arr[2] = if authed { b'\x14' } else { b'\x04' }
    hdr_arr[3] = b'\x00'
    hdr_arr[4] = ((ip >> 24) & 0xFFU).to_byte()
    hdr_arr[5] = ((ip >> 16) & 0xFFU).to_byte()
    hdr_arr[6] = ((ip >> 8) & 0xFFU).to_byte()
    hdr_arr[7] = (ip & 0xFFU).to_byte()
    hdr_arr[8] = ((port >> 8) & 0xFF).to_byte()
    hdr_arr[9] = (port & 0xFF).to_byte()
    let hdr_bytes = hdr_arr.unsafe_reinterpret_as_bytes()
    let arr = FixedArray::make(hdr_len + pkt.length(), b'\x00')
    for i = 0; i < 10; i = i + 1 {
      arr[i] = hdr_bytes.unsafe_get(i)
    }
    if authed {
      let tag = proxy_hmac_tag16(auth_key, dir_tag, hdr_bytes[:], pkt)
      for i = 0; i < 16; i = i + 1 {
        arr[10 + i] = tag[i]
      }
    }
    for i = 0; i < pkt.length(); i = i + 1 {
      arr[hdr_len + i] = pkt.unsafe_get(i)
    }
    arr.unsafe_reinterpret_as_bytes()
  } else {
    let s = peer.to_string()
    let ab = Buffer(capacity=s.length())
    ab.write_string_utf8(s[:])
    let addr_bytes = ab.to_bytes()
    let alen = addr_bytes.length()
    let hdr_buf = Buffer(capacity=4 + alen)
    hdr_buf.write_byte(b'\x4C')
    hdr_buf.write_byte(b'\x55')
    hdr_buf.write_byte(if authed { b'\x16' } else { b'\x06' })
    hdr_buf.write_byte(alen.to_byte())
    hdr_buf.write_bytesview(addr_bytes[:])
    let hdr_bytes = hdr_buf.to_bytes()
    let buf = Buffer(
      capacity=hdr_bytes.length() + (if authed { 16 } else { 0 }) + pkt.length(),
    )
    buf.write_bytesview(hdr_bytes[:])
    if authed {
      let tag = proxy_hmac_tag16(auth_key, dir_tag, hdr_bytes[:], pkt)
      buf.write_bytesview(tag[:])
    }
    buf.write_bytesview(pkt)
    buf.to_bytes()
  }
}

///|
/// Decode and authenticate a loopback UDP proxy envelope.
/// Fails closed if `auth_key` is shorter than 16 bytes or the direction-bound HMAC tag is invalid.
pub fn decode_udp_proxy_envelope(
  raw : BytesView,
  auth_key~ : BytesView = b""[:],
  dir_tag~ : BytesView = b"r2w"[:],
) -> (@socket.Addr, Bytes)? {
  if auth_key.length() < 16 {
    return None
  }
  if raw.length() < 26 ||
    raw.unsafe_get(0) != b'\x4C' ||
    raw.unsafe_get(1) != b'\x55' {
    return None
  }
  let kind = raw.unsafe_get(2)
  if kind == b'\x14' {
    let expected = proxy_hmac_tag16(auth_key, dir_tag, raw[0:10], raw[26:])
    if !ct_eq16(expected[:], raw[10:26]) {
      return None
    }
    let ip = (raw.unsafe_get(4).to_uint() << 24) |
      (raw.unsafe_get(5).to_uint() << 16) |
      (raw.unsafe_get(6).to_uint() << 8) |
      raw.unsafe_get(7).to_uint()
    let port = (raw.unsafe_get(8).to_int() << 8) | raw.unsafe_get(9).to_int()
    let addr = @socket.Addr::new(ip, port)
    Some((addr, raw[26:].to_owned()))
  } else if kind == b'\x16' {
    let alen = raw.unsafe_get(3).to_int()
    if alen <= 0 || alen > 128 || 4 + alen + 16 > raw.length() {
      return None
    }
    let expected = proxy_hmac_tag16(
      auth_key,
      dir_tag,
      raw[0:4 + alen],
      raw[4 + alen + 16:],
    )
    if !ct_eq16(expected[:], raw[4 + alen:4 + alen + 16]) {
      return None
    }
    let sb = StringBuilder(capacity=alen)
    for i = 0; i < alen; i = i + 1 {
      let b = raw.unsafe_get(4 + i).to_int()
      if b < 0x20 || b > 0x7E {
        return None
      }
      sb.write_char(b.unsafe_to_char())
    }
    let addr_opt = Some(@socket.Addr::parse(sb.to_string()[:])) catch {
      _ => None
    }
    match addr_opt {
      Some(addr) => Some((addr, raw[4 + alen + 16:].to_owned()))
      None => None
    }
  } else {
    None
  }
}
