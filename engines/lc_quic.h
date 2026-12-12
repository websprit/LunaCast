#ifndef LC_QUIC_H
#define LC_QUIC_H
#include <stddef.h>
#include <stdint.h>
// LunaCast native QUIC server plugin v1. Poll and all calls are serialized.
// No MoonBit pointers cross threads. Buffers borrowed until call returns.
// Events delivered synchronously ONLY inside poll. Connection ids are
// stable nonzero integers per listener, stream ids are QUIC wire ids.
// Do not deliver any data until CONNECTED, or after CLOSED.
enum { LC_CONNECTED=1, LC_DATA, LC_RESET, LC_STOPPED, LC_DATAGRAM, LC_CLOSED };
enum { LC_WRITE=1, LC_ABORT, LC_STOP, LC_SEND_DGRAM, LC_CLOSE };
typedef void (*lc_emit)(void *ctx, int event, uint64_t conn, uint64_t stream,
                        uint64_t code, const uint8_t *data, size_t len);
// CONNECTED data = negotiated ALPN bytes (h3 or moqt-23); DATA code = fin (0/1).
// WRITE code = fin. Incoming stream data must be in order, FIN exactly once.
// Server initiates bidi and uni streams starting at 1 and 3 respectively, increasing by 4.
// Configure H3 DATAGRAM, >=256 peer bidi and >=1024 uni streams, 60s idle.
// Host is literal IPv4 or IPv6, no brackets. cert and key are PEM file paths.
// cc: 0 = engine default, 1 = BBR, 2 = Reno, 3 = Cubic. Fail if unsupported.
// tick now_us is monotonic, poll is nonblocking and returns 0 on success. send never invokes emit.
// send returns 0 if accepted (queue on transient flow control), +1 if
// LC_WRITE raced stream shutdown, <0 on fatal error. buffered reports
// local unsent + unacked where available.
typedef struct {
 uint32_t abi;
 const char *name;
 void *(*start)(const char *host, uint16_t port, const char *cert,
                const char *key, int cc, char *err, size_t errcap);
 int (*poll)(void *server, uint64_t now_us, lc_emit emit, void *ctx);
 int (*send)(void *server, int op, uint64_t conn, uint64_t stream,
             uint64_t code, const uint8_t *data, size_t len);
 uint64_t (*buffered)(void *server, uint64_t conn, uint64_t stream);
 void (*destroy)(void *server);
 // Optional. keys 1=rtt_us 2=cwnd_bytes 3=inflight_bytes 4=pacing_bps 5=pto_count.
 uint64_t (*stat)(void *server, uint64_t conn, int key);
 // Optional. Atomically reload credentials for future handshakes.
 int (*reload)(void *server, const char *cert, const char *key);
 uint16_t (*port)(void *server); // Actual bound port, including for port 0.
} lc_quic_v1;
const lc_quic_v1 *lc_quic_plugin(void);
#endif
