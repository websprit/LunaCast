// Deterministic test of the private send loop, including socket backpressure.
#include <assert.h>
#include <errno.h>
#include <arpa/inet.h>
#include "picoquic.h"

static unsigned polls, writes, blocked, idle;
static int wait_forever;

static int prepare(uint8_t *bytes, size_t *length, struct sockaddr_storage *to)
{
    polls++;
    if (polls <= idle || polls > idle + 1) {
        *length = 0;
        return 0;
    }
    struct sockaddr_in *dst = (struct sockaddr_in *)to;
    dst->sin_family = AF_INET;
    dst->sin_port = htons(4433);
    bytes[0] = 0xa5;
    *length = 1;
    return 0;
}

static ssize_t transmit(const void *bytes, size_t len, const struct sockaddr *addr)
{
    assert(len == 1 && *(const uint8_t *)bytes == 0xa5);
    assert(addr->sa_family == AF_INET && ((const struct sockaddr_in *)addr)->sin_port == htons(4433));
    if (++writes > blocked) return 1;
    errno = writes == 1 ? EAGAIN : ENOBUFS;
    return -1;
}

#define picoquic_prepare_next_packet(q,t,b,max,n,to,from,iface,cid,last) \
    ((void)(iface), prepare((b), (n), (to)))
#define picoquic_get_next_wake_delay(q,t,max) (wait_forever || polls <= idle ? 0 : (max))
#define sendto(fd,b,n,flags,to,len) ((void)(len), transmit((b), (n), (to)))
#include "plugin.c"

int main(void)
{
    listener s = { .fd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK, 0) };
    assert(s.fd >= 0);
    // Two due connections produce no packet. The third must still run now.
    idle = 2;
    assert(!pump(&s) && writes == 1 && polls == 4);
    // Even a connection that perpetually reschedules itself cannot spin.
    polls = writes = 0;
    idle = PACKET_BUDGET + 1;
    wait_forever = 1;
    assert(!pump(&s) && !writes && polls == PACKET_BUDGET);
    wait_forever = 0;
    // Retry the exact sealed datagram before asking QUIC for another.
    idle = polls = writes = 0;
    blocked = 1;
    assert(!pump(&s) && writes == 1 && polls == 1);
    assert(!pump(&s) && writes == 2 && polls == 2);
    assert(!pump(&s) && writes == 2 && polls == 3);
    // A persistently full socket cannot hold the listener indefinitely.
    polls = writes = 0;
    blocked = 2;
    assert(!pump(&s) && writes == 1);
    assert(!pump(&s) && writes == 2 && polls == 1);
    assert(!pump(&s) && writes == 2 && polls == 2);
    close(s.fd);
    return 0;
}
