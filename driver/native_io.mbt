///|
/// The portable build replaces this file, native_sock and packet_cipher
/// with MoonBit code in its own source tree.
let native_io_supported : Bool = true

///|
/// Private bindings to engine_stub.c. No MoonBit callback runs on a QUIC
/// worker thread. All foreign pointers are invalidated before dlclose.
#borrow(host, cert, key)
extern "c" fn plugin_open(
  engine : Int32,
  host : Bytes,
  port : Int32,
  cc : Int32,
  cert : Bytes,
  key : Bytes,
) -> UInt64 = "lc_open"

///|
extern "c" fn plugin_port(raw : UInt64) -> Int32 = "lc_port"

///|
extern "c" fn plugin_error(raw : UInt64) -> Bytes = "lc_error"

///|
#borrow(cert, key)
extern "c" fn plugin_reload(raw : UInt64, cert : Bytes, key : Bytes) -> Int32 = "lc_reload"

///|
extern "c" fn plugin_poll(raw : UInt64, now_us : Int64) -> Int32 = "lc_poll"

///|
extern "c" fn plugin_kind(raw : UInt64) -> Int32 = "lc_kind"

///|
extern "c" fn plugin_conn(raw : UInt64) -> UInt64 = "lc_conn"

///|
extern "c" fn plugin_stream(raw : UInt64) -> UInt64 = "lc_stream"

///|
extern "c" fn plugin_code(raw : UInt64) -> UInt64 = "lc_code"

///|
extern "c" fn plugin_pop(raw : UInt64) -> Bytes = "lc_pop"

///|
#borrow(data)
extern "c" fn plugin_send(
  raw : UInt64,
  op : Int32,
  conn : UInt64,
  sid : UInt64,
  code : UInt64,
  data : Bytes,
) -> Int32 = "lc_send"

///|
extern "c" fn plugin_buffered(
  raw : UInt64,
  conn : UInt64,
  sid : UInt64,
) -> UInt64 = "lc_buffered"

///|
extern "c" fn plugin_stat(raw : UInt64, conn : UInt64, key : Int32) -> UInt64 = "lc_stat"

///|
extern "c" fn plugin_dispose(raw : UInt64) -> Unit = "lc_dispose"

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
extern "c" fn ffi_udp_prepare(fd : Int32) -> Bool = "lunacast_udp_prepare"

///|
#borrow(packets, peers)
extern "c" fn ffi_udp_send_batch(
  fd : Int32,
  packets : FixedArray[Bytes],
  peers : FixedArray[@socket.Addr],
  count : Int32,
) -> Int32 = "lunacast_udp_send_batch"

///|
#borrow(buf, peer)
extern "c" fn ffi_udp_recv_now(
  fd : Int32,
  buf : FixedArray[Byte],
  peer : FixedArray[@socket.Addr],
) -> Int32 = "lunacast_udp_recv_now"
