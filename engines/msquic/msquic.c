// MsQuic worker threads own receive callbacks. Only the serialized poller
// emits into LunaCast, closes handles and reclaims connection/stream objects.
#define _GNU_SOURCE
#define QUIC_API_ENABLE_PREVIEW_FEATURES // BBR and network statistics
#include <msquic.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include "../lc_quic.h"

// Leave room in the bridge's 32 MiB poll budget for embedded close events.
#define RECEIVE_LIMIT (30u << 20)
#define SEND_LIMIT (16u << 20)
#define CONNECTION_LIMIT 16384
static const QUIC_BUFFER alpns[] = {
    {2, (uint8_t *)"h3"}, {7, (uint8_t *)"moqt-23"}
};

typedef struct event {
    struct event *next;
    uint64_t conn, stream, code;
    size_t len;
    int type;
    // Copied payload follows, except for embedded LC_CLOSED events.
} Event;

typedef struct stream {
    struct stream *next;
    struct connection *conn;
    HQUIC handle;
    uint64_t id;
    _Atomic uint64_t pending;
    atomic_bool send_closed;
    bool received_fin, done;
} Stream;

typedef struct connection {
    struct connection *next;
    struct server *server;
    HQUIC handle;
    uint64_t id, next_id[2];
    Stream *streams;
    _Atomic uint64_t pending, inflight;
    bool announced, done;
    Event closed; // Guaranteed delivery even on receive queue saturation.
} Connection;

typedef struct server {
    const QUIC_API_TABLE *api;
    HQUIC registration, config, listener;
    uint16_t port;
    int cc;
    pthread_mutex_t config_lock;
    pthread_mutex_t lock; // event queue, connection/stream lists, done flags
    pthread_cond_t drained;
    Event *head, *tail;
    size_t queued, count, active;
    Connection *connections;
    uint64_t last_id;
    bool reap;
} Server;

static void append_locked(Server *s, Event *e) {
    if (s->tail) s->tail->next = e;
    else s->head = e;
    s->tail = e;
}

// MsQuic serializes all stream and connection callbacks for a given peer.
static bool enqueue(Connection *c, int type, uint64_t stream, uint64_t code,
                    const QUIC_BUFFER *buf, uint32_t n) {
    Server *s = c->server;
    if (!c->announced && type != LC_CONNECTED) return false;
    size_t len = 0;
    for (uint32_t i = 0; i < n; ++i) len += buf[i].Length;
    size_t bytes = sizeof(Event) + len;
    if (bytes > RECEIVE_LIMIT) return false;
    Event *e = malloc(bytes);
    if (!e) return false;
    *e = (Event){.type=type, .conn=c->id, .stream=stream, .code=code, .len=len};
    uint8_t *dst = (uint8_t *)(e+1);
    for (uint32_t i = 0; i < n; ++i) {
        if (buf[i].Length) memcpy(dst, buf[i].Buffer, buf[i].Length);
        dst += buf[i].Length;
    }
    pthread_mutex_lock(&s->lock);
    if (s->queued + bytes > RECEIVE_LIMIT) {
        pthread_mutex_unlock(&s->lock);
        free(e);
        return false;
    }
    s->queued += bytes;
    append_locked(s, e);
    pthread_mutex_unlock(&s->lock);
    return true;
}

static void finish_send(Connection *c, Stream *st, QUIC_BUFFER *buf) {
    if (st) st->pending -= buf->Length;
    c->pending -= sizeof(*buf) + buf->Length;
    free(buf);
}

// StreamSend can race a peer STOP_SENDING or a previous FIN, even if
// SHUTDOWN_COMPLETE has not yet reached poll. This only ends one stream.
static bool send_disabled(QUIC_STATUS status) {
    return status == QUIC_STATUS_ABORTED || status == QUIC_STATUS_INVALID_STATE;
}

static QUIC_STATUS QUIC_API on_stream(HQUIC handle, void *ctx, QUIC_STREAM_EVENT *e) {
    (void)handle;
    Stream *st = ctx;
    Connection *c = st->conn;
    Server *s = c->server;
    bool ok = true;
    switch (e->Type) {
    case QUIC_STREAM_EVENT_START_COMPLETE:
        if (send_disabled(e->START_COMPLETE.Status)) st->send_closed = true;
        else ok = QUIC_SUCCEEDED(e->START_COMPLETE.Status) && e->START_COMPLETE.ID == st->id;
        break;
    case QUIC_STREAM_EVENT_RECEIVE:
        if (st->received_fin) break;
        st->received_fin = (e->RECEIVE.Flags & QUIC_RECEIVE_FLAG_FIN) != 0;
        ok = enqueue(c, LC_DATA, st->id, st->received_fin,
                     e->RECEIVE.Buffers, e->RECEIVE.BufferCount);
        break;
    case QUIC_STREAM_EVENT_PEER_SEND_SHUTDOWN:
        if (!st->received_fin) ok = enqueue(c, LC_DATA, st->id, 1, NULL, 0);
        st->received_fin = true;
        break;
    case QUIC_STREAM_EVENT_PEER_SEND_ABORTED:
        ok = enqueue(c, LC_RESET, st->id, e->PEER_SEND_ABORTED.ErrorCode, NULL, 0);
        break;
    case QUIC_STREAM_EVENT_PEER_RECEIVE_ABORTED:
        st->send_closed = true;
        ok = enqueue(c, LC_STOPPED, st->id, e->PEER_RECEIVE_ABORTED.ErrorCode, NULL, 0);
        break;
    case QUIC_STREAM_EVENT_SEND_SHUTDOWN_COMPLETE:
        st->send_closed = true;
        break;
    case QUIC_STREAM_EVENT_SEND_COMPLETE:
        finish_send(c, st, e->SEND_COMPLETE.ClientContext);
        break;
    case QUIC_STREAM_EVENT_SHUTDOWN_COMPLETE:
        pthread_mutex_lock(&s->lock);
        st->done = s->reap = true;
        pthread_mutex_unlock(&s->lock);
        return QUIC_STATUS_SUCCESS;
    default:
        break;
    }
    if (!ok) s->api->ConnectionShutdown(c->handle, QUIC_CONNECTION_SHUTDOWN_FLAG_NONE, 1);
    return QUIC_STATUS_SUCCESS;
}

static void attach_stream(Connection *c, Stream *st) {
    Server *s = c->server;
    pthread_mutex_lock(&s->lock);
    st->next = c->streams;
    c->streams = st;
    pthread_mutex_unlock(&s->lock);
}

static bool accept_stream(Connection *c, HQUIC h) {
    const QUIC_API_TABLE *api = c->server->api;
    Stream *st = calloc(1, sizeof(*st));
    uint32_t len = sizeof(uint64_t);
    if (!st || QUIC_FAILED(api->GetParam(h, QUIC_PARAM_STREAM_ID, &len, &st->id))) {
        api->StreamClose(h);
        free(st);
        return false;
    }
    st->handle = h;
    st->conn = c;
    api->SetCallbackHandler(h, (void *)on_stream, st);
    attach_stream(c, st);
    return true;
}

static QUIC_STATUS QUIC_API on_connection(HQUIC handle, void *ctx, QUIC_CONNECTION_EVENT *e) {
    Connection *c = ctx;
    Server *s = c->server;
    bool ok = true;
    switch (e->Type) {
    case QUIC_CONNECTION_EVENT_CONNECTED: {
        QUIC_BUFFER alpn = {e->CONNECTED.NegotiatedAlpnLength, (uint8_t *)e->CONNECTED.NegotiatedAlpn};
        ok = c->announced = enqueue(c, LC_CONNECTED, 0, 0, &alpn, 1);
        break;
    }
    case QUIC_CONNECTION_EVENT_PEER_STREAM_STARTED:
        ok = accept_stream(c, e->PEER_STREAM_STARTED.Stream);
        break;
    case QUIC_CONNECTION_EVENT_DATAGRAM_RECEIVED:
        ok = enqueue(c, LC_DATAGRAM, 0, 0, e->DATAGRAM_RECEIVED.Buffer, 1);
        break;
    case QUIC_CONNECTION_EVENT_DATAGRAM_SEND_STATE_CHANGED:
        if (QUIC_DATAGRAM_SEND_STATE_IS_FINAL(e->DATAGRAM_SEND_STATE_CHANGED.State))
            finish_send(c, NULL, e->DATAGRAM_SEND_STATE_CHANGED.ClientContext);
        break;
    case QUIC_CONNECTION_EVENT_NETWORK_STATISTICS:
        c->inflight = e->NETWORK_STATISTICS.BytesInFlight;
        break;
    case QUIC_CONNECTION_EVENT_SHUTDOWN_INITIATED_BY_PEER:
        c->closed.code = e->SHUTDOWN_INITIATED_BY_PEER.ErrorCode;
        break;
    case QUIC_CONNECTION_EVENT_SHUTDOWN_INITIATED_BY_TRANSPORT:
        c->closed.code = e->SHUTDOWN_INITIATED_BY_TRANSPORT.ErrorCode;
        break;
    case QUIC_CONNECTION_EVENT_SHUTDOWN_COMPLETE:
        pthread_mutex_lock(&s->lock);
        if (c->announced) append_locked(s, &c->closed);
        c->done = s->reap = true;
        if (!--s->active) pthread_cond_signal(&s->drained);
        pthread_mutex_unlock(&s->lock);
        return QUIC_STATUS_SUCCESS;
    default:
        break;
    }
    if (!ok) s->api->ConnectionShutdown(handle, QUIC_CONNECTION_SHUTDOWN_FLAG_NONE, 1);
    return QUIC_STATUS_SUCCESS;
}

static QUIC_STATUS QUIC_API on_listener(HQUIC h, void *ctx, QUIC_LISTENER_EVENT *e) {
    (void)h;
    if (e->Type != QUIC_LISTENER_EVENT_NEW_CONNECTION) return QUIC_STATUS_SUCCESS;
    Server *s = ctx;
    Connection *c = calloc(1, sizeof(*c));
    if (!c) return QUIC_STATUS_OUT_OF_MEMORY;
    c->server = s;
    c->handle = e->NEW_CONNECTION.Connection;
    c->next_id[0] = 1;
    c->next_id[1] = 3;
    pthread_mutex_lock(&s->lock);
    if (s->count == CONNECTION_LIMIT) {
        pthread_mutex_unlock(&s->lock);
        free(c);
        return QUIC_STATUS_CONNECTION_REFUSED;
    }
    ++s->count;
    c->id = ++s->last_id;
    c->closed = (Event){.type=LC_CLOSED, .conn=c->id};
    pthread_mutex_unlock(&s->lock);
    s->api->SetCallbackHandler(c->handle, (void *)on_connection, c);
    pthread_mutex_lock(&s->config_lock);
    QUIC_STATUS rc = s->api->ConnectionSetConfiguration(c->handle, s->config);
    pthread_mutex_unlock(&s->config_lock);
    pthread_mutex_lock(&s->lock);
    if (QUIC_FAILED(rc)) {
        --s->count;
        free(c);
    } else {
        ++s->active;
        c->next = s->connections;
        s->connections = c;
    }
    pthread_mutex_unlock(&s->lock);
    return rc;
}

// Called only by the application thread. Workers mark objects for retirement,
// never free them. No handles are closed while holding the queue lock.
static int poll_events(void *server, uint64_t now_us, lc_emit emit, void *ctx) {
    (void)now_us;
    Server *s = server;
    Stream *streams = NULL;
    Connection *connections = NULL;
    pthread_mutex_lock(&s->lock);
    Event *events = s->head;
    s->head = s->tail = NULL;
    s->queued = 0;
    if (s->reap) {
        s->reap = false;
        Connection **cp = &s->connections;
        while (*cp) {
            Connection *c = *cp;
            Stream **sp = &c->streams;
            while (*sp) {
                Stream *st = *sp;
                if (st->done || c->done) {
                    *sp = st->next;
                    st->next = streams;
                    streams = st;
                } else sp = &st->next;
            }
            if (c->done) {
                *cp = c->next;
                c->next = connections;
                connections = c;
                --s->count;
            } else cp = &c->next;
        }
    }
    pthread_mutex_unlock(&s->lock);
    while (events) {
        Event *e = events;
        events = e->next;
        if (emit) emit(ctx, e->type, e->conn, e->stream, e->code, (uint8_t *)(e+1), e->len);
        if (e->type != LC_CLOSED) free(e);
    }
    while (streams) {
        Stream *st = streams;
        streams = st->next;
        s->api->StreamClose(st->handle);
        free(st);
    }
    while (connections) {
        Connection *c = connections;
        connections = c->next;
        s->api->ConnectionClose(c->handle);
        free(c);
    }
    return 0;
}

static Connection *lookup(Server *s, uint64_t id, uint64_t sid, Stream **stream) {
    pthread_mutex_lock(&s->lock);
    Connection *c = s->connections;
    while (c && c->id != id) c = c->next;
    if (c && c->done) c = NULL;
    if (stream) {
        Stream *st = c ? c->streams : NULL;
        while (st && st->id != sid) st = st->next;
        *stream = st && !st->done ? st : NULL;
    }
    pthread_mutex_unlock(&s->lock);
    return c;
}

static int open_local(Connection *c, uint64_t sid, bool immediate, Stream **result) {
    const QUIC_API_TABLE *api = c->server->api;
    bool uni = (sid & 2) != 0;
    Stream *st = calloc(1, sizeof(*st));
    if (!st) return -1;
    st->id = sid;
    st->conn = c;
    QUIC_STREAM_OPEN_FLAGS flags = uni ? QUIC_STREAM_OPEN_FLAG_UNIDIRECTIONAL : QUIC_STREAM_OPEN_FLAG_NONE;
    QUIC_STATUS rc = api->StreamOpen(c->handle, flags, on_stream, st, &st->handle);
    if (QUIC_FAILED(rc)) {
        free(st);
        return send_disabled(rc) ? 1 : -1;
    }
    QUIC_STREAM_START_FLAGS start = QUIC_STREAM_START_FLAG_SHUTDOWN_ON_FAIL;
    if (immediate) start |= QUIC_STREAM_START_FLAG_IMMEDIATE;
    rc = api->StreamStart(st->handle, start);
    if (QUIC_FAILED(rc)) {
        api->StreamClose(st->handle);
        free(st);
        return send_disabled(rc) ? 1 : -1;
    }
    c->next_id[uni] += 4;
    attach_stream(c, st);
    *result = st;
    return 0;
}

// LunaCast allocates IDs before it submits writes. First writes and resets
// can arrive out of order. Reserve intervening IDs without announcing them.
static int resolve_local(Connection *c, uint64_t sid, bool immediate, Stream **st) {
    bool uni = (sid & 2) != 0;
    if (!(sid & 1) || sid < c->next_id[uni]) return 1;
    if (sid - c->next_id[uni] > 4u * 1024) return -1;
    while (c->next_id[uni] < sid) {
        int rc = open_local(c, c->next_id[uni], false, st);
        if (rc) return rc;
    }
    return open_local(c, sid, immediate, st);
}

static int transmit(void *server, int op, uint64_t id, uint64_t sid, uint64_t code,
                    const uint8_t *data, size_t len) {
    Server *s = server;
    const QUIC_API_TABLE *api = s->api;
    Stream *st;
    Connection *c = lookup(s, id, sid, &st);
    if (!c) return op == LC_WRITE ? 1 : -1;
    if (op == LC_CLOSE) {
        api->ConnectionShutdown(c->handle, QUIC_CONNECTION_SHUTDOWN_FLAG_NONE, code);
        return 0;
    }
    if (op != LC_WRITE && op != LC_ABORT && op != LC_STOP && op != LC_SEND_DGRAM) return -1;
    if (op == LC_SEND_DGRAM) {
        st = NULL;
    } else if (!st) {
        int rc = resolve_local(c, sid, op == LC_WRITE && !len && !code, &st);
        if (rc) return rc > 0 && op != LC_WRITE ? 0 : rc;
    }
    if (op == LC_ABORT || op == LC_STOP) {
        QUIC_STREAM_SHUTDOWN_FLAGS flags = op == LC_ABORT ?
            QUIC_STREAM_SHUTDOWN_FLAG_ABORT_SEND : QUIC_STREAM_SHUTDOWN_FLAG_ABORT_RECEIVE;
        QUIC_STATUS rc = api->StreamShutdown(st->handle, flags, code);
        if (QUIC_FAILED(rc) && !send_disabled(rc)) return -1;
        if (op == LC_ABORT) st->send_closed = true;
        return 0;
    }
    if (st && st->send_closed) return 1;
    if (st && !len && !code) return 0;
    if (len > SEND_LIMIT || c->pending + len + sizeof(QUIC_BUFFER) > SEND_LIMIT) return -1;
    // With send buffering off, MsQuic retains these bytes until ACK/cancel.
    QUIC_BUFFER *buf = malloc(sizeof(*buf) + len);
    if (!buf) return -1;
    buf->Length = (uint32_t)len;
    buf->Buffer = (uint8_t *)(buf+1);
    if (len) memcpy(buf->Buffer, data, len);
    c->pending += sizeof(*buf) + len;
    QUIC_STATUS status;
    if (st) {
        st->pending += len;
        QUIC_SEND_FLAGS flags = code ? QUIC_SEND_FLAG_FIN : QUIC_SEND_FLAG_NONE;
        status = api->StreamSend(st->handle, buf, 1, flags, buf);
        if (code || send_disabled(status)) st->send_closed = true;
    } else {
        status = api->DatagramSend(c->handle, buf, 1, QUIC_SEND_FLAG_NONE, buf);
    }
    if (QUIC_SUCCEEDED(status)) return 0;
    finish_send(c, st, buf);
    return st && send_disabled(status) ? 1 : -1;
}

static uint64_t buffered(void *server, uint64_t id, uint64_t sid) {
    Stream *st;
    lookup(server, id, sid, &st);
    return st ? st->pending : 0;
}

static uint64_t statistics(void *server, uint64_t id, int key) {
    Server *s = server;
    Connection *c = lookup(s, id, 0, NULL);
    if (!c) return 0;
    if (key == 3) return c->inflight;
    if (key != 1 && key != 2) return 0;
    QUIC_STATISTICS_V2 stats = {0};
    uint32_t len = sizeof(stats);
    if (QUIC_FAILED(s->api->GetParam(c->handle, QUIC_PARAM_CONN_STATISTICS_V2, &len, &stats)))
        return 0;
    return key == 1 ? stats.Rtt : stats.SendCongestionWindow;
}

static uint16_t bound_port(void *server) {
    return ((Server *)server)->port;
}

static void destroy(void *server) {
    Server *s = server;
    if (!s) return;
    const QUIC_API_TABLE *api = s->api;
    if (s->listener) api->ListenerClose(s->listener);
    if (s->registration) {
        api->RegistrationShutdown(s->registration, QUIC_CONNECTION_SHUTDOWN_FLAG_SILENT, 0);
        pthread_mutex_lock(&s->lock);
        while (s->active) pthread_cond_wait(&s->drained, &s->lock);
        pthread_mutex_unlock(&s->lock);
        poll_events(s, 0, NULL, NULL);
        if (s->config) api->ConfigurationClose(s->config);
        api->RegistrationClose(s->registration);
    }
    if (api) MsQuicClose(api);
    pthread_cond_destroy(&s->drained);
    pthread_mutex_destroy(&s->lock);
    pthread_mutex_destroy(&s->config_lock);
    free(s);
}

static QUIC_STATUS configure(Server *s, const char *cert, const char *key) {
    QUIC_SETTINGS settings = {0};
#define SET(name, val) do { settings.IsSet.name = TRUE; settings.name = (val); } while (0)
    SET(IdleTimeoutMs, 60000);
    SET(KeepAliveIntervalMs, 10000);
    SET(PeerBidiStreamCount, 256);
    SET(PeerUnidiStreamCount, 1024);
    SET(StreamRecvWindowDefault, 1u << 20);
    SET(ConnFlowControlWindow, 16u << 20);
    SET(DatagramReceiveEnabled, TRUE);
    SET(SendBufferingEnabled, FALSE);
    SET(NetStatsEventEnabled, TRUE);
    if (s->cc) SET(CongestionControlAlgorithm, s->cc == 1 ?
                   QUIC_CONGESTION_CONTROL_ALGORITHM_BBR : QUIC_CONGESTION_CONTROL_ALGORITHM_CUBIC);
#undef SET
    const QUIC_API_TABLE *api = s->api;
    HQUIC cfg;
    QUIC_STATUS rc = api->ConfigurationOpen(s->registration, alpns, 2,
        &settings, sizeof(settings), NULL, &cfg);
    if (QUIC_FAILED(rc)) return rc;
    QUIC_SETTINGS actual = {0};
    uint32_t len = sizeof(actual);
    rc = api->GetParam(cfg, QUIC_PARAM_CONFIGURATION_SETTINGS, &len, &actual);
    if (QUIC_SUCCEEDED(rc) && s->cc &&
        actual.CongestionControlAlgorithm != settings.CongestionControlAlgorithm)
        rc = QUIC_STATUS_NOT_SUPPORTED;
    QUIC_CERTIFICATE_FILE files = {.PrivateKeyFile=key, .CertificateFile=cert};
    QUIC_CREDENTIAL_CONFIG cred = {.Type=QUIC_CREDENTIAL_TYPE_CERTIFICATE_FILE, .CertificateFile=&files};
    if (QUIC_SUCCEEDED(rc)) rc = api->ConfigurationLoadCredential(cfg, &cred);
    if (QUIC_FAILED(rc)) {
        api->ConfigurationClose(cfg);
        return rc;
    }
    pthread_mutex_lock(&s->config_lock);
    HQUIC old = s->config;
    s->config = cfg;
    pthread_mutex_unlock(&s->config_lock);
    if (old) api->ConfigurationClose(old);
    return QUIC_STATUS_SUCCESS;
}

static int reload(void *server, const char *cert, const char *key) {
    return QUIC_FAILED(configure(server, cert, key)) ? -1 : 0;
}

static void *start(const char *host, uint16_t port, const char *cert, const char *key,
                   int cc, char *err, size_t errcap) {
    QUIC_ADDR addr = {0};
    if (!QuicAddrFromString(host, port, &addr)) {
        snprintf(err, errcap, "MsQuic: invalid IP address");
        return NULL;
    }
    if (cc != 0 && cc != 1 && cc != 3) {
        snprintf(err, errcap, "MsQuic supports default, BBR and Cubic");
        return NULL;
    }
    Server *s = calloc(1, sizeof(*s));
    if (!s) {
        snprintf(err, errcap, "MsQuic: out of memory");
        return NULL;
    }
    pthread_mutex_init(&s->lock, NULL);
    pthread_mutex_init(&s->config_lock, NULL);
    pthread_cond_init(&s->drained, NULL);
    s->cc = cc;
    // One worker per listener. Partition migrations rotate server CIDs, and
    // reordered packets using the old CID can trigger a stateless reset
    // during MOQT setup. Keep one partition without disabling peer migration.
    QUIC_REGISTRATION_CONFIG reg = {"LunaCast", QUIC_EXECUTION_PROFILE_TYPE_SCAVENGER};
    const char *stage;
    QUIC_STATUS rc;
#define CHECK(label, call) do { stage = label; rc = (call); if (QUIC_FAILED(rc)) goto fail; } while (0)
    CHECK("open", MsQuicOpen2(&s->api));
    CHECK("registration", s->api->RegistrationOpen(&reg, &s->registration));
    CHECK("settings/credentials", configure(s, cert, key));
    CHECK("listener", s->api->ListenerOpen(s->registration, on_listener, s, &s->listener));
    CHECK("bind", s->api->ListenerStart(s->listener, alpns, 2, &addr));
    uint32_t len = sizeof(addr);
    CHECK("local address", s->api->GetParam(s->listener, QUIC_PARAM_LISTENER_LOCAL_ADDRESS, &len, &addr));
#undef CHECK
    s->port = QuicAddrGetPort(&addr);
    return s;
fail:
    snprintf(err, errcap, "MsQuic %s failed (0x%x)", stage, (unsigned)rc);
    destroy(s);
    return NULL;
}

const lc_quic_v1 *lc_quic_plugin(void) {
    static const lc_quic_v1 plugin = {
        .abi=1, .name="msquic", .start=start, .poll=poll_events, .send=transmit,
        .buffered=buffered, .destroy=destroy, .stat=statistics, .reload=reload, .port=bound_port
    };
    return &plugin;
}
