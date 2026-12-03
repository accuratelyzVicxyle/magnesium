// Magnesium compiler - the x86-64 inline assembler: one line of NASM-syntax (Intel) text, as
// `magnesium asm` prints it, into machine code through the encoder (x64.c).
//
// Forms are chosen the way NASM chooses them (shortest immediate, the `rax` short forms,
// `mov r64, imm` as `mov r32, imm` when the value zero-extends, ...), so the listing line, and
// the text as the programmer wrote it, both reassemble with NASM to exactly these bytes
// (tests/check_encoder.sh checks every form). The listing line is the canonical spelling:
// registers by name, memory as `[base+index*scale+disp]`, sizes written out where no register
// gives them, jumps to the block's labels as `.L<n>`.
#include "asm.h"
#include "x64.h"

#pragma GCC diagnostic ignored "-Wmissing-field-initializers" // the mnemonic table leaves unused fields out

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef enum { XK_NONE, XK_REG, XK_XMM, XK_MEM, XK_IMM, XK_LABEL } XKind;

typedef struct {
    XKind k;
    int col;
    int reg, size; // XK_REG: number and size (1, 2, 4, 8); XK_XMM: number, size 16
    bool rex8;     // spl, bpl, sil, dil: needs a REX prefix
    XMem m;        // XK_MEM
    int msize;     // XK_MEM: `byte` .. `qword` (0 = not written)
    int64_t imm;   // XK_IMM (the 64-bit pattern)
    int label;     // XK_LABEL: index into cx->labels
} XOp;

#define MAXOPS 4

typedef struct {
    AsmCtx *cx;
    const char *mn;   // mnemonic (lower case)
    int mn_col;
    XOp op[MAXOPS];
    int nops;
    bool lock;
    int rep;          // 0, 0xF3 (rep / repe), 0xF2 (repne)
    const char *prefix_text;
} XIns;

static const char *n64[] = {"rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
                            "r8",  "r9",  "r10", "r11", "r12", "r13", "r14", "r15"};
static const char *n32[] = {"eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi",
                            "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d"};
static const char *n16[] = {"ax", "cx", "dx", "bx", "sp", "bp", "si", "di",
                            "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w"};
static const char *n8[] = {"al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil",
                           "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b"};

// A register name: GP (size 1-8) or xmm (size 16). Returns false if it is not one.
static bool xreg(const char *s, int *reg, int *size) {
    const char **tabs[4] = {n64, n32, n16, n8};
    static const int sizes[4] = {8, 4, 2, 1};
    for (int t = 0; t < 4; t++)
        for (int r = 0; r < 16; r++)
            if (strcmp(s, tabs[t][r]) == 0) return *reg = r, *size = sizes[t], true;
    if (strncmp(s, "xmm", 3) == 0 && s[3]) {
        char *end;
        long v = strtol(s + 3, &end, 10);
        if (!*end && v >= 0 && v < 16 && (s[3] != '0' || !s[4])) return *reg = (int)v, *size = 16, true;
    }
    return false;
}

static bool high_byte(const char *s) {
    return strcmp(s, "ah") == 0 || strcmp(s, "bh") == 0 || strcmp(s, "ch") == 0 || strcmp(s, "dh") == 0;
}

// ---------------------------------------------------------------- operands

static const char *size_word(int size) {
    return size == 1 ? "byte" : size == 2 ? "word" : size == 4 ? "dword" : size == 8 ? "qword" : "oword";
}

// A register operand `{x}` with its modifier.
static XOp op_ref(AsmCtx *cx, AsmTok *t, bool address) {
    const AsmOp *op = &cx->ab->ops[t->op];
    XOp o = {.k = XK_REG, .col = t->col, .reg = cx->opreg[t->op]};
    if (op->cls == CLS_FP) {
        if (t->mod && t->mod != 'x') asm_error(cx, t->col, "modifier `:%c` does not apply to a float register (use `:x` or none)", t->mod);
        if (address) asm_error(cx, t->col, "a float register cannot address memory");
        o.k = XK_XMM, o.size = 16;
        return o;
    }
    int size = op->size;
    switch (t->mod) {
    case 0: break;
    case 'r': size = 8; break;
    case 'e': size = 4; break;
    case 'x': size = 2; break;
    case 'l': size = 1; break;
    default: asm_error(cx, t->col, "unknown register modifier `:%c` (x86-64: `:r` `:e` `:x` `:l`)", t->mod);
    }
    if (address) {
        if (t->mod && size != 8) asm_error(cx, t->col, "an address register must be 64-bit");
        size = 8;
    }
    o.size = size;
    o.rex8 = size == 1 && o.reg >= 4 && o.reg < 8;
    return o;
}

static int64_t parse_number(AsmCtx *cx, bool *ok) {
    bool neg = false;
    AsmTok *t = asm_peek(cx);
    int col = t->col;
    if (t->kind == AT_PUNCT && (t->ch == '-' || t->ch == '+')) {
        neg = t->ch == '-';
        asm_next(cx);
        t = asm_peek(cx);
    }
    if (t->kind != AT_NUM) {
        if (neg) asm_error(cx, col, "expected a number after `-`");
        *ok = false;
        return 0;
    }
    asm_next(cx);
    *ok = true;
    uint64_t v = t->num;
    return (int64_t)(neg ? (uint64_t)0 - v : v);
}

static XOp parse_mem(AsmCtx *cx, int msize, int col) {
    XOp o = {.k = XK_MEM, .col = col, .msize = msize};
    o.m = (XMem){-1, -1, 1, 0, -1, -1};
    int64_t disp = 0;
    bool first = true;
    for (;;) {
        AsmTok *t = asm_peek(cx);
        int sign = 1;
        if (!first) {
            if (asm_punct(cx, ']')) break;
            if (asm_punct(cx, '+')) sign = 1;
            else if (asm_punct(cx, '-')) sign = -1;
            else asm_error(cx, t->col, "expected `+`, `-` or `]`%s", asm_found(t));
            t = asm_peek(cx);
            if (t->kind == AT_PUNCT && t->ch == '-') { // [rax+-8]
                asm_next(cx);
                sign = -sign;
                t = asm_peek(cx);
            }
        } else if (t->kind == AT_PUNCT && t->ch == '-') {
            asm_next(cx);
            sign = -1;
            t = asm_peek(cx);
        }
        first = false;
        int reg = -1, rsize = 0, scale = 1, rcol = t->col;
        if (t->kind == AT_OP) {
            XOp r = op_ref(cx, asm_next(cx), true);
            reg = r.reg, rsize = 8;
        } else if (t->kind == AT_IDENT && xreg(t->text, &reg, &rsize)) {
            asm_next(cx);
            if (rsize != 8)
                asm_error(cx, rcol, rsize == 16 ? "`%s` cannot address memory" : "`%s`: addresses use 64-bit registers", t->orig);
        } else if (t->kind == AT_NUM) {
            bool ok;
            int64_t v = parse_number(cx, &ok);
            if (asm_punct(cx, '*')) { // 4*rax
                AsmTok *r = asm_peek(cx);
                if (r->kind == AT_OP) reg = op_ref(cx, asm_next(cx), true).reg;
                else if (r->kind == AT_IDENT && xreg(r->text, &reg, &rsize) && rsize == 8) asm_next(cx);
                else asm_error(cx, r->col, "expected a register after `*`%s", asm_found(r));
                scale = (int)v;
                goto have_scaled;
            }
            disp += sign * v;
            if (disp < INT32_MIN || disp > INT32_MAX) asm_error(cx, t->col, "displacement out of range (32 bits)");
            continue;
        } else if (t->kind == AT_IDENT && (strcmp(t->text, "rel") == 0 || strcmp(t->text, "abs") == 0)) {
            asm_error(cx, t->col, "symbols cannot be used in asm text; pass the address as an operand");
        } else {
            asm_error(cx, t->col, "expected a register or a number in the memory operand%s", asm_found(t));
        }
        if (asm_punct(cx, '*')) {
            AsmTok *n = asm_peek(cx);
            if (n->kind != AT_NUM) asm_error(cx, n->col, "expected a scale (1, 2, 4 or 8)%s", asm_found(n));
            scale = (int)asm_next(cx)->num;
            goto have_scaled;
        }
        if (sign < 0) asm_error(cx, rcol, "a register cannot be subtracted");
        if (o.m.base < 0) {
            o.m.base = reg;
        } else if (o.m.index < 0) {
            o.m.index = reg, o.m.scale = 1;
        } else {
            asm_error(cx, rcol, "too many registers in the memory operand");
        }
        continue;
    have_scaled:
        if (sign < 0) asm_error(cx, rcol, "a register cannot be subtracted");
        if (scale != 1 && scale != 2 && scale != 4 && scale != 8) asm_error(cx, rcol, "the scale must be 1, 2, 4 or 8");
        if (o.m.index >= 0) asm_error(cx, rcol, "only one register can be scaled");
        o.m.index = reg, o.m.scale = scale;
    }
    // what NASM makes of it: [r*1] and [r*2] without a base use the register as the base
    if (o.m.base < 0 && o.m.index >= 0 && o.m.scale <= 2) {
        o.m.base = o.m.index;
        if (o.m.scale == 1) o.m.index = -1;
        o.m.scale = 1;
    }
    if (o.m.index == RSP) { // rsp cannot be an index: swap when it is unscaled
        if (o.m.scale != 1 || o.m.base == RSP) asm_error(cx, col, "`rsp` cannot be an index register");
        o.m.index = o.m.base, o.m.base = RSP;
    }
    if (o.m.base < 0 && o.m.index < 0) asm_error(cx, col, "absolute addresses are not supported; put the address in a register");
    o.m.disp = (int32_t)disp;
    return o;
}

static XOp parse_operand(AsmCtx *cx) {
    AsmTok *t = asm_peek(cx);
    int col = t->col;
    int msize = 0;
    if (t->kind == AT_IDENT) {
        static const char *sz[] = {"byte", "word", "dword", "qword", "oword", "xmmword"};
        static const int szv[] = {1, 2, 4, 8, 16, 16};
        for (int i = 0; i < 6; i++)
            if (strcmp(t->text, sz[i]) == 0) msize = szv[i];
        if (msize) {
            asm_next(cx);
            t = asm_peek(cx);
            if (!(t->kind == AT_PUNCT && t->ch == '['))
                asm_error(cx, t->col, "expected a memory operand `[...]` after `%s`", size_word(msize));
        } else if (strcmp(t->text, "short") == 0 || strcmp(t->text, "near") == 0) {
            asm_next(cx); // the compiler picks the jump size itself
            t = asm_peek(cx);
        }
    }
    if (t->kind == AT_PUNCT && t->ch == '[') {
        asm_next(cx);
        return parse_mem(cx, msize, col);
    }
    if (t->kind == AT_OP) return op_ref(cx, asm_next(cx), false);
    if (t->kind == AT_IDENT) {
        int reg, size;
        if (xreg(t->text, &reg, &size)) {
            asm_next(cx);
            XOp o = {.k = size == 16 ? XK_XMM : XK_REG, .col = col, .reg = reg, .size = size};
            o.rex8 = size == 1 && reg >= 4 && reg < 8;
            return o;
        }
        if (high_byte(t->text)) asm_error(cx, col, "`%s`: the high byte registers (ah, bh, ch, dh) are not supported", t->orig);
        int l = asm_label_ref(cx, t);
        if (l >= 0) {
            asm_next(cx);
            return (XOp){.k = XK_LABEL, .col = col, .label = l};
        }
        asm_error(cx, col, "unknown register or label `%s`", t->orig);
    }
    bool ok;
    int64_t v = parse_number(cx, &ok);
    if (!ok) asm_error(cx, t->col, "expected an operand%s", asm_found(t));
    return (XOp){.k = XK_IMM, .col = col, .imm = v};
}

// ---------------------------------------------------------------- helpers for the forms

static const char *op_text(const XOp *o, bool with_size) {
    switch (o->k) {
    case XK_REG: return x_reg_name(o->reg, o->size);
    case XK_XMM: return x_reg_name(o->reg, 16);
    case XK_MEM: return with_size && o->msize ? sfmt("%s %s", size_word(o->msize), x_mem_text(o->m)) : x_mem_text(o->m);
    case XK_IMM: return sfmt("%lld", (long long)o->imm);
    default: return "?";
    }
}

NORETURN static void bad_operands(XIns *x) {
    asm_error(x->cx, x->mn_col, "invalid operands for `%s`", x->mn);
}

static void want_nops(XIns *x, int n) {
    if (x->nops != n)
        asm_error(x->cx, x->mn_col, "`%s` takes %d operand%s, found %d", x->mn, n, n == 1 ? "" : "s", x->nops);
}

static bool is_rm(const XOp *o) { return o->k == XK_REG || o->k == XK_MEM; }

// The size of an r/m operand: a register's, or the memory size written (or `dflt`).
static int rm_size(XIns *x, const XOp *o, int dflt) {
    if (o->k == XK_REG) return o->size;
    if (o->msize) return o->msize;
    if (dflt) return dflt;
    asm_error(x->cx, o->col, "operation size not specified (write `byte`, `word`, `dword` or `qword`)");
}

// Two operands that must have the same size (r/m and r, or r and r/m).
static int same_size(XIns *x, const XOp *a, const XOp *b) {
    int sa = a->k == XK_REG ? a->size : a->msize, sb = b->k == XK_REG ? b->size : b->msize;
    if (!sa && !sb) asm_error(x->cx, a->col, "operation size not specified");
    if (sa && sb && sa != sb) asm_error(x->cx, b->col, "operand sizes do not match (%d and %d bytes)", sa, sb);
    return sa ? sa : sb;
}

// The value of an immediate for an operand of `size` bytes: must fit, signed or unsigned.
static int64_t imm_fit(XIns *x, const XOp *o, int size) {
    int64_t v = o->imm;
    if (size == 8) {
        if (v < INT32_MIN || v > INT32_MAX) asm_error(x->cx, o->col, "immediate out of range (a 64-bit operation takes a signed 32-bit immediate)");
        return v;
    }
    int bits = size * 8;
    if (v < -((int64_t)1 << (bits - 1)) || v >= ((int64_t)1 << bits))
        asm_error(x->cx, o->col, "immediate out of range for a %d-bit operand", bits);
    int64_t m = (int64_t)(((uint64_t)v << (64 - bits))) >> (64 - bits); // sign-extended from `bits`
    return m;
}

static bool is_imm8(int64_t v) { return v >= -128 && v <= 127; }

// Emit: prefixes (lock/rep, 0x66 for 16-bit, mandatory), REX.W for 64-bit, opcode.
static void emit(XIns *x, int size, int mand, const uint8_t *opc, int nopc, int reg, const XOp *rm, int opreg,
                 int64_t imm, int imm_size, const char *text) {
    XGeneric g = {0};
    if (x->lock) g.pfx[g.npfx++] = 0xF0;
    if (x->rep) g.pfx[g.npfx++] = (uint8_t)x->rep;
    if (size == 2) g.pfx[g.npfx++] = 0x66;
    if (mand) g.pfx[g.npfx++] = (uint8_t)mand;
    g.w = size == 8;
    memcpy(g.opc, opc, (size_t)nopc);
    g.nopc = nopc;
    g.opreg = opreg;
    g.reg = reg;
    g.rm = -1;
    if (rm && rm->k == XK_MEM) g.m = &rm->m;
    else if (rm) g.rm = rm->reg;
    g.force_rex = rm && rm->k == XK_REG && rm->rex8;
    g.imm = imm;
    g.imm_size = imm_size;
    x_generic(&g, sfmt("%s%s", x->prefix_text, text));
}

#define OPC(...) ((const uint8_t[]){__VA_ARGS__}), (int)sizeof((const uint8_t[]){__VA_ARGS__})

static const char *t2(XIns *x, const XOp *a, const XOp *b, bool sized) {
    return sfmt("%s %s, %s", x->mn, op_text(a, sized && a->k == XK_MEM), op_text(b, sized && b->k == XK_MEM));
}
static const char *t1(XIns *x, const XOp *a, bool sized) { return sfmt("%s %s", x->mn, op_text(a, sized)); }

// reg (in ModRM.reg) is a byte register that needs REX
static bool rex8_reg(const XOp *r) { return r->k == XK_REG && r->rex8; }

static void emit_rr(XIns *x, int size, int mand, const uint8_t *opc, int nopc, const XOp *reg, const XOp *rm,
                    int64_t imm, int imm_size, const char *text) {
    XGeneric g = {0};
    if (x->lock) g.pfx[g.npfx++] = 0xF0;
    if (x->rep) g.pfx[g.npfx++] = (uint8_t)x->rep;
    if (size == 2) g.pfx[g.npfx++] = 0x66;
    if (mand) g.pfx[g.npfx++] = (uint8_t)mand;
    g.w = size == 8;
    memcpy(g.opc, opc, (size_t)nopc);
    g.nopc = nopc;
    g.opreg = -1;
    g.reg = reg->reg;
    g.rm = -1;
    if (rm->k == XK_MEM) g.m = &rm->m;
    else g.rm = rm->reg;
    g.force_rex = rex8_reg(reg) || rex8_reg(rm);
    g.imm = imm;
    g.imm_size = imm_size;
    x_generic(&g, sfmt("%s%s", x->prefix_text, text));
}

// ---------------------------------------------------------------- the forms

// add or adc sbb and sub xor cmp
static void f_alu(XIns *x, int op) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (is_rm(a) && b->k == XK_REG) { // r/m, r
        int size = same_size(x, a, b);
        emit_rr(x, size, 0, OPC((uint8_t)(op << 3 | (size == 1 ? 0 : 1))), b, a, 0, 0, t2(x, a, b, false));
    } else if (a->k == XK_REG && b->k == XK_MEM) { // r, r/m
        int size = same_size(x, a, b);
        emit_rr(x, size, 0, OPC((uint8_t)(op << 3 | (size == 1 ? 2 : 3))), a, b, 0, 0, t2(x, a, b, false));
    } else if (is_rm(a) && b->k == XK_IMM) {
        int size = rm_size(x, a, 0);
        int64_t v = imm_fit(x, b, size);
        const char *text = sfmt("%s %s, %lld", x->mn, op_text(a, true), (long long)v);
        if (size == 1) {
            if (a->k == XK_REG && a->reg == RAX) emit(x, 1, 0, OPC((uint8_t)(op << 3 | 4)), -1, NULL, -1, v, 1, text);
            else emit(x, 1, 0, OPC(0x80), op, a, -1, v, 1, text);
        } else if (is_imm8(v)) {
            emit(x, size, 0, OPC(0x83), op, a, -1, v, 1, text);
        } else if (a->k == XK_REG && a->reg == RAX) {
            emit(x, size, 0, OPC((uint8_t)(op << 3 | 5)), -1, NULL, -1, v, size == 2 ? 2 : 4, text);
        } else {
            emit(x, size, 0, OPC(0x81), op, a, -1, v, size == 2 ? 2 : 4, text);
        }
    } else {
        bad_operands(x);
    }
}

static void f_test(XIns *x) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k == XK_REG && b->k == XK_MEM) { XOp *t = a; a = b; b = t; } // test r, m = test m, r
    if (is_rm(a) && b->k == XK_REG) {
        int size = same_size(x, a, b);
        emit_rr(x, size, 0, OPC(size == 1 ? 0x84 : 0x85), b, a, 0, 0, t2(x, a, b, false)); // (listed as encoded: r/m first)
    } else if (is_rm(a) && b->k == XK_IMM) {
        int size = rm_size(x, a, 0);
        int64_t v = imm_fit(x, b, size);
        const char *text = sfmt("test %s, %lld", op_text(a, true), (long long)v);
        int isz = size == 1 ? 1 : size == 2 ? 2 : 4;
        if (a->k == XK_REG && a->reg == RAX) emit(x, size, 0, OPC(size == 1 ? 0xA8 : 0xA9), -1, NULL, -1, v, isz, text);
        else emit(x, size, 0, OPC(size == 1 ? 0xF6 : 0xF7), 0, a, -1, v, isz, text);
    } else {
        bad_operands(x);
    }
}

static void f_mov(XIns *x) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (is_rm(a) && b->k == XK_REG) {
        int size = same_size(x, a, b);
        emit_rr(x, size, 0, OPC(size == 1 ? 0x88 : 0x89), b, a, 0, 0, t2(x, a, b, false));
    } else if (a->k == XK_REG && b->k == XK_MEM) {
        int size = same_size(x, a, b);
        emit_rr(x, size, 0, OPC(size == 1 ? 0x8A : 0x8B), a, b, 0, 0, t2(x, a, b, false));
    } else if (a->k == XK_REG && b->k == XK_IMM) {
        int size = a->size;
        int64_t v = b->imm;
        if (size == 8) {
            const char *text = sfmt("mov %s, %lld", n64[a->reg], (long long)v);
            if (v >= 0 && v <= 0xffffffffLL) // NASM: the zero-extending 32-bit move, listed as what it is
                emit(x, 4, 0, OPC(0xB8), -1, NULL, a->reg, v, 4, sfmt("mov %s, %lld", n32[a->reg], (long long)v));
            else if (v >= INT32_MIN && v < 0)
                emit(x, 8, 0, OPC(0xC7), 0, a, -1, v, 4, text);
            else
                emit(x, 8, 0, OPC(0xB8), -1, NULL, a->reg, v, 8, sfmt("mov %s, 0x%llx", n64[a->reg], (unsigned long long)v));
            return;
        }
        v = imm_fit(x, b, size);
        const char *text = sfmt("mov %s, %lld", x_reg_name(a->reg, size), (long long)v);
        XGeneric g = {0};
        if (size == 2) g.pfx[g.npfx++] = 0x66;
        g.opc[0] = size == 1 ? 0xB0 : 0xB8;
        g.nopc = 1;
        g.opreg = a->reg;
        g.reg = -1, g.rm = -1;
        g.force_rex = a->rex8;
        g.imm = v;
        g.imm_size = size;
        x_generic(&g, text);
    } else if (a->k == XK_MEM && b->k == XK_IMM) {
        int size = rm_size(x, a, 0);
        int64_t v = imm_fit(x, b, size);
        emit(x, size, 0, OPC(size == 1 ? 0xC6 : 0xC7), 0, a, -1, v, size == 1 ? 1 : size == 2 ? 2 : 4,
             sfmt("mov %s, %lld", op_text(a, true), (long long)v));
    } else {
        bad_operands(x);
    }
}

// movzx / movsx r, r/m8|16
static void f_movx(XIns *x, bool sign) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || !is_rm(b) || a->size == 1) bad_operands(x);
    int ss = rm_size(x, b, 0);
    if (ss != 1 && ss != 2) asm_error(x->cx, b->col, "the source of `%s` is a byte or a word", x->mn);
    if (ss >= a->size) asm_error(x->cx, b->col, "the source of `%s` must be narrower than the destination", x->mn);
    uint8_t op2 = (uint8_t)((sign ? 0xBE : 0xB6) | (ss == 2 ? 1 : 0));
    emit_rr(x, a->size, 0, OPC(0x0F, op2), a, b, 0, 0,
            sfmt("%s %s, %s", x->mn, op_text(a, false), b->k == XK_MEM ? sfmt("%s %s", size_word(ss), x_mem_text(b->m)) : op_text(b, false)));
}

static void f_movsxd(XIns *x) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || a->size != 8 || !is_rm(b) || rm_size(x, b, 4) != 4) bad_operands(x);
    emit_rr(x, 8, 0, OPC(0x63), a, b, 0, 0,
            sfmt("movsxd %s, %s", n64[a->reg], b->k == XK_MEM ? sfmt("dword %s", x_mem_text(b->m)) : op_text(b, false)));
}

static void f_lea(XIns *x) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || a->size == 1 || b->k != XK_MEM) bad_operands(x);
    emit_rr(x, a->size, 0, OPC(0x8D), a, b, 0, 0, sfmt("lea %s, %s", op_text(a, false), x_mem_text(b->m)));
}

static void f_xchg(XIns *x) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k == XK_REG && b->k == XK_REG) {
        int size = same_size(x, a, b);
        // NASM: the short form with the accumulator (but not xchg eax, eax, which would be nop)
        bool a0 = a->reg == RAX, b0 = b->reg == RAX;
        if (size != 1 && (a0 || b0) && !(a0 && b0 && size == 4)) {
            int other = a0 ? b->reg : a->reg;
            if (a0 && b0) other = RAX;
            emit(x, size, 0, OPC(0x90), -1, NULL, other, 0, 0, t2(x, a, b, false));
            return;
        }
        emit_rr(x, size, 0, OPC(size == 1 ? 0x86 : 0x87), a, b, 0, 0, t2(x, a, b, false)); // NASM: the first in ModRM.reg
    } else if (a->k == XK_MEM && b->k == XK_REG) {
        int size = same_size(x, a, b);
        emit_rr(x, size, 0, OPC(size == 1 ? 0x86 : 0x87), b, a, 0, 0, t2(x, a, b, false));
    } else if (a->k == XK_REG && b->k == XK_MEM) {
        int size = same_size(x, a, b);
        emit_rr(x, size, 0, OPC(size == 1 ? 0x86 : 0x87), a, b, 0, 0, t2(x, a, b, false));
    } else {
        bad_operands(x);
    }
}

static void f_pushpop(XIns *x, bool push) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (a->k == XK_REG && (a->size == 8 || a->size == 2)) {
        emit(x, a->size == 2 ? 2 : 4, 0, OPC(push ? 0x50 : 0x58), -1, NULL, a->reg, 0, 0, t1(x, a, false));
    } else if (push && a->k == XK_IMM) {
        int64_t v = a->imm;
        if (v < INT32_MIN || v > INT32_MAX) asm_error(x->cx, a->col, "immediate out of range (signed 32 bits)");
        if (is_imm8(v)) emit(x, 4, 0, OPC(0x6A), -1, NULL, -1, v, 1, sfmt("push %lld", (long long)v));
        else emit(x, 4, 0, OPC(0x68), -1, NULL, -1, v, 4, sfmt("push %lld", (long long)v));
    } else if (a->k == XK_MEM && rm_size(x, a, 8) == 8) {
        emit(x, 4, 0, OPC(push ? 0xFF : 0x8F), push ? 6 : 0, a, -1, 0, 0, sfmt("%s qword %s", x->mn, x_mem_text(a->m)));
    } else {
        bad_operands(x);
    }
}

// one-operand group 3/4/5 forms: inc dec not neg mul imul div idiv (`ext` = ModRM.reg)
static void f_unary(XIns *x, int ext) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (!is_rm(a)) bad_operands(x);
    int size = rm_size(x, a, 0);
    bool incdec = ext < 2; // inc, dec: FE/FF; the others F6/F7
    uint8_t opc = incdec ? (size == 1 ? 0xFE : 0xFF) : (size == 1 ? 0xF6 : 0xF7);
    emit(x, size, 0, OPC(opc), ext, a, -1, 0, 0, t1(x, a, true));
}

static void f_imul(XIns *x) {
    if (x->nops == 1) {
        f_unary(x, 5);
        return;
    }
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || a->size == 1 || !is_rm(b)) bad_operands(x);
    int size = same_size(x, a, b);
    if (x->nops == 2) {
        emit_rr(x, size, 0, OPC(0x0F, 0xAF), a, b, 0, 0, t2(x, a, b, false));
        return;
    }
    want_nops(x, 3);
    XOp *c = &x->op[2];
    if (c->k != XK_IMM) bad_operands(x);
    int64_t v = imm_fit(x, c, size);
    const char *text = sfmt("imul %s, %s, %lld", op_text(a, false), op_text(b, false), (long long)v);
    if (is_imm8(v)) emit_rr(x, size, 0, OPC(0x6B), a, b, v, 1, text);
    else emit_rr(x, size, 0, OPC(0x69), a, b, v, size == 2 ? 2 : 4, text);
}

// rol ror rcl rcr shl/sal shr sar (`ext`) by 1, an immediate or cl
static void f_shift(XIns *x, int ext) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (!is_rm(a)) bad_operands(x);
    int size = rm_size(x, a, 0);
    const char *mn = strcmp(x->mn, "sal") == 0 ? "shl" : x->mn; // NASM encodes sal as shl
    if (b->k == XK_REG && b->reg == RCX && b->size == 1) {
        emit(x, size, 0, OPC(size == 1 ? 0xD2 : 0xD3), ext, a, -1, 0, 0, sfmt("%s %s, cl", mn, op_text(a, true)));
    } else if (b->k == XK_IMM) {
        if (b->imm < 0 || b->imm > 255) asm_error(x->cx, b->col, "shift count out of range (0..255)");
        const char *text = sfmt("%s %s, %lld", mn, op_text(a, true), (long long)b->imm);
        if (b->imm == 1) emit(x, size, 0, OPC(size == 1 ? 0xD0 : 0xD1), ext, a, -1, 0, 0, text);
        else emit(x, size, 0, OPC(size == 1 ? 0xC0 : 0xC1), ext, a, -1, b->imm, 1, text);
    } else {
        asm_error(x->cx, b->col, "the shift count is an immediate or `cl`");
    }
}

// shld / shrd r/m, r, imm8|cl
static void f_shd(XIns *x, uint8_t opc) {
    want_nops(x, 3);
    XOp *a = &x->op[0], *b = &x->op[1], *c = &x->op[2];
    if (!is_rm(a) || b->k != XK_REG || b->size == 1) bad_operands(x);
    int size = same_size(x, a, b);
    if (c->k == XK_REG && c->reg == RCX && c->size == 1) {
        emit_rr(x, size, 0, OPC(0x0F, (uint8_t)(opc + 1)), b, a, 0, 0, sfmt("%s %s, %s, cl", x->mn, op_text(a, false), op_text(b, false)));
    } else if (c->k == XK_IMM && c->imm >= 0 && c->imm <= 255) {
        emit_rr(x, size, 0, OPC(0x0F, opc), b, a, c->imm, 1,
                sfmt("%s %s, %s, %lld", x->mn, op_text(a, false), op_text(b, false), (long long)c->imm));
    } else {
        bad_operands(x);
    }
}

// popcnt lzcnt tzcnt bsf bsr: r16/32/64, r/m (mand: 0 or 0xF3)
static void f_bitscan(XIns *x, int mand, uint8_t opc) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || a->size == 1 || !is_rm(b)) bad_operands(x);
    int size = same_size(x, a, b);
    emit_rr(x, size, mand, OPC(0x0F, opc), a, b, 0, 0, t2(x, a, b, false));
}

// bt bts btr btc: r/m, r or r/m, imm8
static void f_bt(XIns *x, int ext) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (!is_rm(a)) bad_operands(x);
    if (b->k == XK_REG) {
        int size = same_size(x, a, b);
        if (size == 1) bad_operands(x);
        static const uint8_t rr[] = {[4] = 0xA3, [5] = 0xAB, [6] = 0xB3, [7] = 0xBB};
        emit_rr(x, size, 0, OPC(0x0F, rr[ext]), b, a, 0, 0, t2(x, a, b, false));
    } else if (b->k == XK_IMM) {
        int size = rm_size(x, a, 0);
        if (size == 1) bad_operands(x);
        if (b->imm < 0 || b->imm > 255) asm_error(x->cx, b->col, "bit number out of range (0..255)");
        emit(x, size, 0, OPC(0x0F, 0xBA), ext, a, -1, b->imm, 1, sfmt("%s %s, %lld", x->mn, op_text(a, true), (long long)b->imm));
    } else {
        bad_operands(x);
    }
}

// xadd / cmpxchg r/m, r
static void f_rm_r(XIns *x, uint8_t opc8) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (!is_rm(a) || b->k != XK_REG) bad_operands(x);
    int size = same_size(x, a, b);
    emit_rr(x, size, 0, OPC(0x0F, (uint8_t)(opc8 + (size == 1 ? 0 : 1))), b, a, 0, 0, t2(x, a, b, false));
}

static void f_cmpxchgnb(XIns *x, int size) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (a->k != XK_MEM || (a->msize && a->msize != size)) bad_operands(x);
    emit(x, size == 16 ? 8 : 4, 0, OPC(0x0F, 0xC7), 1, a, -1, 0, 0, sfmt("%s %s", x->mn, x_mem_text(a->m)));
}

static void f_cmov(XIns *x, int cc) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || a->size == 1 || !is_rm(b)) bad_operands(x);
    int size = same_size(x, a, b);
    static const char *cn[] = {"o", "no", "b", "ae", "e", "ne", "be", "a", "s", "ns", "p", "np", "l", "ge", "le", "g"};
    emit_rr(x, size, 0, OPC(0x0F, (uint8_t)(0x40 | cc)), a, b, 0, 0,
            sfmt("cmov%s %s, %s", cn[cc], op_text(a, false), op_text(b, false)));
}

static void f_set(XIns *x, int cc) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (!is_rm(a) || rm_size(x, a, 1) != 1) bad_operands(x);
    static const char *cn[] = {"o", "no", "b", "ae", "e", "ne", "be", "a", "s", "ns", "p", "np", "l", "ge", "le", "g"};
    emit(x, 1, 0, OPC(0x0F, (uint8_t)(0x90 | cc)), 0, a, -1, 0, 0,
         sfmt("set%s %s", cn[cc], a->k == XK_MEM ? sfmt("byte %s", x_mem_text(a->m)) : op_text(a, false)));
}

static void f_bswap(XIns *x) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (a->k != XK_REG || a->size < 4) bad_operands(x);
    emit(x, a->size, 0, OPC(0x0F, 0xC8), -1, NULL, a->reg, 0, 0, t1(x, a, false));
}

// instructions without operands: a fixed byte sequence (`w`: REX.W, as for cqo)
static void f_fixed(XIns *x, const uint8_t *bytes, int n, bool w) {
    want_nops(x, 0);
    XGeneric g = {0};
    if (x->lock) g.pfx[g.npfx++] = 0xF0;
    if (x->rep) g.pfx[g.npfx++] = (uint8_t)x->rep;
    int i = 0;
    while (i < n - 1 && (bytes[i] == 0x66 || bytes[i] == 0xF3 || bytes[i] == 0xF2)) g.pfx[g.npfx++] = bytes[i++];
    g.w = w;
    memcpy(g.opc, bytes + i, (size_t)(n - i));
    g.nopc = n - i;
    g.opreg = -1, g.reg = -1, g.rm = -1;
    x_generic(&g, sfmt("%s%s", x->prefix_text, x->mn));
}

static void f_nop(XIns *x) {
    if (x->nops == 0) {
        f_fixed(x, OPC(0x90), false);
        return;
    }
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (!is_rm(a)) bad_operands(x);
    int size = rm_size(x, a, 0);
    if (size != 2 && size != 4) bad_operands(x);
    emit(x, size, 0, OPC(0x0F, 0x1F), 0, a, -1, 0, 0, t1(x, a, true));
}

static void f_int(XIns *x) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (a->k != XK_IMM || a->imm < 0 || a->imm > 255) asm_error(x->cx, a->col, "`int` takes a number 0..255");
    if (a->imm == 3) emit(x, 4, 0, OPC(0xCD), -1, NULL, -1, 3, 1, "int 3");
    else emit(x, 4, 0, OPC(0xCD), -1, NULL, -1, a->imm, 1, sfmt("int %lld", (long long)a->imm));
}

static void f_rdrand(XIns *x, int ext) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (a->k != XK_REG || a->size == 1) bad_operands(x);
    emit(x, a->size, 0, OPC(0x0F, 0xC7), ext, a, -1, 0, 0, t1(x, a, false));
}

// clflush / prefetch*: a byte of memory
static void f_mem8(XIns *x, uint8_t o1, uint8_t o2, int ext) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (a->k != XK_MEM || (a->msize && a->msize != 1)) bad_operands(x);
    if (o2) emit(x, 4, 0, OPC(o1, o2), ext, a, -1, 0, 0, sfmt("%s byte %s", x->mn, x_mem_text(a->m)));
    else emit(x, 4, 0, OPC(o1), ext, a, -1, 0, 0, sfmt("%s byte %s", x->mn, x_mem_text(a->m)));
}

// ---- SSE

// xmm, xmm/m (`mand` 0, 0x66, 0xF3, 0xF2)
static void f_sse(XIns *x, int mand, uint8_t opc, int msize) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_XMM || (b->k != XK_XMM && b->k != XK_MEM)) bad_operands(x);
    if (b->k == XK_MEM && b->msize && b->msize != msize) asm_error(x->cx, b->col, "the memory operand of `%s` is %d bytes", x->mn, msize);
    emit_rr(x, mand == 0x66 ? 2 : 4, mand == 0x66 ? 0 : mand, OPC(0x0F, opc), a, b, 0, 0, t2(x, a, b, false));
}

// moves with a load form (xmm, xmm/m) and a store form (m, xmm)
static void f_sse_mov(XIns *x, int mand, uint8_t ld, uint8_t st, int msize) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k == XK_MEM && b->k == XK_XMM) {
        if (a->msize && a->msize != msize) asm_error(x->cx, a->col, "the memory operand of `%s` is %d bytes", x->mn, msize);
        emit_rr(x, mand == 0x66 ? 2 : 4, mand == 0x66 ? 0 : mand, OPC(0x0F, st), b, a, 0, 0, t2(x, a, b, false));
    } else {
        f_sse(x, mand, ld, msize);
    }
}

static void f_movd(XIns *x, bool q) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    int gsize = q ? 8 : 4;
    if (q && a->k == XK_XMM && (b->k == XK_XMM || (b->k == XK_MEM && (!b->msize || b->msize == 8)))) {
        emit_rr(x, 4, 0xF3, OPC(0x0F, 0x7E), a, b, 0, 0, t2(x, a, b, false)); // movq xmm, xmm/m64
    } else if (q && a->k == XK_MEM && b->k == XK_XMM && (!a->msize || a->msize == 8)) {
        emit_rr(x, 2, 0, OPC(0x0F, 0xD6), b, a, 0, 0, t2(x, a, b, false)); // movq m64, xmm
    } else if (a->k == XK_XMM && is_rm(b) && rm_size(x, b, gsize) == gsize) {
        XGeneric g = {0};
        g.pfx[g.npfx++] = 0x66;
        g.w = q;
        g.opc[0] = 0x0F, g.opc[1] = 0x6E, g.nopc = 2;
        g.opreg = -1, g.reg = a->reg, g.rm = -1;
        if (b->k == XK_MEM) g.m = &b->m;
        else g.rm = b->reg;
        x_generic(&g, t2(x, a, b, false));
    } else if (is_rm(a) && b->k == XK_XMM && rm_size(x, a, gsize) == gsize) {
        XGeneric g = {0};
        g.pfx[g.npfx++] = 0x66;
        g.w = q;
        g.opc[0] = 0x0F, g.opc[1] = 0x7E, g.nopc = 2;
        g.opreg = -1, g.reg = b->reg, g.rm = -1;
        if (a->k == XK_MEM) g.m = &a->m;
        else g.rm = a->reg;
        x_generic(&g, t2(x, a, b, false));
    } else {
        bad_operands(x);
    }
}

// cvtsi2ss / cvtsi2sd xmm, r/m32|64
static void f_cvtsi2(XIns *x, int mand) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_XMM || !is_rm(b)) bad_operands(x);
    int size = rm_size(x, b, 0);
    if (size != 4 && size != 8) bad_operands(x);
    XGeneric g = {0};
    g.pfx[g.npfx++] = (uint8_t)mand;
    g.w = size == 8;
    g.opc[0] = 0x0F, g.opc[1] = 0x2A, g.nopc = 2;
    g.opreg = -1, g.reg = a->reg, g.rm = -1;
    if (b->k == XK_MEM) g.m = &b->m;
    else g.rm = b->reg;
    x_generic(&g, sfmt("%s %s, %s", x->mn, op_text(a, false), op_text(b, true)));
}

// cvt(t)ss2si / cvt(t)sd2si r32|64, xmm/m
static void f_cvt2si(XIns *x, int mand, uint8_t opc) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || (a->size != 4 && a->size != 8) || (b->k != XK_XMM && b->k != XK_MEM)) bad_operands(x);
    XGeneric g = {0};
    g.pfx[g.npfx++] = (uint8_t)mand;
    g.w = a->size == 8;
    g.opc[0] = 0x0F, g.opc[1] = opc, g.nopc = 2;
    g.opreg = -1, g.reg = a->reg, g.rm = -1;
    if (b->k == XK_MEM) g.m = &b->m;
    else g.rm = b->reg;
    x_generic(&g, t2(x, a, b, false));
}

static void f_pmovmskb(XIns *x) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || a->size != 4 || b->k != XK_XMM) bad_operands(x);
    XGeneric g = {0};
    g.pfx[g.npfx++] = 0x66;
    g.opc[0] = 0x0F, g.opc[1] = 0xD7, g.nopc = 2;
    g.opreg = -1, g.reg = a->reg, g.rm = b->reg;
    x_generic(&g, t2(x, a, b, false));
}

static void f_crc32(XIns *x) {
    want_nops(x, 2);
    XOp *a = &x->op[0], *b = &x->op[1];
    if (a->k != XK_REG || (a->size != 4 && a->size != 8) || !is_rm(b)) bad_operands(x);
    int ss = rm_size(x, b, 0);
    if (a->size == 4 && ss == 8) bad_operands(x);
    if (a->size == 8 && ss != 1 && ss != 8) bad_operands(x);
    XGeneric g = {0};
    if (ss == 2) g.pfx[g.npfx++] = 0x66;
    g.pfx[g.npfx++] = 0xF2;
    g.w = ss == 8; // NASM leaves REX.W out of `crc32 r64, r/m8` (same result)
    g.opc[0] = 0x0F, g.opc[1] = 0x38, g.opc[2] = ss == 1 ? 0xF0 : 0xF1, g.nopc = 3;
    g.opreg = -1, g.reg = a->reg, g.rm = -1;
    if (b->k == XK_MEM) g.m = &b->m;
    else g.rm = b->reg;
    g.force_rex = b->k == XK_REG && b->rex8;
    // (listed as encoded: the destination of a byte crc32 without REX.W is the 32-bit register)
    x_generic(&g, sfmt("crc32 %s, %s", ss == 1 ? n32[a->reg] : op_text(a, false), op_text(b, true)));
}

// ---- jumps to the block's labels

static void f_jump(XIns *x, int cc) {
    want_nops(x, 1);
    XOp *a = &x->op[0];
    if (a->k != XK_LABEL) {
        if (a->k == XK_REG || a->k == XK_MEM) asm_error(x->cx, a->col, "indirect jumps would leave the asm block; only jumps to its labels are allowed");
        asm_error(x->cx, a->col, "expected a label of this asm block");
    }
    if (!x->cx->emit) return;
    int target = x->cx->labels[a->label].target;
    if (cc < 0) x_jmp(target);
    else x_jcc(cc, target);
}

// ---------------------------------------------------------------- the mnemonic table

typedef struct {
    const char *name;
    int kind, a, b, c, d;
} XDef;

enum {
    M_ALU, M_TEST, M_MOV, M_MOVX, M_MOVSXD, M_LEA, M_XCHG, M_PUSH, M_POP, M_UNARY, M_IMUL, M_SHIFT, M_SHD,
    M_BITSCAN, M_BT, M_RMR, M_CMPXCHGNB, M_BSWAP, M_FIXED, M_NOP, M_INT, M_RDRAND, M_MEM8, M_SSE, M_SSEMOV,
    M_MOVD, M_CVTSI2, M_CVT2SI, M_PMOVMSKB, M_CRC32, M_STRING, M_FORBID,
};

static const XDef defs[] = {
    {"add", M_ALU, 0}, {"or", M_ALU, 1}, {"adc", M_ALU, 2}, {"sbb", M_ALU, 3},
    {"and", M_ALU, 4}, {"sub", M_ALU, 5}, {"xor", M_ALU, 6}, {"cmp", M_ALU, 7},
    {"test", M_TEST}, {"mov", M_MOV}, {"movzx", M_MOVX, 0}, {"movsx", M_MOVX, 1}, {"movsxd", M_MOVSXD},
    {"lea", M_LEA}, {"xchg", M_XCHG}, {"push", M_PUSH}, {"pop", M_POP},
    {"inc", M_UNARY, 0}, {"dec", M_UNARY, 1}, {"not", M_UNARY, 2}, {"neg", M_UNARY, 3},
    {"mul", M_UNARY, 4}, {"div", M_UNARY, 6}, {"idiv", M_UNARY, 7}, {"imul", M_IMUL},
    {"rol", M_SHIFT, 0}, {"ror", M_SHIFT, 1}, {"rcl", M_SHIFT, 2}, {"rcr", M_SHIFT, 3},
    {"shl", M_SHIFT, 4}, {"sal", M_SHIFT, 4}, {"shr", M_SHIFT, 5}, {"sar", M_SHIFT, 7},
    {"shld", M_SHD, 0xA4}, {"shrd", M_SHD, 0xAC},
    {"popcnt", M_BITSCAN, 0xF3, 0xB8}, {"lzcnt", M_BITSCAN, 0xF3, 0xBD}, {"tzcnt", M_BITSCAN, 0xF3, 0xBC},
    {"bsf", M_BITSCAN, 0, 0xBC}, {"bsr", M_BITSCAN, 0, 0xBD},
    {"bt", M_BT, 4}, {"bts", M_BT, 5}, {"btr", M_BT, 6}, {"btc", M_BT, 7},
    {"xadd", M_RMR, 0xC0}, {"cmpxchg", M_RMR, 0xB0},
    {"cmpxchg8b", M_CMPXCHGNB, 8}, {"cmpxchg16b", M_CMPXCHGNB, 16},
    {"bswap", M_BSWAP},
    {"nop", M_NOP}, {"int", M_INT}, {"rdrand", M_RDRAND, 6}, {"rdseed", M_RDRAND, 7},
    {"clflush", M_MEM8, 0xAE, 7}, {"prefetchnta", M_MEM8, 0x18, 0}, {"prefetcht0", M_MEM8, 0x18, 1},
    {"prefetcht1", M_MEM8, 0x18, 2}, {"prefetcht2", M_MEM8, 0x18, 3},
    // SSE / SSE2
    {"addss", M_SSE, 0xF3, 0x58, 4}, {"addsd", M_SSE, 0xF2, 0x58, 8}, {"subss", M_SSE, 0xF3, 0x5C, 4},
    {"subsd", M_SSE, 0xF2, 0x5C, 8}, {"mulss", M_SSE, 0xF3, 0x59, 4}, {"mulsd", M_SSE, 0xF2, 0x59, 8},
    {"divss", M_SSE, 0xF3, 0x5E, 4}, {"divsd", M_SSE, 0xF2, 0x5E, 8}, {"sqrtss", M_SSE, 0xF3, 0x51, 4},
    {"sqrtsd", M_SSE, 0xF2, 0x51, 8}, {"minss", M_SSE, 0xF3, 0x5D, 4}, {"minsd", M_SSE, 0xF2, 0x5D, 8},
    {"maxss", M_SSE, 0xF3, 0x5F, 4}, {"maxsd", M_SSE, 0xF2, 0x5F, 8},
    {"ucomiss", M_SSE, 0, 0x2E, 4}, {"ucomisd", M_SSE, 0x66, 0x2E, 8}, {"comiss", M_SSE, 0, 0x2F, 4},
    {"comisd", M_SSE, 0x66, 0x2F, 8}, {"cvtss2sd", M_SSE, 0xF3, 0x5A, 4}, {"cvtsd2ss", M_SSE, 0xF2, 0x5A, 8},
    {"xorps", M_SSE, 0, 0x57, 16}, {"xorpd", M_SSE, 0x66, 0x57, 16}, {"andps", M_SSE, 0, 0x54, 16},
    {"andpd", M_SSE, 0x66, 0x54, 16}, {"andnps", M_SSE, 0, 0x55, 16}, {"orps", M_SSE, 0, 0x56, 16},
    {"orpd", M_SSE, 0x66, 0x56, 16}, {"pxor", M_SSE, 0x66, 0xEF, 16}, {"pand", M_SSE, 0x66, 0xDB, 16},
    {"pandn", M_SSE, 0x66, 0xDF, 16}, {"por", M_SSE, 0x66, 0xEB, 16},
    {"paddb", M_SSE, 0x66, 0xFC, 16}, {"paddw", M_SSE, 0x66, 0xFD, 16}, {"paddd", M_SSE, 0x66, 0xFE, 16},
    {"paddq", M_SSE, 0x66, 0xD4, 16}, {"psubb", M_SSE, 0x66, 0xF8, 16}, {"psubw", M_SSE, 0x66, 0xF9, 16},
    {"psubd", M_SSE, 0x66, 0xFA, 16}, {"psubq", M_SSE, 0x66, 0xFB, 16},
    {"pcmpeqb", M_SSE, 0x66, 0x74, 16}, {"pcmpeqw", M_SSE, 0x66, 0x75, 16}, {"pcmpeqd", M_SSE, 0x66, 0x76, 16},
    {"movss", M_SSEMOV, 0xF3, 0x10, 0x11, 4}, {"movaps", M_SSEMOV, 0, 0x28, 0x29, 16},
    {"movups", M_SSEMOV, 0, 0x10, 0x11, 16}, {"movdqa", M_SSEMOV, 0x66, 0x6F, 0x7F, 16},
    {"movdqu", M_SSEMOV, 0xF3, 0x6F, 0x7F, 16}, {"movapd", M_SSEMOV, 0x66, 0x28, 0x29, 16},
    {"movupd", M_SSEMOV, 0x66, 0x10, 0x11, 16},
    {"movd", M_MOVD, 0}, {"movq", M_MOVD, 1},
    {"cvtsi2ss", M_CVTSI2, 0xF3}, {"cvtsi2sd", M_CVTSI2, 0xF2},
    {"cvttss2si", M_CVT2SI, 0xF3, 0x2C}, {"cvttsd2si", M_CVT2SI, 0xF2, 0x2C},
    {"cvtss2si", M_CVT2SI, 0xF3, 0x2D}, {"cvtsd2si", M_CVT2SI, 0xF2, 0x2D},
    {"pmovmskb", M_PMOVMSKB}, {"crc32", M_CRC32},
    // string instructions (size, opcode)
    {"movsb", M_STRING, 1, 0xA4}, {"movsw", M_STRING, 2, 0xA5}, {"movsd", M_STRING, 4, 0xA5}, {"movsq", M_STRING, 8, 0xA5},
    {"stosb", M_STRING, 1, 0xAA}, {"stosw", M_STRING, 2, 0xAB}, {"stosd", M_STRING, 4, 0xAB}, {"stosq", M_STRING, 8, 0xAB},
    {"lodsb", M_STRING, 1, 0xAC}, {"lodsw", M_STRING, 2, 0xAD}, {"lodsd", M_STRING, 4, 0xAD}, {"lodsq", M_STRING, 8, 0xAD},
    {"scasb", M_STRING, 1, 0xAE}, {"scasw", M_STRING, 2, 0xAF}, {"scasd", M_STRING, 4, 0xAF}, {"scasq", M_STRING, 8, 0xAF},
    {"cmpsb", M_STRING, 1, 0xA6}, {"cmpsw", M_STRING, 2, 0xA7}, {"cmpsd", M_STRING, 4, 0xA7}, {"cmpsq", M_STRING, 8, 0xA7},
    // leaving the block, or changing the stack in ways the compiler cannot follow
    {"call", M_FORBID}, {"ret", M_FORBID}, {"retn", M_FORBID}, {"iret", M_FORBID}, {"iretq", M_FORBID},
    {"leave", M_FORBID}, {"enter", M_FORBID}, {"sysret", M_FORBID}, {"loop", M_FORBID}, {"jrcxz", M_FORBID},
};

typedef struct {
    const char *name;
    uint8_t bytes[4];
    int n;
    bool w;
} XFixed;

static const XFixed fixed[] = {
    {"syscall", {0x0F, 0x05}, 2, false}, {"rdtsc", {0x0F, 0x31}, 2, false}, {"rdtscp", {0x0F, 0x01, 0xF9}, 3, false},
    {"rdpmc", {0x0F, 0x33}, 2, false},   {"cpuid", {0x0F, 0xA2}, 2, false}, {"pause", {0xF3, 0x90}, 2, false},
    {"mfence", {0x0F, 0xAE, 0xF0}, 3, false}, {"lfence", {0x0F, 0xAE, 0xE8}, 3, false},
    {"sfence", {0x0F, 0xAE, 0xF8}, 3, false}, {"int3", {0xCC}, 1, false}, {"ud2", {0x0F, 0x0B}, 2, false},
    {"hlt", {0xF4}, 1, false}, {"cld", {0xFC}, 1, false}, {"std", {0xFD}, 1, false},
    {"cbw", {0x66, 0x98}, 2, false}, {"cwde", {0x98}, 1, false}, {"cdqe", {0x98}, 1, true},
    {"cwd", {0x66, 0x99}, 2, false}, {"cdq", {0x99}, 1, false}, {"cqo", {0x99}, 1, true},
    {"clc", {0xF8}, 1, false}, {"stc", {0xF9}, 1, false}, {"cmc", {0xF5}, 1, false},
};

static const char *cc_names[] = {"o", "no", "b", "c", "nae", "ae", "nb", "nc", "e", "z", "ne", "nz", "be", "na",
                                 "a", "nbe", "s", "ns", "p", "pe", "np", "po", "l", "nge", "ge", "nl", "le", "ng",
                                 "g", "nle"};
static const int cc_vals[] = {XO, XNO, XB, XB, XB, XAE, XAE, XAE, XE, XE, XNE, XNE, XBE, XBE, XA, XA, XS, XNS,
                              XP, XP, XNP, XNP, XL, XL, XGE, XGE, XLE, XLE, XG, XG};

static int cc_of(const char *s) {
    for (size_t i = 0; i < sizeof cc_names / sizeof *cc_names; i++)
        if (strcmp(s, cc_names[i]) == 0) return cc_vals[i];
    return -1;
}

static bool lockable(const char *mn) {
    static const char *ok[] = {"add", "or", "adc", "sbb", "and", "sub", "xor", "inc", "dec", "neg", "not",
                               "xadd", "cmpxchg", "cmpxchg8b", "cmpxchg16b", "bts", "btr", "btc", "xchg"};
    for (size_t i = 0; i < sizeof ok / sizeof *ok; i++)
        if (strcmp(mn, ok[i]) == 0) return true;
    return false;
}

static void x64_line(AsmCtx *cx) {
    XIns x = {.cx = cx, .prefix_text = ""};
    AsmTok *t = asm_next(cx);
    char pt[32] = "";
    // prefixes
    for (;;) {
        if (t->kind != AT_IDENT) asm_error(cx, t->col, "expected an instruction%s", asm_found(t));
        if (strcmp(t->text, "lock") == 0) {
            if (x.lock) asm_error(cx, t->col, "`lock` is given twice");
            x.lock = true;
            strcat(pt, "lock ");
        } else if (strcmp(t->text, "rep") == 0 || strcmp(t->text, "repe") == 0 || strcmp(t->text, "repz") == 0 ||
                   strcmp(t->text, "repne") == 0 || strcmp(t->text, "repnz") == 0) {
            if (x.rep) asm_error(cx, t->col, "a `rep` prefix is given twice");
            x.rep = t->text[3] == 'n' ? 0xF2 : 0xF3;
            strcat(pt, t->text[3] == 'n' ? "repne " : t->text[3] ? "repe " : "rep ");
        } else {
            break;
        }
        t = asm_next(cx);
    }
    x.prefix_text = xstrndup(pt, strlen(pt));
    x.mn = t->text;
    x.mn_col = t->col;
    // operands
    if (asm_peek(cx)->kind != AT_END) {
        for (;;) {
            if (x.nops == MAXOPS) asm_error(cx, asm_peek(cx)->col, "too many operands");
            x.op[x.nops++] = parse_operand(cx);
            if (!asm_punct(cx, ',')) break;
        }
        AsmTok *e = asm_peek(cx);
        if (e->kind != AT_END) asm_error(cx, e->col, "unexpected text after the operands%s", asm_found(e));
    }
    const char *mn = x.mn;
    if (x.lock) {
        if (!lockable(mn)) asm_error(cx, x.mn_col, "`lock` cannot be used with `%s`", mn);
        if (x.nops < 1 || x.op[0].k != XK_MEM) asm_error(cx, x.mn_col, "`lock` needs a memory destination");
    }
    // string instructions take rep prefixes; nothing else does
    for (size_t i = 0; i < sizeof defs / sizeof *defs; i++)
        if (defs[i].kind == M_STRING && strcmp(defs[i].name, mn) == 0 && !(strcmp(mn, "movsd") == 0 && x.nops)) {
            want_nops(&x, 0);
            bool cmp = mn[0] == 's' && mn[1] == 'c' ? true : mn[0] == 'c';
            if (x.rep == 0xF2 && !cmp) asm_error(cx, x.mn_col, "`repne` goes with `scas` and `cmps`");
            int size = defs[i].a;
            XGeneric g = {0};
            if (size == 2) g.pfx[g.npfx++] = 0x66; // (NASM puts the operand-size prefix first)
            if (x.rep) g.pfx[g.npfx++] = (uint8_t)x.rep;
            g.w = size == 8;
            g.opc[0] = (uint8_t)defs[i].b, g.nopc = 1;
            g.opreg = -1, g.reg = -1, g.rm = -1;
            // the listing spells the prefix as disassemblers do: `repe` for scas/cmps
            const char *pfx = x.rep == 0xF2 ? "repne " : x.rep ? (cmp ? "repe " : "rep ") : "";
            x_generic(&g, sfmt("%s%s", pfx, mn));
            return;
        }
    if (x.rep) asm_error(cx, x.mn_col, "a `rep` prefix only goes with string instructions");
    if (strcmp(mn, "movsd") == 0) { // (without operands it is the string instruction, above)
        f_sse_mov(&x, 0xF2, 0x10, 0x11, 8);
        return;
    }
    for (size_t i = 0; i < sizeof fixed / sizeof *fixed; i++)
        if (strcmp(fixed[i].name, mn) == 0) {
            f_fixed(&x, fixed[i].bytes, fixed[i].n, fixed[i].w);
            return;
        }
    if (mn[0] == 'j') {
        if (strcmp(mn, "jmp") == 0) {
            f_jump(&x, -1);
            return;
        }
        int cc = cc_of(mn + 1);
        if (cc >= 0) {
            f_jump(&x, cc);
            return;
        }
    }
    if (strncmp(mn, "cmov", 4) == 0 && cc_of(mn + 4) >= 0) {
        f_cmov(&x, cc_of(mn + 4));
        return;
    }
    if (strncmp(mn, "set", 3) == 0 && cc_of(mn + 3) >= 0) {
        f_set(&x, cc_of(mn + 3));
        return;
    }
    for (size_t i = 0; i < sizeof defs / sizeof *defs; i++) {
        const XDef *d = &defs[i];
        if (strcmp(d->name, mn) != 0) continue;
        switch (d->kind) {
        case M_ALU: f_alu(&x, d->a); return;
        case M_TEST: f_test(&x); return;
        case M_MOV: f_mov(&x); return;
        case M_MOVX: f_movx(&x, d->a); return;
        case M_MOVSXD: f_movsxd(&x); return;
        case M_LEA: f_lea(&x); return;
        case M_XCHG: f_xchg(&x); return;
        case M_PUSH: f_pushpop(&x, true); return;
        case M_POP: f_pushpop(&x, false); return;
        case M_UNARY: f_unary(&x, d->a); return;
        case M_IMUL: f_imul(&x); return;
        case M_SHIFT: f_shift(&x, d->a); return;
        case M_SHD: f_shd(&x, (uint8_t)d->a); return;
        case M_BITSCAN: f_bitscan(&x, d->a, (uint8_t)d->b); return;
        case M_BT: f_bt(&x, d->a); return;
        case M_RMR: f_rm_r(&x, (uint8_t)d->a); return;
        case M_CMPXCHGNB: f_cmpxchgnb(&x, d->a); return;
        case M_BSWAP: f_bswap(&x); return;
        case M_NOP: f_nop(&x); return;
        case M_INT: f_int(&x); return;
        case M_RDRAND: f_rdrand(&x, d->a); return;
        case M_MEM8: f_mem8(&x, 0x0F, (uint8_t)d->a, d->b); return;
        case M_SSE: f_sse(&x, d->a, (uint8_t)d->b, d->c); return;
        case M_SSEMOV: f_sse_mov(&x, d->a, (uint8_t)d->b, (uint8_t)d->c, d->d); return;
        case M_MOVD: f_movd(&x, d->a); return;
        case M_CVTSI2: f_cvtsi2(&x, d->a); return;
        case M_CVT2SI: f_cvt2si(&x, d->a, (uint8_t)d->b); return;
        case M_PMOVMSKB: f_pmovmskb(&x); return;
        case M_CRC32: f_crc32(&x); return;
        case M_FORBID:
            if (strcmp(mn, "loop") == 0 || strcmp(mn, "jrcxz") == 0)
                asm_error(cx, x.mn_col, "`%s` is not supported (use `dec rcx` / `test rcx, rcx` and a `jcc`)", mn);
            asm_error(cx, x.mn_col, "`%s` would leave the asm block or change the stack frame; it is not allowed in inline assembly", mn);
        }
    }
    asm_error(cx, x.mn_col, "unknown or unsupported instruction `%s`", t->orig);
}

// ---------------------------------------------------------------- registers for gen.c

static bool x64_reg_name(const char *name, int *cls, int *reg) {
    int size;
    char low[16];
    size_t n = strlen(name);
    if (n >= sizeof low) return false;
    for (size_t i = 0; i <= n; i++) low[i] = (char)(name[i] >= 'A' && name[i] <= 'Z' ? name[i] + 32 : name[i]);
    if (!xreg(low, reg, &size)) return false;
    *cls = size == 16 ? CLS_FP : CLS_GP;
    return true;
}

static const char *x64_reserved(int cls, int reg) {
    if (cls == CLS_GP && reg == RSP) return "`rsp` is the stack pointer";
    return NULL;
}

static const char *x64_reg_str(int cls, int reg) { return cls == CLS_FP ? x_reg_name(reg, 16) : n64[reg]; }

static int x64_standin(int cls, uint64_t used) {
    static const int gp[] = {RAX, RCX, RDX, RBX, RSI, RDI, R8, R9, R12, R13, R14, R15, RBP, R10, R11};
    if (cls == CLS_FP) {
        for (int r = 0; r < 16; r++)
            if (!(used >> (32 + r) & 1)) return r;
        return -1;
    }
    for (size_t i = 0; i < sizeof gp / sizeof *gp; i++)
        if (!(used >> gp[i] & 1)) return gp[i];
    return -1;
}

const AsmArchOps asm_x64_ops = {";", x64_line, x64_reg_name, x64_reserved, x64_reg_str, x64_standin};
