// SPDX-License-Identifier: Apache-2.0
// Native Linux `SO_ATTACH_REUSEPORT_EBPF` (`BPF_PROG_TYPE_SK_REUSEPORT`) runtime loader,
// Unix `AF_UNIX` `SCM_RIGHTS` worker-socket registrar, and cross-platform eBPF VM verifier.
//
// Zero external shared-library dependencies (`-lbpf` / `-lelf` NOT required):
// - On Linux (`__linux__`), invokes raw `syscall(__NR_bpf, ...)` directly to create
//   `BPF_MAP_TYPE_REUSEPORT_SOCKARRAY` + `BPF_MAP_TYPE_ARRAY`, load the loop-free DAG eBPF
//   bytecode isomorphic with `bpf/cid_reuseport.c`, receive worker UDP socket fds over an
//   authenticated abstract Unix domain socket, and attach `SO_ATTACH_REUSEPORT_EBPF`.
// - On all platforms (Linux, macOS, Windows), provides `lunacast_ebpf_bytecode_selftest()`
//   executing the exact emitted eBPF instruction stream in a deterministic 64-bit eBPF VM.

#ifdef __linux__
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#endif

#include <errno.h>
#ifndef ENOTSUP
#define ENOTSUP 129
#endif
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef LUNACAST_EBPF_NO_MOONBIT_H
#include <moonbit.h>
#else
#define MOONBIT_FFI_EXPORT
#endif

#ifdef __linux__
#include <fcntl.h>
#include <linux/bpf.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <unistd.h>
#ifndef SO_ATTACH_REUSEPORT_EBPF
#define SO_ATTACH_REUSEPORT_EBPF 52
#endif
#endif

#define LC_UDP_HDR_LEN 8U
#define LC_QUIC_V1     0x00000001U
#define LC_QUIC_V2     0x6B3343CFU
#define LC_MAX_WORKERS 256U

// Exact 56-byte ABI layout shared with `bpf/cid_reuseport.c` and `bpf/ebpf_attach_check.c`.
struct lunacast_cid_cfg {
  uint64_t active_key;
  uint64_t prev_key;
  uint16_t local_node_id;
  uint8_t  active_rot;
  uint8_t  prev_rot;
  uint8_t  has_prev;
  uint8_t  draining;
  uint16_t worker_count;
  uint64_t alive_mask[4];
};

// Portable 8-byte little-endian eBPF instruction matching Linux `<linux/bpf.h> struct bpf_insn`.
struct lc_bpf_insn {
  uint8_t code;
  uint8_t regs;
  int16_t off;
  int32_t imm;
};

#ifdef __linux__
_Static_assert(sizeof(struct lc_bpf_insn) == sizeof(struct bpf_insn), "bpf_insn size mismatch");
_Static_assert(sizeof(struct lunacast_cid_cfg) == 56, "lunacast_cid_cfg size mismatch");
#define LC_MD_OFF_LEN         ((int16_t)offsetof(struct sk_reuseport_md, len))
#define LC_MD_OFF_IP_PROTOCOL ((int16_t)offsetof(struct sk_reuseport_md, ip_protocol))
#define LC_MD_OFF_HASH        ((int16_t)offsetof(struct sk_reuseport_md, hash))
#else
#define LC_MD_OFF_LEN         16
#define LC_MD_OFF_IP_PROTOCOL 24
#define LC_MD_OFF_HASH        32
#endif

// Standard eBPF opcodes (`<linux/bpf_common.h>` / `<linux/bpf.h>`).
#define LC_R0  0
#define LC_R1  1
#define LC_R2  2
#define LC_R3  3
#define LC_R4  4
#define LC_R5  5
#define LC_R6  6
#define LC_R7  7
#define LC_R8  8
#define LC_R9  9
#define LC_R10 10

#define LC_REGS(dst, src) ((uint8_t)((((src) & 0x0FU) << 4) | ((dst) & 0x0FU)))

#define LC_INSN(c, d, s, o, i) \
  ((struct lc_bpf_insn){ (uint8_t)(c), LC_REGS((d), (s)), (int16_t)(o), (int32_t)(i) })

#define LC_BPF_W   0x00
#define LC_BPF_H   0x08
#define LC_BPF_B   0x10
#define LC_BPF_DW  0x18

#define LC_ALU64_K(op, dst, imm32) LC_INSN(0x07 | (op) | 0x00, (dst), 0, 0, (imm32))
#define LC_ALU64_X(op, dst, src)   LC_INSN(0x07 | (op) | 0x08, (dst), (src), 0, 0)
#define LC_MOV64_K(dst, imm32)     LC_ALU64_K(0xb0, (dst), (imm32))
#define LC_MOV64_X(dst, src)       LC_ALU64_X(0xb0, (dst), (src))
#define LC_ADD64_K(dst, imm32)     LC_ALU64_K(0x00, (dst), (imm32))
#define LC_ADD64_X(dst, src)       LC_ALU64_X(0x00, (dst), (src))
#define LC_SUB64_K(dst, imm32)     LC_ALU64_K(0x10, (dst), (imm32))
#define LC_MUL64_X(dst, src)       LC_ALU64_X(0x20, (dst), (src))
#define LC_OR64_X(dst, src)        LC_ALU64_X(0x40, (dst), (src))
#define LC_AND64_K(dst, imm32)     LC_ALU64_K(0x50, (dst), (imm32))
#define LC_AND64_X(dst, src)       LC_ALU64_X(0x50, (dst), (src))
#define LC_LSH64_K(dst, imm32)     LC_ALU64_K(0x60, (dst), (imm32))
#define LC_LSH64_X(dst, src)       LC_ALU64_X(0x60, (dst), (src))
#define LC_RSH64_K(dst, imm32)     LC_ALU64_K(0x70, (dst), (imm32))
#define LC_MOD64_X(dst, src)       LC_ALU64_X(0x90, (dst), (src))
#define LC_XOR64_X(dst, src)       LC_ALU64_X(0xa0, (dst), (src))

#define LC_LDX_MEM(sz, dst, src, off16) LC_INSN(0x61 | (sz), (dst), (src), (off16), 0)
#define LC_STX_MEM(sz, dst, src, off16) LC_INSN(0x63 | (sz), (dst), (src), (off16), 0)

#define LC_JMP_A(off16)                 LC_INSN(0x05, 0, 0, (off16), 0)
#define LC_JMP_K(op, dst, imm32, off16) LC_INSN(0x05 | (op) | 0x00, (dst), 0, (off16), (imm32))
#define LC_JMP_X(op, dst, src, off16)   LC_INSN(0x05 | (op) | 0x08, (dst), (src), (off16), 0)
#define LC_CALL(func_id)                LC_INSN(0x85, 0, 0, 0, (func_id))
#define LC_EXIT()                       LC_INSN(0x95, 0, 0, 0, 0)

#define LC_JOP_EQ  0x10
#define LC_JOP_GT  0x20
#define LC_JOP_GE  0x30
#define LC_JOP_NE  0x50
#define LC_JOP_LT  0xa0
#define LC_JOP_LE  0xb0

#define LC_FUNC_MAP_LOOKUP_ELEM     1
#define LC_FUNC_SKB_LOAD_BYTES      26
#define LC_FUNC_SK_SELECT_REUSEPORT 82

enum {
  LBL_DROP = 0,
  LBL_PASS,
  LBL_LOAD_9_OR_7,
  LBL_LOAD_7,
  LBL_DO_LOAD,
  LBL_LONG_HDR,
  LBL_KNOWN_V1,
  LBL_KNOWN_V2,
  LBL_KNOWN_HS,
  LBL_DECODE_CID,
  LBL_TRY_PREV,
  LBL_CID_MISS,
  LBL_CID_MATCHED,
  LBL_INIT_CHECK_DRAIN,
  LBL_STAGE_A_W1,
  LBL_STAGE_A_W2,
  LBL_STAGE_A_W3,
  LBL_STAGE_A_SCAN_W1,
  LBL_STAGE_A_SCAN_W2,
  LBL_STAGE_A_SCAN_W3,
  LBL_CTZ_A,
  LBL_WRAP_FROM_0,
  LBL_CTZ_B,
  LBL_SELECT_SLOT,
  LBL_COUNT
};

struct lc_jmp_fixup {
  size_t insn_idx;
  int    target_lbl;
};

struct lc_ebpf_builder {
  struct lc_bpf_insn *buf;
  size_t cap;
  size_t len;
  int    lbl_pos[LBL_COUNT];
  struct lc_jmp_fixup fixups[128];
  size_t fixup_len;
  int    overflow;
};

static void lc_emit(struct lc_ebpf_builder *b, struct lc_bpf_insn insn) {
  if (b->len >= b->cap) {
    b->overflow = 1;
    return;
  }
  b->buf[b->len++] = insn;
}

static void lc_emit_ld_imm64(struct lc_ebpf_builder *b, uint8_t dst, uint8_t src, uint64_t val) {
  lc_emit(b, LC_INSN(0x18, dst, src, 0, (int32_t)(uint32_t)(val & 0xFFFFFFFFULL)));
  lc_emit(b, LC_INSN(0x00, 0, 0, 0, (int32_t)(uint32_t)(val >> 32)));
}

static void lc_emit_ld_map_fd(struct lc_ebpf_builder *b, uint8_t dst, int map_fd) {
  // BPF_PSEUDO_MAP_FD == 1 in `src_reg`.
  lc_emit_ld_imm64(b, dst, 1, (uint32_t)map_fd);
}

static void lc_mark_label(struct lc_ebpf_builder *b, int lbl) {
  if (lbl >= 0 && lbl < LBL_COUNT) {
    b->lbl_pos[lbl] = (int)b->len;
  }
}

static void lc_emit_jmp_lbl(struct lc_ebpf_builder *b, struct lc_bpf_insn insn, int lbl) {
  if (b->fixup_len >= 128) {
    b->overflow = 1;
    return;
  }
  b->fixups[b->fixup_len++] = (struct lc_jmp_fixup){ b->len, lbl };
  lc_emit(b, insn);
}

// Load big-endian 24-bit `obf24` (`[fp + base_off + 1..3]`) into `R2` and
// big-endian 32-bit `nonce32` (`[fp + base_off + 4..7]`) into `R3`, and `cid[0]` into `R1`.
static void lc_emit_load_cid8_from_stack(struct lc_ebpf_builder *b, int16_t base_off) {
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R1, LC_R10, base_off + 0));

  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R2, LC_R10, base_off + 1));
  lc_emit(b, LC_LSH64_K(LC_R2, 16));
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, base_off + 2));
  lc_emit(b, LC_LSH64_K(LC_R4, 8));
  lc_emit(b, LC_OR64_X(LC_R2, LC_R4));
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, base_off + 3));
  lc_emit(b, LC_OR64_X(LC_R2, LC_R4));

  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R3, LC_R10, base_off + 4));
  lc_emit(b, LC_LSH64_K(LC_R3, 24));
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, base_off + 5));
  lc_emit(b, LC_LSH64_K(LC_R4, 16));
  lc_emit(b, LC_OR64_X(LC_R3, LC_R4));
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, base_off + 6));
  lc_emit(b, LC_LSH64_K(LC_R4, 8));
  lc_emit(b, LC_OR64_X(LC_R3, LC_R4));
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, base_off + 7));
  lc_emit(b, LC_OR64_X(LC_R3, LC_R4));
}

// Emit in-place SplitMix64 on `reg` using scratch `tmp` (`reg` and `tmp` must differ).
static void lc_emit_splitmix64(struct lc_ebpf_builder *b, uint8_t reg, uint8_t tmp) {
  lc_emit_ld_imm64(b, tmp, 0, 0x9E3779B97F4A7C15ULL);
  lc_emit(b, LC_ADD64_X(reg, tmp));

  lc_emit(b, LC_MOV64_X(tmp, reg));
  lc_emit(b, LC_RSH64_K(tmp, 30));
  lc_emit(b, LC_XOR64_X(reg, tmp));
  lc_emit_ld_imm64(b, tmp, 0, 0xBF58476D1CE4E5B9ULL);
  lc_emit(b, LC_MUL64_X(reg, tmp));

  lc_emit(b, LC_MOV64_X(tmp, reg));
  lc_emit(b, LC_RSH64_K(tmp, 27));
  lc_emit(b, LC_XOR64_X(reg, tmp));
  lc_emit_ld_imm64(b, tmp, 0, 0x94D049BB133111EBULL);
  lc_emit(b, LC_MUL64_X(reg, tmp));

  lc_emit(b, LC_MOV64_X(tmp, reg));
  lc_emit(b, LC_RSH64_K(tmp, 31));
  lc_emit(b, LC_XOR64_X(reg, tmp));
}

// Try decoding saved CID (`[R10-16]=first(u8)`, `[R10-12]=obf24(u32)`, `[R10-8]=nonce32(u32)`)
// against `cfg` key at `key_off` and `rot_off`. On match, sets `R4=node_id`, `R5=worker_slot`
// and jumps to `LBL_CID_MATCHED`; on mismatch, jumps to `miss_lbl`.
static void lc_emit_try_key(
    struct lc_ebpf_builder *b,
    int16_t key_off,
    int16_t rot_off,
    int miss_lbl
) {
  // R1 = first, R2 = rot = (first >> 5) & 7
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R1, LC_R10, -16));
  lc_emit(b, LC_MOV64_X(LC_R2, LC_R1));
  lc_emit(b, LC_RSH64_K(LC_R2, 5));
  lc_emit(b, LC_AND64_K(LC_R2, 0x07));
  lc_emit(b, LC_LDX_MEM(LC_BPF_B, LC_R3, LC_R7, rot_off));
  lc_emit_jmp_lbl(b, LC_JMP_X(LC_JOP_NE, LC_R2, LC_R3, 0), miss_lbl);

  // R8 = key, R3 = nonce32
  lc_emit(b, LC_LDX_MEM(LC_BPF_DW, LC_R8, LC_R7, key_off));
  lc_emit(b, LC_LDX_MEM(LC_BPF_W, LC_R3, LC_R10, -8));

  // mask24 = splitmix64(key ^ nonce32) & 0x00FFFFFF
  lc_emit(b, LC_MOV64_X(LC_R4, LC_R8));
  lc_emit(b, LC_XOR64_X(LC_R4, LC_R3));
  lc_emit_splitmix64(b, LC_R4, LC_R5);
  lc_emit(b, LC_AND64_K(LC_R4, 0x00FFFFFF));

  // plain24 = obf24 ^ mask24; R4 = node_id = plain24 >> 8; R5 = worker_slot = plain24 & 0xFF
  lc_emit(b, LC_LDX_MEM(LC_BPF_W, LC_R5, LC_R10, -12));
  lc_emit(b, LC_XOR64_X(LC_R4, LC_R5));
  lc_emit(b, LC_MOV64_X(LC_R5, LC_R4));
  lc_emit(b, LC_RSH64_K(LC_R4, 8));
  lc_emit(b, LC_AND64_K(LC_R4, 0xFFFF));
  lc_emit(b, LC_AND64_K(LC_R5, 0xFF));

  // packed = (rot << 56) | (node_id << 40) | (worker_slot << 32) | nonce32
  // R2 still holds `rot`, R3 still holds `nonce32`!
  lc_emit(b, LC_LSH64_K(LC_R2, 56));
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R4));
  lc_emit(b, LC_LSH64_K(LC_R0, 40));
  lc_emit(b, LC_OR64_X(LC_R2, LC_R0));
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R5));
  lc_emit(b, LC_LSH64_K(LC_R0, 32));
  lc_emit(b, LC_OR64_X(LC_R2, LC_R0));
  lc_emit(b, LC_OR64_X(LC_R2, LC_R3));

  // chk5 = (splitmix64(key ^ packed ^ 0xA5A55A5AC3C33C3C) >> 59) & 0x1F
  lc_emit(b, LC_XOR64_X(LC_R2, LC_R8));
  lc_emit_ld_imm64(b, LC_R0, 0, 0xA5A55A5AC3C33C3CULL);
  lc_emit(b, LC_XOR64_X(LC_R2, LC_R0));
  lc_emit_splitmix64(b, LC_R2, LC_R0);
  lc_emit(b, LC_RSH64_K(LC_R2, 59));
  lc_emit(b, LC_AND64_K(LC_R2, 0x1F));

  // got_chk5 = first & 0x1F (R1 still holds `first`!)
  lc_emit(b, LC_AND64_K(LC_R1, 0x1F));
  lc_emit_jmp_lbl(b, LC_JMP_X(LC_JOP_NE, LC_R1, LC_R2, 0), miss_lbl);
  lc_emit_jmp_lbl(b, LC_JMP_A(0), LBL_CID_MATCHED);
}

// Compute `R5 = base_slot + ctz64(R2)` (`R2` guaranteed non-zero, `R5` initially `word_idx << 6`),
// using `R0` and `R3` as scratch registers (100% branch-forward binary ctz64).
static void lc_emit_add_ctz64(struct lc_ebpf_builder *b) {
  // if ((R2 & 0xFFFFFFFF) == 0) { R5 += 32; R2 >>= 32; }
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R2));
  lc_emit(b, LC_LSH64_K(LC_R0, 32));
  lc_emit(b, LC_JMP_K(LC_JOP_NE, LC_R0, 0, 2));
  lc_emit(b, LC_ADD64_K(LC_R5, 32));
  lc_emit(b, LC_RSH64_K(LC_R2, 32));

  // if ((R2 & 0xFFFF) == 0) { R5 += 16; R2 >>= 16; }
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R2));
  lc_emit(b, LC_AND64_K(LC_R0, 0xFFFF));
  lc_emit(b, LC_JMP_K(LC_JOP_NE, LC_R0, 0, 2));
  lc_emit(b, LC_ADD64_K(LC_R5, 16));
  lc_emit(b, LC_RSH64_K(LC_R2, 16));

  // if ((R2 & 0xFF) == 0) { R5 += 8; R2 >>= 8; }
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R2));
  lc_emit(b, LC_AND64_K(LC_R0, 0xFF));
  lc_emit(b, LC_JMP_K(LC_JOP_NE, LC_R0, 0, 2));
  lc_emit(b, LC_ADD64_K(LC_R5, 8));
  lc_emit(b, LC_RSH64_K(LC_R2, 8));

  // if ((R2 & 0x0F) == 0) { R5 += 4; R2 >>= 4; }
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R2));
  lc_emit(b, LC_AND64_K(LC_R0, 0x0F));
  lc_emit(b, LC_JMP_K(LC_JOP_NE, LC_R0, 0, 2));
  lc_emit(b, LC_ADD64_K(LC_R5, 4));
  lc_emit(b, LC_RSH64_K(LC_R2, 4));

  // if ((R2 & 0x03) == 0) { R5 += 2; R2 >>= 2; }
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R2));
  lc_emit(b, LC_AND64_K(LC_R0, 0x03));
  lc_emit(b, LC_JMP_K(LC_JOP_NE, LC_R0, 0, 2));
  lc_emit(b, LC_ADD64_K(LC_R5, 2));
  lc_emit(b, LC_RSH64_K(LC_R2, 2));

  // if ((R2 & 0x01) == 0) { R5 += 1; }
  lc_emit(b, LC_MOV64_X(LC_R0, LC_R2));
  lc_emit(b, LC_AND64_K(LC_R0, 0x01));
  lc_emit(b, LC_JMP_K(LC_JOP_NE, LC_R0, 0, 1));
  lc_emit(b, LC_ADD64_K(LC_R5, 1));
}

size_t lunacast_build_reuseport_bpf_insns(
    int cfg_map_fd,
    int sock_map_fd,
    struct lc_bpf_insn *out_buf,
    size_t cap
) {
  struct lc_ebpf_builder b;
  memset(&b, 0, sizeof(b));
  b.buf = out_buf;
  b.cap = cap;
  for (int i = 0; i < LBL_COUNT; i++) {
    b.lbl_pos[i] = -1;
  }

  // 1. Entry: save `reuse_md` in R6, require `ip_protocol == IPPROTO_UDP (17)`.
  lc_emit(&b, LC_MOV64_X(LC_R6, LC_R1));
  lc_emit(&b, LC_LDX_MEM(LC_BPF_W, LC_R2, LC_R6, LC_MD_OFF_IP_PROTOCOL));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 17, 0), LBL_DROP);

  // Zero-initialize stack `[R10 - 24 .. R10 - 1]` (three 8-byte slots).
  lc_emit(&b, LC_MOV64_K(LC_R0, 0));
  lc_emit(&b, LC_STX_MEM(LC_BPF_DW, LC_R10, LC_R0, -8));
  lc_emit(&b, LC_STX_MEM(LC_BPF_DW, LC_R10, LC_R0, -16));
  lc_emit(&b, LC_STX_MEM(LC_BPF_DW, LC_R10, LC_R0, -24));

  // Lookup `cfg = bpf_map_lookup_elem(&lunacast_cfg_map, R10 - 4)`.
  lc_emit_ld_map_fd(&b, LC_R1, cfg_map_fd);
  lc_emit(&b, LC_MOV64_X(LC_R2, LC_R10));
  lc_emit(&b, LC_ADD64_K(LC_R2, -4));
  lc_emit(&b, LC_CALL(LC_FUNC_MAP_LOOKUP_ELEM));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R0, 0, 0), LBL_DROP);
  lc_emit(&b, LC_MOV64_X(LC_R7, LC_R0));

  // Validate `0 < cfg->worker_count <= 256`.
  lc_emit(&b, LC_LDX_MEM(LC_BPF_H, LC_R1, LC_R7, 22));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R1, 0, 0), LBL_DROP);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_GT, LC_R1, LC_MAX_WORKERS, 0), LBL_DROP);

  // Validate `reuse_md->len >= 8 + 7` and compute `R8 = quic_len = len - 8`.
  lc_emit(&b, LC_LDX_MEM(LC_BPF_W, LC_R8, LC_R6, LC_MD_OFF_LEN));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_LT, LC_R8, (int32_t)(LC_UDP_HDR_LEN + 7U), 0), LBL_DROP);
  lc_emit(&b, LC_SUB64_K(LC_R8, (int32_t)LC_UDP_HDR_LEN));

  // Load 14, 9, or 7 constant bytes starting after the 8-byte UDP header into `[R10 - 24]`.
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_LT, LC_R8, 14, 0), LBL_LOAD_9_OR_7);
  lc_emit(&b, LC_MOV64_K(LC_R4, 14));
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_DO_LOAD);

  lc_mark_label(&b, LBL_LOAD_9_OR_7);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_LT, LC_R8, 9, 0), LBL_LOAD_7);
  lc_emit(&b, LC_MOV64_K(LC_R4, 9));
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_DO_LOAD);

  lc_mark_label(&b, LBL_LOAD_7);
  lc_emit(&b, LC_MOV64_K(LC_R4, 7));

  lc_mark_label(&b, LBL_DO_LOAD);
  lc_emit(&b, LC_MOV64_X(LC_R1, LC_R6));
  lc_emit(&b, LC_MOV64_K(LC_R2, (int32_t)LC_UDP_HDR_LEN));
  lc_emit(&b, LC_MOV64_X(LC_R3, LC_R10));
  lc_emit(&b, LC_ADD64_K(LC_R3, -24));
  lc_emit(&b, LC_CALL(LC_FUNC_SKB_LOAD_BYTES));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R0, 0, 0), LBL_DROP);

  // 2. Classify QUIC header (`first = hdr[0]` at `[R10 - 24]`).
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R1, LC_R10, -24));
  lc_emit(&b, LC_MOV64_X(LC_R2, LC_R1));
  lc_emit(&b, LC_AND64_K(LC_R2, 0x80));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_LONG_HDR);

  // Short Header (`is_long == 0`): accepts greased `0x40 == 0` (RFC 9287), requires `quic_len >= 9`.
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_LT, LC_R8, 9, 0), LBL_DROP);
  lc_emit_load_cid8_from_stack(&b, -23); // `hdr[1..8]`
  lc_emit(&b, LC_MOV64_K(LC_R9, 0));     // decode miss -> DROP
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_DECODE_CID);

  // Long Header (`hdr[0..13]` at `[R10 - 24 .. -11]`).
  lc_mark_label(&b, LBL_LONG_HDR);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R2, LC_R10, -23));
  lc_emit(&b, LC_LSH64_K(LC_R2, 24));
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, -22));
  lc_emit(&b, LC_LSH64_K(LC_R4, 16));
  lc_emit(&b, LC_OR64_X(LC_R2, LC_R4));
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, -21));
  lc_emit(&b, LC_LSH64_K(LC_R4, 8));
  lc_emit(&b, LC_OR64_X(LC_R2, LC_R4));
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, -20));
  lc_emit(&b, LC_OR64_X(LC_R2, LC_R4));
  // Drop Version Negotiation (`version == 0`).
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R2, 0, 0), LBL_DROP);

  // `dcid_len = hdr[5]` at `[R10 - 19]`.
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R3, LC_R10, -19));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_GT, LC_R3, 20, 0), LBL_DROP);
  lc_emit(&b, LC_MOV64_X(LC_R4, LC_R3));
  lc_emit(&b, LC_ADD64_K(LC_R4, 6));
  lc_emit_jmp_lbl(&b, LC_JMP_X(LC_JOP_LT, LC_R8, LC_R4, 0), LBL_DROP);

  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R2, (int32_t)LC_QUIC_V1, 0), LBL_KNOWN_V1);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R2, (int32_t)LC_QUIC_V2, 0), LBL_KNOWN_V2);

  // Unknown QUIC version (RFC 8999 §5.1): try routing 8B CID if valid, else INITIAL.
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R3, 8, 0), LBL_INIT_CHECK_DRAIN);
  lc_emit_load_cid8_from_stack(&b, -18); // `hdr[6..13]`
  lc_emit(&b, LC_MOV64_K(LC_R9, 1));     // decode miss -> INITIAL
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_DECODE_CID);

  // QUIC v1: Retry(3) -> DROP; Initial(0) / 0-RTT(1) -> INITIAL; Handshake(2) -> require 8B CID.
  lc_mark_label(&b, LBL_KNOWN_V1);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, -24));
  lc_emit(&b, LC_RSH64_K(LC_R4, 4));
  lc_emit(&b, LC_AND64_K(LC_R4, 0x03));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R4, 3, 0), LBL_DROP);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_LE, LC_R4, 1, 0), LBL_INIT_CHECK_DRAIN);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_KNOWN_HS);

  // QUIC v2: Retry(0) -> DROP; Initial(1) / 0-RTT(2) -> INITIAL; Handshake(3) -> require 8B CID.
  lc_mark_label(&b, LBL_KNOWN_V2);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R10, -24));
  lc_emit(&b, LC_RSH64_K(LC_R4, 4));
  lc_emit(&b, LC_AND64_K(LC_R4, 0x03));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R4, 0, 0), LBL_DROP);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_LE, LC_R4, 2, 0), LBL_INIT_CHECK_DRAIN);

  lc_mark_label(&b, LBL_KNOWN_HS);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R3, 8, 0), LBL_DROP);
  lc_emit_load_cid8_from_stack(&b, -18); // `hdr[6..13]`
  lc_emit(&b, LC_MOV64_K(LC_R9, 0));     // decode miss -> DROP

  // 3. 8-byte routing CID decoder (`R1=first, R2=obf24, R3=nonce32, R9=fallback_initial`).
  lc_mark_label(&b, LBL_DECODE_CID);
  lc_emit(&b, LC_MOV64_X(LC_R4, LC_R1));
  lc_emit(&b, LC_RSH64_K(LC_R4, 5));
  lc_emit(&b, LC_AND64_K(LC_R4, 0x07));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R4, 0x07, 0), LBL_CID_MISS);

  // Stash `(first, obf24, nonce32)` into aligned stack slots `[-16], [-12], [-8]`.
  lc_emit(&b, LC_STX_MEM(LC_BPF_B, LC_R10, LC_R1, -16));
  lc_emit(&b, LC_STX_MEM(LC_BPF_W, LC_R10, LC_R2, -12));
  lc_emit(&b, LC_STX_MEM(LC_BPF_W, LC_R10, LC_R3, -8));

  // Try `active_key` (`off=0`, `active_rot` at `off=18`).
  lc_emit_try_key(&b, 0, 18, LBL_TRY_PREV);

  // Try `prev_key` (`off=8`, `prev_rot` at `off=19`) when `has_prev != 0` (`off=20`).
  lc_mark_label(&b, LBL_TRY_PREV);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R4, LC_R7, 20));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R4, 0, 0), LBL_CID_MISS);
  lc_emit_try_key(&b, 8, 19, LBL_CID_MISS);

  lc_mark_label(&b, LBL_CID_MISS);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R9, 0, 0), LBL_INIT_CHECK_DRAIN);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_DROP);

  // Matched CID (`R4 = node_id`, `R5 = worker_slot`): check local node & worker bounds!
  lc_mark_label(&b, LBL_CID_MATCHED);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_H, LC_R1, LC_R7, 16)); // `local_node_id`
  lc_emit_jmp_lbl(&b, LC_JMP_X(LC_JOP_NE, LC_R4, LC_R1, 0), LBL_DROP);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_H, LC_R1, LC_R7, 22)); // `worker_count`
  lc_emit_jmp_lbl(&b, LC_JMP_X(LC_JOP_GE, LC_R5, LC_R1, 0), LBL_DROP);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_SELECT_SLOT);

  // 4. `LC_ACT_INITIAL`: reject when draining (`off=21`), else O(1) loop-free bitmask probe!
  lc_mark_label(&b, LBL_INIT_CHECK_DRAIN);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_B, LC_R1, LC_R7, 21));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R1, 0, 0), LBL_DROP);

  lc_emit(&b, LC_LDX_MEM(LC_BPF_H, LC_R8, LC_R7, 22)); // `wcnt`
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R8, 0, 0), LBL_DROP);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_GT, LC_R8, LC_MAX_WORKERS, 0), LBL_DROP);

  lc_emit(&b, LC_LDX_MEM(LC_BPF_W, LC_R9, LC_R6, LC_MD_OFF_HASH));
  lc_emit(&b, LC_MOD64_X(LC_R9, LC_R8)); // `base = hash % wcnt` (0..255)

  // `R4 = w0 = base >> 6` (0..3), `R0 = ~0ULL << (base & 63)`.
  lc_emit(&b, LC_MOV64_X(LC_R4, LC_R9));
  lc_emit(&b, LC_RSH64_K(LC_R4, 6));
  lc_emit(&b, LC_AND64_K(LC_R9, 63));
  lc_emit(&b, LC_MOV64_K(LC_R0, -1));
  lc_emit(&b, LC_LSH64_X(LC_R0, LC_R9));

  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R4, 1, 0), LBL_STAGE_A_W1);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R4, 2, 0), LBL_STAGE_A_W2);
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_GE, LC_R4, 3, 0), LBL_STAGE_A_W3);

  // w0 == 0: check `alive_mask[0] & mask_ge`, else scan w1, w2, w3.
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 24));
  lc_emit(&b, LC_AND64_X(LC_R2, LC_R0));
  lc_emit(&b, LC_MOV64_K(LC_R5, 0));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_A);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_STAGE_A_SCAN_W1);

  lc_mark_label(&b, LBL_STAGE_A_W1);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 32));
  lc_emit(&b, LC_AND64_X(LC_R2, LC_R0));
  lc_emit(&b, LC_MOV64_K(LC_R5, 64));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_A);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_STAGE_A_SCAN_W2);

  lc_mark_label(&b, LBL_STAGE_A_W2);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 40));
  lc_emit(&b, LC_AND64_X(LC_R2, LC_R0));
  lc_emit(&b, LC_MOV64_K(LC_R5, 128));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_A);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_STAGE_A_SCAN_W3);

  lc_mark_label(&b, LBL_STAGE_A_W3);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 48));
  lc_emit(&b, LC_AND64_X(LC_R2, LC_R0));
  lc_emit(&b, LC_MOV64_K(LC_R5, 192));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_A);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_WRAP_FROM_0);

  lc_mark_label(&b, LBL_STAGE_A_SCAN_W1);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 32));
  lc_emit(&b, LC_MOV64_K(LC_R5, 64));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_A);

  lc_mark_label(&b, LBL_STAGE_A_SCAN_W2);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 40));
  lc_emit(&b, LC_MOV64_K(LC_R5, 128));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_A);

  lc_mark_label(&b, LBL_STAGE_A_SCAN_W3);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 48));
  lc_emit(&b, LC_MOV64_K(LC_R5, 192));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_A);
  lc_emit_jmp_lbl(&b, LC_JMP_A(0), LBL_WRAP_FROM_0);

  lc_mark_label(&b, LBL_CTZ_A);
  lc_emit_add_ctz64(&b);
  lc_emit_jmp_lbl(&b, LC_JMP_X(LC_JOP_LT, LC_R5, LC_R8, 0), LBL_SELECT_SLOT);

  // Stage B: wrap around from slot 0 (`alive_mask[0..3]`).
  lc_mark_label(&b, LBL_WRAP_FROM_0);
  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 24));
  lc_emit(&b, LC_MOV64_K(LC_R5, 0));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_B);

  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 32));
  lc_emit(&b, LC_MOV64_K(LC_R5, 64));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_B);

  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 40));
  lc_emit(&b, LC_MOV64_K(LC_R5, 128));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_NE, LC_R2, 0, 0), LBL_CTZ_B);

  lc_emit(&b, LC_LDX_MEM(LC_BPF_DW, LC_R2, LC_R7, 48));
  lc_emit(&b, LC_MOV64_K(LC_R5, 192));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R2, 0, 0), LBL_DROP);

  lc_mark_label(&b, LBL_CTZ_B);
  lc_emit_add_ctz64(&b);
  lc_emit_jmp_lbl(&b, LC_JMP_X(LC_JOP_GE, LC_R5, LC_R8, 0), LBL_DROP);

  // 5. Select socket `R5` from `lunacast_worker_socks`!
  lc_mark_label(&b, LBL_SELECT_SLOT);
  lc_emit(&b, LC_STX_MEM(LC_BPF_W, LC_R10, LC_R5, -4));
  lc_emit(&b, LC_MOV64_X(LC_R1, LC_R6));
  lc_emit_ld_map_fd(&b, LC_R2, sock_map_fd);
  lc_emit(&b, LC_MOV64_X(LC_R3, LC_R10));
  lc_emit(&b, LC_ADD64_K(LC_R3, -4));
  lc_emit(&b, LC_MOV64_K(LC_R4, 0));
  lc_emit(&b, LC_CALL(LC_FUNC_SK_SELECT_REUSEPORT));
  lc_emit_jmp_lbl(&b, LC_JMP_K(LC_JOP_EQ, LC_R0, 0, 0), LBL_PASS);

  lc_mark_label(&b, LBL_DROP);
  lc_emit(&b, LC_MOV64_K(LC_R0, 0)); // SK_DROP == 0
  lc_emit(&b, LC_EXIT());

  lc_mark_label(&b, LBL_PASS);
  lc_emit(&b, LC_MOV64_K(LC_R0, 1)); // SK_PASS == 1
  lc_emit(&b, LC_EXIT());

  if (b.overflow) {
    return 0;
  }
  // Patch forward jump offsets (`target_pc - (pc + 1)`) and enforce loop-free DAG invariant!
  for (size_t i = 0; i < b.fixup_len; i++) {
    size_t pc = b.fixups[i].insn_idx;
    int tgt = b.lbl_pos[b.fixups[i].target_lbl];
    if (tgt < 0 || tgt <= (int)pc || (tgt - (int)(pc + 1)) > 32767) {
      return 0;
    }
    b.buf[pc].off = (int16_t)(tgt - (int)(pc + 1));
  }
  return b.len;
}

// ============================================================================
// Cross-platform deterministic 64-bit eBPF VM verifier for `lunacast_build_reuseport_bpf_insns`
// ============================================================================

struct lc_vm_md {
  const uint8_t *udp_frame;
  uint32_t       total_len;
  uint32_t       ip_protocol;
  uint32_t       hash;
};

static int lc_run_ebpf_vm(
    const struct lc_bpf_insn *prog,
    size_t prog_len,
    const struct lc_vm_md *md,
    const struct lunacast_cid_cfg *cfg,
    int32_t *out_selected_slot
) {
  uint64_t r[11] = {0};
  uint8_t stack[512] = {0};
  const uintptr_t md_tag  = 0x10000000ULL;
  const uintptr_t cfg_tag = 0x20000000ULL;
  const uintptr_t fp_base = 0x30000000ULL;
  const uintptr_t map_cfg_tag  = 0x40000001ULL;
  const uintptr_t map_sock_tag = 0x40000002ULL;

  r[LC_R1] = md_tag;
  r[LC_R10] = fp_base + sizeof(stack);
  *out_selected_slot = -1;

  size_t pc = 0;
  size_t steps = 0;
  while (pc < prog_len) {
    if (++steps > 1024) {
      return -1; // Guaranteed loop-free DAG must finish in << 1024 instructions
    }
    struct lc_bpf_insn in = prog[pc];
    uint8_t dst = in.regs & 0x0FU;
    uint8_t src = (in.regs >> 4) & 0x0FU;
    if (dst > 10 || src > 10) {
      return -2;
    }

    if (in.code == 0x18) { // LD_IMM64
      if (pc + 1 >= prog_len) {
        return -3;
      }
      uint64_t lo = (uint32_t)in.imm;
      uint64_t hi = (uint32_t)prog[pc + 1].imm;
      if (src == 1) {
        r[dst] = (in.imm == 101) ? map_cfg_tag : ((in.imm == 102) ? map_sock_tag : 0);
      } else {
        r[dst] = lo | (hi << 32);
      }
      pc += 2;
      continue;
    }

    uint8_t cls = in.code & 0x07U;
    if (cls == 0x07U) { // ALU64
      uint64_t rhs = (in.code & 0x08U) ? r[src] : (uint64_t)(int64_t)in.imm;
      uint8_t op = in.code & 0xF0U;
      switch (op) {
        case 0x00: r[dst] += rhs; break;
        case 0x10: r[dst] -= rhs; break;
        case 0x20: r[dst] *= rhs; break;
        case 0x40: r[dst] |= rhs; break;
        case 0x50: r[dst] &= rhs; break;
        case 0x60: r[dst] <<= (rhs & 63U); break;
        case 0x70: r[dst] >>= (rhs & 63U); break;
        case 0x90: if (rhs == 0) return -4; r[dst] %= rhs; break;
        case 0xa0: r[dst] ^= rhs; break;
        case 0xb0: r[dst] = rhs; break;
        default: return -5;
      }
      pc += 1;
      continue;
    }

    if (cls == 0x01U) { // LDX_MEM
      uint8_t sz = in.code & 0x18U;
      size_t nbytes = (sz == LC_BPF_B) ? 1 : ((sz == LC_BPF_H) ? 2 : ((sz == LC_BPF_W) ? 4 : 8));
      uintptr_t addr = (uintptr_t)((int64_t)r[src] + in.off);
      const uint8_t *p = NULL;
      uint32_t md_val = 0;
      if (r[src] == md_tag) {
        if (nbytes != 4) return -6;
        if (in.off == LC_MD_OFF_LEN) md_val = md->total_len;
        else if (in.off == LC_MD_OFF_IP_PROTOCOL) md_val = md->ip_protocol;
        else if (in.off == LC_MD_OFF_HASH) md_val = md->hash;
        else return -6;
        p = (const uint8_t *)&md_val;
      } else if (addr >= cfg_tag && addr + nbytes <= cfg_tag + sizeof(*cfg)) {
        p = ((const uint8_t *)cfg) + (addr - cfg_tag);
      } else if (addr >= fp_base && addr + nbytes <= fp_base + sizeof(stack)) {
        p = stack + (addr - fp_base);
      } else {
        return -7;
      }
      uint64_t v = 0;
      memcpy(&v, p, nbytes);
      r[dst] = v;
      pc += 1;
      continue;
    }

    if (cls == 0x03U) { // STX_MEM
      uint8_t sz = in.code & 0x18U;
      size_t nbytes = (sz == LC_BPF_B) ? 1 : ((sz == LC_BPF_H) ? 2 : ((sz == LC_BPF_W) ? 4 : 8));
      uintptr_t addr = (uintptr_t)((int64_t)r[dst] + in.off);
      if (addr < fp_base || addr + nbytes > fp_base + sizeof(stack)) {
        return -8;
      }
      memcpy(stack + (addr - fp_base), &r[src], nbytes);
      pc += 1;
      continue;
    }

    if (cls == 0x05U) { // JMP64 / CALL / EXIT
      if (in.code == 0x95U) { // EXIT
        return (int)r[LC_R0];
      }
      if (in.code == 0x85U) { // CALL
        if (in.imm == LC_FUNC_MAP_LOOKUP_ELEM) {
          if (r[LC_R1] != map_cfg_tag) return -9;
          uintptr_t ka = (uintptr_t)r[LC_R2];
          if (ka < fp_base || ka + 4 > fp_base + sizeof(stack)) return -9;
          uint32_t k = 0;
          memcpy(&k, stack + (ka - fp_base), 4);
          r[LC_R0] = (k == 0) ? cfg_tag : 0;
        } else if (in.imm == LC_FUNC_SKB_LOAD_BYTES) {
          if (r[LC_R1] != md_tag) return -10;
          uint64_t off = r[LC_R2];
          uintptr_t dst_a = (uintptr_t)r[LC_R3];
          uint64_t len = r[LC_R4];
          if (dst_a < fp_base || dst_a + len > fp_base + sizeof(stack)) return -10;
          if (off + len > md->total_len) {
            r[LC_R0] = (uint64_t)(int64_t)(-EFAULT);
          } else {
            memcpy(stack + (dst_a - fp_base), md->udp_frame + off, (size_t)len);
            r[LC_R0] = 0;
          }
        } else if (in.imm == LC_FUNC_SK_SELECT_REUSEPORT) {
          if (r[LC_R1] != md_tag || r[LC_R2] != map_sock_tag) return -11;
          uintptr_t ka = (uintptr_t)r[LC_R3];
          if (ka < fp_base || ka + 4 > fp_base + sizeof(stack)) return -11;
          uint32_t slot = 0;
          memcpy(&slot, stack + (ka - fp_base), 4);
          if (slot < cfg->worker_count) {
            *out_selected_slot = (int32_t)slot;
            r[LC_R0] = 0;
          } else {
            r[LC_R0] = (uint64_t)(int64_t)(-ENOENT);
          }
        } else {
          return -12;
        }
        // Clobber caller-saved R1..R5 just like the Linux kernel ABI!
        r[LC_R1] = r[LC_R2] = r[LC_R3] = r[LC_R4] = r[LC_R5] = 0xDEADDEADDEADDEADULL;
        pc += 1;
        continue;
      }
      if (in.code == 0x05U) { // JA
        if (in.off < 0) return -13;
        pc = pc + 1 + (size_t)in.off;
        continue;
      }
      uint64_t lhs = r[dst];
      uint64_t rhs = (in.code & 0x08U) ? r[src] : (uint64_t)(int64_t)in.imm;
      uint8_t op = in.code & 0xF0U;
      int take = 0;
      switch (op) {
        case LC_JOP_EQ: take = (lhs == rhs); break;
        case LC_JOP_NE: take = (lhs != rhs); break;
        case LC_JOP_GT: take = (lhs > rhs); break;
        case LC_JOP_GE: take = (lhs >= rhs); break;
        case LC_JOP_LT: take = (lhs < rhs); break;
        case LC_JOP_LE: take = (lhs <= rhs); break;
        default: return -14;
      }
      if (in.off < 0) return -13;
      pc = take ? (pc + 1 + (size_t)in.off) : (pc + 1);
      continue;
    }
    return -15;
  }
  return -16;
}

static uint64_t lc_host_splitmix64(uint64_t z0) {
  uint64_t z = z0 + 0x9E3779B97F4A7C15ULL;
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
  return z ^ (z >> 31);
}

static void lc_host_encode_cid8(
    uint8_t out[8],
    uint64_t key,
    uint8_t rot,
    uint16_t node_id,
    uint8_t worker_slot,
    uint32_t nonce32
) {
  uint32_t mask24 = (uint32_t)(lc_host_splitmix64(key ^ (uint64_t)nonce32) & 0x00FFFFFFULL);
  uint32_t plain24 = (((uint32_t)node_id) << 8) | (uint32_t)worker_slot;
  uint32_t obf24 = plain24 ^ mask24;
  uint64_t packed = (((uint64_t)(rot & 0x07U)) << 56) |
                    (((uint64_t)node_id) << 40) |
                    (((uint64_t)worker_slot) << 32) |
                    ((uint64_t)nonce32);
  uint8_t chk5 = (uint8_t)((lc_host_splitmix64(key ^ packed ^ 0xA5A55A5AC3C33C3CULL) >> 59) & 0x1FU);
  out[0] = (uint8_t)(((rot & 0x07U) << 5) | chk5);
  out[1] = (uint8_t)((obf24 >> 16) & 0xFFU);
  out[2] = (uint8_t)((obf24 >> 8) & 0xFFU);
  out[3] = (uint8_t)(obf24 & 0xFFU);
  out[4] = (uint8_t)((nonce32 >> 24) & 0xFFU);
  out[5] = (uint8_t)((nonce32 >> 16) & 0xFFU);
  out[6] = (uint8_t)((nonce32 >> 8) & 0xFFU);
  out[7] = (uint8_t)(nonce32 & 0xFFU);
}

MOONBIT_FFI_EXPORT
int32_t lunacast_ebpf_bytecode_selftest(void) {
  struct lc_bpf_insn prog[512];
  size_t len = lunacast_build_reuseport_bpf_insns(101, 102, prog, 512);
  if (len == 0 || len >= 512) {
    return -100;
  }

  struct lunacast_cid_cfg cfg;
  memset(&cfg, 0, sizeof(cfg));
  cfg.active_key = 0x0123456789ABCDEFULL;
  cfg.prev_key   = 0xFEDCBA9876543210ULL;
  cfg.local_node_id = 7U;
  cfg.active_rot = 2U;
  cfg.prev_rot   = 1U;
  cfg.has_prev   = 1U;
  cfg.worker_count = 70U;
  cfg.alive_mask[0] = (1ULL << 2);  // slot 2 alive
  cfg.alive_mask[1] = (1ULL << 3);  // slot 67 alive

  uint8_t cid_active[8];
  lc_host_encode_cid8(cid_active, cfg.active_key, cfg.active_rot, 7U, 67U, 0xAABBCCDDUL);
  uint8_t cid_prev[8];
  lc_host_encode_cid8(cid_prev, cfg.prev_key, cfg.prev_rot, 7U, 2U, 0x11223344UL);

  // 1. Short Header with greased fixed bit (0x00) + active key -> SK_PASS(1), slot 67
  uint8_t udp_short[LC_UDP_HDR_LEN + 16];
  memset(udp_short, 0x55, sizeof(udp_short));
  udp_short[LC_UDP_HDR_LEN + 0] = 0x00U;
  memcpy(udp_short + LC_UDP_HDR_LEN + 1, cid_active, 8);
  struct lc_vm_md md = { udp_short, sizeof(udp_short), 17U, 0U };
  int32_t slot = -1;
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 1 || slot != 67) return -101;

  // 2. Short Header with `prev_key` rotation -> SK_PASS(1), slot 2
  memcpy(udp_short + LC_UDP_HDR_LEN + 1, cid_prev, 8);
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 1 || slot != 2) return -102;

  // 3. Tampered Short Header -> SK_DROP(0)
  udp_short[LC_UDP_HDR_LEN + 3] ^= 0x01U;
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 0) return -103;

  // 4. QUIC v1 Initial carrying random/colliding ODCID:
  //    hash=60 -> scans past word 0 bit 2 into word 1 bit 3 -> slot 67!
  uint8_t udp_init[LC_UDP_HDR_LEN + 20];
  memset(udp_init, 0, sizeof(udp_init));
  udp_init[LC_UDP_HDR_LEN + 0] = 0xC0U;
  udp_init[LC_UDP_HDR_LEN + 4] = 0x01U;
  udp_init[LC_UDP_HDR_LEN + 5] = 0x08U;
  memcpy(udp_init + LC_UDP_HDR_LEN + 6, cid_active, 8);
  md.udp_frame = udp_init;
  md.total_len = sizeof(udp_init);
  md.hash = 60U;
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 1 || slot != 67) return -104;

  // 5. Wrap-around Initial probe: hash=68 (past slot 67) -> wraps around to slot 2!
  md.hash = 68U;
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 1 || slot != 2) return -105;

  // 6. Draining drops Initial, still routes Short Header!
  cfg.draining = 1U;
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 0) return -106;
  memcpy(udp_short + LC_UDP_HDR_LEN + 1, cid_active, 8);
  md.udp_frame = udp_short;
  md.total_len = sizeof(udp_short);
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 1 || slot != 67) return -107;
  cfg.draining = 0U;

  // 7. QUIC v1 forged Retry (`0xF0`) & Version Negotiation (`version == 0`) -> SK_DROP(0)
  uint8_t udp_retry[LC_UDP_HDR_LEN + 20];
  memcpy(udp_retry, udp_init, sizeof(udp_retry));
  udp_retry[LC_UDP_HDR_LEN + 0] = 0xF0U;
  md.udp_frame = udp_retry;
  md.total_len = sizeof(udp_retry);
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 0) return -108;

  udp_retry[LC_UDP_HDR_LEN + 0] = 0xC0U;
  udp_retry[LC_UDP_HDR_LEN + 4] = 0x00U;
  if (lc_run_ebpf_vm(prog, len, &md, &cfg, &slot) != 0) return -109;

  return (int32_t)len;
}

// ============================================================================
// Linux Runtime Kernel `SO_ATTACH_REUSEPORT_EBPF` Manager & `SCM_RIGHTS` IPC
// ============================================================================

#ifdef __linux__

struct lc_ebpf_ctx {
  int prog_fd;
  int sock_map_fd;
  int cfg_map_fd;
  int unix_srv_fd;
  int attached;
  uint8_t auth_token[32];
  struct lunacast_cid_cfg cfg;
};

static int lc_sys_bpf(int cmd, union bpf_attr *attr, unsigned int size) {
  return (int)syscall(__NR_bpf, cmd, attr, size);
}

static int lc_const_time_eq32(const uint8_t a[32], const uint8_t b[32]) {
  uint8_t diff = 0;
  for (int i = 0; i < 32; i++) {
    diff |= (uint8_t)(a[i] ^ b[i]);
  }
  return diff == 0;
}

static int lc_update_cfg_map(struct lc_ebpf_ctx *ctx) {
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  uint32_t zero = 0;
  attr.map_fd = (uint32_t)ctx->cfg_map_fd;
  attr.key = (uintptr_t)&zero;
  attr.value = (uintptr_t)&ctx->cfg;
  attr.flags = BPF_ANY;
  return lc_sys_bpf(BPF_MAP_UPDATE_ELEM, &attr, sizeof(attr));
}

static void lc_close_ebpf_ctx(struct lc_ebpf_ctx *ctx) {
  if (!ctx) return;
  if (ctx->unix_srv_fd >= 0) close(ctx->unix_srv_fd);
  if (ctx->prog_fd >= 0) close(ctx->prog_fd);
  if (ctx->sock_map_fd >= 0) close(ctx->sock_map_fd);
  if (ctx->cfg_map_fd >= 0) close(ctx->cfg_map_fd);
  memset(ctx, 0, sizeof(*ctx));
  free(ctx);
}

static struct lc_ebpf_ctx *lc_create_ebpf_ctx_internal(
    uint16_t node_id,
    uint16_t worker_count,
    uint64_t active_key,
    uint8_t  active_rot,
    uint64_t prev_key,
    uint8_t  prev_rot,
    uint8_t  has_prev,
    const uint8_t *sock_name_ascii,
    int32_t  sock_name_len,
    const uint8_t *auth_token32,
    int32_t *out_err_code
) {
  *out_err_code = 0;
  struct lc_ebpf_ctx *ctx = (struct lc_ebpf_ctx *)calloc(1, sizeof(struct lc_ebpf_ctx));
  if (!ctx) {
    *out_err_code = ENOMEM;
    return NULL;
  }
  ctx->prog_fd = -1;
  ctx->sock_map_fd = -1;
  ctx->cfg_map_fd = -1;
  ctx->unix_srv_fd = -1;
  if (auth_token32) {
    memcpy(ctx->auth_token, auth_token32, 32);
  }

  // 1. Create `BPF_MAP_TYPE_REUSEPORT_SOCKARRAY` (`max_entries = 256`).
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_type = BPF_MAP_TYPE_REUSEPORT_SOCKARRAY;
  attr.key_size = sizeof(uint32_t);
  attr.value_size = sizeof(uint64_t);
  attr.max_entries = LC_MAX_WORKERS;
  ctx->sock_map_fd = lc_sys_bpf(BPF_MAP_CREATE, &attr, sizeof(attr));
  if (ctx->sock_map_fd < 0) {
    *out_err_code = errno ? errno : EPERM;
    lc_close_ebpf_ctx(ctx);
    return NULL;
  }

  // 2. Create `BPF_MAP_TYPE_ARRAY` (`max_entries = 1`, value = `struct lunacast_cid_cfg`).
  memset(&attr, 0, sizeof(attr));
  attr.map_type = BPF_MAP_TYPE_ARRAY;
  attr.key_size = sizeof(uint32_t);
  attr.value_size = sizeof(struct lunacast_cid_cfg);
  attr.max_entries = 1;
  ctx->cfg_map_fd = lc_sys_bpf(BPF_MAP_CREATE, &attr, sizeof(attr));
  if (ctx->cfg_map_fd < 0) {
    *out_err_code = errno ? errno : EPERM;
    lc_close_ebpf_ctx(ctx);
    return NULL;
  }

  ctx->cfg.active_key = active_key;
  ctx->cfg.prev_key = prev_key;
  ctx->cfg.local_node_id = node_id;
  ctx->cfg.active_rot = active_rot;
  ctx->cfg.prev_rot = prev_rot;
  ctx->cfg.has_prev = has_prev;
  ctx->cfg.draining = 0;
  ctx->cfg.worker_count = worker_count;
  if (lc_update_cfg_map(ctx) < 0) {
    *out_err_code = errno ? errno : EINVAL;
    lc_close_ebpf_ctx(ctx);
    return NULL;
  }

  // 3. Build & load `BPF_PROG_TYPE_SK_REUSEPORT` program into the Linux kernel.
  struct lc_bpf_insn insns[512];
  size_t insn_cnt = lunacast_build_reuseport_bpf_insns(
      ctx->cfg_map_fd, ctx->sock_map_fd, insns, 512);
  if (insn_cnt == 0) {
    *out_err_code = EFAULT;
    lc_close_ebpf_ctx(ctx);
    return NULL;
  }

  static const char license_str[] = "Apache-2.0";
  memset(&attr, 0, sizeof(attr));
  attr.prog_type = BPF_PROG_TYPE_SK_REUSEPORT;
  attr.insn_cnt = (uint32_t)insn_cnt;
  attr.insns = (uintptr_t)insns;
  attr.license = (uintptr_t)license_str;
  ctx->prog_fd = lc_sys_bpf(BPF_PROG_LOAD, &attr, sizeof(attr));
  if (ctx->prog_fd < 0) {
    *out_err_code = errno ? errno : EPERM;
    lc_close_ebpf_ctx(ctx);
    return NULL;
  }

  // 4. Optional abstract Unix Domain Socket listener for multi-worker `SCM_RIGHTS` registration.
  if (sock_name_ascii && sock_name_len > 0) {
    if ((size_t)sock_name_len + 2 > sizeof(((struct sockaddr_un *)0)->sun_path)) {
      *out_err_code = ENAMETOOLONG;
      lc_close_ebpf_ctx(ctx);
      return NULL;
    }
    int usrv = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (usrv < 0) {
      *out_err_code = errno ? errno : EIO;
      lc_close_ebpf_ctx(ctx);
      return NULL;
    }
    ctx->unix_srv_fd = usrv;
    struct sockaddr_un sun;
    memset(&sun, 0, sizeof(sun));
    sun.sun_family = AF_UNIX;
    sun.sun_path[0] = '\0'; // Linux abstract namespace: zero filesystem footprint!
    memcpy(&sun.sun_path[1], sock_name_ascii, (size_t)sock_name_len);
    socklen_t slen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)sock_name_len);
    if (bind(usrv, (struct sockaddr *)&sun, slen) < 0 || listen(usrv, 256) < 0) {
      *out_err_code = errno ? errno : EADDRINUSE;
      lc_close_ebpf_ctx(ctx);
      return NULL;
    }
  }
  return ctx;
}

static int lc_register_worker_sock_fd(struct lc_ebpf_ctx *ctx, uint32_t slot, int udp_fd) {
  if (!ctx || slot >= ctx->cfg.worker_count || slot >= LC_MAX_WORKERS || udp_fd < 0) {
    return -EINVAL;
  }
  uint64_t val = (uint64_t)(uint32_t)udp_fd;
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_fd = (uint32_t)ctx->sock_map_fd;
  attr.key = (uintptr_t)&slot;
  attr.value = (uintptr_t)&val;
  attr.flags = BPF_ANY;
  if (lc_sys_bpf(BPF_MAP_UPDATE_ELEM, &attr, sizeof(attr)) < 0) {
    return -(errno ? errno : EINVAL);
  }
  if (!ctx->attached) {
    int pfd = ctx->prog_fd;
    if (setsockopt(udp_fd, SOL_SOCKET, SO_ATTACH_REUSEPORT_EBPF, &pfd, sizeof(pfd)) < 0) {
      return -(errno ? errno : EPERM);
    }
    ctx->attached = 1;
  } else {
    // Idempotent re-attach in case all previous sockets in the reuseport group cycled.
    int pfd = ctx->prog_fd;
    (void)setsockopt(udp_fd, SOL_SOCKET, SO_ATTACH_REUSEPORT_EBPF, &pfd, sizeof(pfd));
  }
  return 0;
}

#endif // __linux__

MOONBIT_FFI_EXPORT
uint64_t lunacast_ebpf_create(
    int32_t  node_id,
    int32_t  worker_count,
    uint64_t active_key,
    int32_t  active_rot,
    uint64_t prev_key,
    int32_t  prev_rot,
    int32_t  has_prev,
    const uint8_t *sock_name_ascii,
    int32_t  sock_name_len,
    const uint8_t *auth_token32,
    int32_t *out_err_arr
) {
#ifdef __linux__
  int32_t err = 0;
  struct lc_ebpf_ctx *ctx = lc_create_ebpf_ctx_internal(
      (uint16_t)node_id,
      (uint16_t)worker_count,
      active_key,
      (uint8_t)active_rot,
      prev_key,
      (uint8_t)prev_rot,
      (uint8_t)(has_prev ? 1 : 0),
      sock_name_ascii,
      sock_name_len,
      auth_token32,
      &err);
  if (out_err_arr) {
    out_err_arr[0] = err;
  }
  return (uint64_t)(uintptr_t)ctx;
#else
  (void)node_id; (void)worker_count; (void)active_key; (void)active_rot;
  (void)prev_key; (void)prev_rot; (void)has_prev;
  (void)sock_name_ascii; (void)sock_name_len; (void)auth_token32;
  if (out_err_arr) {
    out_err_arr[0] = ENOTSUP;
  }
  return 0ULL;
#endif
}

MOONBIT_FFI_EXPORT
void lunacast_ebpf_close(uint64_t handle) {
#ifdef __linux__
  if (handle != 0ULL) {
    lc_close_ebpf_ctx((struct lc_ebpf_ctx *)(uintptr_t)handle);
  }
#else
  (void)handle;
#endif
}

MOONBIT_FFI_EXPORT
int32_t lunacast_ebpf_attach_local_fd(uint64_t handle, int32_t slot, int32_t udp_fd) {
#ifdef __linux__
  struct lc_ebpf_ctx *ctx = (struct lc_ebpf_ctx *)(uintptr_t)handle;
  if (!ctx) return -EINVAL;
  int rc = lc_register_worker_sock_fd(ctx, (uint32_t)slot, udp_fd);
  if (rc < 0) return rc;
  uint32_t w = ((uint32_t)slot >> 6) & 3U;
  uint32_t b = (uint32_t)slot & 63U;
  ctx->cfg.alive_mask[w] |= (1ULL << b);
  if (lc_update_cfg_map(ctx) < 0) {
    return -(errno ? errno : EINVAL);
  }
  return 0;
#else
  (void)handle; (void)slot; (void)udp_fd;
  return -ENOTSUP;
#endif
}

MOONBIT_FFI_EXPORT
int32_t lunacast_ebpf_poll_accept_worker(uint64_t handle) {
#ifdef __linux__
  struct lc_ebpf_ctx *ctx = (struct lc_ebpf_ctx *)(uintptr_t)handle;
  if (!ctx || ctx->unix_srv_fd < 0) return -EINVAL;
  int cfd = accept4(ctx->unix_srv_fd, NULL, NULL, SOCK_CLOEXEC);
  if (cfd < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
      return -1; // No pending connection yet
    }
    return -2;
  }
  struct timeval tv = { .tv_sec = 1, .tv_usec = 0 };
  (void)setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

  uint8_t payload[33]; // [0: slot_u8][1..32: auth_token32]
  struct iovec iov = { .iov_base = payload, .iov_len = sizeof(payload) };
  union {
    char buf[CMSG_SPACE(sizeof(int))];
    struct cmsghdr align;
  } cmsg_u;
  memset(&cmsg_u, 0, sizeof(cmsg_u));

  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = cmsg_u.buf;
  msg.msg_controllen = sizeof(cmsg_u.buf);

  ssize_t n = recvmsg(cfd, &msg, MSG_CMSG_CLOEXEC);
  int recv_fd = -1;
  struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
  if (cmsg && cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS &&
      cmsg->cmsg_len == CMSG_LEN(sizeof(int))) {
    memcpy(&recv_fd, CMSG_DATA(cmsg), sizeof(int));
  }

  if (n != (ssize_t)sizeof(payload) || recv_fd < 0 ||
      !lc_const_time_eq32(&payload[1], ctx->auth_token)) {
    if (recv_fd >= 0) close(recv_fd);
    close(cfd);
    return -3;
  }

  uint8_t slot = payload[0];
  int rc = lc_register_worker_sock_fd(ctx, (uint32_t)slot, recv_fd);
  uint8_t ack = (rc == 0) ? 1U : 0U;
  (void)send(cfd, &ack, 1, MSG_NOSIGNAL);
  close(recv_fd);
  close(cfd);
  return (rc == 0) ? (int32_t)slot : rc;
#else
  (void)handle;
  return -ENOTSUP;
#endif
}

MOONBIT_FFI_EXPORT
int32_t lunacast_ebpf_set_worker_alive(uint64_t handle, int32_t slot, int32_t alive) {
#ifdef __linux__
  struct lc_ebpf_ctx *ctx = (struct lc_ebpf_ctx *)(uintptr_t)handle;
  if (!ctx || slot < 0 || slot >= (int32_t)LC_MAX_WORKERS) return -EINVAL;
  uint32_t w = ((uint32_t)slot >> 6) & 3U;
  uint32_t b = (uint32_t)slot & 63U;
  if (alive) {
    ctx->cfg.alive_mask[w] |= (1ULL << b);
  } else {
    ctx->cfg.alive_mask[w] &= ~(1ULL << b);
  }
  return (lc_update_cfg_map(ctx) == 0) ? 0 : -(errno ? errno : EINVAL);
#else
  (void)handle; (void)slot; (void)alive;
  return -ENOTSUP;
#endif
}

MOONBIT_FFI_EXPORT
int32_t lunacast_ebpf_set_draining(uint64_t handle, int32_t draining) {
#ifdef __linux__
  struct lc_ebpf_ctx *ctx = (struct lc_ebpf_ctx *)(uintptr_t)handle;
  if (!ctx) return -EINVAL;
  ctx->cfg.draining = (uint8_t)(draining ? 1U : 0U);
  return (lc_update_cfg_map(ctx) == 0) ? 0 : -(errno ? errno : EINVAL);
#else
  (void)handle; (void)draining;
  return -ENOTSUP;
#endif
}

MOONBIT_FFI_EXPORT
int32_t lunacast_ebpf_send_worker_fd(
    const uint8_t *sock_name_ascii,
    int32_t sock_name_len,
    int32_t slot,
    int32_t udp_fd,
    const uint8_t *auth_token32
) {
#ifdef __linux__
  if (!sock_name_ascii || sock_name_len <= 0 || udp_fd < 0 || !auth_token32) {
    return -EINVAL;
  }
  if ((size_t)sock_name_len + 2 > sizeof(((struct sockaddr_un *)0)->sun_path)) {
    return -ENAMETOOLONG;
  }
  int cfd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
  if (cfd < 0) {
    return -(errno ? errno : EIO);
  }
  struct timeval tv = { .tv_sec = 2, .tv_usec = 0 };
  (void)setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
  (void)setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

  struct sockaddr_un sun;
  memset(&sun, 0, sizeof(sun));
  sun.sun_family = AF_UNIX;
  sun.sun_path[0] = '\0';
  memcpy(&sun.sun_path[1], sock_name_ascii, (size_t)sock_name_len);
  socklen_t slen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)sock_name_len);
  if (connect(cfd, (struct sockaddr *)&sun, slen) < 0) {
    int err = errno ? errno : ECONNREFUSED;
    close(cfd);
    return -err;
  }

  uint8_t payload[33];
  payload[0] = (uint8_t)(slot & 0xFF);
  memcpy(&payload[1], auth_token32, 32);
  struct iovec iov = { .iov_base = payload, .iov_len = sizeof(payload) };

  union {
    char buf[CMSG_SPACE(sizeof(int))];
    struct cmsghdr align;
  } cmsg_u;
  memset(&cmsg_u, 0, sizeof(cmsg_u));

  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = cmsg_u.buf;
  msg.msg_controllen = sizeof(cmsg_u.buf);

  struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
  cmsg->cmsg_level = SOL_SOCKET;
  cmsg->cmsg_type = SCM_RIGHTS;
  cmsg->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(cmsg), &udp_fd, sizeof(int));

  if (sendmsg(cfd, &msg, MSG_NOSIGNAL) != (ssize_t)sizeof(payload)) {
    int err = errno ? errno : EIO;
    close(cfd);
    return -err;
  }
  uint8_t ack = 0;
  ssize_t rn = recv(cfd, &ack, 1, 0);
  close(cfd);
  return (rn == 1 && ack == 1U) ? 0 : -EPROTO;
#else
  (void)sock_name_ascii; (void)sock_name_len; (void)slot; (void)udp_fd; (void)auth_token32;
  return -ENOTSUP;
#endif
}
