// Magnesium compiler - AArch64 (ARM64) instruction encoder.
//
// Every function appends the machine code of one instruction to the shared
// code buffer and, when g_listing is set, the matching line of GNU/LLVM-syntax
// assembly to the listing. The listing uses the forms an assembler accepts for
// exactly these bytes (preferred aliases such as mov, cmp, lsl, cset where they
// exist), so tests/check_a64_encoder.sh can reassemble it with clang and require
// byte identity.
//
// Encodings: Arm Architecture Reference Manual for A-profile (DDI 0487),
// chapter C4 "A64 Instruction Set Encoding". The logical-immediate algorithm
// follows the manual's DecodeBitMasks() pseudocode, run in reverse.
#include "a64.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

NORETURN static void bad(const char *what);
static void bad(const char *what) { fatal("internal error: aarch64 encoder: %s", what); }

int a_pos(void) { return code_pos(); }

static void emit(uint32_t w) {
    for (int i = 0; i < 4; i++) code_byte((int)(w >> (8 * i)) & 0xff);
}

static void patch(int off, uint32_t w) {
    for (int i = 0; i < 4; i++) g_code[off + i] = (uint8_t)(w >> (8 * i));
}

// ---------------------------------------------------------------- listing

#define L(...)                                    \
    do {                                          \
        if (g_listing) asm_text("    %s", sfmt(__VA_ARGS__)); \
    } while (0)

static const char *ccname[] = {"eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc",
                               "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"};
static const char *shname[] = {"lsl", "lsr", "asr", "ror"};
static const char *extname[] = {"uxtb", "uxth", "uxtw", "uxtx", "sxtb", "sxth", "sxtw", "sxtx"};
static const char *arrname[] = {"8b", "16b", "4h", "8h", "2s", "4s", "1d", "2d"};

const char *a_xname(int r, int sz) {
    if (r == A_SP) return sz == 8 ? "sp" : "wsp";
    if (r == A_ZR) return sz == 8 ? "xzr" : "wzr";
    return sfmt("%c%d", sz == 8 ? 'x' : 'w', r);
}
#define XN(r, sz) a_xname(r, sz)

static char fpchar(int size) {
    return size == 1 ? 'b' : size == 2 ? 'h' : size == 4 ? 's' : size == 8 ? 'd' : 'q';
}
static const char *fn_(int r, int size) { return sfmt("%c%d", fpchar(size), r); }
static const char *vn(int r, int arr) { return sfmt("v%d.%s", r, arrname[arr]); }

// ---------------------------------------------------------------- operand checks

// Register field value of a general register. `sp` / `zr`: what field 31 means
// in this operand position (the other one is rejected).
static uint32_t R(int r, bool sp, bool zr) {
    if (r >= 0 && r <= 30) return (uint32_t)r;
    if (r == A_SP && sp) return 31;
    if (r == A_ZR && zr) return 31;
    bad(sfmt("register %d not allowed here", r));
}
#define RZ(r) R(r, false, true)  // field 31 = zero register
#define RS(r) R(r, true, false)  // field 31 = stack pointer

static uint32_t V(int r) {
    if (r < 0 || r > 31) bad("bad vector register");
    return (uint32_t)r;
}

static uint32_t SF(int sz) {
    if (sz != 4 && sz != 8) bad("operand size must be 4 or 8");
    return sz == 8 ? 1u << 31 : 0;
}

static uint32_t ftype(int fsz) {
    switch (fsz) {
    case 4: return 0;
    case 8: return 1;
    case 2: return 3;
    }
    bad("bad floating-point size");
}

static int log2i(int v) {
    int n = 0;
    while ((1 << n) < v) n++;
    return n;
}

// ---------------------------------------------------------------- labels

typedef struct {
    int pos;   // bound position, or -1
    bool used; // some instruction refers to it
} Label;

enum { FX_IMM26, FX_IMM19, FX_IMM14, FX_ADR };

typedef struct {
    int label, off, kind;
    uint32_t word; // the instruction with a zero displacement
} Fix;

static Label *labels;
static int nlabels;
static Fix *fixes;
static int nfixes;
static int label_scope = -1;

void a_reset_labels(void) {
    nlabels = 0;
    nfixes = 0;
}

// Labels are written ".L<n>", or ".L<scope>_<n>" after a_set_label_scope(), so
// that the labels of different functions stay distinct in one listing.
void a_set_label_scope(int scope) { label_scope = scope; }

static const char *lname(int l) {
    return label_scope >= 0 ? sfmt(".L%d_%d", label_scope, l) : sfmt(".L%d", l);
}

int a_new_label(void) {
    Label l = {-1, false};
    PUSH(labels, nlabels, l);
    return nlabels - 1;
}

int a_label_pos(int label) { return labels[label].pos; }
void a_use_label(int label) { labels[label].used = true; }

// Insert the byte displacement `disp` into instruction `w` of the given kind.
static uint32_t with_disp(uint32_t w, int kind, int64_t disp) {
    int64_t q = disp >> 2;
    switch (kind) {
    case FX_IMM26:
        if (q < -(1 << 25) || q >= (1 << 25)) fatal("program too large: branch beyond +-128 MiB");
        return w | ((uint32_t)q & 0x3ffffff);
    case FX_IMM19:
        if (q < -(1 << 18) || q >= (1 << 18)) fatal("function too large: conditional branch beyond +-1 MiB");
        return w | ((uint32_t)q & 0x7ffff) << 5;
    case FX_IMM14:
        if (q < -(1 << 13) || q >= (1 << 13)) fatal("function too large: test-and-branch beyond +-32 KiB");
        return w | ((uint32_t)q & 0x3fff) << 5;
    default: // FX_ADR: byte offset
        if (disp < -(1 << 20) || disp >= (1 << 20)) fatal("function too large: adr beyond +-1 MiB");
        return w | ((uint32_t)disp & 3) << 29 | ((uint32_t)(disp >> 2) & 0x7ffff) << 5;
    }
}

void a_bind(int label) {
    int here = code_pos();
    labels[label].pos = here;
    int n = 0;
    for (int i = 0; i < nfixes; i++) {
        Fix *f = &fixes[i];
        if (f->label == label) patch(f->off, with_disp(f->word, f->kind, here - f->off));
        else fixes[n++] = *f;
    }
    nfixes = n;
    if (g_listing) asm_text("%s:", lname(label));
}

// Emit `w`, whose displacement field refers to `label`.
static void emit_to_label(uint32_t w, int kind, int label) {
    labels[label].used = true;
    int here = code_pos();
    if (labels[label].pos >= 0) {
        emit(with_disp(w, kind, labels[label].pos - here));
    } else {
        Fix f = {label, here, kind, w};
        PUSH(fixes, nfixes, f);
        emit(w);
    }
}

// Drop the listing lines of labels nothing refers to (text from offset `from` on).
void a_prune_labels(size_t from) {
    if (!g_listing || from >= g_asm.len) return;
    char *src = g_asm.s + from, *dst = src;
    while (*src) {
        char *eol = strchr(src, '\n');
        size_t n = eol ? (size_t)(eol - src) + 1 : strlen(src);
        bool drop = false;
        if (src[0] == '.' && src[1] == 'L') {
            const char *p = src + 2;
            if (label_scope >= 0) {
                p = strchr(p, '_');
                p = p ? p + 1 : src;
            }
            int id = atoi(p);
            drop = id >= 0 && id < nlabels && !labels[id].used;
        }
        if (!drop) {
            memmove(dst, src, n);
            dst += n;
        }
        src += n;
    }
    *dst = 0;
    g_asm.len = (size_t)(dst - g_asm.s);
}

void a_align(int boundary, int max) {
    int pad = (boundary - code_pos() % boundary) % boundary;
    if (pad > max) return;
    for (; pad > 0; pad -= 4) a_nop();
}

// ---------------------------------------------------------------- immediates

bool a_addsub_imm_ok(int64_t imm) {
    return (imm >= 0 && imm < 4096) || (imm >= 0 && (imm & 0xfff) == 0 && imm < (4096 << 12));
}

static uint64_t ror_bits(uint64_t x, int r, int size) {
    uint64_t mask = size == 64 ? ~0ull : (1ull << size) - 1;
    x &= mask;
    if (r == 0) return x;
    return ((x >> r) | (x << (size - r))) & mask;
}

// A logical immediate is a 2, 4, ..., 64-bit element, replicated, which is a
// rotated run of 1 to size-1 ones. enc gets N (bit 12), immr (bits 6-11), imms (0-5).
bool a_bitmask_imm(uint64_t imm, int sz, uint32_t *enc) {
    if (sz == 4) {
        imm &= 0xffffffffull;
        imm |= imm << 32;
    }
    if (imm == 0 || imm == ~0ull) return false;
    int size = 64;
    while (size > 2) {
        int half = size / 2;
        uint64_t m = (1ull << half) - 1;
        if ((imm & m) != ((imm >> half) & m)) break;
        size = half;
    }
    uint64_t mask = size == 64 ? ~0ull : (1ull << size) - 1;
    uint64_t elt = imm & mask;
    int ones = __builtin_popcountll(elt);
    uint64_t pat = (1ull << ones) - 1;
    for (int r = 0; r < size; r++) {
        if (ror_bits(pat, r, size) == elt) {
            uint32_t n = size == 64;
            uint32_t imms = ((uint32_t)(-size * 2) | (uint32_t)(ones - 1)) & 0x3f;
            if (enc) *enc = n << 12 | (uint32_t)r << 6 | imms;
            return true;
        }
    }
    return false;
}

bool a_ldst_off_ok(int size, int64_t off) {
    if (off >= 0 && off % size == 0 && off / size < 4096) return true;
    return off >= -256 && off <= 255;
}

// fmov #imm: +-(16..31)/16 * 2^(-3..4): sign, 3-bit exponent, 4-bit fraction
// (VFPExpandImm in the manual).
static double fimm8_value(int i) {
    int sign = i >> 7, b = (i >> 6) & 1, c = (i >> 4) & 3, frac = i & 15;
    int exp = b ? c - 3 : c + 1;
    double val = (16 + frac) / 16.0;
    for (int k = 0; k < exp; k++) val *= 2;
    for (int k = 0; k < -exp; k++) val /= 2;
    return sign ? -val : val;
}

bool a_fmov_imm_ok(double v, int *imm8) {
    for (int i = 0; i < 256; i++) {
        if (fimm8_value(i) == v) {
            if (imm8) *imm8 = i;
            return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------- add / subtract

static const char *addsub_name[] = {"add", "adds", "sub", "subs"};

void a_addsub_imm(int op, int sz, int d, int n, uint32_t imm12, bool lsl12) {
    if (imm12 > 4095) bad("add/sub immediate out of range");
    bool s = op & 1;
    uint32_t rd = s ? RZ(d) : RS(d);
    emit(SF(sz) | (uint32_t)(op >> 1) << 30 | (uint32_t)s << 29 | 0x11000000u | (uint32_t)lsl12 << 22 |
         imm12 << 10 | RS(n) << 5 | rd);
    const char *imm = lsl12 ? sfmt("#%u, lsl #12", imm12) : sfmt("#%u", imm12);
    if (s && d == A_ZR) L("%s %s, %s", op == A_SUBS ? "cmp" : "cmn", XN(n, sz), imm);
    else if (op == A_ADD && imm12 == 0 && !lsl12 && (d == A_SP || n == A_SP)) L("mov %s, %s", XN(d, sz), XN(n, sz));
    else L("%s %s, %s, %s", addsub_name[op], XN(d, sz), XN(n, sz), imm);
}

void a_addsub_ri(int op, int sz, int d, int n, int64_t imm) {
    if (imm < 0) {
        op ^= 2; // add <-> sub
        imm = -imm;
    }
    if (!a_addsub_imm_ok(imm)) bad("add/sub immediate not encodable");
    if (imm < 4096) a_addsub_imm(op, sz, d, n, (uint32_t)imm, false);
    else a_addsub_imm(op, sz, d, n, (uint32_t)(imm >> 12), true);
}

void a_addsub_rr(int op, int sz, int d, int n, int m, int shift, int amount) {
    bool s = op & 1;
    if (d == A_SP || n == A_SP) { // only the extended-register form can name sp
        if (shift != A_LSL) bad("shifted sp operand");
        a_addsub_ext(op, sz, d, n, m, sz == 8 ? A_UXTX : A_UXTW, amount);
        return;
    }
    if (shift == A_ROR || amount < 0 || amount >= sz * 8) bad("bad add/sub shift");
    if (amount == 0) shift = A_LSL; // the form an assembler picks for a plain register
    emit(SF(sz) | (uint32_t)(op >> 1) << 30 | (uint32_t)s << 29 | 0x0b000000u | (uint32_t)shift << 22 |
         RZ(m) << 16 | (uint32_t)amount << 10 | RZ(n) << 5 | RZ(d));
    const char *sh = amount ? sfmt(", %s #%d", shname[shift], amount) : "";
    if (s && d == A_ZR) L("%s %s, %s%s", op == A_SUBS ? "cmp" : "cmn", XN(n, sz), XN(m, sz), sh);
    else if ((op == A_SUB || op == A_SUBS) && n == A_ZR) L("%s %s, %s%s", s ? "negs" : "neg", XN(d, sz), XN(m, sz), sh);
    else L("%s %s, %s, %s%s", addsub_name[op], XN(d, sz), XN(n, sz), XN(m, sz), sh);
}

void a_addsub_ext(int op, int sz, int d, int n, int m, int ext, int amount) {
    bool s = op & 1;
    if (amount < 0 || amount > 4 || ext < 0 || ext > 7) bad("bad extend");
    emit(SF(sz) | (uint32_t)(op >> 1) << 30 | (uint32_t)s << 29 | 0x0b200000u | RZ(m) << 16 | (uint32_t)ext << 13 |
         (uint32_t)amount << 10 | RS(n) << 5 | (s ? RZ(d) : RS(d)));
    int msz = sz == 8 && (ext & 3) == 3 ? 8 : 4;
    const char *e;
    if ((d == A_SP || n == A_SP) && ext == (sz == 8 ? A_UXTX : A_UXTW))
        e = amount ? sfmt(", lsl #%d", amount) : "";
    else
        e = amount ? sfmt(", %s #%d", extname[ext], amount) : sfmt(", %s", extname[ext]);
    if (s && d == A_ZR) L("%s %s, %s%s", op == A_SUBS ? "cmp" : "cmn", XN(n, sz), XN(m, msz), e);
    else L("%s %s, %s, %s%s", addsub_name[op], XN(d, sz), XN(n, sz), XN(m, msz), e);
}

void a_adc(bool sub, bool setflags, int sz, int d, int n, int m) {
    emit(SF(sz) | (uint32_t)sub << 30 | (uint32_t)setflags << 29 | 0x1a000000u | RZ(m) << 16 | RZ(n) << 5 | RZ(d));
    L("%s%s %s, %s, %s", sub ? "sbc" : "adc", setflags ? "s" : "", XN(d, sz), XN(n, sz), XN(m, sz));
}

// ---------------------------------------------------------------- logical

static const char *logic_name[] = {"and", "orr", "eor", "ands", "bic", "orn", "eon", "bics"};

void a_logic_ri(int op, int sz, int d, int n, uint64_t imm) {
    uint32_t enc;
    if (op < A_AND || op > A_ANDS || !a_bitmask_imm(imm, sz, &enc)) bad("not a logical immediate");
    if (sz == 4) imm &= 0xffffffffull;
    emit(SF(sz) | (uint32_t)op << 29 | 0x12000000u | (enc >> 12) << 22 | ((enc >> 6) & 63) << 16 | (enc & 63) << 10 |
         RZ(n) << 5 | (op == A_ANDS ? RZ(d) : RS(d)));
    if (op == A_ANDS && d == A_ZR) L("tst %s, #0x%llx", XN(n, sz), (unsigned long long)imm);
    else L("%s %s, %s, #0x%llx", logic_name[op], XN(d, sz), XN(n, sz), (unsigned long long)imm);
}

void a_logic_rr(int op, int sz, int d, int n, int m, int shift, int amount) {
    if (amount < 0 || amount >= sz * 8 || op < 0 || op > 7) bad("bad logical operands");
    if (amount == 0) shift = A_LSL;
    emit(SF(sz) | (uint32_t)(op & 3) << 29 | 0x0a000000u | (uint32_t)shift << 22 | (uint32_t)(op >> 2) << 21 |
         RZ(m) << 16 | (uint32_t)amount << 10 | RZ(n) << 5 | RZ(d));
    const char *sh = amount ? sfmt(", %s #%d", shname[shift], amount) : "";
    if (op == A_ANDS && d == A_ZR) L("tst %s, %s%s", XN(n, sz), XN(m, sz), sh);
    else if (op == A_ORR && n == A_ZR && !amount) L("mov %s, %s", XN(d, sz), XN(m, sz));
    else if (op == A_ORN && n == A_ZR) L("mvn %s, %s%s", XN(d, sz), XN(m, sz), sh);
    else L("%s %s, %s, %s%s", logic_name[op], XN(d, sz), XN(n, sz), XN(m, sz), sh);
}

void a_mov_rr(int sz, int d, int s) {
    if (d == s && sz == 8) return;
    if (d == A_SP || s == A_SP) a_addsub_imm(A_ADD, sz, d, s, 0, false);
    else a_logic_rr(A_ORR, sz, d, A_ZR, s, A_LSL, 0);
}

// ---------------------------------------------------------------- move wide / constants

void a_movw(int opc, int sz, int d, uint32_t imm16, int shift) {
    if (imm16 > 0xffff || shift % 16 || shift < 0 || shift >= sz * 8 || (opc != A_MOVN && opc != A_MOVZ && opc != A_MOVK))
        bad("bad move-wide operands");
    emit(SF(sz) | (uint32_t)opc << 29 | 0x12800000u | (uint32_t)(shift / 16) << 21 | imm16 << 5 | RZ(d));
    const char *name = opc == A_MOVN ? "movn" : opc == A_MOVZ ? "movz" : "movk";
    if (shift) L("%s %s, #0x%x, lsl #%d", name, XN(d, sz), imm16, shift);
    else L("%s %s, #0x%x", name, XN(d, sz), imm16);
}

int a_mov_imm_len(int sz, uint64_t imm) {
    int parts = sz / 2;
    if (sz == 4) imm &= 0xffffffffull;
    int zeros = 0, ones = 0;
    for (int i = 0; i < parts; i++) {
        uint32_t h = (uint32_t)(imm >> (16 * i)) & 0xffff;
        zeros += h == 0;
        ones += h == 0xffff;
    }
    if (zeros >= parts - 1 || ones >= parts - 1) return 1;
    if (a_bitmask_imm(imm, sz, NULL)) return 1;
    return parts - (zeros > ones ? zeros : ones);
}

void a_mov_imm(int sz, int d, uint64_t imm) {
    int parts = sz / 2;
    if (sz == 4) imm &= 0xffffffffull;
    int zeros = 0, ones = 0;
    for (int i = 0; i < parts; i++) {
        uint32_t h = (uint32_t)(imm >> (16 * i)) & 0xffff;
        zeros += h == 0;
        ones += h == 0xffff;
    }
    bool inv = ones > zeros;
    if (imm == 0 || (sz == 8 ? imm == ~0ull : imm == 0xffffffffull)) {
        a_movw(imm ? A_MOVN : A_MOVZ, sz, d, 0, 0);
        return;
    }
    if (!(zeros >= parts - 1 || ones >= parts - 1) && a_bitmask_imm(imm, sz, NULL)) {
        a_logic_ri(A_ORR, sz, d, A_ZR, imm);
        return;
    }
    // movz (or movn for mostly-ones values) on the first halfword that is not
    // the background, movk for the others
    bool first = true;
    for (int i = 0; i < parts; i++) {
        uint32_t h = (uint32_t)(imm >> (16 * i)) & 0xffff;
        if (h == (inv ? 0xffffu : 0)) continue;
        if (first) {
            a_movw(inv ? A_MOVN : A_MOVZ, sz, d, inv ? ~h & 0xffff : h, 16 * i);
            first = false;
        } else {
            a_movw(A_MOVK, sz, d, h, 16 * i);
        }
    }
}

// ---------------------------------------------------------------- bitfield

static void bitfield(int opc, int sz, int d, int n, int immr, int imms, const char *text) {
    int bits = sz * 8;
    if (immr < 0 || immr >= bits || imms < 0 || imms >= bits) bad("bad bitfield operands");
    emit(SF(sz) | (uint32_t)opc << 29 | 0x13000000u | (uint32_t)(sz == 8) << 22 | (uint32_t)immr << 16 |
         (uint32_t)imms << 10 | RZ(n) << 5 | RZ(d));
    if (text) L("%s", text);
}

void a_bitfield(int opc, int sz, int d, int n, int immr, int imms) {
    const char *name = opc == A_SBFM ? "sbfm" : opc == A_BFM ? "bfm" : "ubfm";
    bitfield(opc, sz, d, n, immr, imms, g_listing ? sfmt("%s %s, %s, #%d, #%d", name, XN(d, sz), XN(n, sz), immr, imms) : NULL);
}

void a_lsl_ri(int sz, int d, int n, int sh) {
    int bits = sz * 8;
    if (sh < 0 || sh >= bits) bad("shift out of range");
    bitfield(A_UBFM, sz, d, n, (bits - sh) % bits, bits - 1 - sh,
             g_listing ? sfmt("lsl %s, %s, #%d", XN(d, sz), XN(n, sz), sh) : NULL);
}

void a_lsr_ri(int sz, int d, int n, int sh) {
    bitfield(A_UBFM, sz, d, n, sh, sz * 8 - 1, g_listing ? sfmt("lsr %s, %s, #%d", XN(d, sz), XN(n, sz), sh) : NULL);
}

void a_asr_ri(int sz, int d, int n, int sh) {
    bitfield(A_SBFM, sz, d, n, sh, sz * 8 - 1, g_listing ? sfmt("asr %s, %s, #%d", XN(d, sz), XN(n, sz), sh) : NULL);
}

void a_extr(int sz, int d, int n, int m, int lsb) {
    if (lsb < 0 || lsb >= sz * 8) bad("bad extr");
    emit(SF(sz) | 0x13800000u | (uint32_t)(sz == 8) << 22 | RZ(m) << 16 | (uint32_t)lsb << 10 | RZ(n) << 5 | RZ(d));
    if (n == m) L("ror %s, %s, #%d", XN(d, sz), XN(n, sz), lsb);
    else L("extr %s, %s, %s, #%d", XN(d, sz), XN(n, sz), XN(m, sz), lsb);
}

void a_ror_ri(int sz, int d, int n, int sh) { a_extr(sz, d, n, n, sh); }

void a_sxt(int sz, int d, int n, int from) {
    if (from != 1 && from != 2 && !(from == 4 && sz == 8)) bad("bad sign extension");
    const char *name = from == 1 ? "sxtb" : from == 2 ? "sxth" : "sxtw";
    bitfield(A_SBFM, sz, d, n, 0, from * 8 - 1, g_listing ? sfmt("%s %s, %s", name, XN(d, sz), XN(n, 4)) : NULL);
}

void a_uxt(int d, int n, int from) {
    if (from != 1 && from != 2) bad("bad zero extension");
    bitfield(A_UBFM, 4, d, n, 0, from * 8 - 1, g_listing ? sfmt("%s %s, %s", from == 1 ? "uxtb" : "uxth", XN(d, 4), XN(n, 4)) : NULL);
}

static void bfx(int opc, const char *name, bool insert, int sz, int d, int n, int lsb, int width) {
    int bits = sz * 8;
    if (lsb < 0 || width < 1 || lsb + width > bits) bad("bad bitfield position");
    const char *t = g_listing ? sfmt("%s %s, %s, #%d, #%d", name, XN(d, sz), XN(n, sz), lsb, width) : NULL;
    if (insert) bitfield(opc, sz, d, n, (bits - lsb) % bits, width - 1, t);
    else bitfield(opc, sz, d, n, lsb, lsb + width - 1, t);
}

void a_ubfx(int sz, int d, int n, int lsb, int width) { bfx(A_UBFM, "ubfx", false, sz, d, n, lsb, width); }
void a_sbfx(int sz, int d, int n, int lsb, int width) { bfx(A_SBFM, "sbfx", false, sz, d, n, lsb, width); }
void a_bfxil(int sz, int d, int n, int lsb, int width) { bfx(A_BFM, "bfxil", false, sz, d, n, lsb, width); }
void a_ubfiz(int sz, int d, int n, int lsb, int width) { bfx(A_UBFM, "ubfiz", true, sz, d, n, lsb, width); }
void a_sbfiz(int sz, int d, int n, int lsb, int width) { bfx(A_SBFM, "sbfiz", true, sz, d, n, lsb, width); }
void a_bfi(int sz, int d, int n, int lsb, int width) { bfx(A_BFM, "bfi", true, sz, d, n, lsb, width); }

// ---------------------------------------------------------------- multiply / divide / misc

void a_shift_rr(int kind, int sz, int d, int n, int m) {
    emit(SF(sz) | 0x1ac02000u | (uint32_t)kind << 10 | RZ(m) << 16 | RZ(n) << 5 | RZ(d));
    L("%s %s, %s, %s", shname[kind], XN(d, sz), XN(n, sz), XN(m, sz));
}

void a_div(bool sign, int sz, int d, int n, int m) {
    emit(SF(sz) | 0x1ac00800u | (uint32_t)sign << 10 | RZ(m) << 16 | RZ(n) << 5 | RZ(d));
    L("%s %s, %s, %s", sign ? "sdiv" : "udiv", XN(d, sz), XN(n, sz), XN(m, sz));
}

static void dp3(int sz, uint32_t op31, bool o0, int d, int n, int m, int a) {
    emit(SF(sz) | 0x1b000000u | op31 << 21 | RZ(m) << 16 | (uint32_t)o0 << 15 | RZ(a) << 10 | RZ(n) << 5 | RZ(d));
}

void a_madd(bool sub, int sz, int d, int n, int m, int a) {
    dp3(sz, 0, sub, d, n, m, a);
    L("%s %s, %s, %s, %s", sub ? "msub" : "madd", XN(d, sz), XN(n, sz), XN(m, sz), XN(a, sz));
}

void a_mul(int sz, int d, int n, int m) {
    dp3(sz, 0, false, d, n, m, A_ZR);
    L("mul %s, %s, %s", XN(d, sz), XN(n, sz), XN(m, sz));
}

void a_mneg(int sz, int d, int n, int m) {
    dp3(sz, 0, true, d, n, m, A_ZR);
    L("mneg %s, %s, %s", XN(d, sz), XN(n, sz), XN(m, sz));
}

void a_mull(bool sign, bool sub, int d, int n, int m, int a) {
    dp3(8, sign ? 1 : 5, sub, d, n, m, a);
    const char *name = sfmt("%c%s", sign ? 's' : 'u', sub ? "msubl" : "maddl");
    if (a == A_ZR) L("%c%s %s, %s, %s", sign ? 's' : 'u', sub ? "mnegl" : "mull", XN(d, 8), XN(n, 4), XN(m, 4));
    else L("%s %s, %s, %s, %s", name, XN(d, 8), XN(n, 4), XN(m, 4), XN(a, 8));
}

void a_mulh(bool sign, int d, int n, int m) {
    dp3(8, sign ? 2 : 6, false, d, n, m, A_ZR);
    L("%s %s, %s, %s", sign ? "smulh" : "umulh", XN(d, 8), XN(n, 8), XN(m, 8));
}

void a_dp1(int op, int sz, int d, int n) {
    static const char *names[] = {"rbit", "rev16", "rev32", "rev", "clz", "cls"};
    uint32_t opcode;
    switch (op) {
    case A_RBIT: opcode = 0; break;
    case A_REV16: opcode = 1; break;
    case A_REV32:
        if (sz != 8) bad("rev32 needs x registers");
        opcode = 2;
        break;
    case A_REV: opcode = sz == 8 ? 3 : 2; break;
    case A_CLZ: opcode = 4; break;
    case A_CLS: opcode = 5; break;
    default: bad("bad one-source operation");
    }
    emit(SF(sz) | 0x5ac00000u | opcode << 10 | RZ(n) << 5 | RZ(d));
    L("%s %s, %s", names[op], XN(d, sz), XN(n, sz));
}

// ---------------------------------------------------------------- conditional

static const char *csel_name[] = {"csel", "csinc", "csinv", "csneg"};

static void csel_raw(int op, int sz, int d, int n, int m, int cc) {
    emit(SF(sz) | (uint32_t)(op >> 1) << 30 | 0x1a800000u | RZ(m) << 16 | (uint32_t)cc << 12 | (uint32_t)(op & 1) << 10 |
         RZ(n) << 5 | RZ(d));
}

void a_csel(int op, int sz, int d, int n, int m, int cc) {
    csel_raw(op, sz, d, n, m, cc);
    L("%s %s, %s, %s, %s", csel_name[op], XN(d, sz), XN(n, sz), XN(m, sz), ccname[cc]);
}

void a_cset(int sz, int d, int cc) {
    if (cc >= A_AL) bad("cset al");
    csel_raw(A_CSINC, sz, d, A_ZR, A_ZR, cc ^ 1);
    L("cset %s, %s", XN(d, sz), ccname[cc]);
}

void a_csetm(int sz, int d, int cc) {
    if (cc >= A_AL) bad("csetm al");
    csel_raw(A_CSINV, sz, d, A_ZR, A_ZR, cc ^ 1);
    L("csetm %s, %s", XN(d, sz), ccname[cc]);
}

void a_cinc(int sz, int d, int n, int cc) {
    if (cc >= A_AL || n == A_ZR) bad("bad cinc");
    csel_raw(A_CSINC, sz, d, n, n, cc ^ 1);
    L("cinc %s, %s, %s", XN(d, sz), XN(n, sz), ccname[cc]);
}

void a_cneg(int sz, int d, int n, int cc) {
    if (cc >= A_AL || n == A_ZR) bad("bad cneg");
    csel_raw(A_CSNEG, sz, d, n, n, cc ^ 1);
    L("cneg %s, %s, %s", XN(d, sz), XN(n, sz), ccname[cc]);
}

void a_ccmp_rr(bool cmn, int sz, int n, int m, int nzcv, int cc) {
    if (nzcv < 0 || nzcv > 15) bad("bad nzcv");
    emit(SF(sz) | (uint32_t)!cmn << 30 | 0x3a400000u | RZ(m) << 16 | (uint32_t)cc << 12 | RZ(n) << 5 | (uint32_t)nzcv);
    L("%s %s, %s, #%d, %s", cmn ? "ccmn" : "ccmp", XN(n, sz), XN(m, sz), nzcv, ccname[cc]);
}

void a_ccmp_ri(bool cmn, int sz, int n, int imm5, int nzcv, int cc) {
    if (nzcv < 0 || nzcv > 15 || imm5 < 0 || imm5 > 31) bad("bad ccmp immediate");
    emit(SF(sz) | (uint32_t)!cmn << 30 | 0x3a400800u | (uint32_t)imm5 << 16 | (uint32_t)cc << 12 | RZ(n) << 5 |
         (uint32_t)nzcv);
    L("%s %s, #%d, #%d, %s", cmn ? "ccmn" : "ccmp", XN(n, sz), imm5, nzcv, ccname[cc]);
}

// ---------------------------------------------------------------- pc-relative addresses

void a_adr_label(int d, int label) {
    emit_to_label(0x10000000u | RZ(d), FX_ADR, label);
    L("adr %s, %s", XN(d, 8), lname(label));
}

void a_adr(int d, int32_t rel) {
    emit(with_disp(0x10000000u | RZ(d), FX_ADR, rel));
    L("adr %s, .%+d", XN(d, 8), rel);
}

void a_adrp_sym(int d, const char *sym) {
    emit(0x90000000u | RZ(d));
    L("adrp %s, %s", XN(d, 8), sym);
}

void a_add_lo12_sym(int d, int n, const char *sym) {
    emit(0x91000000u | RS(n) << 5 | RS(d));
    L("add %s, %s, :lo12:%s", XN(d, 8), XN(n, 8), sym);
}

// ---------------------------------------------------------------- loads and stores

// size (bits 30-31), V (bit 26) and opc (bits 22-23) of a load/store, plus
// its mnemonic and the name of the transfer register.
typedef struct {
    uint32_t bits;
    const char *name, *reg;
    int scale;
} LdSt;

static LdSt ldst_kind(int kind, int size, bool fp, int t) {
    LdSt k;
    k.scale = size;
    if (fp) {
        if (kind != A_ST && kind != A_LD) bad("sign-extending fp load");
        if (size != 1 && size != 2 && size != 4 && size != 8 && size != 16) bad("bad fp load size");
        uint32_t sz = size == 16 ? 0 : (uint32_t)log2i(size), opc = (kind == A_LD) | (size == 16 ? 2 : 0);
        k.bits = sz << 30 | 1u << 26 | opc << 22;
        k.name = kind == A_LD ? "ldr" : "str";
        k.reg = fn_((int)V(t), size);
        return k;
    }
    if (size != 1 && size != 2 && size != 4 && size != 8) bad("bad load size");
    uint32_t sz = (uint32_t)log2i(size), opc;
    int rsz = size == 8 ? 8 : 4;
    switch (kind) {
    case A_ST: opc = 0; break;
    case A_LD: opc = 1; break;
    case A_LDSX:
        if (size == 8) bad("ldrs of 8 bytes");
        opc = 2;
        rsz = 8;
        break;
    case A_LDSW:
        if (size > 2) bad("ldrs into w of 4 bytes");
        opc = 3;
        break;
    default: bad("bad load/store kind");
    }
    static const char *names[4][4] = {{"strb", "strh", "str", "str"},
                                      {"ldrb", "ldrh", "ldr", "ldr"},
                                      {"ldrsb", "ldrsh", "ldrsw", "?"},
                                      {"ldrsb", "ldrsh", "?", "?"}};
    k.bits = sz << 30 | opc << 22;
    k.name = names[kind][sz];
    k.reg = XN(t, rsz);
    if (t == A_SP) bad("sp as transfer register");
    return k;
}

static uint32_t ldst_rt(int t, bool fp) { return fp ? V(t) : RZ(t); }

// "ldr" -> "ldur", "strb" -> "sturb", ...
static const char *unscaled(const char *name) { return sfmt("%.2su%s", name, name + 2); }

static const char *memstr(int base, int64_t off) {
    if (off == 0) return sfmt("[%s]", XN(base, 8));
    return sfmt("[%s, #%lld]", XN(base, 8), (long long)off);
}

void a_ldst(int kind, int size, bool fp, int t, int base, int64_t off) {
    LdSt k = ldst_kind(kind, size, fp, t);
    uint32_t rt = ldst_rt(t, fp), rn = RS(base);
    if (off >= 0 && off % k.scale == 0 && off / k.scale < 4096) {
        emit(k.bits | 0x39000000u | (uint32_t)(off / k.scale) << 10 | rn << 5 | rt);
        L("%s %s, %s", k.name, k.reg, memstr(base, off));
    } else if (off >= -256 && off <= 255) {
        emit(k.bits | 0x38000000u | ((uint32_t)off & 0x1ff) << 12 | rn << 5 | rt);
        L("%s %s, %s", unscaled(k.name), k.reg, memstr(base, off));
    } else {
        bad("load/store offset not encodable");
    }
}

void a_ldst_idx(int kind, int size, bool fp, int t, int base, int64_t off, bool pre) {
    LdSt k = ldst_kind(kind, size, fp, t);
    if (off < -256 || off > 255) bad("pre/post-index offset out of range");
    emit(k.bits | 0x38000000u | ((uint32_t)off & 0x1ff) << 12 | (pre ? 3u : 1u) << 10 | RS(base) << 5 | ldst_rt(t, fp));
    if (pre) L("%s %s, [%s, #%lld]!", k.name, k.reg, XN(base, 8), (long long)off);
    else L("%s %s, [%s], #%lld", k.name, k.reg, XN(base, 8), (long long)off);
}

void a_ldst_reg(int kind, int size, bool fp, int t, int base, int index, int ext, bool shift) {
    LdSt k = ldst_kind(kind, size, fp, t);
    if (ext != A_UXTW && ext != A_UXTX && ext != A_SXTW && ext != A_SXTX) bad("bad index extend");
    emit(k.bits | 0x38200800u | RZ(index) << 16 | (uint32_t)ext << 13 | (uint32_t)shift << 12 | RS(base) << 5 |
         ldst_rt(t, fp));
    int isz = (ext & 3) == 3 ? 8 : 4;
    const char *e;
    if (ext == A_UXTX) e = shift ? sfmt(", lsl #%d", log2i(k.scale)) : "";
    else e = shift ? sfmt(", %s #%d", extname[ext], log2i(k.scale)) : sfmt(", %s", extname[ext]);
    L("%s %s, [%s, %s%s]", k.name, k.reg, XN(base, 8), XN(index, isz), e);
}

void a_ldst_lit(int kind, int size, bool fp, int t, int label) {
    uint32_t opc;
    const char *name = "ldr", *reg;
    if (fp) {
        if (kind != A_LD || (size != 4 && size != 8 && size != 16)) bad("bad literal load");
        opc = size == 4 ? 0 : size == 8 ? 1 : 2;
        reg = fn_((int)V(t), size);
    } else if (kind == A_LD && (size == 4 || size == 8)) {
        opc = size == 8;
        reg = XN(t, size);
    } else if (kind == A_LDSX && size == 4) {
        opc = 2;
        name = "ldrsw";
        reg = XN(t, 8);
    } else {
        bad("bad literal load");
    }
    emit_to_label(opc << 30 | 0x18000000u | (uint32_t)fp << 26 | ldst_rt(t, fp), FX_IMM19, label);
    L("%s %s, %s", name, reg, lname(label));
}

void a_ldst_lo12_sym(int kind, int size, bool fp, int t, int base, const char *sym) {
    LdSt k = ldst_kind(kind, size, fp, t);
    emit(k.bits | 0x39000000u | RS(base) << 5 | ldst_rt(t, fp));
    L("%s %s, [%s, :lo12:%s]", k.name, k.reg, XN(base, 8), sym);
}

static void ldp_raw(uint32_t opc, bool v, bool load, int scale, int t1, int t2, int base, int off, int mode,
                    const char *name, const char *r1, const char *r2) {
    if (off % scale || off / scale < -64 || off / scale > 63) bad("load/store pair offset out of range");
    uint32_t m = mode == A_POST ? 1 : mode == A_OFF ? 2 : 3;
    uint32_t rt1 = v ? V(t1) : RZ(t1), rt2 = v ? V(t2) : RZ(t2);
    emit(opc << 30 | 0x28000000u | (uint32_t)v << 26 | m << 23 | (uint32_t)load << 22 |
         ((uint32_t)(off / scale) & 0x7f) << 15 | rt2 << 10 | RS(base) << 5 | rt1);
    const char *b = XN(base, 8);
    if (mode == A_POST) L("%s %s, %s, [%s], #%d", name, r1, r2, b, off);
    else if (mode == A_PRE) L("%s %s, %s, [%s, #%d]!", name, r1, r2, b, off);
    else if (off) L("%s %s, %s, [%s, #%d]", name, r1, r2, b, off);
    else L("%s %s, %s, [%s]", name, r1, r2, b);
}

void a_ldp(bool load, int size, bool fp, int t1, int t2, int base, int off, int mode) {
    uint32_t opc;
    if (fp) {
        if (size != 4 && size != 8 && size != 16) bad("bad fp pair size");
        opc = (uint32_t)log2i(size) - 2;
    } else {
        if (size != 4 && size != 8) bad("bad pair size");
        opc = size == 8 ? 2 : 0;
    }
    const char *r1 = fp ? fn_(t1, size) : XN(t1, size), *r2 = fp ? fn_(t2, size) : XN(t2, size);
    ldp_raw(opc, fp, load, size, t1, t2, base, off, mode, load ? "ldp" : "stp", r1, r2);
}

void a_ldpsw(int t1, int t2, int base, int off, int mode) {
    ldp_raw(1, false, true, 4, t1, t2, base, off, mode, "ldpsw", XN(t1, 8), XN(t2, 8));
}

// ---------------------------------------------------------------- branches

void a_b(int label) {
    emit_to_label(0x14000000u, FX_IMM26, label);
    L("b %s", lname(label));
}

void a_bl_label(int label) {
    emit_to_label(0x94000000u, FX_IMM26, label);
    L("bl %s", lname(label));
}

void a_bcond(int cc, int label) {
    emit_to_label(0x54000000u | (uint32_t)cc, FX_IMM19, label);
    L("b.%s %s", ccname[cc], lname(label));
}

void a_cbz(bool nz, int sz, int t, int label) {
    emit_to_label(SF(sz) | 0x34000000u | (uint32_t)nz << 24 | RZ(t), FX_IMM19, label);
    L("%s %s, %s", nz ? "cbnz" : "cbz", XN(t, sz), lname(label));
}

void a_tbz(bool nz, int t, int bit, int label) {
    if (bit < 0 || bit > 63) bad("bad test bit");
    emit_to_label((uint32_t)(bit >> 5) << 31 | 0x36000000u | (uint32_t)nz << 24 | (uint32_t)(bit & 31) << 19 | RZ(t),
                  FX_IMM14, label);
    L("%s %s, #%d, %s", nz ? "tbnz" : "tbz", XN(t, bit >= 32 ? 8 : 4), bit, lname(label));
}

void a_b_sym(const char *sym) {
    emit(0x14000000u);
    L("b %s", sym);
}

void a_bl_sym(const char *sym) {
    emit(0x94000000u);
    L("bl %s", sym);
}

void a_br(int n) {
    emit(0xd61f0000u | RZ(n) << 5);
    L("br %s", XN(n, 8));
}

void a_blr(int n) {
    emit(0xd63f0000u | RZ(n) << 5);
    L("blr %s", XN(n, 8));
}

void a_ret(void) {
    emit(0xd65f03c0u);
    L("ret");
}

void a_svc(int imm16) {
    emit(0xd4000001u | (uint32_t)(imm16 & 0xffff) << 5);
    L("svc #0x%x", imm16 & 0xffff);
}

void a_brk(int imm16) {
    emit(0xd4200000u | (uint32_t)(imm16 & 0xffff) << 5);
    L("brk #0x%x", imm16 & 0xffff);
}

void a_udf(int imm16) {
    emit((uint32_t)(imm16 & 0xffff));
    L("udf #%d", imm16 & 0xffff);
}

void a_nop(void) {
    emit(0xd503201fu);
    L("nop");
}

// ---------------------------------------------------------------- scalar floating point

void a_fmov_rr(int fsz, int d, int n) { a_fop1(A_FMOV1, fsz, d, n); }

void a_fmov_to_gp(int fsz, int d, int n) {
    if (fsz != 4 && fsz != 8) bad("bad fmov size");
    emit(SF(fsz) | 0x1e260000u | ftype(fsz) << 22 | V(n) << 5 | RZ(d));
    L("fmov %s, %s", XN(d, fsz), fn_(n, fsz));
}

void a_fmov_from_gp(int fsz, int d, int n) {
    if (fsz != 4 && fsz != 8) bad("bad fmov size");
    emit(SF(fsz) | 0x1e270000u | ftype(fsz) << 22 | RZ(n) << 5 | V(d));
    L("fmov %s, %s", fn_(d, fsz), XN(n, fsz));
}

void a_fmov_imm(int fsz, int d, int imm8) {
    if (imm8 < 0 || imm8 > 255 || fsz == 2) bad("bad fmov immediate");
    emit(0x1e201000u | ftype(fsz) << 22 | (uint32_t)imm8 << 13 | V(d));
    L("fmov %s, #%.7f", fn_(d, fsz), fimm8_value(imm8));
}

void a_fmov_zero(int fsz, int d) {
    (void)fsz;
    a_vmovi_zero(d, false);
}

static const char *fop2_name[] = {"fmul", "fdiv", "fadd", "fsub", "fmax", "fmin", "fmaxnm", "fminnm", "fnmul"};

void a_fop2(int op, int fsz, int d, int n, int m) {
    if (op < 0 || op > A_FNMUL || fsz == 2) bad("bad fp operation");
    emit(0x1e200800u | ftype(fsz) << 22 | V(m) << 16 | (uint32_t)op << 12 | V(n) << 5 | V(d));
    L("%s %s, %s, %s", fop2_name[op], fn_(d, fsz), fn_(n, fsz), fn_(m, fsz));
}

void a_fop1(int op, int fsz, int d, int n) {
    static const char *names[16] = {"fmov", "fabs", "fneg", "fsqrt", 0, 0, 0, 0,
                                    "frintn", "frintp", "frintm", "frintz", "frinta", 0, "frintx", "frinti"};
    if (op < 0 || op > 15 || !names[op] || fsz == 2) bad("bad fp one-source operation");
    emit(0x1e204000u | ftype(fsz) << 22 | (uint32_t)op << 15 | V(n) << 5 | V(d));
    L("%s %s, %s", names[op], fn_(d, fsz), fn_(n, fsz));
}

void a_fcvt(int dsz, int ssz, int d, int n) {
    if (dsz == ssz) bad("fcvt to the same size");
    uint32_t opc = 4 + ftype(dsz); // 4 single, 5 double, 7 half
    emit(0x1e204000u | ftype(ssz) << 22 | opc << 15 | V(n) << 5 | V(d));
    L("fcvt %s, %s", fn_(d, dsz), fn_(n, ssz));
}

void a_fcmp(int fsz, int n, int m, bool e) {
    emit(0x1e202000u | ftype(fsz) << 22 | (m < 0 ? 0 : V(m)) << 16 | V(n) << 5 | (m < 0 ? 8u : 0) | (e ? 16u : 0));
    if (m < 0) L("%s %s, #0.0", e ? "fcmpe" : "fcmp", fn_(n, fsz));
    else L("%s %s, %s", e ? "fcmpe" : "fcmp", fn_(n, fsz), fn_(m, fsz));
}

void a_fcsel(int fsz, int d, int n, int m, int cc) {
    emit(0x1e200c00u | ftype(fsz) << 22 | V(m) << 16 | (uint32_t)cc << 12 | V(n) << 5 | V(d));
    L("fcsel %s, %s, %s, %s", fn_(d, fsz), fn_(n, fsz), fn_(m, fsz), ccname[cc]);
}

void a_fccmp(int fsz, int n, int m, int nzcv, int cc) {
    if (nzcv < 0 || nzcv > 15) bad("bad nzcv");
    emit(0x1e200400u | ftype(fsz) << 22 | V(m) << 16 | (uint32_t)cc << 12 | V(n) << 5 | (uint32_t)nzcv);
    L("fccmp %s, %s, #%d, %s", fn_(n, fsz), fn_(m, fsz), nzcv, ccname[cc]);
}

void a_fcvt_int(int op, int fsz, int isz, int d, int n) {
    static const char *names[] = {"scvtf", "ucvtf", "fcvtzs", "fcvtzu", "fcvtns", "fcvtnu",
                                  "fcvtps", "fcvtpu", "fcvtms", "fcvtmu", "fcvtas", "fcvtau"};
    // rmode:opcode
    static const uint32_t code[] = {0x02, 0x03, 0x18, 0x19, 0x00, 0x01, 0x08, 0x09, 0x10, 0x11, 0x04, 0x05};
    if (op < 0 || op > A_FCVTAU) bad("bad conversion");
    bool to_fp = op == A_SCVTF || op == A_UCVTF;
    emit(SF(isz) | 0x1e200000u | ftype(fsz) << 22 | code[op] << 16 | (to_fp ? RZ(n) : V(n)) << 5 | (to_fp ? V(d) : RZ(d)));
    if (to_fp) L("%s %s, %s", names[op], fn_(d, fsz), XN(n, isz));
    else L("%s %s, %s", names[op], XN(d, isz), fn_(n, fsz));
}

void a_fmadd(int op, int fsz, int d, int n, int m, int a) {
    static const char *names[] = {"fmadd", "fmsub", "fnmadd", "fnmsub"};
    if (fsz == 2) bad("half-precision fmadd");
    emit(0x1f000000u | ftype(fsz) << 22 | (uint32_t)(op >> 1) << 21 | V(m) << 16 | (uint32_t)(op & 1) << 15 |
         V(a) << 10 | V(n) << 5 | V(d));
    L("%s %s, %s, %s, %s", names[op], fn_(d, fsz), fn_(n, fsz), fn_(m, fsz), fn_(a, fsz));
}

// ---------------------------------------------------------------- Advanced SIMD

static uint32_t Q(int arr) { return (uint32_t)(arr & 1) << 30; }
static int esize_of(int arr) { return 1 << (arr >> 1); } // element bytes

// Three-same operations: U, opcode, and which arrangements are allowed.
// kind: 0 integer (size from arrangement), 1 logical (size field is part of the op),
//       2 fp (size<1> = `hi`, size<0> = double), 3 permute
typedef struct {
    const char *name;
    uint8_t kind, u, opcode, hi;
    uint8_t no_2d; // integer ops without a 64-bit lane form
} VOp3;

static const VOp3 vop3[A_VOP3_COUNT] = {
    [A_VADD] = {"add", 0, 0, 0x10, 0, 0},    [A_VSUB] = {"sub", 0, 1, 0x10, 0, 0},
    [A_VMUL] = {"mul", 0, 0, 0x13, 0, 1},    [A_VMLA] = {"mla", 0, 0, 0x12, 0, 1},
    [A_VMLS] = {"mls", 0, 1, 0x12, 0, 1},    [A_VAND] = {"and", 1, 0, 0x03, 0, 0},
    [A_VBIC] = {"bic", 1, 0, 0x03, 1, 0},    [A_VORR] = {"orr", 1, 0, 0x03, 2, 0},
    [A_VORN] = {"orn", 1, 0, 0x03, 3, 0},    [A_VEOR] = {"eor", 1, 1, 0x03, 0, 0},
    [A_VBSL] = {"bsl", 1, 1, 0x03, 1, 0},    [A_VBIT] = {"bit", 1, 1, 0x03, 2, 0},
    [A_VBIF] = {"bif", 1, 1, 0x03, 3, 0},    [A_VCMEQ] = {"cmeq", 0, 1, 0x11, 0, 0},
    [A_VCMGT] = {"cmgt", 0, 0, 0x06, 0, 0},  [A_VCMGE] = {"cmge", 0, 0, 0x07, 0, 0},
    [A_VCMHI] = {"cmhi", 0, 1, 0x06, 0, 0},  [A_VCMHS] = {"cmhs", 0, 1, 0x07, 0, 0},
    [A_VSMAX] = {"smax", 0, 0, 0x0c, 0, 1},  [A_VSMIN] = {"smin", 0, 0, 0x0d, 0, 1},
    [A_VUMAX] = {"umax", 0, 1, 0x0c, 0, 1},  [A_VUMIN] = {"umin", 0, 1, 0x0d, 0, 1},
    [A_VADDP] = {"addp", 0, 0, 0x17, 0, 0},  [A_VSSHL] = {"sshl", 0, 0, 0x08, 0, 0},
    [A_VUSHL] = {"ushl", 0, 1, 0x08, 0, 0},
    [A_VFADD] = {"fadd", 2, 0, 0x1a, 0, 0},  [A_VFSUB] = {"fsub", 2, 0, 0x1a, 1, 0},
    [A_VFMUL] = {"fmul", 2, 1, 0x1b, 0, 0},  [A_VFDIV] = {"fdiv", 2, 1, 0x1f, 0, 0},
    [A_VFMAX] = {"fmax", 2, 0, 0x1e, 0, 0},  [A_VFMIN] = {"fmin", 2, 0, 0x1e, 1, 0},
    [A_VFMAXNM] = {"fmaxnm", 2, 0, 0x18, 0, 0}, [A_VFMINNM] = {"fminnm", 2, 0, 0x18, 1, 0},
    [A_VFMLA] = {"fmla", 2, 0, 0x19, 0, 0},  [A_VFMLS] = {"fmls", 2, 0, 0x19, 1, 0},
    [A_VFADDP] = {"faddp", 2, 1, 0x1a, 0, 0}, [A_VFCMEQ] = {"fcmeq", 2, 0, 0x1c, 0, 0},
    [A_VFCMGE] = {"fcmge", 2, 1, 0x1c, 0, 0}, [A_VFCMGT] = {"fcmgt", 2, 1, 0x1c, 1, 0},
    [A_VUZP1] = {"uzp1", 3, 0, 1, 0, 0},     [A_VTRN1] = {"trn1", 3, 0, 2, 0, 0},
    [A_VZIP1] = {"zip1", 3, 0, 3, 0, 0},     [A_VUZP2] = {"uzp2", 3, 0, 5, 0, 0},
    [A_VTRN2] = {"trn2", 3, 0, 6, 0, 0},     [A_VZIP2] = {"zip2", 3, 0, 7, 0, 0},
};

void a_vop3(int op, int arr, int d, int n, int m) {
    if (op < 0 || op >= A_VOP3_COUNT || arr < 0 || arr > A_2D) bad("bad vector operation");
    const VOp3 *o = &vop3[op];
    uint32_t w, size = (uint32_t)(arr >> 1);
    switch (o->kind) {
    case 0:
        if (arr == A_1D || (o->no_2d && arr == A_2D)) bad("bad arrangement");
        w = Q(arr) | (uint32_t)o->u << 29 | 0x0e200400u | size << 22 | (uint32_t)o->opcode << 11;
        break;
    case 1:
        if (arr != A_8B && arr != A_16B) bad("logical vector ops are .8b/.16b");
        w = Q(arr) | (uint32_t)o->u << 29 | 0x0e200400u | (uint32_t)o->hi << 22 | (uint32_t)o->opcode << 11;
        break;
    case 2:
        if (arr != A_2S && arr != A_4S && arr != A_2D) bad("fp vector ops are .2s/.4s/.2d");
        w = Q(arr) | (uint32_t)o->u << 29 | 0x0e200400u | (uint32_t)o->hi << 23 | (uint32_t)(arr == A_2D) << 22 |
            (uint32_t)o->opcode << 11;
        break;
    default:
        if (arr == A_1D) bad("bad arrangement");
        w = Q(arr) | 0x0e000800u | size << 22 | (uint32_t)o->opcode << 12;
        break;
    }
    emit(w | V(m) << 16 | V(n) << 5 | V(d));
    L("%s %s, %s, %s", o->name, vn(d, arr), vn(n, arr), vn(m, arr));
}

void a_vop2(int op, int arr, int d, int n) {
    // name, U, opcode, kind (0 integer, 1 byte-only, 2 fp with size<1> = hi), hi
    static const struct { const char *name; uint8_t u, opcode, kind, hi; } t[A_VOP2_COUNT] = {
        [A_VNEG] = {"neg", 1, 0x0b, 0, 0},     [A_VABS] = {"abs", 0, 0x0b, 0, 0},
        [A_VNOT] = {"mvn", 1, 0x05, 1, 0},     [A_VCNT] = {"cnt", 0, 0x05, 1, 0},
        [A_VFNEG] = {"fneg", 1, 0x0f, 2, 1},   [A_VFABS] = {"fabs", 0, 0x0f, 2, 1},
        [A_VFSQRT] = {"fsqrt", 1, 0x1f, 2, 1}, [A_VSCVTF] = {"scvtf", 0, 0x1d, 2, 0},
        [A_VUCVTF] = {"ucvtf", 1, 0x1d, 2, 0}, [A_VFCVTZS] = {"fcvtzs", 0, 0x1b, 2, 1},
        [A_VFCVTZU] = {"fcvtzu", 1, 0x1b, 2, 1}, [A_VREV64] = {"rev64", 0, 0x00, 0, 0},
        [A_VCMEQ0] = {"cmeq", 0, 0x09, 0, 0},
    };
    if (op < 0 || op >= A_VOP2_COUNT) bad("bad vector operation");
    uint32_t size;
    if (t[op].kind == 1) {
        if (arr != A_8B && arr != A_16B) bad("byte-only vector op");
        size = 0;
    } else if (t[op].kind == 2) {
        if (arr != A_2S && arr != A_4S && arr != A_2D) bad("fp vector ops are .2s/.4s/.2d");
        size = (uint32_t)t[op].hi << 1 | (arr == A_2D);
    } else {
        if (arr == A_1D || (op == A_VREV64 && arr >= A_1D)) bad("bad arrangement");
        size = (uint32_t)(arr >> 1);
    }
    emit(Q(arr) | (uint32_t)t[op].u << 29 | 0x0e200800u | size << 22 | (uint32_t)t[op].opcode << 12 | V(n) << 5 | V(d));
    if (op == A_VCMEQ0) L("cmeq %s, %s, #0", vn(d, arr), vn(n, arr));
    else L("%s %s, %s", t[op].name, vn(d, arr), vn(n, arr));
}

void a_vreduce(int op, int arr, int d, int n) {
    static const char *names[] = {"addv", "smaxv", "sminv", "umaxv", "uminv", "fmaxv", "fminv", "fmaxnmv", "fminnmv"};
    uint32_t w;
    if (op <= A_VUMINV) {
        static const uint8_t u[] = {0, 0, 0, 1, 1}, opc[] = {0x1b, 0x0a, 0x1a, 0x0a, 0x1a};
        if (arr >= A_2S && arr != A_4S) bad("bad reduction arrangement");
        w = Q(arr) | (uint32_t)u[op] << 29 | 0x0e300800u | (uint32_t)(arr >> 1) << 22 | (uint32_t)opc[op] << 12;
    } else {
        static const uint8_t o1[] = {0, 1, 0, 1}, opc[] = {0x0f, 0x0f, 0x0c, 0x0c};
        if (arr != A_4S) bad("fp reductions are .4s");
        int k = op - A_VFMAXV;
        w = 0x6e300800u | (uint32_t)o1[k] << 23 | (uint32_t)opc[k] << 12;
    }
    emit(w | V(n) << 5 | V(d));
    L("%s %s, %s", names[op], fn_(d, esize_of(arr)), vn(n, arr));
}

void a_vpair(bool fp, int esz, int d, int n) {
    if (!fp) {
        if (esz != 8) bad("addp scalar is .2d");
        emit(0x5ef1b800u | V(n) << 5 | V(d));
        L("addp %s, %s", fn_(d, 8), vn(n, A_2D));
    } else {
        if (esz != 4 && esz != 8) bad("bad faddp size");
        emit(0x7e30d800u | (uint32_t)(esz == 8) << 22 | V(n) << 5 | V(d));
        L("faddp %s, %s", fn_(d, esz), vn(n, esz == 8 ? A_2D : A_2S));
    }
}

void a_vmov(int d, int n, bool q) {
    int arr = q ? A_16B : A_8B;
    emit(Q(arr) | 0x0ea01c00u | V(n) << 16 | V(n) << 5 | V(d));
    L("mov %s, %s", vn(d, arr), vn(n, arr));
}

// imm5 for an element of `esz` bytes at index idx
static uint32_t imm5(int esz, int idx) {
    int sh = log2i(esz);
    if (esz != 1 && esz != 2 && esz != 4 && esz != 8) bad("bad element size");
    if (idx < 0 || idx >= 16 / esz) bad("bad element index");
    return ((uint32_t)idx << (sh + 1) | 1u << sh) & 31;
}

void a_vdup_gp(int arr, int d, int n) {
    int esz = esize_of(arr);
    if (arr == A_1D) bad("dup .1d");
    emit(Q(arr) | 0x0e000c00u | imm5(esz, 0) << 16 | RZ(n) << 5 | V(d));
    L("dup %s, %s", vn(d, arr), XN(n, esz == 8 ? 8 : 4));
}

static const char *elem(int r, int esz, int idx) {
    return sfmt("v%d.%c[%d]", r, esz == 1 ? 'b' : esz == 2 ? 'h' : esz == 4 ? 's' : 'd', idx);
}

void a_vdup_elem(int arr, int d, int n, int idx) {
    int esz = esize_of(arr);
    if (arr == A_1D) bad("dup .1d");
    emit(Q(arr) | 0x0e000400u | imm5(esz, idx) << 16 | V(n) << 5 | V(d));
    L("dup %s, %s", vn(d, arr), elem(n, esz, idx));
}

void a_vmov_to_gp(int esz, int d, int n, int idx, bool sign) {
    if (sign && esz > 4) bad("smov of a doubleword");
    // umov: Q=1 only for doublewords; smov (into x) always Q=1
    uint32_t q = sign || esz == 8 ? 1u << 30 : 0;
    emit(q | 0x0e000400u | (sign ? 5u : 7u) << 11 | imm5(esz, idx) << 16 | V(n) << 5 | RZ(d));
    if (sign) L("smov %s, %s", XN(d, 8), elem(n, esz, idx));
    else if (esz >= 4) L("mov %s, %s", XN(d, esz), elem(n, esz, idx));
    else L("umov %s, %s", XN(d, 4), elem(n, esz, idx));
}

void a_vins_gp(int esz, int d, int idx, int n) {
    emit(0x4e001c00u | imm5(esz, idx) << 16 | RZ(n) << 5 | V(d));
    L("mov %s, %s", elem(d, esz, idx), XN(n, esz == 8 ? 8 : 4));
}

void a_vins_elem(int esz, int d, int di, int n, int ni) {
    imm5(esz, ni); // range check
    emit(0x6e000400u | imm5(esz, di) << 16 | (uint32_t)(ni << log2i(esz)) << 11 | V(n) << 5 | V(d));
    L("mov %s, %s", elem(d, esz, di), elem(n, esz, ni));
}

void a_vmovi_zero(int d, bool q) {
    emit((q ? 0x6f00e400u : 0x2f00e400u) | V(d));
    if (q) L("movi v%d.2d, #0", d);
    else L("movi d%d, #0", d);
}

void a_vshift_imm(int kind, int arr, int d, int n, int sh) {
    int bits = esize_of(arr) * 8;
    uint32_t w;
    const char *name;
    if (arr == A_1D) bad("bad arrangement");
    if (kind == A_LSL) {
        if (sh < 0 || sh >= bits) bad("bad vector shift");
        w = 0x0f005400u | (uint32_t)(bits + sh) << 16;
        name = "shl";
    } else {
        if (sh < 1 || sh > bits || (kind != A_LSR && kind != A_ASR)) bad("bad vector shift");
        w = 0x0f000400u | (uint32_t)(kind == A_LSR) << 29 | (uint32_t)(2 * bits - sh) << 16;
        name = kind == A_LSR ? "ushr" : "sshr";
    }
    emit(Q(arr) | w | V(n) << 5 | V(d));
    L("%s %s, %s, #%d", name, vn(d, arr), vn(n, arr), sh);
}

void a_vld1(bool load, int arr, int t, int nregs, int base, bool post) {
    static const uint32_t opc[] = {0, 7, 10, 6, 2};
    if (nregs < 1 || nregs > 4) bad("ld1 of 1 to 4 registers");
    uint32_t w = Q(arr) | 0x0c000000u | (uint32_t)load << 22 | opc[nregs] << 12 | (uint32_t)(arr >> 1) << 10 |
                 RS(base) << 5 | V(t);
    if (post) w |= 0x00800000u | 31u << 16;
    emit(w);
    if (!g_listing) return;
    StrBuf sb = {0};
    for (int i = 0; i < nregs; i++) sb_printf(&sb, "%s%s", i ? ", " : "", vn((t + i) & 31, arr));
    if (post) L("%s {%s}, [%s], #%d", load ? "ld1" : "st1", sb.s, XN(base, 8), nregs * ((arr & 1) ? 16 : 8));
    else L("%s {%s}, [%s]", load ? "ld1" : "st1", sb.s, XN(base, 8));
}

void a_vld1r(int arr, int t, int base) {
    emit(Q(arr) | 0x0d40c000u | (uint32_t)(arr >> 1) << 10 | RS(base) << 5 | V(t));
    L("ld1r {%s}, [%s]", vn(t, arr), XN(base, 8));
}

void a_vext(bool q, int d, int n, int m, int idx) {
    if (idx < 0 || idx >= (q ? 16 : 8)) bad("bad ext index");
    emit((q ? 0x40000000u : 0) | 0x2e000000u | V(m) << 16 | (uint32_t)idx << 11 | V(n) << 5 | V(d));
    int arr = q ? A_16B : A_8B;
    L("ext %s, %s, %s, #%d", vn(d, arr), vn(n, arr), vn(m, arr), idx);
}

void a_vtbl(bool q, int d, int n, int m) {
    emit((q ? 0x40000000u : 0) | 0x0e000000u | V(m) << 16 | V(n) << 5 | V(d));
    int arr = q ? A_16B : A_8B;
    L("tbl %s, {%s}, %s", vn(d, arr), vn(n, A_16B), vn(m, arr));
}

// arr is the source arrangement (8b/4h/2s, or 16b/8h/4s for the "2" forms)
void a_vxtl(bool sign, int arr, int d, int n, bool high) {
    int esz = esize_of(arr);
    if (esz > 4 || (bool)(arr & 1) != high) bad("bad widening");
    emit((high ? 0x40000000u : 0) | (uint32_t)!sign << 29 | 0x0f00a400u | (uint32_t)(esz * 8) << 16 | V(n) << 5 | V(d));
    int warr = (arr & ~1) + 2 + 1; // twice the element size, full register
    L("%cxtl%s %s, %s", sign ? 's' : 'u', high ? "2" : "", vn(d, warr), vn(n, arr));
}

// arr is the destination arrangement (8b/4h/2s, or 16b/8h/4s for xtn2)
void a_vxtn(int arr, int d, int n, bool high) {
    int esz = esize_of(arr);
    if (esz > 4 || (bool)(arr & 1) != high) bad("bad narrowing");
    emit((high ? 0x40000000u : 0) | 0x0e212800u | (uint32_t)(arr >> 1) << 22 | V(n) << 5 | V(d));
    int warr = (arr & ~1) + 2 + 1;
    L("xtn%s %s, %s", high ? "2" : "", vn(d, arr), vn(n, warr));
}

// ---------------------------------------------------------------- for the inline assembler (a64asm.c)

// An instruction the inline assembler encoded itself; `text` is its listing line.
void a_raw(uint32_t w, const char *text) {
    emit(w);
    L("%s", text);
}

// ldur/stur and friends: the unscaled 9-bit offset form even where a scaled one exists.
void a_ldur(int kind, int size, bool fp, int t, int base, int64_t off) {
    LdSt k = ldst_kind(kind, size, fp, t);
    if (off < -256 || off > 255) bad("unscaled offset out of range");
    emit(k.bits | 0x38000000u | ((uint32_t)off & 0x1ff) << 12 | RS(base) << 5 | ldst_rt(t, fp));
    L("%s %s, %s", unscaled(k.name), k.reg, memstr(base, off));
}

// cinv d, n, cc (= csinv d, n, n, !cc)
void a_cinv(int sz, int d, int n, int cc) {
    if (cc >= A_AL || n == A_ZR) bad("bad cinv");
    csel_raw(A_CSINV, sz, d, n, n, cc ^ 1);
    L("cinv %s, %s, %s", XN(d, sz), XN(n, sz), ccname[cc]);
}

const char *a_ccname(int cc) { return ccname[cc & 15]; }
