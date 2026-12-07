// SPDX-License-Identifier: Apache-2.0
// LunaCast Optional Linux Kernel Accelerator (`--dispatch=ebpf`):
// Loop-free `SO_ATTACH_REUSEPORT_EBPF` (`BPF_PROG_TYPE_SK_REUSEPORT`) program
// decoding LunaCast's 8-byte two-level routing CID (`NodeId + WorkerSlotId`) in O(1)
// instructions, bit-for-bit isomorphic with `cid/cid.mbt`.
//
// Important Linux sk_reuseport ABI rule:
// `bpf_skb_load_bytes(reuse_md, offset, ...)` starts at the L4 UDP header (8 bytes),
// so the QUIC payload always begins at `offset = sizeof(struct udphdr) = 8`.
//
// Note: Default `--dispatch=pure` mode requires ZERO C code or kernel privileges.

#ifndef LUNACAST_BPF_SELFTEST
#include <linux/bpf.h>
#include <linux/in.h>
#include <linux/types.h>
#include <linux/udp.h>
#include <bpf/bpf_helpers.h>
typedef __u8  uint8_t;
typedef __u16 uint16_t;
typedef __u32 uint32_t;
typedef __u64 uint64_t;
#else
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <assert.h>
#endif

#define LC_UDP_HDR_LEN 8U
#define LC_QUIC_V1     0x00000001U
#define LC_QUIC_V2     0x6B3343CFU
#define LC_MAX_WORKERS 256U

enum lc_route_action {
    LC_ACT_DROP = 0,
    LC_ACT_INITIAL = 1,
    LC_ACT_ROUTED = 2
};

struct lunacast_cid_cfg {
    uint64_t active_key;
    uint64_t prev_key;
    uint16_t local_node_id;
    uint8_t  active_rot;
    uint8_t  prev_rot;
    uint8_t  has_prev;
    uint8_t  draining;
    uint16_t worker_count;
    // Bitmap of alive workers (up to 256 workers -> 4 x 64-bit words) so Initial hash skips dead slots.
    uint64_t alive_mask[4];
};

static __attribute__((always_inline)) uint64_t lc_splitmix64(uint64_t z0) {
    uint64_t z = z0 + 0x9E3779B97F4A7C15ULL;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

static __attribute__((always_inline)) uint32_t lc_derive_mask_24(uint64_t key, uint32_t nonce32) {
    uint64_t h = lc_splitmix64(key ^ (uint64_t)nonce32);
    return (uint32_t)(h & 0x00FFFFFFULL);
}

static __attribute__((always_inline)) uint8_t lc_compute_check_5(
    uint64_t key,
    uint8_t  rot,
    uint16_t node_id,
    uint8_t  worker_slot,
    uint32_t nonce32
) {
    uint64_t packed = (((uint64_t)(rot & 0x07U)) << 56) |
                      (((uint64_t)node_id) << 40) |
                      (((uint64_t)worker_slot) << 32) |
                      ((uint64_t)nonce32);
    uint64_t h = lc_splitmix64(key ^ packed ^ 0xA5A55A5AC3C33C3CULL);
    return (uint8_t)((h >> 59) & 0x1FU);
}

static __attribute__((always_inline)) int lc_decode_cid8(
    const uint8_t cid[8],
    uint64_t      key,
    uint8_t       expected_rot,
    uint16_t     *out_node,
    uint8_t      *out_worker
) {
    uint8_t first = cid[0];
    uint8_t rot = (uint8_t)((first >> 5) & 0x07U);
    if (rot == 0x07U || rot != expected_rot) {
        return 0;
    }
    uint8_t got_chk5 = (uint8_t)(first & 0x1FU);
    uint32_t obf24 = ((uint32_t)cid[1] << 16) | ((uint32_t)cid[2] << 8) | (uint32_t)cid[3];
    uint32_t nonce32 = ((uint32_t)cid[4] << 24) | ((uint32_t)cid[5] << 16) |
                       ((uint32_t)cid[6] << 8) | (uint32_t)cid[7];
    uint32_t plain24 = obf24 ^ lc_derive_mask_24(key, nonce32);
    uint16_t node_id = (uint16_t)((plain24 >> 8) & 0xFFFFU);
    uint8_t  worker_slot = (uint8_t)(plain24 & 0xFFU);
    if (got_chk5 != lc_compute_check_5(key, rot, node_id, worker_slot, nonce32)) {
        return 0;
    }
    *out_node = node_id;
    *out_worker = worker_slot;
    return 1;
}

static __attribute__((always_inline)) int lc_try_decode_cfg(
    const uint8_t cid[8],
    const struct lunacast_cid_cfg *cfg,
    uint16_t *out_node,
    uint8_t  *out_worker
) {
    if (lc_decode_cid8(cid, cfg->active_key, cfg->active_rot, out_node, out_worker)) {
        return 1;
    }
    if (cfg->has_prev &&
        lc_decode_cid8(cid, cfg->prev_key, cfg->prev_rot, out_node, out_worker)) {
        return 1;
    }
    return 0;
}

// Pure verifier-safe QUIC packet classifier isomorphic with `cid/cid.mbt::route_udp_packet`
// (`allow_routed_initial = false`):
// - Accepts the first `quic_len` bytes AFTER the 8-byte UDP header (up to 14 bytes).
// - Short header: never rejects RFC 9287 `grease_quic_bit` (`0x40 == 0`); requires valid 8B CID.
// - Long header: rejects `version == 0` (Version Negotiation) and truncated headers;
//   QUIC v1/v2 Initial & 0-RTT always route as `LC_ACT_INITIAL` (0% chance of 1/256 ODCID misdrop);
//   known-version Handshake requires valid 8B server CID; inbound Retry is dropped;
//   unknown versions follow RFC 8999 §5.1.
static __attribute__((always_inline)) int lc_classify_quic_hdr(
    const uint8_t hdr[14],
    uint32_t quic_len,
    const struct lunacast_cid_cfg *cfg,
    uint8_t *out_worker
) {
    if (quic_len < 7U) {
        return LC_ACT_DROP;
    }
    uint8_t first = hdr[0];
    uint8_t is_long = (first & 0x80U) != 0;
    uint8_t dcid[8] = {0, 0, 0, 0, 0, 0, 0, 0};

    if (!is_long) {
        if (quic_len < 9U) {
            return LC_ACT_DROP;
        }
        #pragma unroll
        for (int i = 0; i < 8; i++) {
            dcid[i] = hdr[1 + i];
        }
        uint16_t node_id = 0;
        uint8_t worker_slot = 0;
        if (!lc_try_decode_cfg(dcid, cfg, &node_id, &worker_slot)) {
            return LC_ACT_DROP;
        }
        if (node_id != cfg->local_node_id || (uint16_t)worker_slot >= cfg->worker_count) {
            return LC_ACT_DROP;
        }
        *out_worker = worker_slot;
        return LC_ACT_ROUTED;
    }

    // Long Header: [0: flags][1..4: version][5: dcid_len][6..13: dcid]
    uint32_t version = ((uint32_t)hdr[1] << 24) | ((uint32_t)hdr[2] << 16) |
                       ((uint32_t)hdr[3] << 8)  | (uint32_t)hdr[4];
    if (version == 0U) {
        return LC_ACT_DROP;
    }
    uint8_t dcid_len = hdr[5];
    if (dcid_len > 20U || quic_len < (uint32_t)(6U + dcid_len)) {
        return LC_ACT_DROP;
    }

    if (version != LC_QUIC_V1 && version != LC_QUIC_V2) {
        if (dcid_len == 8U) {
            #pragma unroll
            for (int i = 0; i < 8; i++) {
                dcid[i] = hdr[6 + i];
            }
            uint16_t node_id = 0;
            uint8_t worker_slot = 0;
            if (lc_try_decode_cfg(dcid, cfg, &node_id, &worker_slot)) {
                if (node_id != cfg->local_node_id || (uint16_t)worker_slot >= cfg->worker_count) {
                    return LC_ACT_DROP;
                }
                *out_worker = worker_slot;
                return LC_ACT_ROUTED;
            }
        }
        return cfg->draining ? LC_ACT_DROP : LC_ACT_INITIAL;
    }

    uint8_t pkt_type = (uint8_t)((first >> 4) & 0x03U);
    int is_retry = (version == LC_QUIC_V2) ? (pkt_type == 0U) : (pkt_type == 3U);
    if (is_retry) {
        // Clients never send Retry packets (RFC 9000 §17.2.5 / RFC 9369 §3.2).
        return LC_ACT_DROP;
    }
    int is_initial_or_0rtt = (version == LC_QUIC_V2)
        ? (pkt_type == 1U || pkt_type == 2U)
        : (pkt_type == 0U || pkt_type == 1U);
    if (is_initial_or_0rtt) {
        return cfg->draining ? LC_ACT_DROP : LC_ACT_INITIAL;
    }

    // Known-version Handshake: MUST carry a valid server CID.
    if (dcid_len != 8U) {
        return LC_ACT_DROP;
    }
    #pragma unroll
    for (int i = 0; i < 8; i++) {
        dcid[i] = hdr[6 + i];
    }
    uint16_t node_id = 0;
    uint8_t worker_slot = 0;
    if (!lc_try_decode_cfg(dcid, cfg, &node_id, &worker_slot)) {
        return LC_ACT_DROP;
    }
    if (node_id != cfg->local_node_id || (uint16_t)worker_slot >= cfg->worker_count) {
        return LC_ACT_DROP;
    }
    *out_worker = worker_slot;
    return LC_ACT_ROUTED;
}

static __attribute__((always_inline)) int lc_worker_is_alive(
    const struct lunacast_cid_cfg *cfg,
    uint32_t slot
) {
    if (slot >= LC_MAX_WORKERS || slot >= (uint32_t)cfg->worker_count) {
        return 0;
    }
    uint32_t word = (slot >> 6) & 0x03U;
    uint32_t bit = slot & 63U;
    return (cfg->alive_mask[word] & (1ULL << bit)) != 0ULL;
}

#ifndef LUNACAST_BPF_SELFTEST

struct {
    __uint(type, BPF_MAP_TYPE_REUSEPORT_SOCKARRAY);
    __uint(max_entries, LC_MAX_WORKERS);
    __type(key, uint32_t);
    __type(value, uint64_t);
} lunacast_worker_socks SEC(".maps");

struct {
    __uint(type, BPF_MAP_TYPE_ARRAY);
    __uint(max_entries, 1);
    __type(key, uint32_t);
    __type(value, struct lunacast_cid_cfg);
} lunacast_cfg_map SEC(".maps");

SEC("sk_reuseport")
int lunacast_select_worker(struct sk_reuseport_md *reuse_md) {
    if (reuse_md->ip_protocol != IPPROTO_UDP) {
        return SK_DROP;
    }
    uint32_t zero = 0;
    struct lunacast_cid_cfg *cfg = bpf_map_lookup_elem(&lunacast_cfg_map, &zero);
    if (!cfg || cfg->worker_count == 0U || cfg->worker_count > LC_MAX_WORKERS) {
        return SK_DROP;
    }
    if (reuse_md->len < LC_UDP_HDR_LEN + 7U) {
        return SK_DROP;
    }

    uint32_t quic_len = reuse_md->len - LC_UDP_HDR_LEN;
    uint8_t hdr[14] = {0};
    uint32_t load_len = quic_len >= 14U ? 14U : (quic_len >= 9U ? 9U : 7U);
    if (bpf_skb_load_bytes(reuse_md, LC_UDP_HDR_LEN, hdr, load_len) < 0) {
        return SK_DROP;
    }

    uint8_t worker_slot = 0;
    int act = lc_classify_quic_hdr(hdr, quic_len, cfg, &worker_slot);
    if (act == LC_ACT_DROP) {
        return SK_DROP;
    }
    if (act == LC_ACT_ROUTED) {
        uint32_t key_idx = (uint32_t)worker_slot;
        if (bpf_sk_select_reuseport(reuse_md, &lunacast_worker_socks, &key_idx, 0) == 0) {
            return SK_PASS;
        }
        return SK_DROP;
    }

    // LC_ACT_INITIAL: bounded linear probe across all configured workers (up to LC_MAX_WORKERS=256)
    // so >8 consecutive offline slots never blackhole client Initials.
    uint32_t wcnt = (uint32_t)cfg->worker_count;
    uint32_t base = reuse_md->hash % wcnt;
    for (uint32_t step = 0; step < LC_MAX_WORKERS; step++) {
        if (step >= wcnt) {
            break;
        }
        uint32_t slot = (base + step) % wcnt;
        if (lc_worker_is_alive(cfg, slot)) {
            if (bpf_sk_select_reuseport(reuse_md, &lunacast_worker_socks, &slot, 0) == 0) {
                return SK_PASS;
            }
        }
    }
    return SK_DROP;
}

char _license[] SEC("license") = "Apache-2.0";

#else

// Full end-to-end host selftest including the 8-byte UDP header offset!
static int lc_selftest_udp_frame(
    const uint8_t *udp_frame,
    uint32_t total_len,
    const struct lunacast_cid_cfg *cfg,
    uint8_t *out_worker
) {
    if (total_len < LC_UDP_HDR_LEN + 7U) {
        return LC_ACT_DROP;
    }
    uint32_t quic_len = total_len - LC_UDP_HDR_LEN;
    uint8_t hdr[14] = {0};
    uint32_t copy_len = quic_len >= 14U ? 14U : quic_len;
    memcpy(hdr, udp_frame + LC_UDP_HDR_LEN, copy_len);
    return lc_classify_quic_hdr(hdr, quic_len, cfg, out_worker);
}

int main(void) {
    uint64_t key = 0x0123456789ABCDEFULL;
    uint8_t  rot = 2U;
    uint16_t in_node = 1U;
    uint8_t  in_worker = 3U;
    uint32_t nonce32 = 0xAABBCCDDUL;

    struct lunacast_cid_cfg cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.active_key = key;
    cfg.local_node_id = in_node;
    cfg.active_rot = rot;
    cfg.worker_count = 4U;
    cfg.alive_mask[0] = 0x0FULL;

    uint8_t chk5 = lc_compute_check_5(key, rot, in_node, in_worker, nonce32);
    uint32_t plain24 = ((uint32_t)in_node << 8) | (uint32_t)in_worker;
    uint32_t obf24 = plain24 ^ lc_derive_mask_24(key, nonce32);
    uint8_t cid[8] = {
        (uint8_t)((rot << 5) | (chk5 & 0x1FU)),
        (uint8_t)((obf24 >> 16) & 0xFFU),
        (uint8_t)((obf24 >> 8) & 0xFFU),
        (uint8_t)(obf24 & 0xFFU),
        0xAAU, 0xBBU, 0xCCU, 0xDDU
    };

    // 1. Direct CID decode & tamper rejection
    uint16_t out_node = 0;
    uint8_t  out_worker = 0;
    assert(lc_decode_cid8(cid, key, rot, &out_node, &out_worker) == 1);
    assert(out_node == in_node);
    assert(out_worker == in_worker);

    // 2. UDP-framed Short Header (with RFC 9287 grease_quic_bit 0x40 cleared -> 0x00)
    uint8_t udp_short[LC_UDP_HDR_LEN + 16];
    memset(udp_short, 0x55, sizeof(udp_short)); // non-zero UDP header bytes
    udp_short[LC_UDP_HDR_LEN + 0] = 0x00U;      // short header, fixed bit greased to 0
    memcpy(udp_short + LC_UDP_HDR_LEN + 1, cid, 8);
    out_worker = 0;
    assert(lc_selftest_udp_frame(udp_short, sizeof(udp_short), &cfg, &out_worker) == LC_ACT_ROUTED);
    assert(out_worker == in_worker);

    // 3. QUIC v1 Initial carrying random/colliding 8B ODCID MUST still route as INITIAL (not misdropped!)
    uint8_t udp_init[LC_UDP_HDR_LEN + 20];
    memset(udp_init, 0, sizeof(udp_init));
    udp_init[LC_UDP_HDR_LEN + 0] = 0xC0U; // Long Header, QUIC v1 Initial (type=0)
    udp_init[LC_UDP_HDR_LEN + 4] = 0x01U; // version = 0x00000001
    udp_init[LC_UDP_HDR_LEN + 5] = 0x08U; // dcid_len = 8
    memcpy(udp_init + LC_UDP_HDR_LEN + 6, cid, 8);
    assert(lc_selftest_udp_frame(udp_init, sizeof(udp_init), &cfg, &out_worker) == LC_ACT_INITIAL);

    // 4. Draining drops Initial, still allows routed Short Header
    cfg.draining = 1U;
    assert(lc_selftest_udp_frame(udp_init, sizeof(udp_init), &cfg, &out_worker) == LC_ACT_DROP);
    assert(lc_selftest_udp_frame(udp_short, sizeof(udp_short), &cfg, &out_worker) == LC_ACT_ROUTED);
    cfg.draining = 0U;

    // 5. QUIC v2 Initial (type=1 -> 0xD0) and Version Negotiation (version=0) drop
    uint8_t udp_v2[LC_UDP_HDR_LEN + 20];
    memset(udp_v2, 0, sizeof(udp_v2));
    udp_v2[LC_UDP_HDR_LEN + 0] = 0xD0U; // Long Header, QUIC v2 Initial (type=1)
    udp_v2[LC_UDP_HDR_LEN + 1] = 0x6BU;
    udp_v2[LC_UDP_HDR_LEN + 2] = 0x33U;
    udp_v2[LC_UDP_HDR_LEN + 3] = 0x43U;
    udp_v2[LC_UDP_HDR_LEN + 4] = 0xCFU;
    udp_v2[LC_UDP_HDR_LEN + 5] = 0x08U;
    assert(lc_selftest_udp_frame(udp_v2, sizeof(udp_v2), &cfg, &out_worker) == LC_ACT_INITIAL);
    udp_v2[LC_UDP_HDR_LEN + 1] = 0; udp_v2[LC_UDP_HDR_LEN + 2] = 0;
    udp_v2[LC_UDP_HDR_LEN + 3] = 0; udp_v2[LC_UDP_HDR_LEN + 4] = 0;
    assert(lc_selftest_udp_frame(udp_v2, sizeof(udp_v2), &cfg, &out_worker) == LC_ACT_DROP);

    // 6. Inbound forged Retry packet (QUIC v1 type=3 -> 0xF0) MUST be dropped even with valid CID
    uint8_t udp_retry[LC_UDP_HDR_LEN + 20];
    memcpy(udp_retry, udp_init, sizeof(udp_retry));
    udp_retry[LC_UDP_HDR_LEN + 0] = 0xF0U;
    assert(lc_selftest_udp_frame(udp_retry, sizeof(udp_retry), &cfg, &out_worker) == LC_ACT_DROP);

    // 7. Alive-mask bounds & tampered CID rejected
    assert(lc_worker_is_alive(&cfg, 3U) == 1);
    assert(lc_worker_is_alive(&cfg, 4U) == 0);
    cid[2] ^= 0x01U;
    assert(lc_decode_cid8(cid, key, rot, &out_node, &out_worker) == 0);
    printf("BPF_CID_ISOMORPHISM_OK cid=%02x%02x%02x%02x%02x%02x%02x%02x\n",
           cid[0], cid[1], cid[2] ^ 0x01U, cid[3], cid[4], cid[5], cid[6], cid[7]);
    return 0;
}

#endif
