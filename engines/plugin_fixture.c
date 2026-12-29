/* A deterministic test of the v1 host ABI, never distributed as an engine.
 * Bind a real ephemeral loopback port. Emit a known sequence of events,
 * including a refused connection, one idle tick, then a graceful drain. */
#include "lc_quic.h"
#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

typedef struct {
  int fd, tick, cc, rejected, reloaded;
  uint16_t port;
  size_t queued;
} fixture;

static int pem(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return 0;
  char line[128];
  int ok = fgets(line, sizeof line, f) && !strncmp(line, "-----BEGIN ", 11);
  fclose(f);
  return ok;
}

static void *start(const char *host, uint16_t port, const char *cert,
                   const char *key, int cc, char *error, size_t cap) {
  if (strcmp(host, "127.0.0.1") || port || !pem(cert) || !pem(key)) {
    snprintf(error, cap, "expected a loopback endpoint and two PEM files");
    return NULL;
  }
  fixture *s = calloc(1, sizeof *s);
  if (!s) return NULL;
  s->cc = cc;
  struct sockaddr_in addr = {0};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  socklen_t len = sizeof addr;
  s->fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (s->fd < 0 || bind(s->fd, (struct sockaddr *)&addr, len) ||
      getsockname(s->fd, (struct sockaddr *)&addr, &len)) {
    if (s->fd >= 0) close(s->fd);
    free(s);
    return NULL;
  }
  s->port = ntohs(addr.sin_port);
  return s;
}

static uint16_t bound_port(void *server) { return ((fixture *)server)->port; }

static void destroy(void *server) {
  fixture *s = server;
  close(s->fd);
  free(s);
}

static int reload(void *server, const char *cert, const char *key) {
  if (!pem(cert) || !pem(key)) return -1;
  ((fixture *)server)->reloaded = 1;
  return 0;
}

static int poll_events(void *server, uint64_t now, lc_emit emit, void *ctx) {
  (void)now;
  fixture *s = server;
  if (s->cc == 2) return -1;
  switch (++s->tick) {
    case 1:
      emit(ctx, LC_CONNECTED, 1, 0, 0, (const uint8_t *)"moqt-23", 7);
      emit(ctx, LC_DATA, 1, 6, 1, (const uint8_t *)"request", 7);
      emit(ctx, LC_CONNECTED, 2, 0, 0, (const uint8_t *)"h3", 2);
      break;
    case 2: break;
    case 3:
      if (!s->rejected || !s->reloaded || s->queued != 5) return -1;
      s->queued = 0;
      emit(ctx, LC_DATAGRAM, 1, 0, 0, (const uint8_t *)"ack", 3);
      break;
    case 4:
      emit(ctx, LC_CLOSED, 1, 0, 42, NULL, 0);
      break;
    default: return -1;
  }
  return 0;
}

static int send_frame(void *server, int op, uint64_t conn, uint64_t sid,
                      uint64_t code, const uint8_t *data, size_t len) {
  fixture *s = server;
  if (op == LC_CLOSE && conn == 2) s->rejected = 1;
  if (op == LC_WRITE && conn == 1 && sid == 3 && code == 1 &&
      len == 5 && !memcmp(data, "reply", 5)) s->queued += len;
  return 0;
}

static uint64_t buffered(void *server, uint64_t conn, uint64_t sid) {
  return conn == 1 && sid == 3 ? ((fixture *)server)->queued : 0;
}

static uint64_t sample(void *server, uint64_t conn, int key) {
  (void)server;
  return conn == 1 ? (uint64_t)key * 10 : 0;
}

const lc_quic_v1 *lc_quic_plugin(void) {
  static const lc_quic_v1 plugin = {
    .abi = 1, .name = "msquic", .start = start, .port = bound_port,
    .poll = poll_events, .send = send_frame, .buffered = buffered,
    .destroy = destroy, .stat = sample, .reload = reload
  };
  return &plugin;
}
