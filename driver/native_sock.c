#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <moonbit.h>

#if defined(__GNUC__) || defined(__clang__)
// Force line-buffered stdout & unbuffered stderr when running under non-TTY pipes
// (Kubernetes `kubectl logs`, Docker container runtime, systemd journald).
__attribute__((constructor))
static void lunacast_init_stdio_buffering(void) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  setvbuf(stderr, NULL, _IONBF, 0);
}
#endif

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

static inline uint16_t lunacast_be16(const void *p) {
  const uint8_t *b = (const uint8_t *)p;
  return (uint16_t)(((uint16_t)b[0] << 8) | (uint16_t)b[1]);
}

static inline uint32_t lunacast_be32(const void *p) {
  const uint8_t *b = (const uint8_t *)p;
  return ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) |
         ((uint32_t)b[2] << 8) | (uint32_t)b[3];
}

static inline uint64_t lunacast_splitmix64(uint64_t x) {
  uint64_t z = x + 0x9E3779B97F4A7C15ULL;
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
  return z ^ (z >> 31);
}

MOONBIT_FFI_EXPORT
int32_t lunacast_addr_eq(const void *a_ptr, const void *b_ptr) {
  if (a_ptr == b_ptr) {
    return 1;
  }
  const struct sockaddr *sa = (const struct sockaddr *)a_ptr;
  const struct sockaddr *sb = (const struct sockaddr *)b_ptr;
  if (sa->sa_family != sb->sa_family) {
    return 0;
  }
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *ia = (const struct sockaddr_in *)sa;
    const struct sockaddr_in *ib = (const struct sockaddr_in *)sb;
    return (ia->sin_port == ib->sin_port &&
            ia->sin_addr.s_addr == ib->sin_addr.s_addr)
               ? 1
               : 0;
  }
  if (sa->sa_family == AF_INET6) {
    const struct sockaddr_in6 *ia6 = (const struct sockaddr_in6 *)sa;
    const struct sockaddr_in6 *ib6 = (const struct sockaddr_in6 *)sb;
    return (ia6->sin6_port == ib6->sin6_port &&
            ia6->sin6_scope_id == ib6->sin6_scope_id &&
            memcmp(&ia6->sin6_addr, &ib6->sin6_addr, 16) == 0)
               ? 1
               : 0;
  }
  return 0;
}

MOONBIT_FFI_EXPORT
uint64_t lunacast_addr_hash64(const void *addr_ptr) {
  const struct sockaddr *sa = (const struct sockaddr *)addr_ptr;
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *ia = (const struct sockaddr_in *)sa;
    uint64_t ip = (uint64_t)lunacast_be32(&ia->sin_addr.s_addr);
    uint64_t port = (uint64_t)lunacast_be16(&ia->sin_port);
    return lunacast_splitmix64((ip << 16) | port);
  }
  if (sa->sa_family == AF_INET6) {
    const struct sockaddr_in6 *ia6 = (const struct sockaddr_in6 *)sa;
    uint64_t hi = 0;
    uint64_t lo = 0;
    memcpy(&hi, ia6->sin6_addr.s6_addr, 8);
    memcpy(&lo, ia6->sin6_addr.s6_addr + 8, 8);
    uint64_t meta = ((uint64_t)ia6->sin6_scope_id << 16) |
                    (uint64_t)lunacast_be16(&ia6->sin6_port);
    uint64_t h = lunacast_splitmix64(hi ^ 0xA5A55A5AC3C33C3CULL);
    h = lunacast_splitmix64(h ^ lo);
    return lunacast_splitmix64(h ^ meta);
  }
  return 0;
}
