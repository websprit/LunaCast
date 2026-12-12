// Linux UDP loopback integration test of the public LunaCast plugin ABI.
// Each client has its own trust anchor and limits receive credit to 4 KiB.
#include "../lc_quic.h"
#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "picoquic.h"
#include "bbr_media.h"

typedef struct {
    int fd;
    struct sockaddr_in local;
    picoquic_quic_t *q;
    const char *alpn;
    uint64_t id;
    size_t received;
    int request, datagram, fin, closed, stopped, reset, aborted;
    unsigned packets;
} client;

static uint8_t payload[256 * 1024];
static uint64_t now;
static const lc_quic_v1 *api;
static void *server;

static int receive(picoquic_cnx_t *cnx, uint64_t stream, uint8_t *bytes,
                   size_t len, picoquic_call_back_event_t event, void *ctx, void *unused)
{
    (void)unused;
    client *c = ctx;
    if (event == picoquic_callback_ready) {
        const picoquic_tp_t *tp = picoquic_get_transport_parameters(cnx, 0);
        assert(tp->initial_max_streams_uni >= 1024 && tp->initial_max_streams_bidi >= 256);
        assert(tp->max_idle_timeout == 60000 && tp->max_datagram_frame_size > 0);
        assert(!strcmp(picoquic_tls_get_negotiated_alpn(cnx), c->alpn));
        assert(!picoquic_add_to_stream(cnx, 0, (const uint8_t *)"ok", 2, 1));
        assert(!picoquic_add_to_stream(cnx, 4, (const uint8_t *)"x", 1, 0));
        assert(!picoquic_queue_datagram_frame(cnx, 2, (const uint8_t *)"dg"));
    } else if (event == picoquic_callback_stop_sending) {
        assert(stream == 4);
        assert(!picoquic_reset_stream(cnx, 4, 42));
    } else if (event == picoquic_callback_stream_reset) {
        assert(stream == 1 && picoquic_get_remote_stream_error(cnx, 1) == 43);
        c->aborted++;
    } else if (event == picoquic_callback_stream_data || event == picoquic_callback_stream_fin) {
        if (stream == 1) {
            assert(!picoquic_stop_sending(cnx, stream, 41));
            return 0;
        }
        assert(stream == 3 && !c->fin && c->received + len <= sizeof(payload));
        if (len) assert(!memcmp(bytes, payload + c->received, len));
        c->received += len;
        c->fin = event == picoquic_callback_stream_fin;
        if (c->fin) assert(c->received == sizeof(payload));
    } else if (event == picoquic_callback_datagram) {
        assert(len == 2 && !memcmp(bytes, "dg", len));
        c->datagram++;
    }
    return 0;
}

static void connect_client(client *c, const char *cert, const char *alpn)
{
    c->alpn = alpn;
    c->fd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    assert(c->fd >= 0);
    c->local.sin_family = AF_INET;
    c->local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t len = sizeof(c->local);
    assert(!bind(c->fd, (struct sockaddr *)&c->local, len));
    assert(!getsockname(c->fd, (struct sockaddr *)&c->local, &len));
    c->q = picoquic_create(1, NULL, NULL, cert, alpn, receive, c, NULL,
                           NULL, NULL, now, &now, NULL, NULL, 0);
    assert(c->q);
    picoquic_set_default_tp_value(c->q, picoquic_tp_max_datagram_frame_size,
                                  !strcmp(alpn, "moqt-23") ? 67 : 65535);
    picoquic_set_default_tp_value(c->q, picoquic_tp_initial_max_stream_data_uni, 4096);
    struct sockaddr_in addr = c->local;
    addr.sin_port = htons(api->port(server));
    assert(picoquic_create_client_cnx(c->q, (struct sockaddr *)&addr, now, 0,
                                      "localhost", alpn, receive, c));
}

static void drive(client *c)
{
    uint8_t buf[PICOQUIC_MAX_PACKET_SIZE];
    struct sockaddr_storage from, to;
    for (;;) {
        socklen_t len = sizeof(from);
        ssize_t n = recvfrom(c->fd, buf, sizeof(buf), 0, (struct sockaddr *)&from, &len);
        if (n < 0) {
            assert(errno == EAGAIN);
            break;
        }
        // Drop every tenth downstream packet after the datagram echo.
        if (c->datagram && ++c->packets % 10 == 0) continue;
        picoquic_incoming_packet(c->q, buf, n, (struct sockaddr *)&from,
                                 (struct sockaddr *)&c->local, 0, 0, now);
    }
    for (;;) {
        size_t n = 0;
        int iface = 0;
        assert(!picoquic_prepare_next_packet(c->q, now, buf, sizeof(buf), &n,
                                              &to, &from, &iface, NULL, NULL));
        if (!n) break;
        assert(sendto(c->fd, buf, n, 0, (struct sockaddr *)&to, sizeof(c->local)) == (ssize_t)n);
    }
}

static void event(void *ctx, int kind, uint64_t id, uint64_t stream,
                  uint64_t code, const uint8_t *data, size_t len)
{
    client *pair = ctx;
    if (kind == LC_CONNECTED) {
        client *c = &pair[len == 2];
        assert(!c->id && id && len == strlen(c->alpn) && !memcmp(data, c->alpn, len));
        c->id = id;
        return;
    }
    client *c = &pair[id != pair[0].id];
    assert(id == c->id && !c->closed);
    if (kind == LC_DATA && stream == 4) {
        assert(!api->send(server, LC_STOP, id, stream, 40, NULL, 0));
    } else if (kind == LC_RESET) {
        assert(stream == 4 && code == 42);
        c->reset++;
    } else if (kind == LC_STOPPED) {
        assert(stream == 1 && code == 41);
        assert(api->send(server, LC_WRITE, id, stream, 0, payload, 1) == 1);
        assert(!api->send(server, LC_ABORT, id, stream, 43, NULL, 0));
        c->stopped++;
    } else if (kind == LC_DATA) {
        assert(stream == 0 && len == 2 && !memcmp(data, "ok", len) && code && !c->request);
        c->request++;
        assert(!api->send(server, LC_WRITE, id, 1, 0, payload, 1));
        assert(!api->send(server, LC_WRITE, id, 3, 0, NULL, 0));
        assert(!api->send(server, LC_WRITE, id, 3, 1, payload, sizeof(payload)));
        assert(api->send(server, LC_WRITE, id, 3, 0, payload, 1) == 1);
        assert(api->buffered(server, id, 3) == sizeof(payload));
    } else if (kind == LC_DATAGRAM) {
        assert(!api->send(server, LC_SEND_DGRAM, id, 0, 0, data, len));
    } else if (kind == LC_CLOSED) {
        c->closed++;
    }
}

static int complete(client *c)
{
    return c->fin && c->datagram && c->packets >= 10 && c->reset == 1 &&
           c->stopped == 1 && c->aborted == 1 && !api->buffered(server, c->id, 3);
}

static void test_bbr_media(void)
{
    assert(lc_bbr_reorder_threshold(0) == 3);
    assert(lc_bbr_reorder_threshold(2) == 3);
    assert(lc_bbr_reorder_threshold(3) == 4);
    assert(lc_bbr_reorder_threshold(17) == 18);
    assert(lc_bbr_reorder_threshold(UINT64_MAX) == 32);
    double rate = 0;
    uint64_t last = 0;
    // Isolated losses and duplicate indications must not collapse the window.
    for (uint64_t packet = 20; packet <= 2000; packet += 20)
        assert(!lc_bbr_loss(&rate, &last, packet, 0));
    double before = rate;
    assert(!lc_bbr_loss(&rate, &last, 2000, 0) && rate == before);
    assert(!lc_bbr_loss(&rate, &last, 1999, 0) && rate == before);
    // A sustained burst still signals congestion, even without ECN.
    for (uint64_t packet = 2001; packet < 2016; packet++)
        lc_bbr_loss(&rate, &last, packet, 0);
    assert(lc_bbr_loss(&rate, &last, 2016, 0));
    assert(!lc_bbr_loss(&rate, &last, UINT64_MAX - 1, 0));
    assert(lc_bbr_loss(&rate, &last, UINT64_MAX, 1));
}

int main(void)
{
    test_bbr_media();
    api = lc_quic_plugin();
    assert(api->abi == 1 && !strcmp(api->name, "picoquic"));
    now = picoquic_current_time();
    for (size_t i = 0; i < sizeof(payload); i++) payload[i] = (uint8_t)(i * 37 + i / 1024);
    for (int cc = 0; cc <= 3; cc++) {
        client pair[2] = {0};
        char err[256] = {0};
        server = api->start("0.0.0.0", 0, "a.pem", "a.key", cc, err, sizeof(err));
        if (!server) fprintf(stderr, "%s\n", err);
        assert(server && api->port(server));
        assert(api->reload(server, "b.pem", "a.key") != 0);
        connect_client(&pair[0], "a.pem", "moqt-23");
        for (int step = 0; step < 20000; ++step, now += 1000) {
            drive(&pair[0]);
            if (pair[1].q) drive(&pair[1]);
            assert(!api->poll(server, now, event, pair));
            if (!pair[1].q && pair[0].request) {
                assert(!api->reload(server, "b.pem", "b.key"));
                connect_client(&pair[1], "b.pem", "h3");
            }
            if (complete(&pair[0]) && complete(&pair[1])) break;
        }
        for (int i = 0; i < 2; ++i) {
            client *c = &pair[i];
            fprintf(stderr, "cc=%d alpn=%s bytes=%zu fin=%d dg=%d queued=%lu\n",
                    cc, c->alpn, c->received, c->fin, c->datagram,
                    (unsigned long)api->buffered(server, c->id, 3));
            assert(complete(c) && api->stat(server, c->id, 2));
            // A 64-byte payload needs 1 type byte and a 2-byte length.
            // The second client allows larger frames, up to the path MTU.
            size_t oversized = i == 0 ? 65 : PICOQUIC_MAX_PACKET_SIZE;
            assert(api->send(server, LC_SEND_DGRAM, c->id, 0, 0, payload, oversized) == -1);
            assert(api->send(server, LC_SEND_DGRAM, c->id, 0, 0, payload, SIZE_MAX) == -1);
            // No poll between writes. Each peer can queue 256 datagrams.
            for (int j = 0; j < 256; j++)
                assert(!api->send(server, LC_SEND_DGRAM, c->id, 0, 0, payload, 64));
            assert(api->send(server, LC_SEND_DGRAM, c->id, 0, 0, payload, 1) == -1);
            assert(!api->send(server, LC_CLOSE, c->id, 0, 0, NULL, 0));
            assert(!c->closed);
        }
        for (int i = 0; i < 5000 && !(pair[0].closed && pair[1].closed); i++) {
            now += 1000;
            assert(!api->poll(server, now, event, pair));
        }
        assert(pair[0].closed == 1 && pair[1].closed == 1);
        assert(api->send(server, LC_WRITE, pair[0].id, 7, 1, payload, 1) == -1);
        api->destroy(server);
        for (int i = 0; i < 2; ++i) {
            picoquic_free(pair[i].q);
            close(pair[i].fd);
        }
    }
    return 0;
}
