// Exercise every function of the AArch64 encoder (src/a64.c) over a wide range
// of operands. Writes the machine code to OUT.bin, the listing to OUT.s and,
// for error reports, the listing line of every instruction to OUT.map.
// tests/check_a64_encoder.sh assembles OUT.s with clang and requires that the
// result is byte-identical to OUT.bin.
//
//   a64_encoder_gen OUT
#include "../src/a64.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---- the code-buffer and listing services the encoder uses (src/code.c in the compiler)

uint8_t *g_code;
int g_code_len;
static int code_cap;
static int *line_of; // listing line of each 4-byte word
static int nlines;
StrBuf g_asm;
bool g_listing = true;

void code_byte(int v) {
    if (g_code_len == code_cap) {
        code_cap = code_cap ? code_cap * 2 : 1 << 20;
        g_code = realloc(g_code, (size_t)code_cap);
        line_of = realloc(line_of, sizeof(int) * (size_t)(code_cap / 4 + 1));
    }
    if (g_code_len % 4 == 0) line_of[g_code_len / 4] = nlines; // the encoder writes the line after the bytes
    g_code[g_code_len++] = (uint8_t)v;
}

int code_pos(void) { return g_code_len; }

void asm_text(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    sb_puts(&g_asm, buf);
    sb_puts(&g_asm, "\n");
    nlines++;
}

// ---- operand sets

static uint64_t rng = 0x9e3779b97f4a7c15ull;
static uint64_t rnd(void) {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}
static int rr(int n) { return (int)(rnd() % (uint64_t)n); } // 0..n-1

static int counts[64];
static const char *count_names[64];
static int ncount;
static int cur_count;
static void group(const char *name) {
    count_names[ncount] = name;
    cur_count = ncount++;
}
#define C() (counts[cur_count]++)

static int gp(int i) { return i % 31; } // x0..x30
static const int szs[] = {4, 8};

static void test_addsub(void) {
    group("add/sub");
    for (int op = 0; op < 4; op++)
        for (int k = 0; k < 2; k++) {
            int sz = szs[k];
            bool s = op & 1;
            for (int r = 0; r <= 32; r++) {
                if (r == 31 && !s) continue;
                if (r == 32 && s) continue;
                int d = r == 31 ? A_ZR : r == 32 ? A_SP : r;
                a_addsub_imm(op, sz, d, gp(r + 3), (uint32_t)rr(4096), false), C();
                a_addsub_imm(op, sz, d, r == 32 ? A_SP : gp(r + 5), (uint32_t)rr(4096), true), C();
            }
            for (int n = 0; n <= 31; n++) a_addsub_imm(op, sz, gp(n + 1), n == 31 ? A_SP : n, 4095, n & 1), C();
            uint32_t edges[] = {0, 1, 2, 0x7ff, 0x800, 0xffe, 0xfff};
            for (int i = 0; i < 7; i++) a_addsub_imm(op, sz, 1, 2, edges[i], false), a_addsub_imm(op, sz, 1, 2, edges[i], true), C(), C();
            int64_t vals[] = {0, 1, -1, 4095, -4095, 4096, -4096, 0xfff000, -0xfff000, 0x123000};
            for (int i = 0; i < 10; i++) a_addsub_ri(op, sz, 3, 4, vals[i]), C();
            // shifted register
            for (int r = 0; r < 32; r++) {
                int x = r == 31 ? A_ZR : r;
                for (int sh = 0; sh < 3; sh++) {
                    int amt = rr(sz * 8);
                    a_addsub_rr(op, sz, x, gp(r + 1), gp(r + 2), sh, amt), C();
                    a_addsub_rr(op, sz, gp(r + 3), x, gp(r + 4), sh, amt), C();
                    a_addsub_rr(op, sz, gp(r + 5), gp(r + 6), x, sh, amt), C();
                }
                a_addsub_rr(op, sz, gp(r), gp(r + 1), gp(r + 2), A_LSL, sz * 8 - 1), C();
                a_addsub_rr(op, sz, gp(r), gp(r + 1), gp(r + 2), A_ASR, 0), C();
            }
            // sp operands (extended form chosen automatically)
            for (int amt = 0; amt <= 4; amt++) {
                if (!s) a_addsub_rr(op, sz, A_SP, A_SP, gp(amt + 7), A_LSL, amt), C();
                a_addsub_rr(op, sz, s ? A_ZR : 5, A_SP, gp(amt + 9), A_LSL, amt), C();
                a_addsub_rr(op, sz, s ? 6 : A_SP, gp(amt), gp(amt + 11), A_LSL, amt), C();
            }
            // extended register
            for (int ext = 0; ext < 8; ext++)
                for (int amt = 0; amt <= 4; amt++) {
                    a_addsub_ext(op, sz, gp(ext * 5 + amt), gp(ext + amt + 1), gp(ext * 3 + amt), ext, amt), C();
                    a_addsub_ext(op, sz, s ? A_ZR : A_SP, A_SP, gp(ext + amt), ext, amt), C();
                    a_addsub_ext(op, sz, s ? A_ZR : 3, gp(amt + 20), A_ZR, ext, amt), C();
                }
        }
    for (int i = 0; i < 8; i++)
        for (int k = 0; k < 2; k++) a_adc(i & 1, i & 2, szs[k], gp(i + 4), gp(i * 3), i & 4 ? A_ZR : gp(i + 9)), C();
}

static void all_bitmasks(int sz, void (*f)(int sz, uint64_t v)) {
    for (int size = 2; size <= (sz == 8 ? 64 : 32); size *= 2)
        for (int ones = 1; ones < size; ones++)
            for (int rot = 0; rot < size; rot++) {
                uint64_t mask = size == 64 ? ~0ull : (1ull << size) - 1;
                uint64_t elt = (1ull << ones) - 1;
                if (rot) elt = ((elt >> rot) | (elt << (size - rot))) & mask;
                uint64_t v = 0;
                for (int i = 0; i < 64; i += size) v |= elt << i;
                if (sz == 4) v &= 0xffffffffull;
                f(sz, v);
            }
}

static int bm_i;
static void bm_logic(int sz, uint64_t v) {
    uint32_t enc;
    if (!a_bitmask_imm(v, sz, &enc)) {
        fprintf(stderr, "a_bitmask_imm rejected valid pattern %llx (sz %d)\n", (unsigned long long)v, sz);
        exit(1);
    }
    int op = bm_i & 3;
    int d = gp(bm_i * 7);
    if (bm_i % 97 == 0) d = op == A_ANDS ? A_ZR : A_SP;
    a_logic_ri(op, sz, d, bm_i % 89 == 0 ? A_ZR : gp(bm_i * 11 + 1), v), C();
    bm_i++;
}

static void bm_mov(int sz, uint64_t v) {
    a_mov_imm(sz, gp(bm_i++), v), C();
}

static void test_logic(void) {
    group("logical");
    all_bitmasks(4, bm_logic);
    all_bitmasks(8, bm_logic);
    // values that are not bitmask immediates must be rejected
    uint64_t bad[] = {0, ~0ull, 0x5, 0x1234, 0xff00ff00ff00ff01ull};
    for (int i = 0; i < 5; i++)
        if (a_bitmask_imm(bad[i], 8, NULL)) { fprintf(stderr, "accepted %llx\n", (unsigned long long)bad[i]); exit(1); }
    for (int op = 0; op < 8; op++)
        for (int k = 0; k < 2; k++) {
            int sz = szs[k];
            for (int r = 0; r < 32; r++) {
                int x = r == 31 ? A_ZR : r;
                for (int sh = 0; sh < 4; sh++) {
                    int amt = rr(sz * 8);
                    a_logic_rr(op, sz, x, gp(r + 1), gp(r + 2), sh, amt), C();
                    a_logic_rr(op, sz, gp(r + 3), x, gp(r + 4), sh, amt), C();
                    a_logic_rr(op, sz, gp(r + 5), gp(r + 6), x, sh, amt), C();
                }
            }
            a_logic_rr(op, sz, 1, 2, 3, A_ROR, sz * 8 - 1), C();
            a_logic_rr(op, sz, 1, A_ZR, 3, A_LSL, 0), C();
            a_logic_rr(op, sz, 1, A_ZR, 3, A_LSL, 5), C();
        }
    for (int r = 0; r <= 32; r++)
        for (int k = 0; k < 2; k++) {
            int x = r == 31 ? A_ZR : r == 32 ? A_SP : r;
            if (x != A_ZR) a_mov_rr(szs[k], x, gp(r + 1)), C();
            if (x != A_ZR) a_mov_rr(szs[k], gp(r + 2), x), C();
            if (x == A_ZR) a_mov_rr(szs[k], 4, x), a_mov_rr(szs[k], x, 5), C(), C();
        }
    a_mov_rr(4, 7, 7), C(); // a 32-bit move to itself still zero-extends
}

static void test_movw(void) {
    group("move wide / constants");
    int opcs[] = {A_MOVN, A_MOVZ, A_MOVK};
    uint32_t imms[] = {0, 1, 0x7fff, 0x8000, 0xffff, 0x1234};
    for (int o = 0; o < 3; o++)
        for (int k = 0; k < 2; k++)
            for (int sh = 0; sh < szs[k] * 8; sh += 16)
                for (int i = 0; i < 6; i++)
                    for (int r = 0; r < 32; r += 5) a_movw(opcs[o], szs[k], r == 30 ? A_ZR : r, imms[i], sh), C();
    // every combination of halfwords from {0, ffff, other}
    uint32_t hv[] = {0, 0xffff, 0x1234, 0x8001};
    for (int c = 0; c < 256; c++) {
        uint64_t v = 0;
        for (int i = 0; i < 4; i++) v |= (uint64_t)hv[(c >> (2 * i)) & 3] << (16 * i);
        a_mov_imm(8, gp(c), v), C();
        a_mov_imm(4, gp(c + 1), v), C();
    }
    for (int i = 0; i < 3000; i++) {
        uint64_t v = rnd();
        switch (i % 6) {
        case 1: v &= 0xffff; break;
        case 2: v = ~(v & 0xffff0000ull); break;
        case 3: v = (uint64_t)(int64_t)(int32_t)v; break;
        case 4: v = (int64_t)(int8_t)v; break;
        }
        int before = code_pos();
        a_mov_imm(8, gp(i), v), C();
        if ((code_pos() - before) / 4 != a_mov_imm_len(8, v)) { fprintf(stderr, "mov_imm_len mismatch %llx\n", (unsigned long long)v); exit(1); }
        before = code_pos();
        a_mov_imm(4, gp(i + 3), v), C();
        if ((code_pos() - before) / 4 != a_mov_imm_len(4, v)) { fprintf(stderr, "mov_imm_len(4) mismatch %llx\n", (unsigned long long)v); exit(1); }
    }
    bm_i = 0;
    all_bitmasks(8, bm_mov);
    all_bitmasks(4, bm_mov);
}

static void test_bitfield(void) {
    group("bitfield / shifts");
    for (int k = 0; k < 2; k++) {
        int sz = szs[k], bits = sz * 8;
        for (int opc = 0; opc < 3; opc++)
            for (int i = 0; i < 200; i++) a_bitfield(opc, sz, gp(i), i % 37 == 0 ? A_ZR : gp(i + 7), rr(bits), rr(bits)), C();
        for (int sh = 0; sh < bits; sh++) {
            a_lsl_ri(sz, gp(sh), gp(sh + 1), sh), C();
            a_lsr_ri(sz, gp(sh + 2), gp(sh + 3), sh), C();
            a_asr_ri(sz, gp(sh + 4), gp(sh + 5), sh), C();
            a_ror_ri(sz, gp(sh + 6), gp(sh + 7), sh), C();
            a_extr(sz, gp(sh + 8), gp(sh + 9), gp(sh + 10), sh), C();
        }
        for (int i = 0; i < 300; i++) {
            int lsb = rr(bits), width = 1 + rr(bits - lsb);
            a_ubfx(sz, gp(i), gp(i + 1), lsb, width), C();
            a_sbfx(sz, gp(i + 2), gp(i + 3), lsb, width), C();
            a_ubfiz(sz, gp(i + 4), gp(i + 5), lsb, width), C();
            a_sbfiz(sz, gp(i + 6), gp(i + 7), lsb, width), C();
            a_bfi(sz, gp(i + 8), gp(i + 9), lsb, width), C();
            a_bfxil(sz, gp(i + 10), gp(i + 11), lsb, width), C();
        }
        for (int r = 0; r < 31; r++) {
            a_sxt(sz, r, gp(r + 1), 1), a_sxt(sz, r, gp(r + 2), 2), C(), C();
            if (sz == 8) a_sxt(sz, r, gp(r + 3), 4), C();
        }
    }
    for (int r = 0; r < 31; r++) a_uxt(r, gp(r + 4), 1), a_uxt(gp(r + 5), r, 2), C(), C();
}

static void test_muldiv(void) {
    group("multiply / divide / misc");
    for (int k = 0; k < 2; k++) {
        int sz = szs[k];
        for (int r = 0; r < 32; r++) {
            int x = r == 31 ? A_ZR : r;
            for (int kind = 0; kind < 4; kind++) a_shift_rr(kind, sz, x, gp(r + 1), gp(r + 2 + kind)), C();
            a_div(true, sz, gp(r), x, gp(r + 3)), a_div(false, sz, gp(r + 1), gp(r + 4), x), C(), C();
            a_madd(false, sz, x, gp(r + 1), gp(r + 2), gp(r + 3)), C();
            a_madd(true, sz, gp(r + 4), x, gp(r + 2), gp(r + 3)), C();
            a_madd(true, sz, gp(r + 4), gp(r + 5), x, gp(r + 6)), C();
            a_madd(false, sz, gp(r + 4), gp(r + 5), gp(r + 7), r == 31 ? 9 : x), C();
            a_mul(sz, gp(r), gp(r + 8), x), a_mneg(sz, x, gp(r + 9), gp(r + 10)), C(), C();
            for (int op = 0; op < 6; op++)
                if (!(op == A_REV32 && sz == 4)) a_dp1(op, sz, x, gp(r + op)), C();
        }
    }
    for (int r = 0; r < 31; r++) {
        for (int i = 0; i < 4; i++) a_mull(i & 1, i & 2, gp(r + i), gp(r + 1), gp(r + 2), gp(r + 3)), C();
        a_mull(true, false, r, gp(r + 1), gp(r + 2), A_ZR), a_mull(false, true, r, gp(r + 1), gp(r + 2), A_ZR), C(), C();
        a_mulh(true, r, gp(r + 3), gp(r + 4)), a_mulh(false, r, gp(r + 3), gp(r + 4)), C(), C();
    }
}

static void test_cond(void) {
    group("conditional select / compare");
    for (int k = 0; k < 2; k++) {
        int sz = szs[k];
        for (int cc = 0; cc < 16; cc++) {
            for (int op = 0; op < 4; op++) {
                a_csel(op, sz, gp(cc + op), gp(cc * 3), gp(cc + 7), cc), C();
                a_csel(op, sz, A_ZR, A_ZR, gp(cc + 2), cc), C();
            }
            for (int nz = 0; nz < 16; nz += 5) {
                a_ccmp_rr(nz & 1, sz, gp(cc + nz), gp(cc * 2), nz, cc), C();
                a_ccmp_ri(nz & 1, sz, gp(cc), (cc * 7 + nz) & 31, nz, cc), C();
            }
            if (cc >= A_AL) continue;
            a_cset(sz, gp(cc), cc), a_csetm(sz, gp(cc + 1), cc), C(), C();
            a_cinc(sz, gp(cc), gp(cc + 3), cc), a_cneg(sz, gp(cc + 4), gp(cc + 5), cc), C(), C();
        }
    }
}

static void test_ldst(void) {
    group("loads / stores");
    struct { int kind, size; bool fp; } k[] = {
        {A_ST, 1, 0}, {A_ST, 2, 0}, {A_ST, 4, 0}, {A_ST, 8, 0}, {A_LD, 1, 0}, {A_LD, 2, 0}, {A_LD, 4, 0}, {A_LD, 8, 0},
        {A_LDSX, 1, 0}, {A_LDSX, 2, 0}, {A_LDSX, 4, 0}, {A_LDSW, 1, 0}, {A_LDSW, 2, 0},
        {A_ST, 1, 1}, {A_ST, 2, 1}, {A_ST, 4, 1}, {A_ST, 8, 1}, {A_ST, 16, 1},
        {A_LD, 1, 1}, {A_LD, 2, 1}, {A_LD, 4, 1}, {A_LD, 8, 1}, {A_LD, 16, 1},
    };
    for (unsigned i = 0; i < sizeof k / sizeof k[0]; i++) {
        int s = k[i].size;
        int64_t offs[] = {0, s, 4095LL * s, 4094LL * s, -256, 255, -1, 1, 3, -s, 256, 248, 17 * s};
        for (int j = 0; j < 13; j++) {
            if (!a_ldst_off_ok(s, offs[j])) continue;
            for (int r = 0; r < 32; r++) {
                int base = r == 31 ? A_SP : r;
                int t = k[i].fp ? (r * 7 + j) & 31 : (r == 30 ? A_ZR : gp(r * 7 + j));
                a_ldst(k[i].kind, s, k[i].fp, t, base, offs[j]), C();
            }
        }
        int64_t ioffs[] = {-256, 255, 0, 8, -16, 1};
        for (int j = 0; j < 6; j++)
            for (int r = 0; r < 32; r += 3) {
                int base = r == 30 ? A_SP : gp(r);
                int t = k[i].fp ? r : gp(r + 1);
                a_ldst_idx(k[i].kind, s, k[i].fp, t, base, ioffs[j], true), C();
                a_ldst_idx(k[i].kind, s, k[i].fp, t, base, ioffs[j], false), C();
            }
        int exts[] = {A_UXTW, A_UXTX, A_SXTW, A_SXTX};
        for (int e = 0; e < 4; e++)
            for (int r = 0; r < 32; r += 2) {
                int base = r == 30 ? A_SP : gp(r);
                int t = k[i].fp ? r : gp(r + 5);
                int idx = r == 4 ? A_ZR : gp(r + 9);
                a_ldst_reg(k[i].kind, s, k[i].fp, t, base, idx, exts[e], false), C();
                a_ldst_reg(k[i].kind, s, k[i].fp, t, base, idx, exts[e], true), C();
            }
        a_ldst_lo12_sym(k[i].kind, s, k[i].fp, k[i].fp ? 3 : 4, 5, "ext_data"), C();
    }
    // pairs
    struct { int size; bool fp; } p[] = {{4, 0}, {8, 0}, {4, 1}, {8, 1}, {16, 1}};
    for (int i = 0; i < 5; i++) {
        int s = p[i].size;
        int offs[] = {0, s, -64 * s, 63 * s, -s, 2 * s};
        for (int load = 0; load < 2; load++)
            for (int mode = 0; mode < 3; mode++)
                for (int j = 0; j < 6; j++)
                    for (int r = 0; r < 32; r += 3) {
                        int base = r == 30 ? A_SP : gp(r);
                        int t1 = p[i].fp ? r : (r == 27 ? A_ZR : gp(r + 1)), t2 = p[i].fp ? (r + 9) & 31 : gp(r + 2);
                        a_ldp(load, s, p[i].fp, t1, t2, base, offs[j], mode), C();
                    }
    }
    for (int mode = 0; mode < 3; mode++)
        for (int r = 0; r < 31; r++) a_ldpsw(r, gp(r + 1), r == 3 ? A_SP : gp(r + 2), (r - 16) * 4, mode), C();
    // fp_register sp-based frame stores, the typical prologue forms
    a_ldp(false, 8, false, A_FP, A_LR, A_SP, -16, A_PRE), C();
    a_ldp(true, 8, false, A_FP, A_LR, A_SP, 16, A_POST), C();
}

static void test_branches(void) {
    group("branches / labels / literals");
    a_reset_labels();
    int back = a_new_label();
    a_bind(back);
    a_nop(), C();
    for (int cc = 0; cc < 16; cc++) {
        int fwd = a_new_label();
        a_bcond(cc, fwd), a_bcond(cc, back), C(), C();
        a_cbz(cc & 1, szs[cc & 1], gp(cc * 3), fwd), a_cbz(cc & 1, szs[cc & 1], cc == 7 ? A_ZR : gp(cc), back), C(), C();
        a_b(fwd), a_bl_label(back), a_b(back), a_bl_label(fwd), C(), C(), C(), C();
        a_adr_label(gp(cc), fwd), a_adr_label(gp(cc + 1), back), C(), C();
        a_ldst_lit(A_LD, 4, false, gp(cc), fwd), a_ldst_lit(A_LD, 8, false, gp(cc + 1), back), C(), C();
        a_ldst_lit(A_LDSX, 4, false, gp(cc + 2), fwd), C();
        a_ldst_lit(A_LD, 4, true, cc, back), a_ldst_lit(A_LD, 8, true, cc + 1, fwd), a_ldst_lit(A_LD, 16, true, cc + 2, back), C(), C(), C();
        a_bind(fwd);
    }
    for (int bit = 0; bit < 64; bit++) {
        int fwd = a_new_label();
        a_tbz(bit & 1, gp(bit), bit, fwd), a_tbz(!(bit & 1), gp(bit + 1), bit, back), C(), C();
        a_bind(fwd);
    }
    int32_t rels[] = {0, 4, -4, 1, -1, 1048575, -1048576, 12345, -54321};
    for (int i = 0; i < 9; i++) a_adr(gp(i), rels[i]), C();
    // range edges: tbz +-32 KiB, b.cond / cbz / literal +-1 MiB
    int far = a_new_label();
    a_tbz(false, 3, 5, far), C();
    for (int i = 0; i < 8190; i++) a_nop();
    a_bind(far); // 8191 words ahead: the largest forward tbz displacement
    int far2 = a_new_label();
    a_bind(far2);
    for (int i = 0; i < 8191; i++) a_nop();
    a_tbz(true, 3, 40, far2), C(); // -8191 words
    int far3 = a_new_label();
    a_bcond(A_GT, far3), a_cbz(true, 8, 9, far3), a_adr_label(5, far3), C(), C(), C();
    for (int i = 0; i < 262140; i++) a_nop();
    a_bind(far3);
    a_b_sym("ext_fn"), a_bl_sym("ext_fn"), C(), C();
    a_adrp_sym(3, "ext_data"), a_add_lo12_sym(3, 3, "ext_data"), a_add_lo12_sym(A_SP, A_SP, "ext_data"), C(), C(), C();
    for (int r = 0; r < 32; r++) {
        int x = r == 31 ? A_ZR : r;
        a_br(x), a_blr(x), C(), C();
    }
    a_ret(), C();
    int imms[] = {0, 1, 0x80, 0xffff, 0x1234};
    for (int i = 0; i < 5; i++) a_svc(imms[i]), a_brk(imms[i]), a_udf(imms[i]), C(), C(), C();
    a_nop(), C();
    for (int b = 4; b <= 64; b *= 2) a_nop(), a_align(b, 64), C();
}

static void test_fp(void) {
    group("scalar floating point");
    int fs[] = {4, 8};
    for (int k = 0; k < 2; k++) {
        int f = fs[k];
        for (int r = 0; r < 32; r++) {
            a_fmov_rr(f, r, (r + 1) & 31), C();
            a_fmov_to_gp(f, r == 31 ? A_ZR : r, (r + 5) & 31), C();
            a_fmov_from_gp(f, (r + 3) & 31, r == 31 ? A_ZR : r), C();
            for (int op = 0; op <= A_FNMUL; op++) a_fop2(op, f, r, (r + op) & 31, (r * 3 + op) & 31), C();
            int ops1[] = {A_FMOV1, A_FABS, A_FNEG, A_FSQRT, A_FRINTN, A_FRINTP, A_FRINTM, A_FRINTZ, A_FRINTA, A_FRINTX, A_FRINTI};
            for (int i = 0; i < 11; i++) a_fop1(ops1[i], f, (r + i) & 31, r), C();
            a_fcmp(f, r, (r + 1) & 31, false), a_fcmp(f, r, (r + 2) & 31, true), a_fcmp(f, r, -1, false), a_fcmp(f, r, -1, true);
            C(), C(), C(), C();
            for (int i = 0; i < 4; i++) a_fmadd(i, f, r, (r + 1) & 31, (r + 2) & 31, (r + 3) & 31), C();
            for (int isz = 4; isz <= 8; isz += 4)
                for (int op = 0; op <= A_FCVTAU; op++) {
                    bool to_fp = op == A_SCVTF || op == A_UCVTF;
                    int g = r == 31 ? A_ZR : r;
                    if (to_fp) a_fcvt_int(op, f, isz, (r + 7) & 31, g);
                    else a_fcvt_int(op, f, isz, g, (r + 7) & 31);
                    C();
                }
        }
        for (int cc = 0; cc < 16; cc++) {
            a_fcsel(f, cc, cc + 1, cc + 2, cc), C();
            a_fccmp(f, cc, cc + 3, cc, cc), C();
        }
        for (int i = 0; i < 256; i++) a_fmov_imm(f, i & 31, i), C();
        a_fmov_zero(f, 7), C();
    }
    int sizes[] = {2, 4, 8};
    for (int a = 0; a < 3; a++)
        for (int b = 0; b < 3; b++)
            if (a != b)
                for (int r = 0; r < 32; r += 7) a_fcvt(sizes[a], sizes[b], r, (r + 3) & 31), C();
    // a_fmov_imm_ok agrees with the encodings
    int imm8;
    if (!a_fmov_imm_ok(1.0, &imm8) || imm8 != 0x70 || !a_fmov_imm_ok(-0.125, &imm8) || a_fmov_imm_ok(0.0, &imm8) ||
        a_fmov_imm_ok(0.1, &imm8) || !a_fmov_imm_ok(31.0, &imm8)) {
        fprintf(stderr, "a_fmov_imm_ok wrong\n");
        exit(1);
    }
}

static void test_simd(void) {
    group("Advanced SIMD");
    for (int op = 0; op < A_VOP3_COUNT; op++)
        for (int arr = 0; arr <= A_2D; arr++) {
            bool logical = op >= A_VAND && op <= A_VBIF;
            bool fp = op >= A_VFADD && op <= A_VFCMGT;
            bool no2d = op == A_VMUL || op == A_VMLA || op == A_VMLS || (op >= A_VSMAX && op <= A_VUMIN);
            if (logical && arr > A_16B) continue;
            if (fp && arr != A_2S && arr != A_4S && arr != A_2D) continue;
            if (!logical && !fp && (arr == A_1D || (no2d && arr == A_2D))) continue;
            for (int r = 0; r < 32; r += 5) a_vop3(op, arr, r, (r + op) & 31, (r + arr + 1) & 31), C();
        }
    for (int op = 0; op < A_VOP2_COUNT; op++)
        for (int arr = 0; arr <= A_2D; arr++) {
            bool bytes = op == A_VNOT || op == A_VCNT;
            bool fp = op >= A_VFNEG && op <= A_VFCVTZU;
            if (bytes && arr > A_16B) continue;
            if (fp && arr != A_2S && arr != A_4S && arr != A_2D) continue;
            if (!bytes && !fp && (arr == A_1D || (op == A_VREV64 && arr == A_2D))) continue;
            for (int r = 0; r < 32; r += 7) a_vop2(op, arr, r, (r + op + 1) & 31), C();
        }
    int iarrs[] = {A_8B, A_16B, A_4H, A_8H, A_4S};
    for (int op = A_VADDV; op <= A_VUMINV; op++)
        for (int i = 0; i < 5; i++) a_vreduce(op, iarrs[i], i, op + 3), C();
    for (int op = A_VFMAXV; op <= A_VFMINNMV; op++) a_vreduce(op, A_4S, op, 30), C();
    a_vpair(false, 8, 1, 2), a_vpair(true, 4, 3, 4), a_vpair(true, 8, 31, 0), C(), C(), C();
    for (int r = 0; r < 32; r++)
        for (int q = 0; q < 2; q++) a_vmov(r, (r + 1 + q) & 31, q), a_vmovi_zero(r, q), C(), C();
    for (int arr = 0; arr <= A_2D; arr++) {
        if (arr == A_1D) continue;
        int esz = 1 << (arr >> 1);
        for (int r = 0; r < 32; r += 3) {
            a_vdup_gp(arr, r, r == 30 ? A_ZR : gp(r + 1)), C();
            for (int idx = 0; idx < 16 / esz; idx += 1 + 8 / esz / 2) a_vdup_elem(arr, r, (r + 2) & 31, idx), C();
        }
        int bits = esz * 8;
        for (int sh = 0; sh < bits; sh += 1 + bits / 16) a_vshift_imm(A_LSL, arr, sh & 31, (sh + 1) & 31, sh), C();
        for (int sh = 1; sh <= bits; sh += 1 + bits / 16) {
            a_vshift_imm(A_LSR, arr, sh & 31, (sh + 2) & 31, sh), C();
            a_vshift_imm(A_ASR, arr, sh & 31, (sh + 3) & 31, sh), C();
        }
        a_vshift_imm(A_LSR, arr, 1, 2, bits), a_vshift_imm(A_LSL, arr, 1, 2, bits - 1), C(), C();
    }
    for (int esz = 1; esz <= 8; esz *= 2)
        for (int idx = 0; idx < 16 / esz; idx++) {
            a_vmov_to_gp(esz, gp(idx), idx * 2, idx, false), C();
            if (esz < 8) a_vmov_to_gp(esz, gp(idx + 1), idx * 2 + 1, idx, true), C();
            a_vins_gp(esz, idx, idx, idx == 3 ? A_ZR : gp(idx + 4)), C();
            a_vins_elem(esz, idx + 1, idx, idx + 2, (16 / esz - 1) - idx), C();
        }
    for (int arr = 0; arr <= A_2D; arr++)
        for (int n = 1; n <= 4; n++)
            for (int r = 0; r < 32; r += 9) {
                int base = r == 27 ? A_SP : gp(r);
                a_vld1(true, arr, (r + 30) & 31, n, base, false), a_vld1(false, arr, r, n, base, true), C(), C();
                a_vld1(false, arr, (r + 1) & 31, n, base, false), a_vld1(true, arr, r, n, base, true), C(), C();
            }
    for (int arr = 0; arr <= A_2D; arr++) a_vld1r(arr, arr * 3, arr == 2 ? A_SP : arr), C();
    for (int i = 0; i < 16; i++) a_vext(true, i, i + 1, i + 2, i), C();
    for (int i = 0; i < 8; i++) a_vext(false, i, i + 1, i + 2, i), C();
    a_vtbl(true, 1, 2, 3), a_vtbl(false, 4, 5, 6), C(), C();
    int warrs[] = {A_8B, A_16B, A_4H, A_8H, A_2S, A_4S};
    for (int i = 0; i < 6; i++) {
        a_vxtl(true, warrs[i], i, i + 9, warrs[i] & 1), a_vxtl(false, warrs[i], i + 1, i + 7, warrs[i] & 1), C(), C();
        a_vxtn(warrs[i], i + 2, i + 11, warrs[i] & 1), C();
    }
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: a64_encoder_gen OUT\n");
        return 2;
    }
    sb_puts(&g_asm, ".text\n");
    nlines = 1;
    a_reset_labels();
    test_addsub();
    test_logic();
    test_movw();
    test_bitfield();
    test_muldiv();
    test_cond();
    test_ldst();
    test_branches();
    test_fp();
    test_simd();
    char path[1024];
    snprintf(path, sizeof path, "%s.s", argv[1]);
    FILE *f = fopen(path, "w");
    fwrite(g_asm.s, 1, g_asm.len, f);
    fclose(f);
    snprintf(path, sizeof path, "%s.bin", argv[1]);
    f = fopen(path, "wb");
    fwrite(g_code, 1, (size_t)g_code_len, f);
    fclose(f);
    snprintf(path, sizeof path, "%s.map", argv[1]);
    f = fopen(path, "w");
    for (int i = 0; i < g_code_len / 4; i++) fprintf(f, "%d\n", line_of[i]);
    fclose(f);
    int total = 0;
    for (int i = 0; i < ncount; i++) {
        printf("  %-34s %6d calls\n", count_names[i], counts[i]);
        total += counts[i];
    }
    printf("  %-34s %6d calls, %d instructions\n", "total", total, g_code_len / 4);
    return 0;
}
