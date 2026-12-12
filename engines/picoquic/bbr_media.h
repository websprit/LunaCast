#ifndef LC_PICO_BBR_MEDIA_H
#define LC_PICO_BBR_MEDIA_H

#include <stdint.h>

// Acknowledging a previously declared loss proves reordering. Retain the
// normal three-packet trigger until then and never defer beyond 32 packets.
// picoquic still runs its time-based loss detection below this threshold.
static inline int64_t lc_bbr_reorder_threshold(uint64_t gap)
{
    return gap < 3 ? 3 : gap >= 31 ? 32 : (int64_t)gap + 1;
}

// Smooth over 32 packets instead of 16 so a few adjacent gaps caused by
// jitter do not force BBR1L out of STARTUP. A repeated timeout takes the
// original fast path. Persistent congestion and ECN bypass this filter.
static inline int lc_bbr_loss(double *rate, uint64_t *last, uint64_t packet, int repeated_timeout)
{
    if (packet <= *last) return 0;
    uint64_t distance = packet - *last;
    if (distance > 128) distance = 128;
    for (uint64_t i = 0; i < distance; i++) *rate *= 31.0 / 32.0;
    *rate += (1.0 - *rate) / 32.0;
    *last = packet;
    return repeated_timeout || *rate > 0.20;
}

#endif
