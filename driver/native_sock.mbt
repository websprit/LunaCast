///|
#borrow(a, b)
extern "c" fn ffi_addr_eq(a : @socket.Addr, b : @socket.Addr) -> Bool = "lunacast_addr_eq"

///|
#borrow(addr)
extern "c" fn ffi_addr_hash64(addr : @socket.Addr) -> UInt64 = "lunacast_addr_hash64"

///|
/// Zero-allocation 64-bit SplitMix64 hash over raw IPv4/IPv6 `sockaddr` bytes
/// (ignores BSD/macOS `sin_len` / `sin6_flowinfo` padding and never calls `Addr::to_string()`).
pub fn addr_hash64(addr : @socket.Addr) -> UInt64 {
  ffi_addr_hash64(addr)
}
