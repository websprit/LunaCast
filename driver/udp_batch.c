#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <moonbit.h>
#include <stdint.h>

#ifdef __linux__
#include <errno.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#endif

// No user-space backlog. Allow the socket to absorb a short ACK burst from
// many receivers. Linux caps the request at rmem_max and doubles the value
// reported by getsockopt. Leave an already large receive buffer alone.
MOONBIT_FFI_EXPORT
int32_t lunacast_udp_prepare(int32_t fd) {
#ifdef __linux__
  if (fd < 0) return 0;
  int current;
  socklen_t len = sizeof current;
  const int request = 2 * 1024 * 1024;
  if (getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &current, &len) == 0 &&
      current < request)
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &request, sizeof request);
  return 1;
#else
  (void)fd;
  return 0;
#endif
}

// Return the accepted prefix. On a short write Linux only reports a count.
// The caller retries the suffix via the async socket, which handles EAGAIN.
MOONBIT_FFI_EXPORT
int32_t lunacast_udp_send_batch(int32_t fd, moonbit_bytes_t *packets,
                               moonbit_bytes_t *peers, int32_t count) {
#ifdef __linux__
  enum { capacity = 16 };
  if (count <= 0 || count > capacity || count > Moonbit_array_length(packets) ||
      count > Moonbit_array_length(peers)) return -1;
  struct mmsghdr messages[capacity] = {0};
  struct iovec iov[capacity];
  for (int i = 0; i < count; i++) {
    iov[i].iov_base = packets[i];
    iov[i].iov_len = Moonbit_array_length(packets[i]);
    struct msghdr *header = &messages[i].msg_hdr;
    header->msg_name = peers[i];
    header->msg_namelen = Moonbit_array_length(peers[i]);
    header->msg_iov = &iov[i];
    header->msg_iovlen = 1;
  }
  int n = sendmmsg(fd, messages, (unsigned)count, MSG_DONTWAIT);
  if (n >= 0) return n;
  return errno == ENOSYS || errno == EPERM || errno == EOPNOTSUPP ? -1 : 0;
#else
  (void)fd; (void)packets; (void)peers; (void)count;
  return -1;
#endif
}

// Addr wraps a sockaddr in Bytes, as in moonbitlang/async/socket. A session
// may retain the peer, so replace the slot with a fresh value on every read.
MOONBIT_FFI_EXPORT
int32_t lunacast_udp_recv_now(int32_t fd, moonbit_bytes_t buf,
                             moonbit_bytes_t *peer) {
#ifdef __linux__
  if (Moonbit_array_length(peer) < 1) return -1;
  struct sockaddr_storage from;
  socklen_t len = sizeof from;
  ssize_t n = recvfrom(fd, buf, Moonbit_array_length(buf), MSG_DONTWAIT,
                       (struct sockaddr *)&from, &len);
  if (n < 0 || len > sizeof from) return -1;
  moonbit_bytes_t addr = moonbit_make_bytes_raw((int32_t)len);
  memcpy(addr, &from, len);
  moonbit_decref(peer[0]);
  peer[0] = addr;
  return (int32_t)n;
#else
  (void)fd; (void)buf; (void)peer;
  return -1;
#endif
}
