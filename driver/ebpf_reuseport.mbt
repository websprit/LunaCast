///|
/// Native Linux `SO_ATTACH_REUSEPORT_EBPF` (`BPF_PROG_TYPE_SK_REUSEPORT`) kernel steering manager
/// and cross-platform eBPF bytecode VM self-test bindings.

///|
extern "c" fn ffi_ebpf_bytecode_selftest() -> Int32 = "lunacast_ebpf_bytecode_selftest"

///|
#borrow(sock_name_ascii, auth_token32, out_err_arr)
extern "c" fn ffi_ebpf_create(
  node_id : Int32,
  worker_count : Int32,
  active_key : UInt64,
  active_rot : Int32,
  prev_key : UInt64,
  prev_rot : Int32,
  has_prev : Int32,
  sock_name_ascii : Bytes,
  sock_name_len : Int32,
  auth_token32 : Bytes,
  out_err_arr : FixedArray[Int32],
) -> UInt64 = "lunacast_ebpf_create"

///|
extern "c" fn ffi_ebpf_close(handle : UInt64) -> Unit = "lunacast_ebpf_close"

///|
extern "c" fn ffi_ebpf_attach_local_fd(
  handle : UInt64,
  slot : Int32,
  udp_fd : Int32,
) -> Int32 = "lunacast_ebpf_attach_local_fd"

///|
extern "c" fn ffi_ebpf_poll_accept_worker(handle : UInt64) -> Int32 = "lunacast_ebpf_poll_accept_worker"

///|
extern "c" fn ffi_ebpf_set_worker_alive(
  handle : UInt64,
  slot : Int32,
  alive : Int32,
) -> Int32 = "lunacast_ebpf_set_worker_alive"

///|
extern "c" fn ffi_ebpf_set_draining(handle : UInt64, draining : Int32) -> Int32 = "lunacast_ebpf_set_draining"

///|
#borrow(sock_name_ascii, auth_token32)
extern "c" fn ffi_ebpf_send_worker_fd(
  sock_name_ascii : Bytes,
  sock_name_len : Int32,
  slot : Int32,
  udp_fd : Int32,
  auth_token32 : Bytes,
) -> Int32 = "lunacast_ebpf_send_worker_fd"

///|
fn ascii_string_to_bytes(s : String) -> Bytes {
  FixedArray::makei(s.length(), i => {
    (s.code_unit_at(i).to_int() & 0xFF).to_byte()
  }).unsafe_reinterpret_as_bytes()
}

///|
fn format_ebpf_errno(code : Int32) -> String {
  let pos = if code < 0 { -code } else { code }
  if pos == 1 || pos == 13 {
    "CAP_BPF / CAP_NET_ADMIN privilege required (errno=\{pos})"
  } else if pos == 38 || pos == 45 || pos == 95 || pos == 102 {
    "Linux kernel SO_ATTACH_REUSEPORT_EBPF unsupported on this host (errno=\{pos})"
  } else {
    "kernel eBPF syscall error (errno=\{pos})"
  }
}

///|
/// Execute the cross-platform 64-bit eBPF VM verifier against the exact emitted `sk_reuseport`
/// instruction stream. Returns the positive instruction count on pass, or `<= 0` on failure.
pub fn ebpf_bytecode_selftest() -> Int32 {
  ffi_ebpf_bytecode_selftest()
}

///|
#cfg(not(platform="windows"))
pub fn udp_server_raw_fd(srv : @socket.UdpServer) -> Int32 {
  srv.fd()
}

///|
#cfg(platform="windows")
pub fn udp_server_raw_fd(_srv : @socket.UdpServer) -> Int32 {
  -1
}

///|
pub struct EbpfSteering {
  priv mut handle : UInt64
}

///|
pub fn EbpfSteering::try_create(
  node_id~ : UInt16,
  worker_count~ : Int32,
  secret~ : @cid.CidSecret,
  prev_secret? : @cid.CidSecret,
  sock_name~ : String = "",
  auth_token~ : Bytes = b"",
) -> Result[EbpfSteering, String] {
  if !sock_name.is_empty() && auth_token.length() < 32 {
    return Err("ebpf SCM_RIGHTS socket requires a 32-byte authentication token")
  }
  let (prev_k, prev_r, has_p) = match prev_secret {
    Some(ps) => (ps.key, ps.config_rotation.to_int(), 1)
    None => (0UL, 0, 0)
  }
  let name_bytes = ascii_string_to_bytes(sock_name)
  let padded_tok = if auth_token.length() >= 32 {
    auth_token
  } else {
    Bytes::make(32, b'\x00')
  }
  let err_box : FixedArray[Int32] = [0]
  let h = ffi_ebpf_create(
    node_id.to_int(),
    worker_count,
    secret.key,
    secret.config_rotation.to_int(),
    prev_k,
    prev_r,
    has_p,
    name_bytes,
    name_bytes.length(),
    padded_tok,
    err_box,
  )
  if h == 0UL {
    Err(format_ebpf_errno(err_box[0]))
  } else {
    Ok({ handle: h, })
  }
}

///|
pub fn EbpfSteering::attach_local_fd(
  self : EbpfSteering,
  slot : Int32,
  udp_fd : Int32,
) -> Result[Unit, String] {
  if self.handle == 0UL {
    return Err("ebpf steering handle already closed")
  }
  let rc = ffi_ebpf_attach_local_fd(self.handle, slot, udp_fd)
  if rc == 0 {
    Ok(())
  } else {
    Err(format_ebpf_errno(rc))
  }
}

///|
/// Non-blocking poll for one child worker `SCM_RIGHTS` registration:
/// - `>= 0`: worker slot registered into `BPF_MAP_TYPE_REUSEPORT_SOCKARRAY`
/// - `-1`: no pending worker registration right now
/// - `< -1`: transport / verification error
pub fn EbpfSteering::poll_accept_worker(self : EbpfSteering) -> Int32 {
  if self.handle == 0UL {
    -2
  } else {
    ffi_ebpf_poll_accept_worker(self.handle)
  }
}

///|
pub fn EbpfSteering::set_worker_alive(
  self : EbpfSteering,
  slot : Int32,
  alive : Bool,
) -> Unit {
  if self.handle != 0UL {
    ignore(
      ffi_ebpf_set_worker_alive(self.handle, slot, if alive { 1 } else { 0 }),
    )
  }
}

///|
pub fn EbpfSteering::set_draining(self : EbpfSteering, draining : Bool) -> Unit {
  if self.handle != 0UL {
    ignore(ffi_ebpf_set_draining(self.handle, if draining { 1 } else { 0 }))
  }
}

///|
pub fn EbpfSteering::close(self : EbpfSteering) -> Unit {
  if self.handle != 0UL {
    let h = self.handle
    self.handle = 0UL
    ffi_ebpf_close(h)
  }
}

///|
pub fn ebpf_send_worker_fd(
  sock_name : String,
  slot : Int32,
  udp_fd : Int32,
  auth_token : Bytes,
) -> Result[Unit, String] {
  if sock_name.is_empty() || auth_token.length() < 32 || udp_fd < 0 {
    return Err("invalid ebpf worker fd registration parameters")
  }
  let name_bytes = ascii_string_to_bytes(sock_name)
  let rc = ffi_ebpf_send_worker_fd(
    name_bytes,
    name_bytes.length(),
    slot,
    udp_fd,
    auth_token,
  )
  if rc == 0 {
    Ok(())
  } else {
    Err(format_ebpf_errno(rc))
  }
}
