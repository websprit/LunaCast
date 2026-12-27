#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "../engines/lc_quic.h"
#include <moonbit.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <dlfcn.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#ifdef __linux__
#include <sys/mman.h>
#endif
#endif

/* Only the MoonBit event loop enters this bridge. Plugins must marshal
 * worker-thread callbacks into poll(), which copies each borrowed buffer once. */
typedef struct event {
  struct event *next;
  uint64_t conn, stream, code;
  int kind;
  moonbit_bytes_t data;
} event;

typedef struct {
  void *lib, *server;
  const lc_quic_v1 *api;
  event *head, *tail;
  size_t budget;
  // Bound overflow tracking independently of the data budget. All plugins
  // cap active peers at or below the public listener limit of 16384.
  uint64_t overflow[32768];
  size_t overflow_count;
  int failed;
  char err[512];
} listener;

#define L ((listener *)(uintptr_t)handle)
static void emit(void *ctx, int kind, uint64_t conn, uint64_t stream,
                 uint64_t code, const uint8_t *data, size_t len) {
  listener *l = ctx;
  if (l->failed) return;
  if (!conn || kind < LC_CONNECTED || kind > LC_CLOSED || (len && !data)) {
    l->failed = 1;
    return;
  }
  // Once any part of an ordered stream has been rejected, a later,
  // smaller fragment must never be delivered across the resulting gap.
  size_t slot = conn % 32768;
  if (l->overflow_count) {
    while (l->overflow[slot] && l->overflow[slot] != conn)
      slot = (slot + 1) % 32768;
    if (l->overflow[slot]) return;
  }
  if (len > l->budget || l->budget - len < sizeof(event)) {
    // Never call back into a plugin from its own poll. Close only the
    // affected connections after it returns, preserving all other sessions.
    l->overflow[slot] = conn;
    if (++l->overflow_count == 32768) l->failed = 1;
    return;
  }
  event *e = calloc(1, sizeof *e);
  if (!e) { l->failed = 1; return; }
  l->budget -= sizeof *e + len;
  e->kind = kind;
  e->conn = conn;
  e->stream = stream;
  e->code = code;
  e->data = moonbit_make_bytes_raw((int32_t)len);
  if (len) memcpy(e->data, data, len);
  if (l->tail) l->tail->next = e;
  else l->head = e;
  l->tail = e;
}

#ifndef _WIN32
static int put_pem(int fd, moonbit_bytes_t bytes) {
  if (fd < 0) return -1;
  size_t len = Moonbit_array_length(bytes);
  while (len) {
    ssize_t n = write(fd, bytes, len);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return -1;
    len -= n;
    bytes += n;
  }
  return 0;
}

static int credentials(listener *l, const char *host, int port, int cc,
                       moonbit_bytes_t cert, moonbit_bytes_t key) {
  char crt[64], pk[64];
  int ok = 0;
#ifdef __linux__
  // Keep the private key off disk, including in read-only Kubernetes Pods.
  int cfd = memfd_create("lc-cert", MFD_CLOEXEC);
  int kfd = memfd_create("lc-key", MFD_CLOEXEC);
  snprintf(crt, sizeof crt, "/proc/self/fd/%d", cfd);
  snprintf(pk, sizeof pk, "/proc/self/fd/%d", kfd);
#else
  char dir[] = "/tmp/lunacast-XXXXXX";
  if (!mkdtemp(dir)) {
    snprintf(l->err, sizeof l->err, "cannot create temporary TLS directory: %s", strerror(errno));
    return 0;
  }
  snprintf(crt, sizeof crt, "%s/cert.pem", dir);
  snprintf(pk, sizeof pk, "%s/key.pem", dir);
  int cfd = open(crt, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
  int kfd = open(pk, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
#endif
  if (put_pem(cfd, cert) || put_pem(kfd, key)) {
    snprintf(l->err, sizeof l->err, "cannot write temporary TLS credentials");
  } else if (host) {
    l->server = l->api->start(host, port, crt, pk, cc, l->err, sizeof l->err);
    ok = l->server != NULL;
  } else {
    ok = l->api->reload && l->api->reload(l->server, crt, pk) == 0;
  }
  if (kfd >= 0) close(kfd);
  if (cfd >= 0) close(cfd);
#ifndef __linux__
  unlink(pk);
  unlink(crt);
  rmdir(dir);
#endif
  return ok;
}
#endif

MOONBIT_FFI_EXPORT
uint64_t lc_open(int32_t id, moonbit_bytes_t addr, int32_t port, int32_t cc,
                 moonbit_bytes_t cert, moonbit_bytes_t key) {
  listener *l = calloc(1, sizeof *l);
  if (!l) return 0;
#ifdef _WIN32
  (void)id; (void)addr; (void)port; (void)cc; (void)cert; (void)key;
  snprintf(l->err, sizeof l->err, "QUIC plugins are unsupported on Windows");
#else
  const char *names[] = { "msquic", "quiche", "picoquic" };
  if (id < 0 || id > 2) goto done;
  const char *name = names[id];
  char path[4096], host[128] = {0};
  if (Moonbit_array_length(addr) >= (int)sizeof host) goto done;
  memcpy(host, addr, Moonbit_array_length(addr));
  const char *dir = getenv("LUNACAST_QUIC_PLUGIN_DIR");
  if (!dir) dir = "/usr/local/lib/lunacast";
  if (*dir != '/' || snprintf(path, sizeof path, "%s/%s/liblc_%s.so", dir, name, name) >= (int)sizeof path) {
    snprintf(l->err, sizeof l->err, "invalid absolute LUNACAST_QUIC_PLUGIN_DIR");
    goto done;
  }
  l->lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!l->lib) {
    snprintf(l->err, sizeof l->err, "%s", dlerror());
    goto done;
  }
  const lc_quic_v1 *(*entry)(void) = (const lc_quic_v1 *(*)(void))dlsym(l->lib, "lc_quic_plugin");
  const lc_quic_v1 *api = entry ? entry() : NULL;
  if (!api || api->abi != 1 || !api->name || strcmp(api->name, name) ||
      !api->start || !api->destroy || !api->port || !api->poll || !api->send || !api->buffered) {
    snprintf(l->err, sizeof l->err, "%s plugin ABI mismatch", name);
    goto done;
  }
  l->api = api;
  credentials(l, host, port, cc, cert, key);
done:
#endif
  return (uintptr_t)l;
}

MOONBIT_FFI_EXPORT
int32_t lc_port(uint64_t handle) { return L->server ? L->api->port(L->server) : 0; }
MOONBIT_FFI_EXPORT
moonbit_bytes_t lc_error(uint64_t handle) {
  L->err[sizeof L->err - 1] = 0;
  size_t n = strlen(L->err);
  moonbit_bytes_t bytes = moonbit_make_bytes_raw((int32_t)n);
  if (n) memcpy(bytes, L->err, n);
  return bytes;
}

MOONBIT_FFI_EXPORT
int32_t lc_reload(uint64_t handle, moonbit_bytes_t cert, moonbit_bytes_t key) {
#ifndef _WIN32
  return credentials(L, NULL, 0, 0, cert, key);
#else
  (void)handle; (void)cert; (void)key;
  return 0;
#endif
}

MOONBIT_FFI_EXPORT
int32_t lc_poll(uint64_t handle, int64_t now) {
  L->budget = 32u << 20;
  if (L->api->poll(L->server, now, emit, L) || L->failed) return -1;
  if (L->overflow_count) {
    L->budget = sizeof(event) * L->overflow_count;
    for (size_t i = 0; i < 32768; ++i) {
      uint64_t id = L->overflow[i];
      if (!id) continue;
      L->overflow[i] = 0;
      L->api->send(L->server, LC_CLOSE, id, 0, 1, NULL, 0);
      emit(L, LC_CLOSED, id, 0, 1, NULL, 0);
    }
    L->overflow_count = 0;
  }
  return L->failed ? -1 : 0;
}
MOONBIT_FFI_EXPORT
int32_t lc_kind(uint64_t handle) { return L->head ? L->head->kind : 0; }
MOONBIT_FFI_EXPORT
uint64_t lc_conn(uint64_t handle) { return L->head->conn; }
MOONBIT_FFI_EXPORT
uint64_t lc_stream(uint64_t handle) { return L->head->stream; }
MOONBIT_FFI_EXPORT
uint64_t lc_code(uint64_t handle) { return L->head->code; }
MOONBIT_FFI_EXPORT
moonbit_bytes_t lc_pop(uint64_t handle) {
  event *e = L->head;
  moonbit_bytes_t data = e->data;
  L->head = e->next;
  if (!L->head) L->tail = NULL;
  free(e);
  return data;
}
MOONBIT_FFI_EXPORT
int32_t lc_send(uint64_t handle, int32_t op, uint64_t conn, uint64_t stream,
                uint64_t code, moonbit_bytes_t bytes) {
  return L->api->send(L->server, op, conn, stream, code, bytes, Moonbit_array_length(bytes));
}
MOONBIT_FFI_EXPORT
uint64_t lc_buffered(uint64_t handle, uint64_t conn, uint64_t stream) {
  return L->api->buffered(L->server, conn, stream);
}
MOONBIT_FFI_EXPORT
uint64_t lc_stat(uint64_t handle, uint64_t conn, int32_t key) {
  return L->api->stat ? L->api->stat(L->server, conn, key) : 0;
}
MOONBIT_FFI_EXPORT
void lc_dispose(uint64_t handle) {
  if (L->server) L->api->destroy(L->server);
  while (L->head) moonbit_decref(lc_pop(handle));
#ifndef _WIN32
  if (L->lib) dlclose(L->lib);
#endif
  free(L);
}
