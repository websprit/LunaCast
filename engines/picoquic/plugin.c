#include "../lc_quic.h"
#include <arpa/inet.h>
#include <errno.h>
#include <openssl/pem.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "picoquic.h"
#include "picoquic_internal.h"
#include "picoquic_bbr1.h"
#include "picoquic_cubic.h"
#include "picoquic_newreno.h"

enum { MAX_PEERS = 4096, PACKET_BUDGET = 256, MAX_PENDING_DATAGRAMS = 256 };

typedef struct {
    picoquic_cnx_t *cnx;
    uint64_t id;
} peer;

typedef struct {
    picoquic_quic_t *quic;
    int fd;
    struct sockaddr_storage local;
    struct sockaddr_storage destination;
    uint8_t outgoing[PICOQUIC_MAX_PACKET_SIZE];
    size_t retry_len;
    uint64_t clock, last_tick, next_id;
    lc_emit emit;
    void *ctx;
    peer peers[MAX_PEERS];
} listener;

static picoquic_cnx_t *lookup(listener *s, uint64_t id)
{
    peer *p = &s->peers[id % MAX_PEERS];
    return p->id == id ? p->cnx : NULL;
}

static size_t select_alpn(picoquic_quic_t *q, picoquic_iovec_t *list, size_t count)
{
    (void)q;
    for (size_t i = 0; i < count; i++) {
        if ((list[i].len == 2 && !memcmp(list[i].base, "h3", 2)) ||
            (list[i].len == 7 && !memcmp(list[i].base, "moqt-23", 7)))
            return i;
    }
    return count;
}

static int on_event(picoquic_cnx_t *c, uint64_t stream, uint8_t *bytes,
                    size_t len, picoquic_call_back_event_t event,
                    void *context, void *stream_ctx)
{
    (void)stream_ctx;
    listener *s = picoquic_get_default_callback_context(picoquic_get_quic_ctx(c));
    if (!s->emit) return 0; // Destroying the listener.
    peer *p = context == s ? NULL : context;
    if (!p) {
        // TLS can deliver the first stream in the same packet as the handshake.
        if (event != picoquic_callback_ready && event != picoquic_callback_stream_data &&
            event != picoquic_callback_stream_fin && event != picoquic_callback_datagram &&
            event != picoquic_callback_stream_reset && event != picoquic_callback_stop_sending)
            return 0;
        const char *alpn = picoquic_tls_get_negotiated_alpn(c);
        if (!alpn) return -1;
        // The slot remains stable until the connection closes. New connections
        // always use a fresh ID, so queued writes cannot target a reused slot.
        for (int i = 0; i < MAX_PEERS; i++) {
            if (++s->next_id == 0) ++s->next_id;
            p = &s->peers[s->next_id % MAX_PEERS];
            if (!p->cnx) break;
        }
        if (p->cnx) return -1;
        p->cnx = c;
        p->id = s->next_id;
        picoquic_set_callback(c, on_event, p);
        picoquic_enable_keep_alive(c, 10000000);
        s->emit(s->ctx, LC_CONNECTED, p->id, 0, 0, (const uint8_t *)alpn, strlen(alpn));
    }

    switch (event) {
    case picoquic_callback_stream_data:
    case picoquic_callback_stream_fin:
        // ACK each receive batch before returning to the event loop. Otherwise
        // the adaptive ACK timer can stall an application-limited publisher.
        picoquic_set_ack_needed(c, s->clock, picoquic_packet_context_application, c->path[0], 1);
        s->emit(s->ctx, LC_DATA, p->id, stream, event == picoquic_callback_stream_fin, bytes, len);
        break;
    case picoquic_callback_stream_reset:
        s->emit(s->ctx, LC_RESET, p->id, stream, picoquic_get_remote_stream_error(c, stream), NULL, 0);
        break;
    case picoquic_callback_stop_sending: {
        picoquic_stream_head_t *st = picoquic_find_stream(c, stream);
        s->emit(s->ctx, LC_STOPPED, p->id, stream, st ? st->remote_stop_error : 0, NULL, 0);
        break;
    }
    case picoquic_callback_datagram:
        s->emit(s->ctx, LC_DATAGRAM, p->id, 0, 0, bytes, len);
        break;
    case picoquic_callback_stateless_reset:
    case picoquic_callback_close:
    case picoquic_callback_application_close: {
        uint64_t code = event == picoquic_callback_application_close ?
            picoquic_get_application_error(c) : picoquic_get_remote_error(c);
        picoquic_set_callback(c, NULL, NULL);
        p->cnx = NULL;
        s->emit(s->ctx, LC_CLOSED, p->id, 0, code, NULL, 0);
        break;
    }
    default:
        break;
    }
    return 0;
}

static void destroy(void *server)
{
    listener *s = server;
    if (!s) return;
    if (s->quic) picoquic_free(s->quic);
    if (s->fd >= 0) close(s->fd);
    free(s);
}

static int bind_socket(listener *s, const char *host, uint16_t port)
{
    struct sockaddr_in *v4 = (struct sockaddr_in *)&s->local;
    struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&s->local;
    socklen_t size;
    if (inet_pton(AF_INET, host, &v4->sin_addr) == 1) {
        v4->sin_family = AF_INET;
        v4->sin_port = htons(port);
        size = sizeof(*v4);
    } else if (inet_pton(AF_INET6, host, &v6->sin6_addr) == 1) {
        v6->sin6_family = AF_INET6;
        v6->sin6_port = htons(port);
        size = sizeof(*v6);
    } else {
        errno = EINVAL;
        return -1;
    }
    s->fd = socket(s->local.ss_family, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (s->fd < 0) return -1;
    int buffer = 4 * 1024 * 1024;
    setsockopt(s->fd, SOL_SOCKET, SO_RCVBUF, &buffer, sizeof(buffer));
    setsockopt(s->fd, SOL_SOCKET, SO_SNDBUF, &buffer, sizeof(buffer));
    if (bind(s->fd, (struct sockaddr *)&s->local, size)) return -1;
    return getsockname(s->fd, (struct sockaddr *)&s->local, &size);
}

static uint16_t bound_port(void *server)
{
    listener *s = server;
    return ntohs(s->local.ss_family == AF_INET ?
        ((struct sockaddr_in *)&s->local)->sin_port : ((struct sockaddr_in6 *)&s->local)->sin6_port);
}

// picoquic loads the two files independently. Reject mismatched credentials
// before replacing the active TLS context, and never prompt on an encrypted key.
static int credentials_match(const char *cert, const char *key)
{
    if (!cert || !key) return 0;
    FILE *file = fopen(cert, "r");
    if (!file) return 0;
    X509 *leaf = PEM_read_X509(file, NULL, NULL, "");
    fclose(file);
    if (!leaf) return 0;
    file = fopen(key, "r");
    EVP_PKEY *private_key = file ? PEM_read_PrivateKey(file, NULL, NULL, "") : NULL;
    if (file) fclose(file);
    int valid = private_key && X509_check_private_key(leaf, private_key) == 1;
    EVP_PKEY_free(private_key);
    X509_free(leaf);
    return valid;
}

static int reload(void *server, const char *cert, const char *key)
{
    listener *s = server;
    if (!credentials_match(cert, key)) return -1;
    return picoquic_refresh_tls_certificate(s->quic, cert, key);
}

static void *start(const char *host, uint16_t port, const char *cert,
                   const char *key, int cc, char *err, size_t cap)
{
    if (!credentials_match(cert, key)) {
        snprintf(err, cap, "invalid or mismatched picoquic TLS credentials");
        return NULL;
    }
    listener *s = calloc(1, sizeof(*s));
    if (!s) {
        snprintf(err, cap, "picoquic allocation failed");
        return NULL;
    }
    s->fd = -1;
    if (bind_socket(s, host, port)) {
        snprintf(err, cap, "picoquic bind failed (%s)", strerror(errno));
        goto fail;
    }
    s->clock = picoquic_current_time();
    s->last_tick = UINT64_MAX;
    s->quic = picoquic_create(MAX_PEERS, cert, key, NULL, NULL, on_event, s,
                               NULL, NULL, NULL, s->clock, &s->clock, NULL, NULL, 0);
    if (!s->quic) {
        snprintf(err, cap, "picoquic context or TLS credentials failed");
        goto fail;
    }
    const picoquic_congestion_algorithm_t *algos[] = {
        NULL, picoquic_bbr1L_algorithm, picoquic_newreno_algorithm, picoquic_cubic_algorithm
    };
    if (cc < 0 || cc > 3) {
        snprintf(err, cap, "unsupported picoquic congestion control");
        goto fail;
    }
    // BBR1L retains picoquic's ECN and sustained loss responses. Q limits
    // accumulated pacing credit to 8 ms, subject to the MTU and 64 KiB caps.
    if (cc) picoquic_set_default_congestion_algorithm_ex(
        s->quic, algos[cc], cc == 1 ? "Q0.008:" : NULL);
    picoquic_set_accept_0rtt(s->quic, 0);
    picoquic_set_alpn_select_fn_v2(s->quic, select_alpn);
    picoquic_set_default_idle_timeout(s->quic, 60000);
    picoquic_set_default_tp_value(s->quic, picoquic_tp_max_datagram_frame_size, 65535);
    picoquic_set_default_tp_value(s->quic, picoquic_tp_initial_max_streams_bidi, 256);
    picoquic_set_default_tp_value(s->quic, picoquic_tp_initial_max_streams_uni, 1024);
    picoquic_set_default_tp_value(s->quic, picoquic_tp_initial_max_data, 64 << 20);
    picoquic_set_default_tp_value(s->quic, picoquic_tp_initial_max_stream_data_bidi_local, 4 << 20);
    picoquic_set_default_tp_value(s->quic, picoquic_tp_initial_max_stream_data_bidi_remote, 4 << 20);
    picoquic_set_default_tp_value(s->quic, picoquic_tp_initial_max_stream_data_uni, 4 << 20);
    return s;
fail:
    destroy(s);
    return NULL;
}

// A full local socket blocks all peers. Address-specific errors, on the
// other hand, must not block unrelated connections on this listener.
static int socket_blocked(listener *s, size_t n)
{
    socklen_t len = s->destination.ss_family == AF_INET ?
        sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6);
    ssize_t written;
    do {
        written = sendto(s->fd, s->outgoing, n, 0, (struct sockaddr *)&s->destination, len);
    } while (written < 0 && errno == EINTR);
    return written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS);
}

static int pump(listener *s)
{
    uint8_t packet[65536];
    struct sockaddr_storage from;
    for (int i = 0; i < PACKET_BUDGET; ++i) {
        socklen_t len = sizeof(from);
        ssize_t n = recvfrom(s->fd, packet, sizeof(packet), 0, (struct sockaddr *)&from, &len);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            return -1;
        }
        if (n > 0)
            picoquic_incoming_packet(s->quic, packet, (size_t)n, (struct sockaddr *)&from,
                                     (struct sockaddr *)&s->local, 0, 0, s->clock);
    }
    // QUIC already assigned a packet number. Retry the same datagram once
    // on the next poll, then leave any further recovery to the transport.
    if (s->retry_len) {
        size_t n = s->retry_len;
        s->retry_len = 0;
        if (socket_blocked(s, n)) return 0;
    }
    for (int i = 0; i < PACKET_BUDGET; ++i) {
        int iface = 0;
        size_t n = 0;
        int rc = picoquic_prepare_next_packet(s->quic, s->clock, s->outgoing, sizeof(s->outgoing),
                                               &n, &s->destination, &from, &iface, NULL, NULL);
        // A single connection may close or fail. Keep serving other peers.
        if (rc) continue;
        if (!n) {
            // prepare_next_packet services only one due connection. An
            // empty wakeup can be followed by a different, writable peer.
            if (picoquic_get_next_wake_delay(s->quic, s->clock, 1) > 0) break;
            continue;
        }
        if (socket_blocked(s, n)) {
            s->retry_len = n;
            break;
        }
    }
    return 0;
}

static int tick(void *server, uint64_t now, lc_emit emit, void *ctx)
{
    listener *s = server;
    // Anchor monotonic host ticks to the wall clock used for TLS tickets.
    if (now > s->last_tick) s->clock += now - s->last_tick;
    s->last_tick = now;
    s->emit = emit;
    s->ctx = ctx;
    int rc = pump(s);
    s->emit = NULL;
    s->ctx = NULL;
    return rc;
}

static int submit(void *server, int op, uint64_t id, uint64_t stream,
                  uint64_t code, const uint8_t *data, size_t len)
{
    picoquic_cnx_t *c = lookup(server, id);
    if (!c) return -1;
    switch (op) {
    case LC_WRITE: {
        picoquic_stream_head_t *st = picoquic_find_stream(c, stream);
        if (st && (st->fin_requested || st->reset_requested || st->stop_sending_received)) return 1;
        if (!st && stream < c->next_stream_id[STREAM_TYPE_FROM_ID(stream)]) return 1;
        return picoquic_add_to_stream(c, stream, data, len, code != 0) ? -1 : 0;
    }
    case LC_ABORT: return picoquic_reset_stream(c, stream, code) ? -1 : 0;
    case LC_STOP: return picoquic_stop_sending(c, stream, code) ? -1 : 0;
    case LC_SEND_DGRAM: {
        const picoquic_tp_t *tp = picoquic_get_transport_parameters(c, 0);
        if (len > PICOQUIC_MAX_PACKET_SIZE) return -1;
        // picoquic queues DATAGRAM with an explicit length. The negotiated
        // limit includes both the frame type and the QUIC varint.
        size_t frame = len + 1 + (len < 64 ? 1 : 2);
        if (frame > tp->max_datagram_frame_size) return -1;
        // Reserve a short header, up to four packet number bytes and the tag.
        size_t overhead = 1 + picoquic_get_remote_cnxid(c).id_len + 4 +
                          picoquic_get_checksum_length(c, picoquic_epoch_1rtt);
        if (frame + overhead > c->path[0]->send_mtu) return -1;
        // The engine can dequeue or discard frames without a callback.
        // Inspect its bounded queue directly to avoid stale counters.
        unsigned pending = 0;
        for (picoquic_misc_frame_header_t *dg = c->first_datagram; dg; dg = dg->next_misc_frame)
            if (++pending >= MAX_PENDING_DATAGRAMS) return -1;
        return picoquic_queue_datagram_frame(c, len, data) ? -1 : 0;
    }
    case LC_CLOSE: return picoquic_close(c, code) ? -1 : 0;
    default: return -1;
    }
}

static uint64_t buffered(void *server, uint64_t id, uint64_t stream)
{
    picoquic_cnx_t *c = lookup(server, id);
    picoquic_stream_head_t *st = c ? picoquic_find_stream(c, stream) : NULL;
    if (!st || st->reset_requested) return 0;
    // picoquic's per-stream queue and SACK ranges require the pinned internal
    // headers. ACKs are inclusive and a FIN can cover a virtual extra byte.
    uint64_t n = st->sent_offset;
    for (picoquic_sack_item_t *a = picoquic_sack_first_item(&st->sack_list);
         a; a = picoquic_sack_next_item(a)) {
        uint64_t end = a->end_of_sack_range + 1;
        if (end > st->sent_offset) end = st->sent_offset;
        if (end > a->start_of_sack_range) n -= end - a->start_of_sack_range;
    }
    for (picoquic_stream_queue_node_t *q = st->send_queue; q; q = q->next_stream_data)
        n += q->length - q->offset;
    return n;
}

static uint64_t stat_value(void *server, uint64_t id, int key)
{
    picoquic_cnx_t *c = lookup(server, id);
    if (!c) return 0;
    picoquic_path_quality_t q = {0};
    picoquic_get_default_path_quality(c, &q);
    switch (key) {
    case 1: return q.rtt;
    case 2: return q.cwin;
    case 3: return q.bytes_in_transit;
    case 4: return q.pacing_rate * 8;
    case 5: return c->path[0]->nb_retransmit; // Timeout retransmissions since last ACK.
    default: return 0;
    }
}

const lc_quic_v1 *lc_quic_plugin(void)
{
    static const lc_quic_v1 api = {
        .abi = 1, .name = "picoquic", .start = start, .poll = tick, .send = submit,
        .buffered = buffered, .destroy = destroy, .stat = stat_value,
        .reload = reload, .port = bound_port
    };
    return &api;
}
