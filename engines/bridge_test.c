// Compile this file alone against the MoonBit runtime (see docs/quic-engines.md).
#include "../driver/engine_stub.c"
#include <assert.h>

// In a MoonBit executable this entry point is supplied by the generated C.
_Noreturn void moonbit_panic(void) { abort(); }

static int closed;
static int input(void *server, uint64_t now, lc_emit callback, void *ctx) {
  (void)server;
  (void)now;
  const uint8_t p[] = {7, 9};
  listener *l = ctx;
  l->budget = 2 * (sizeof(event) + 1);
  callback(ctx, LC_DATA, 1, 2, 0, p, 1);
  callback(ctx, LC_DATA, 1, 2, 0, p, 2); // cannot fit
  callback(ctx, LC_DATA, 1, 2, 1, p, 1); // fits but would skip bytes
  callback(ctx, LC_DATA, 32769, 2, 1, p, 1); // collision, healthy peer
  return 0;
}
static int drop(void *s, int op, uint64_t id, uint64_t sid, uint64_t code,
                const uint8_t *buf, size_t len) {
  (void)s; (void)sid; (void)code; (void)buf; (void)len;
  assert(op == LC_CLOSE && id == 1);
  ++closed;
  return 0;
}
int main(void) {
  const lc_quic_v1 api = {.poll = input, .send = drop};
  listener *l = calloc(1, sizeof *l);
  assert(l);
  l->api = &api;
  uint64_t handle = (uintptr_t)l;
  for (int i = 1; i <= 2; ++i) {
    assert(lc_poll(handle, i) == 0 && closed == i);
    assert(lc_kind(handle) == LC_DATA && lc_conn(handle) == 1);
    moonbit_decref(lc_pop(handle));
    assert(lc_kind(handle) == LC_DATA && lc_conn(handle) == 32769);
    moonbit_decref(lc_pop(handle));
    assert(lc_kind(handle) == LC_CLOSED && lc_conn(handle) == 1);
    moonbit_decref(lc_pop(handle));
    assert(lc_kind(handle) == 0);
  }
  lc_dispose(handle);
}
