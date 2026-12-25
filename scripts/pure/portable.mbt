///|
/// Portable implementations for the driver's private I/O boundary.
/// The regular build never imports this file.
let native_io_supported : Bool = false

///|
fn ffi_addr_eq(a : @socket.Addr, b : @socket.Addr) -> Bool {
  if a.is_ipv6() != b.is_ipv6() || a.port() != b.port() {
    return false
  }
  // The socket library renders the IPv6 scope but never the BSD padding.
  if a.is_ipv6() {
    a.to_string() == b.to_string()
  } else {
    a.ip() == b.ip()
  }
}

///|
/// A process-local lookup key. Only full address equality identifies a peer.
pub fn addr_hash64(addr : @socket.Addr) -> UInt64 {
  let mut n = if addr.is_ipv6() {
    let mut h = 0xCBF29CE484222325UL
    for byte in @utf8.encode(addr.to_string()) {
      h = (h ^ byte.to_uint64()) * 0x100000001B3UL
    }
    h
  } else {
    (addr.ip().to_uint64() << 16) | addr.port().to_uint64()
  }
  n += 0x9E3779B97F4A7C15UL
  n = (n ^ (n >> 30)) * 0xBF58476D1CE4E5B9UL
  n = (n ^ (n >> 27)) * 0x94D049BB133111EBUL
  n ^ (n >> 31)
}

///|
/// None selects MoonQUIC's built-in packet protection for every connection.
fn packet_cipher_available() -> Bool {
  false
}

///|
fn prepare_packet_cipher(_keys : @crypto.Keys) -> @crypto.Suite? {
  None
}

///|
/// No raw socket fast path. The driver calls UdpServer.recvfrom and sendto.
fn ffi_udp_prepare(_fd : Int32) -> Bool {
  false
}

///|
fn ffi_udp_send_batch(
  _fd : Int32,
  _packets : FixedArray[Bytes],
  _peers : FixedArray[@socket.Addr],
  _count : Int32,
) -> Int32 {
  -1
}

///|
fn ffi_udp_recv_now(
  _fd : Int32,
  _buf : FixedArray[Byte],
  _peer : FixedArray[@socket.Addr],
) -> Int32 {
  -1
}

///|
/// No steering handle can be created. Report unsupported for direct probes.
fn ffi_ebpf_bytecode_selftest() -> Int32 {
  -1
}

///|
fn ffi_ebpf_create(
  _node : Int32,
  _workers : Int32,
  _key : UInt64,
  _rot : Int32,
  _prev : UInt64,
  _prev_rot : Int32,
  _has_prev : Int32,
  _name : Bytes,
  _len : Int32,
  _auth : Bytes,
  _err : FixedArray[Int32],
) -> UInt64 {
  0UL
}

///|
fn ffi_ebpf_send_worker_fd(
  _name : Bytes,
  _len : Int32,
  _slot : Int32,
  _fd : Int32,
  _auth : Bytes,
) -> Int32 {
  -38
}

///|
fn ffi_ebpf_attach_local_fd(_h : UInt64, _slot : Int32, _fd : Int32) -> Int32 {
  -38
}

///|
fn ffi_ebpf_poll_accept_worker(_h : UInt64) -> Int32 {
  -38
}

///|
fn ffi_ebpf_set_worker_alive(
  _h : UInt64,
  _slot : Int32,
  _alive : Int32,
) -> Int32 {
  -38
}

///|
fn ffi_ebpf_set_draining(_h : UInt64, _draining : Int32) -> Int32 {
  -38
}

///|
fn ffi_ebpf_close(_h : UInt64) -> Unit {
  ()
}

///|
/// run_server_transport rejects foreign engines before resolving any plugin.
fn plugin_open(
  _engine : Int32,
  _host : Bytes,
  _port : Int32,
  _cc : Int32,
  _cert : Bytes,
  _key : Bytes,
) -> UInt64 {
  0UL
}

///|
fn plugin_port(_h : UInt64) -> Int32 {
  -1
}

///|
fn plugin_error(_h : UInt64) -> Bytes {
  b"no native QUIC plugins"
}

///|
fn plugin_reload(_h : UInt64, _cert : Bytes, _key : Bytes) -> Int32 {
  0
}

///|
fn plugin_poll(_h : UInt64, _us : Int64) -> Int32 {
  -1
}

///|
fn plugin_kind(_h : UInt64) -> Int32 {
  0
}

///|
fn plugin_conn(_h : UInt64) -> UInt64 {
  0UL
}

///|
fn plugin_stream(_h : UInt64) -> UInt64 {
  0UL
}

///|
fn plugin_code(_h : UInt64) -> UInt64 {
  0UL
}

///|
fn plugin_pop(_h : UInt64) -> Bytes {
  b""
}

///|
fn plugin_send(
  _h : UInt64,
  _op : Int32,
  _conn : UInt64,
  _sid : UInt64,
  _code : UInt64,
  _data : Bytes,
) -> Int32 {
  -1
}

///|
fn plugin_buffered(_h : UInt64, _conn : UInt64, _sid : UInt64) -> UInt64 {
  0UL
}

///|
fn plugin_stat(_h : UInt64, _conn : UInt64, _key : Int32) -> UInt64 {
  0UL
}

///|
fn plugin_dispose(_h : UInt64) -> Unit {
  ()
}
