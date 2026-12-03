// Magnesium compiler - the AArch64 inline assembler: one line of GNU-syntax text into machine
// code through the encoder (a64.c).
//
// Most instructions go through the same a_* functions the code generator uses (so they share its
// encodings and listing lines); the few the code generator never needs (exclusive and atomic
// memory operations, barriers, system registers, CRC32, hints) are encoded here and emitted with
// a_raw. Aliases are chosen as clang chooses them (`mov x0, #imm` is the movz, movn or orr form
// clang would pick), so the listing line, and the text as written, both assemble with clang to
// exactly these bytes (tests/check_asm_forms.sh checks every form).
#include "asm.h"
#include "a64.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma GCC diagnostic ignored "-Wmissing-field-initializers" // tables leave unused fields out

typedef enum { K_NONE, K_GP, K_FP, K_VEC, K_ELEM, K_IMM, K_FIMM, K_MEM, K_SHIFT, K_EXT, K_NAME, K_LABEL } AKind;

typedef struct {
    AKind k;
    int col;
    int reg, sz;   // K_GP: 0..30, A_ZR or A_SP, sz 4 / 8; K_FP: reg, sz 1, 2, 4, 8, 16; K_ELEM: reg, element size
    int arr, idx;  // K_VEC: arrangement; K_ELEM: index
    int64_t imm;   // K_IMM
    double f;      // K_FIMM
    // K_MEM: [base], [base, #off], [base, #off]!, [base, index{, ext #amount}]
    int base, mode; // A_OFF / A_PRE (written `!`); a post-index offset is the next operand
    int64_t off;
    int index, isz, ext, amount;
    bool has_amount, has_index;
    int kind;      // K_SHIFT (A_LSL..A_ROR), K_EXT (A_UXTB..A_SXTX); amount/has_amount as above
    char name[48]; // K_NAME (lower case)
    int label;     // K_LABEL
} AOp;

#define MAXOPS 6

typedef struct {
    AsmCtx *cx;
    const char *mn;
    int mn_col;
    AOp op[MAXOPS];
    int n;
} AIns;

static const char *arr_names[] = {"8b", "16b", "4h", "8h", "2s", "4s", "1d", "2d"};

// ---------------------------------------------------------------- registers

static int num_suffix(const char *s, int max) { // "17" -> 17, or -1
    if (!s[0] || (s[0] == '0' && s[1])) return -1;
    int v = 0;
    for (const char *p = s; *p; p++) {
        if (*p < '0' || *p > '9') return -1;
        v = v * 10 + (*p - '0');
        if (v > max) return -1;
    }
    return v;
}

// A general register name: x0-x30, w0-w30, xzr, wzr, sp, wsp.
static bool gp_name(const char *s, int *reg, int *sz) {
    if (strcmp(s, "xzr") == 0) return *reg = A_ZR, *sz = 8, true;
    if (strcmp(s, "wzr") == 0) return *reg = A_ZR, *sz = 4, true;
    if (strcmp(s, "sp") == 0) return *reg = A_SP, *sz = 8, true;
    if (strcmp(s, "wsp") == 0) return *reg = A_SP, *sz = 4, true;
    if ((s[0] == 'x' || s[0] == 'w') && (*reg = num_suffix(s + 1, 30)) >= 0) return *sz = s[0] == 'x' ? 8 : 4, true;
    return false;
}

// b0-b31, h.., s.., d.., q..: a scalar float/SIMD register
static bool fp_name(const char *s, int *reg, int *sz) {
    const char *k = s[0] ? strchr("bhsdq", s[0]) : NULL;
    if (!k) return false;
    if ((*reg = num_suffix(s + 1, 31)) < 0) return false;
    *sz = 1 << (int)(k - "bhsdq");
    return true;
}

// v0-v31, with an arrangement (`.16b`) or an element size (`.s`, then `[i]`); arr -1 / esz 0 if none
static bool vec_name(const char *s, int *reg, int *arr, int *esz) {
    if (s[0] != 'v') return false;
    const char *dot = strchr(s, '.');
    char num[8];
    size_t len = dot ? (size_t)(dot - s - 1) : strlen(s + 1);
    if (len == 0 || len >= sizeof num) return false;
    memcpy(num, s + 1, len);
    num[len] = 0;
    if ((*reg = num_suffix(num, 31)) < 0) return false;
    *arr = -1, *esz = 0;
    if (!dot) return true;
    for (int i = 0; i < 8; i++)
        if (strcmp(dot + 1, arr_names[i]) == 0) return *arr = i, true;
    const char *e = dot[1] ? strchr("bhsd", dot[1]) : NULL;
    if (e && !dot[2]) return *esz = 1 << (int)(e - "bhsd"), true;
    return false;
}

static int esize_of(int arr) { return 1 << (arr >> 1); }

// ---------------------------------------------------------------- operands

static int64_t number(AsmCtx *cx, bool *ok, bool *is_float, double *f) {
    AsmTok *t = asm_peek(cx);
    bool neg = false;
    int col = t->col;
    *is_float = false;
    if (t->kind == AT_PUNCT && (t->ch == '-' || t->ch == '+')) {
        neg = t->ch == '-';
        asm_next(cx);
        t = asm_peek(cx);
    }
    if (t->kind == AT_FLT) {
        asm_next(cx);
        *ok = *is_float = true;
        *f = neg ? -t->fval : t->fval;
        return 0;
    }
    if (t->kind != AT_NUM) {
        if (neg) asm_error(cx, col, "expected a number after `-`");
        *ok = false;
        return 0;
    }
    asm_next(cx);
    *ok = true;
    return (int64_t)(neg ? (uint64_t)0 - t->num : t->num);
}

static int64_t hash_number(AsmCtx *cx, const char *what) { // `#n` (the # may be left out)
    asm_punct(cx, '#');
    bool ok, fl;
    double f;
    AsmTok *t = asm_peek(cx);
    int64_t v = number(cx, &ok, &fl, &f);
    if (!ok || fl) asm_error(cx, t->col, "expected %s%s", what, asm_found(t));
    return v;
}

static bool shift_kw(const char *s, int *kind) {
    static const char *sh[] = {"lsl", "lsr", "asr", "ror"};
    for (int i = 0; i < 4; i++)
        if (strcmp(s, sh[i]) == 0) return *kind = i, true;
    return false;
}

static bool ext_kw(const char *s, int *kind) {
    static const char *ex[] = {"uxtb", "uxth", "uxtw", "uxtx", "sxtb", "sxth", "sxtw", "sxtx"};
    for (int i = 0; i < 8; i++)
        if (strcmp(s, ex[i]) == 0) return *kind = i, true;
    return false;
}

static AOp op_ref(AsmCtx *cx, AsmTok *t) {
    const AsmOp *op = &cx->ab->ops[t->op];
    AOp o = {.col = t->col, .reg = cx->opreg[t->op]};
    if (op->cls == CLS_GP) {
        o.k = K_GP;
        switch (t->mod) {
        case 0: o.sz = op->size == 8 ? 8 : 4; break;
        case 'x': o.sz = 8; break;
        case 'w': o.sz = 4; break;
        default: asm_error(cx, t->col, "unknown register modifier `:%c` (AArch64 integer registers: `:x` `:w`)", t->mod);
        }
        return o;
    }
    switch (t->mod) {
    case 0: o.k = K_FP, o.sz = op->size == 4 ? 4 : 8; break;
    case 'b': o.k = K_FP, o.sz = 1; break;
    case 'h': o.k = K_FP, o.sz = 2; break;
    case 's': o.k = K_FP, o.sz = 4; break;
    case 'd': o.k = K_FP, o.sz = 8; break;
    case 'q': o.k = K_FP, o.sz = 16; break;
    case 'v': { // `{x:v}.16b` or `{x:v}.s[1]`
        AsmTok *n = asm_peek(cx);
        if (n->kind != AT_IDENT || n->text[0] != '.')
            asm_error(cx, t->col, "`:v` needs an arrangement right after it, as in `{%s:v}.16b`", op->name ? op->name : "x");
        int reg, arr, esz;
        if (!vec_name(sfmt("v0%s", n->text), &reg, &arr, &esz) || (arr < 0 && !esz))
            asm_error(cx, n->col, "unknown arrangement `%s`", n->orig);
        asm_next(cx);
        if (esz) o.k = K_ELEM, o.sz = esz;
        else o.k = K_VEC, o.arr = arr;
        break;
    }
    default:
        asm_error(cx, t->col, "unknown register modifier `:%c` (AArch64 float registers: `:b` `:h` `:s` `:d` `:q` `:v`)", t->mod);
    }
    return o;
}

// A register operand: a name or `{x}`. Returns false (consuming nothing) when it is not one.
static bool reg_operand(AsmCtx *cx, AOp *o) {
    AsmTok *t = asm_peek(cx);
    if (t->kind == AT_OP) {
        *o = op_ref(cx, asm_next(cx));
        return true;
    }
    if (t->kind != AT_IDENT) return false;
    int reg, sz, arr, esz;
    if (gp_name(t->text, &reg, &sz)) {
        *o = (AOp){.k = K_GP, .col = t->col, .reg = reg, .sz = sz};
    } else if (fp_name(t->text, &reg, &sz)) {
        *o = (AOp){.k = K_FP, .col = t->col, .reg = reg, .sz = sz};
    } else if (vec_name(t->text, &reg, &arr, &esz)) {
        if (!esz && arr < 0) asm_error(cx, t->col, "`%s` needs an arrangement such as `.16b` or `.4s`", t->orig);
        *o = (AOp){.k = esz ? K_ELEM : K_VEC, .col = t->col, .reg = reg, .arr = arr, .sz = esz};
    } else {
        return false;
    }
    asm_next(cx);
    return true;
}

static AOp parse_mem(AsmCtx *cx, int col) {
    AOp o = {.k = K_MEM, .col = col, .mode = A_OFF, .index = -1, .ext = A_UXTX};
    AOp b;
    AsmTok *t = asm_peek(cx);
    if (!reg_operand(cx, &b) || b.k != K_GP || b.sz != 8 || b.reg == A_ZR)
        asm_error(cx, t->col, "the base register must be an x register or sp%s", asm_found(t));
    o.base = b.reg;
    if (asm_punct(cx, ',')) {
        t = asm_peek(cx);
        AOp ix;
        if (reg_operand(cx, &ix)) {
            if (ix.k != K_GP || ix.reg == A_SP) asm_error(cx, t->col, "the index must be an x or w register");
            o.has_index = true, o.index = ix.reg, o.isz = ix.sz;
            o.ext = ix.sz == 8 ? A_UXTX : -1;
            if (asm_punct(cx, ',')) {
                AsmTok *k = asm_peek(cx);
                int kind = -1;
                if (k->kind == AT_IDENT && strcmp(k->text, "lsl") == 0) kind = A_UXTX;
                else if (k->kind != AT_IDENT || !ext_kw(k->text, &kind) || (kind != A_UXTW && kind != A_SXTW && kind != A_SXTX))
                    asm_error(cx, k->col, "expected `lsl`, `uxtw`, `sxtw` or `sxtx`%s", asm_found(k));
                asm_next(cx);
                o.ext = kind;
                AsmTok *a = asm_peek(cx);
                if (k->text[0] == 'l' || a->kind == AT_NUM || (a->kind == AT_PUNCT && a->ch == '#')) {
                    o.amount = (int)hash_number(cx, "a shift amount");
                    o.has_amount = true;
                }
            }
            if (o.ext < 0) asm_error(cx, ix.col, "a w index register needs `uxtw` or `sxtw`");
            if ((o.ext == A_UXTX || o.ext == A_SXTX) != (o.isz == 8))
                asm_error(cx, ix.col, "the index register does not match the extension (x with lsl/sxtx, w with uxtw/sxtw)");
        } else {
            o.off = hash_number(cx, "an offset or an index register");
        }
    }
    asm_expect(cx, ']');
    if (asm_punct(cx, '!')) {
        if (o.has_index) asm_error(cx, col, "a register offset cannot be written back");
        o.mode = A_PRE;
    }
    return o;
}

static AOp parse_operand(AsmCtx *cx) {
    AsmTok *t = asm_peek(cx);
    int col = t->col;
    AOp o = {0};
    if (t->kind == AT_PUNCT && t->ch == '[') {
        asm_next(cx);
        return parse_mem(cx, col);
    }
    if (t->kind == AT_PUNCT && t->ch == '{') asm_error(cx, col, "register lists are not supported");
    if (reg_operand(cx, &o)) {
        if (o.k == K_ELEM) { // v1.s[2]
            asm_expect(cx, '[');
            AsmTok *n = asm_peek(cx);
            if (n->kind != AT_NUM) asm_error(cx, n->col, "expected an element index%s", asm_found(n));
            asm_next(cx);
            if (n->num >= (uint64_t)(16 / o.sz)) asm_error(cx, n->col, "element index out of range (0..%d)", 16 / o.sz - 1);
            o.idx = (int)n->num;
            asm_expect(cx, ']');
        }
        return o;
    }
    if (t->kind == AT_IDENT) {
        int kind;
        if (shift_kw(t->text, &kind)) {
            asm_next(cx);
            o.k = K_SHIFT, o.col = col, o.kind = kind;
            o.amount = (int)hash_number(cx, "a shift amount");
            o.has_amount = true;
            return o;
        }
        if (ext_kw(t->text, &kind)) {
            asm_next(cx);
            o.k = K_EXT, o.col = col, o.kind = kind;
            AsmTok *a = asm_peek(cx);
            if (a->kind == AT_NUM || (a->kind == AT_PUNCT && a->ch == '#')) {
                o.amount = (int)hash_number(cx, "a shift amount");
                o.has_amount = true;
            }
            return o;
        }
        int l = asm_label_ref(cx, t);
        asm_next(cx);
        if (l >= 0) return (AOp){.k = K_LABEL, .col = col, .label = l};
        o.k = K_NAME, o.col = col;
        snprintf(o.name, sizeof o.name, "%s", t->text);
        return o;
    }
    asm_punct(cx, '#');
    bool ok, fl;
    double f;
    AsmTok *nt = asm_peek(cx);
    int64_t v = number(cx, &ok, &fl, &f);
    if (!ok) asm_error(cx, nt->col, "expected an operand%s", asm_found(nt));
    if (fl) return (AOp){.k = K_FIMM, .col = col, .f = f};
    return (AOp){.k = K_IMM, .col = col, .imm = v};
}

// ---------------------------------------------------------------- checks

NORETURN static void bad_ops(AIns *x) { asm_error(x->cx, x->mn_col, "invalid operands for `%s`", x->mn); }

static void want(AIns *x, int lo, int hi) {
    if (x->n >= lo && x->n <= hi) return;
    if (lo == hi) asm_error(x->cx, x->mn_col, "`%s` takes %d operand%s, found %d", x->mn, lo, lo == 1 ? "" : "s", x->n);
    asm_error(x->cx, x->mn_col, "`%s` takes %d to %d operands, found %d", x->mn, lo, hi, x->n);
}

// operand i is a general register (`sp_ok`: sp/wsp may be used, `zr_ok`: xzr/wzr)
static AOp *gp(AIns *x, int i, bool sp_ok, bool zr_ok) {
    AOp *o = &x->op[i];
    if (o->k != K_GP) asm_error(x->cx, o->col, "operand %d of `%s` must be an integer register", i + 1, x->mn);
    if (o->reg == A_SP && !sp_ok) asm_error(x->cx, o->col, "`%s` cannot be used here", o->sz == 8 ? "sp" : "wsp");
    if (o->reg == A_ZR && !zr_ok) asm_error(x->cx, o->col, "`%s` cannot be used here", o->sz == 8 ? "xzr" : "wzr");
    return o;
}

static AOp *gpw(AIns *x, int i, int sz) { // a plain register (no sp) of the given size
    AOp *o = gp(x, i, false, true);
    if (o->sz != sz) asm_error(x->cx, o->col, "operand %d of `%s` must be a%s register", i + 1, x->mn, sz == 8 ? "n x" : " w");
    return o;
}

static int same_sz(AIns *x, int a, int b) {
    if (x->op[a].sz != x->op[b].sz) asm_error(x->cx, x->op[b].col, "register sizes do not match (mixing x and w registers)");
    return x->op[a].sz;
}

static AOp *fpr(AIns *x, int i) {
    AOp *o = &x->op[i];
    if (o->k != K_FP) asm_error(x->cx, o->col, "operand %d of `%s` must be a float register", i + 1, x->mn);
    return o;
}

static AOp *imm(AIns *x, int i, int64_t lo, int64_t hi) {
    AOp *o = &x->op[i];
    if (o->k != K_IMM) asm_error(x->cx, o->col, "operand %d of `%s` must be an immediate", i + 1, x->mn);
    if (o->imm < lo || o->imm > hi) asm_error(x->cx, o->col, "immediate out of range (%lld..%lld)", (long long)lo, (long long)hi);
    return o;
}

static AOp *label(AIns *x, int i) {
    AOp *o = &x->op[i];
    if (o->k != K_LABEL) asm_error(x->cx, o->col, "expected a label of this asm block (jumps cannot leave it)");
    return o;
}

static int cond_of(AIns *x, int i, bool no_al) {
    static const char *names[] = {"eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"};
    AOp *o = &x->op[i];
    int c = -1;
    if (o->k == K_NAME) {
        for (int k = 0; k < 16; k++)
            if (strcmp(o->name, names[k]) == 0) c = k;
        if (strcmp(o->name, "cs") == 0) c = A_HS;
        if (strcmp(o->name, "cc") == 0) c = A_LO;
    }
    if (c < 0) asm_error(x->cx, o->col, "expected a condition (eq ne hs lo mi pl vs vc hi ls ge lt gt le)");
    if (no_al && c >= A_AL) asm_error(x->cx, o->col, "`%s` cannot be used here", names[c]);
    return c;
}

static int target(AIns *x, int i) { return x->cx->labels[label(x, i)->label].target; }

// ---------------------------------------------------------------- moves and arithmetic

static void mov_imm(AIns *x, AOp *d, AOp *s) {
    int sz = d->sz;
    if (d->reg == A_SP) asm_error(x->cx, d->col, "an immediate cannot be moved into sp directly");
    uint64_t v = (uint64_t)s->imm;
    if (sz == 4) {
        if (s->imm < -(int64_t)0x80000000LL || s->imm > 0xffffffffLL) asm_error(x->cx, s->col, "immediate out of range for a w register");
        v &= 0xffffffffull;
    }
    uint64_t mask = sz == 8 ? ~0ull : 0xffffffffull;
    for (int sh = 0; sh < sz * 8; sh += 16) // clang: movz, then movn, then orr
        if ((v & ~(0xffffull << sh) & mask) == 0) {
            a_movw(A_MOVZ, sz, d->reg, (uint32_t)(v >> sh) & 0xffff, sh);
            return;
        }
    uint64_t nv = ~v & mask;
    for (int sh = 0; sh < sz * 8; sh += 16)
        if ((nv & ~(0xffffull << sh)) == 0) {
            a_movw(A_MOVN, sz, d->reg, (uint32_t)(nv >> sh) & 0xffff, sh);
            return;
        }
    if (a_bitmask_imm(v, sz, NULL)) {
        a_logic_ri(A_ORR, sz, d->reg, A_ZR, v);
        return;
    }
    asm_error(x->cx, s->col, "0x%llx cannot be moved in one instruction; use movz and movk", (unsigned long long)v);
}

static void i_mov(AIns *x, int a, int b) {
    want(x, 2, 2);
    AOp *d = &x->op[0], *s = &x->op[1];
    if (d->k == K_GP && s->k == K_GP) {
        int sz = same_sz(x, 0, 1);
        if (d->reg == A_SP || s->reg == A_SP) {
            if (d->reg == A_ZR || s->reg == A_ZR) bad_ops(x);
            a_addsub_imm(A_ADD, sz, d->reg, s->reg, 0, false);
        } else {
            a_logic_rr(A_ORR, sz, d->reg, A_ZR, s->reg, A_LSL, 0);
        }
    } else if (d->k == K_GP && s->k == K_IMM) {
        mov_imm(x, d, s);
    } else if (d->k == K_VEC && s->k == K_VEC) {
        if (d->arr != s->arr || (d->arr != 0 && d->arr != 1)) asm_error(x->cx, s->col, "vector `mov` copies `.8b` or `.16b`");
        a_vmov(d->reg, s->reg, d->arr == 1);
    } else if (d->k == K_GP && s->k == K_ELEM) {
        gp(x, 0, false, true);
        if (s->sz < 4) asm_error(x->cx, s->col, "use `umov` for a byte or halfword element");
        if (d->sz != s->sz) asm_error(x->cx, d->col, "the register must be %s for a .%c element", s->sz == 8 ? "x" : "w", s->sz == 8 ? 'd' : 's');
        a_vmov_to_gp(s->sz, d->reg, s->reg, s->idx, false);
    } else if (d->k == K_ELEM && s->k == K_GP) {
        gp(x, 1, false, true);
        if (s->sz != (d->sz == 8 ? 8 : 4)) asm_error(x->cx, s->col, "the register must be %s for a .%c element", d->sz == 8 ? "x" : "w", "bhsd"[__builtin_ctz((unsigned)d->sz)]);
        a_vins_gp(d->sz, d->reg, d->idx, s->reg);
    } else if (d->k == K_ELEM && s->k == K_ELEM) {
        if (d->sz != s->sz) bad_ops(x);
        a_vins_elem(d->sz, d->reg, d->idx, s->reg, s->idx);
    } else {
        bad_ops(x);
    }
}

static void i_movw(AIns *x, int opc, int b) { // movz movn movk
    want(x, 2, 3);
    AOp *d = gp(x, 0, false, true);
    AOp *v = imm(x, 1, 0, 0xffff);
    int sh = 0;
    if (x->n == 3) {
        AOp *s = &x->op[2];
        if (s->k != K_SHIFT || s->kind != A_LSL || s->amount % 16 || s->amount < 0 || s->amount >= d->sz * 8)
            asm_error(x->cx, s->col, "the shift is `lsl #0`, `#16`%s", d->sz == 8 ? ", `#32` or `#48`" : "");
        sh = s->amount;
    }
    a_movw(opc, d->sz, d->reg, (uint32_t)v->imm, sh);
}

// add adds sub subs, and cmp cmn (`cmp`: no destination)
static void i_addsub(AIns *x, int op, int cmp);

static const char *shift_names[] = {"lsl", "lsr", "asr", "ror"};

// `lsr #0`, `asr #0`, `ror #0` encode their shift type (a64.c writes such a shift as lsl #0, the
// same operation, but not the same bytes as the text): these forms are encoded here.
static void addsub_shift0(int op, int sz, int d, int n, int m, int shift) {
    static const char *names[] = {"add", "adds", "sub", "subs"};
    uint32_t w = (sz == 8 ? 1u << 31 : 0) | (uint32_t)(op >> 1) << 30 | (uint32_t)(op & 1) << 29 | 0x0b000000u |
                 (uint32_t)shift << 22 | (uint32_t)(m & 31) << 16 | (uint32_t)(n & 31) << 5 | (uint32_t)(d & 31);
    const char *sh = sfmt(", %s #0", shift_names[shift]);
    if ((op & 1) && d == A_ZR) a_raw(w, sfmt("%s %s, %s%s", op == A_SUBS ? "cmp" : "cmn", a_xname(n, sz), a_xname(m, sz), sh));
    else if (op >= A_SUB && n == A_ZR) a_raw(w, sfmt("%s %s, %s%s", op & 1 ? "negs" : "neg", a_xname(d, sz), a_xname(m, sz), sh));
    else a_raw(w, sfmt("%s %s, %s, %s%s", names[op], a_xname(d, sz), a_xname(n, sz), a_xname(m, sz), sh));
}

static void logic_shift0(int op, int sz, int d, int n, int m, int shift) {
    static const char *names[] = {"and", "orr", "eor", "ands", "bic", "orn", "eon", "bics"};
    uint32_t w = (sz == 8 ? 1u << 31 : 0) | (uint32_t)(op & 3) << 29 | 0x0a000000u | (uint32_t)shift << 22 |
                 (uint32_t)(op >> 2) << 21 | (uint32_t)(m & 31) << 16 | (uint32_t)(n & 31) << 5 | (uint32_t)(d & 31);
    const char *sh = sfmt(", %s #0", shift_names[shift]);
    if (op == A_ANDS && d == A_ZR) a_raw(w, sfmt("tst %s, %s%s", a_xname(n, sz), a_xname(m, sz), sh));
    else if (op == A_ORN && n == A_ZR) a_raw(w, sfmt("mvn %s, %s%s", a_xname(d, sz), a_xname(m, sz), sh));
    else a_raw(w, sfmt("%s %s, %s, %s%s", names[op], a_xname(d, sz), a_xname(n, sz), a_xname(m, sz), sh));
}

static const struct {
    const char *name;
    int op, kind; // kind: 0 integer, 1 integer without .2d, 2 logical (.8b/.16b), 3 float, 4 permute
} vops3[] = {
    {"add", A_VADD, 0},     {"sub", A_VSUB, 0},     {"mul", A_VMUL, 1},     {"mla", A_VMLA, 1},
    {"mls", A_VMLS, 1},     {"and", A_VAND, 2},     {"orr", A_VORR, 2},     {"eor", A_VEOR, 2},
    {"bic", A_VBIC, 2},     {"orn", A_VORN, 2},     {"bsl", A_VBSL, 2},     {"bit", A_VBIT, 2},
    {"bif", A_VBIF, 2},     {"cmeq", A_VCMEQ, 0},   {"cmgt", A_VCMGT, 0},   {"cmge", A_VCMGE, 0},
    {"cmhi", A_VCMHI, 0},   {"cmhs", A_VCMHS, 0},   {"smax", A_VSMAX, 1},   {"smin", A_VSMIN, 1},
    {"umax", A_VUMAX, 1},   {"umin", A_VUMIN, 1},   {"addp", A_VADDP, 0},   {"sshl", A_VSSHL, 0},
    {"ushl", A_VUSHL, 0},   {"fadd", A_VFADD, 3},   {"fsub", A_VFSUB, 3},   {"fmul", A_VFMUL, 3},
    {"fdiv", A_VFDIV, 3},   {"fmax", A_VFMAX, 3},   {"fmin", A_VFMIN, 3},   {"fmaxnm", A_VFMAXNM, 3},
    {"fminnm", A_VFMINNM, 3}, {"fmla", A_VFMLA, 3}, {"fmls", A_VFMLS, 3},   {"faddp", A_VFADDP, 3},
    {"fcmeq", A_VFCMEQ, 3}, {"fcmge", A_VFCMGE, 3}, {"fcmgt", A_VFCMGT, 3}, {"zip1", A_VZIP1, 4},
    {"zip2", A_VZIP2, 4},   {"uzp1", A_VUZP1, 4},   {"uzp2", A_VUZP2, 4},   {"trn1", A_VTRN1, 4},
    {"trn2", A_VTRN2, 4},
};

// a three-register vector operation, if the operands are vectors; returns false otherwise
static bool vector3(AIns *x) {
    if (x->n != 3 || x->op[0].k != K_VEC) return false;
    for (size_t i = 0; i < sizeof vops3 / sizeof *vops3; i++) {
        if (strcmp(vops3[i].name, x->mn) != 0) continue;
        for (int k = 1; k < 3; k++)
            if (x->op[k].k != K_VEC || x->op[k].arr != x->op[0].arr)
                asm_error(x->cx, x->op[k].col, "all three registers must be vectors with the same arrangement");
        int arr = x->op[0].arr, kind = vops3[i].kind;
        bool ok = kind == 2 ? arr <= A_16B : kind == 3 ? (arr == A_2S || arr == A_4S || arr == A_2D)
                                                       : arr != A_1D && !(kind == 1 && arr == A_2D);
        if (!ok) asm_error(x->cx, x->op[0].col, "`%s` cannot be used with `.%s`", x->mn, arr_names[arr]);
        a_vop3(vops3[i].op, arr, x->op[0].reg, x->op[1].reg, x->op[2].reg);
        return true;
    }
    return false;
}

static const struct {
    const char *name;
    int op, kind; // kind: 0 integer (no .1d), 1 bytes, 2 float, 3 rev64 (8/16-bit elements and .2s/.4s)
} vops2[] = {
    {"neg", A_VNEG, 0}, {"abs", A_VABS, 0}, {"mvn", A_VNOT, 1}, {"not", A_VNOT, 1}, {"cnt", A_VCNT, 1},
    {"fneg", A_VFNEG, 2}, {"fabs", A_VFABS, 2}, {"fsqrt", A_VFSQRT, 2}, {"scvtf", A_VSCVTF, 2},
    {"ucvtf", A_VUCVTF, 2}, {"fcvtzs", A_VFCVTZS, 2}, {"fcvtzu", A_VFCVTZU, 2}, {"rev64", A_VREV64, 3},
};

static bool vector2(AIns *x) {
    if (x->n != 2 || x->op[0].k != K_VEC) return false;
    for (size_t i = 0; i < sizeof vops2 / sizeof *vops2; i++) {
        if (strcmp(vops2[i].name, x->mn) != 0) continue;
        if (x->op[1].k != K_VEC || x->op[1].arr != x->op[0].arr)
            asm_error(x->cx, x->op[1].col, "both registers must be vectors with the same arrangement");
        int arr = x->op[0].arr, kind = vops2[i].kind;
        bool ok = kind == 1 ? arr <= A_16B : kind == 2 ? (arr == A_2S || arr == A_4S || arr == A_2D)
                : kind == 3 ? arr < A_1D : arr != A_1D;
        if (!ok) asm_error(x->cx, x->op[0].col, "`%s` cannot be used with `.%s`", x->mn, arr_names[arr]);
        a_vop2(vops2[i].op, arr, x->op[0].reg, x->op[1].reg);
        return true;
    }
    return false;
}

static void i_addsub(AIns *x, int op, int cmp) {
    if (!cmp && vector3(x)) return;
    int first = cmp ? 0 : 1; // the first source
    want(x, first + 2, first + 3);
    bool s = op & 1;
    AOp *n = gp(x, first, true, false), *m = &x->op[first + 1];
    AOp *extra = x->n > first + 2 ? &x->op[first + 2] : NULL;
    int d = A_ZR, sz = n->sz;
    if (!cmp) {
        AOp *dd = gp(x, 0, !s, true);
        d = dd->reg;
        same_sz(x, 0, first);
    }
    if (m->k == K_IMM) {
        if (d == A_ZR && !s) asm_error(x->cx, x->op[0].col, "the destination of `%s` with an immediate cannot be the zero register", x->mn);
        int64_t v = m->imm;
        bool lsl12 = false;
        if (extra) {
            if (extra->k != K_SHIFT || extra->kind != A_LSL || (extra->amount != 0 && extra->amount != 12))
                asm_error(x->cx, extra->col, "the immediate can only be shifted with `lsl #12`");
            lsl12 = extra->amount == 12;
        }
        if (v < 0) {
            static const char *other[] = {"sub", "subs", "add", "adds"};
            asm_error(x->cx, m->col, "negative immediate: use `%s` with %lld", cmp ? (op == A_SUBS ? "cmn" : "cmp") : other[op],
                      -(long long)v);
        }
        if (!lsl12 && v > 4095 && (v & 0xfff) == 0 && (v >> 12) <= 4095) lsl12 = true, v >>= 12; // as clang does
        if (v > 4095) asm_error(x->cx, m->col, "immediate out of range (0..4095, optionally shifted by `lsl #12`)");
        a_addsub_imm(op, sz, d, n->reg, (uint32_t)v, lsl12);
        return;
    }
    if (m->k != K_GP) bad_ops(x);
    gp(x, first + 1, false, true);
    if (extra && extra->k == K_EXT) {
        int ext = extra->kind, amount = extra->has_amount ? extra->amount : 0;
        int msz = sz == 8 && (ext & 3) == 3 ? 8 : 4;
        if (m->sz != msz) asm_error(x->cx, m->col, "with `%s` the last register must be a%s register", extra->name[0] ? extra->name : "this extension", msz == 8 ? "n x" : " w");
        if (amount < 0 || amount > 4) asm_error(x->cx, extra->col, "the shift after an extension is 0..4");
        if (s && d == A_SP) bad_ops(x);
        a_addsub_ext(op, sz, d, n->reg, m->reg, ext, amount);
        return;
    }
    same_sz(x, first, first + 1);
    int shift = A_LSL, amount = 0;
    if (extra) {
        if (extra->k != K_SHIFT || extra->kind == A_ROR) asm_error(x->cx, extra->col, "expected `lsl`, `lsr` or `asr`");
        shift = extra->kind, amount = extra->amount;
        if (amount < 0 || amount >= sz * 8) asm_error(x->cx, extra->col, "shift amount out of range (0..%d)", sz * 8 - 1);
    }
    if (d == A_SP || n->reg == A_SP) { // only the extended-register form can use sp
        if (shift != A_LSL || amount > 4) asm_error(x->cx, extra ? extra->col : x->mn_col, "with sp only `lsl #0` to `lsl #4` is possible");
        if (s && d == A_SP) bad_ops(x);
        a_addsub_ext(op, sz, d, n->reg, m->reg, sz == 8 ? A_UXTX : A_UXTW, amount);
        return;
    }
    if (amount == 0 && shift != A_LSL) addsub_shift0(op, sz, d, n->reg, m->reg, shift);
    else a_addsub_rr(op, sz, d, n->reg, m->reg, shift, amount);
}

static void i_neg(AIns *x, int op, int b) { // neg negs (also vector neg)
    if (vector2(x)) return;
    want(x, 2, 3);
    AOp *d = gp(x, 0, false, true), *m = gp(x, 1, false, true);
    same_sz(x, 0, 1);
    int shift = A_LSL, amount = 0;
    if (x->n == 3) {
        AOp *e = &x->op[2];
        if (e->k != K_SHIFT || e->kind == A_ROR || e->amount < 0 || e->amount >= d->sz * 8) bad_ops(x);
        shift = e->kind, amount = e->amount;
    }
    if (amount == 0 && shift != A_LSL) addsub_shift0(op, d->sz, d->reg, A_ZR, m->reg, shift);
    else a_addsub_rr(op, d->sz, d->reg, A_ZR, m->reg, shift, amount);
}

// and orr eor ands bic bics orn eon, tst (`tst`: no destination), mvn
static void i_logic(AIns *x, int op, int tst) {
    if (!tst && vector3(x)) return;
    int first = tst ? 0 : 1;
    want(x, first + 2, first + 3);
    AOp *n = gp(x, first, false, true), *m = &x->op[first + 1];
    int d = A_ZR, sz = n->sz;
    if (!tst) {
        AOp *dd = gp(x, 0, m->k == K_IMM && op != A_ANDS, true);
        d = dd->reg;
        same_sz(x, 0, first);
    }
    if (m->k == K_IMM) {
        if (op > A_ANDS) asm_error(x->cx, m->col, "`%s` has no immediate form", x->mn);
        if (x->n > first + 2) bad_ops(x);
        uint64_t v = (uint64_t)m->imm;
        if (sz == 4) {
            if (m->imm < -(int64_t)0x80000000LL || m->imm > 0xffffffffLL) asm_error(x->cx, m->col, "immediate out of range for a w register");
            v &= 0xffffffffull;
        }
        if (!a_bitmask_imm(v, sz, NULL))
            asm_error(x->cx, m->col, "0x%llx is not a logical immediate (a rotated run of ones, repeated)", (unsigned long long)v);
        if (d == A_ZR && op != A_ANDS) asm_error(x->cx, x->op[0].col, "the destination cannot be the zero register here");
        a_logic_ri(op, sz, d, n->reg, v);
        return;
    }
    gp(x, first + 1, false, true);
    same_sz(x, first, first + 1);
    int shift = A_LSL, amount = 0;
    if (x->n > first + 2) {
        AOp *e = &x->op[first + 2];
        if (e->k != K_SHIFT) asm_error(x->cx, e->col, "expected a shift (`lsl`, `lsr`, `asr`, `ror`)");
        if (e->amount < 0 || e->amount >= sz * 8) asm_error(x->cx, e->col, "shift amount out of range (0..%d)", sz * 8 - 1);
        shift = e->kind, amount = e->amount;
    }
    if (amount == 0 && shift != A_LSL) logic_shift0(op, sz, d, n->reg, m->reg, shift);
    else a_logic_rr(op, sz, d, n->reg, m->reg, shift, amount);
}

static void i_mvn(AIns *x, int a, int b) {
    if (vector2(x)) return;
    want(x, 2, 3);
    AOp *d = gp(x, 0, false, true), *m = gp(x, 1, false, true);
    same_sz(x, 0, 1);
    int shift = A_LSL, amount = 0;
    if (x->n == 3) {
        AOp *e = &x->op[2];
        if (e->k != K_SHIFT || e->amount < 0 || e->amount >= d->sz * 8) bad_ops(x);
        shift = e->kind, amount = e->amount;
    }
    if (amount == 0 && shift != A_LSL) logic_shift0(A_ORN, d->sz, d->reg, A_ZR, m->reg, shift);
    else a_logic_rr(A_ORN, d->sz, d->reg, A_ZR, m->reg, shift, amount);
}

static void i_adc(AIns *x, int sub, int flags) {
    want(x, 3, 3);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true), *m = gp(x, 2, false, true);
    same_sz(x, 0, 1), same_sz(x, 0, 2);
    a_adc(sub, flags, d->sz, d->reg, n->reg, m->reg);
}

static void i_mul(AIns *x, int neg, int b) { // mul mneg (also vector mul)
    if (!neg && vector3(x)) return;
    want(x, 3, 3);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true), *m = gp(x, 2, false, true);
    same_sz(x, 0, 1), same_sz(x, 0, 2);
    if (neg) a_mneg(d->sz, d->reg, n->reg, m->reg);
    else a_mul(d->sz, d->reg, n->reg, m->reg);
}

static void i_madd(AIns *x, int sub, int b) {
    if (vector3(x)) return; // (mla, mls)
    want(x, 4, 4);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true), *m = gp(x, 2, false, true), *a = gp(x, 3, false, true);
    same_sz(x, 0, 1), same_sz(x, 0, 2), same_sz(x, 0, 3);
    a_madd(sub, d->sz, d->reg, n->reg, m->reg, a->reg);
}

// smull umull smnegl umnegl (3 operands), smaddl umaddl smsubl umsubl (4)
static void i_mull(AIns *x, int sign, int sub) {
    bool acc = strstr(x->mn, "addl") || strstr(x->mn, "subl");
    want(x, acc ? 4 : 3, acc ? 4 : 3);
    AOp *d = gpw(x, 0, 8), *n = gpw(x, 1, 4), *m = gpw(x, 2, 4);
    int a = acc ? gpw(x, 3, 8)->reg : A_ZR;
    a_mull(sign, sub, d->reg, n->reg, m->reg, a);
}

static void i_mulh(AIns *x, int sign, int b) {
    want(x, 3, 3);
    a_mulh(sign, gpw(x, 0, 8)->reg, gpw(x, 1, 8)->reg, gpw(x, 2, 8)->reg);
}

static void i_div(AIns *x, int sign, int b) {
    want(x, 3, 3);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true), *m = gp(x, 2, false, true);
    same_sz(x, 0, 1), same_sz(x, 0, 2);
    a_div(sign, d->sz, d->reg, n->reg, m->reg);
}

static void i_shift(AIns *x, int kind, int b) { // lsl lsr asr ror
    want(x, 3, 3);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true), *m = &x->op[2];
    same_sz(x, 0, 1);
    if (m->k == K_IMM) {
        imm(x, 2, 0, d->sz * 8 - 1);
        int sh = (int)m->imm;
        if (kind == A_LSL) a_lsl_ri(d->sz, d->reg, n->reg, sh);
        else if (kind == A_LSR) a_lsr_ri(d->sz, d->reg, n->reg, sh);
        else if (kind == A_ASR) a_asr_ri(d->sz, d->reg, n->reg, sh);
        else a_ror_ri(d->sz, d->reg, n->reg, sh);
        return;
    }
    gp(x, 2, false, true);
    same_sz(x, 0, 2);
    a_shift_rr(kind, d->sz, d->reg, n->reg, m->reg);
}

static void i_dp1(AIns *x, int op, int b) { // clz cls rbit rev rev16 rev32
    if (vector2(x)) return; // (rev64 / cnt-like vector forms)
    want(x, 2, 2);
    AOp *d = gp(x, 0, false, true);
    gp(x, 1, false, true);
    same_sz(x, 0, 1);
    if (op == A_REV32 && d->sz != 8) asm_error(x->cx, d->col, "`rev32` works on x registers");
    a_dp1(op, d->sz, d->reg, x->op[1].reg);
}

static void i_csel(AIns *x, int op, int b) {
    want(x, 4, 4);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true), *m = gp(x, 2, false, true);
    same_sz(x, 0, 1), same_sz(x, 0, 2);
    a_csel(op, d->sz, d->reg, n->reg, m->reg, cond_of(x, 3, false));
}

static void i_cset(AIns *x, int mask, int b) { // cset csetm
    want(x, 2, 2);
    AOp *d = gp(x, 0, false, true);
    int cc = cond_of(x, 1, true);
    if (mask) a_csetm(d->sz, d->reg, cc);
    else a_cset(d->sz, d->reg, cc);
}

static void i_cinc(AIns *x, int which, int b) { // cinc cinv cneg
    want(x, 3, 3);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, false);
    same_sz(x, 0, 1);
    int cc = cond_of(x, 2, true);
    if (which == 0) a_cinc(d->sz, d->reg, n->reg, cc);
    else if (which == 1) a_cinv(d->sz, d->reg, n->reg, cc);
    else a_cneg(d->sz, d->reg, n->reg, cc);
}

// ubfx sbfx bfxil ubfiz sbfiz bfi: (d, n, #lsb, #width)
static void i_bfx(AIns *x, int which, int b) {
    want(x, 4, 4);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true);
    same_sz(x, 0, 1);
    int bits = d->sz * 8;
    int lsb = (int)imm(x, 2, 0, bits - 1)->imm, width = (int)imm(x, 3, 1, bits)->imm;
    if (lsb + width > bits) asm_error(x->cx, x->op[3].col, "the field does not fit in %d bits", bits);
    switch (which) {
    case 0: a_ubfx(d->sz, d->reg, n->reg, lsb, width); break;
    case 1: a_sbfx(d->sz, d->reg, n->reg, lsb, width); break;
    case 2: a_bfxil(d->sz, d->reg, n->reg, lsb, width); break;
    case 3: a_ubfiz(d->sz, d->reg, n->reg, lsb, width); break;
    case 4: a_sbfiz(d->sz, d->reg, n->reg, lsb, width); break;
    default: a_bfi(d->sz, d->reg, n->reg, lsb, width); break;
    }
}

static void i_bfm(AIns *x, int opc, int b) { // sbfm bfm ubfm
    want(x, 4, 4);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true);
    same_sz(x, 0, 1);
    int bits = d->sz * 8;
    a_bitfield(opc, d->sz, d->reg, n->reg, (int)imm(x, 2, 0, bits - 1)->imm, (int)imm(x, 3, 0, bits - 1)->imm);
}

static void i_extr(AIns *x, int a, int b) {
    if (vector3(x)) return;
    want(x, 4, 4);
    AOp *d = gp(x, 0, false, true), *n = gp(x, 1, false, true), *m = gp(x, 2, false, true);
    same_sz(x, 0, 1), same_sz(x, 0, 2);
    a_extr(d->sz, d->reg, n->reg, m->reg, (int)imm(x, 3, 0, d->sz * 8 - 1)->imm);
}

static void i_ext(AIns *x, int from, int sign) { // sxtb sxth sxtw uxtb uxth
    want(x, 2, 2);
    AOp *d = gp(x, 0, false, true);
    gpw(x, 1, 4);
    if (sign) {
        if (from == 4 && d->sz != 8) asm_error(x->cx, d->col, "`sxtw` writes an x register");
        a_sxt(d->sz, d->reg, x->op[1].reg, from);
    } else {
        if (d->sz != 4) asm_error(x->cx, d->col, "`%s` writes a w register", x->mn);
        a_uxt(d->reg, x->op[1].reg, from);
    }
}

static void i_ccmp(AIns *x, int cmn, int b) {
    want(x, 4, 4);
    AOp *n = gp(x, 0, false, true), *m = &x->op[1];
    int nzcv = (int)imm(x, 2, 0, 15)->imm, cc = cond_of(x, 3, false);
    if (m->k == K_IMM) {
        imm(x, 1, 0, 31);
        a_ccmp_ri(cmn, n->sz, n->reg, (int)m->imm, nzcv, cc);
    } else {
        gp(x, 1, false, true);
        same_sz(x, 0, 1);
        a_ccmp_rr(cmn, n->sz, n->reg, m->reg, nzcv, cc);
    }
}

// ---------------------------------------------------------------- loads and stores

// ldr str ldrb ... : `cls` 0 store, 1 load, 2 signed load; `size` 0 = the register's; `unscaled`: ldur ...
static void i_ldst(AIns *x, int cls, int size_and_flags) {
    int msize = size_and_flags & 0xff;
    bool unscaled = size_and_flags & 0x100;
    want(x, 2, 3);
    AOp *t = &x->op[0], *m = &x->op[1];
    bool fp = t->k == K_FP;
    if (t->k != K_GP && !fp) asm_error(x->cx, t->col, "the first operand of `%s` is the register to %s", x->mn, cls ? "load" : "store");
    if (t->k == K_GP && t->reg == A_SP) asm_error(x->cx, t->col, "sp cannot be loaded or stored directly");
    if (m->k != K_MEM) asm_error(x->cx, m->col, "expected a memory operand `[...]`");
    int size, kind;
    if (fp) {
        if (msize || cls == 2) asm_error(x->cx, t->col, "`%s` works on integer registers", x->mn);
        size = t->sz, kind = cls ? A_LD : A_ST;
    } else if (cls == 2) {
        size = msize;
        if (size == 4 && t->sz != 8) asm_error(x->cx, t->col, "`%s` loads into an x register", x->mn);
        kind = t->sz == 8 ? A_LDSX : A_LDSW;
    } else {
        size = msize ? msize : t->sz;
        if (msize && t->sz != 4) asm_error(x->cx, t->col, "`%s` %s a w register", x->mn, cls ? "loads into" : "stores");
        kind = cls ? A_LD : A_ST;
    }
    if (cls == 0 && t->k == K_GP && t->reg == A_ZR) {} // storing zero is fine
    bool wb = x->n == 3 || m->mode == A_PRE;
    if (wb && t->k == K_GP && t->reg == m->base) asm_error(x->cx, t->col, "unpredictable: the written-back base is also the transfer register");
    if (x->n == 3) { // post-index: [xn], #imm
        if (unscaled || m->has_index || m->off) bad_ops(x);
        AOp *o = imm(x, 2, -256, 255);
        a_ldst_idx(kind, size, fp, t->reg, m->base, o->imm, false);
    } else if (m->mode == A_PRE) {
        if (unscaled) bad_ops(x);
        if (m->off < -256 || m->off > 255) asm_error(x->cx, m->col, "pre-index offset out of range (-256..255)");
        a_ldst_idx(kind, size, fp, t->reg, m->base, m->off, true);
    } else if (m->has_index) {
        if (unscaled) bad_ops(x);
        int lg = __builtin_ctz((unsigned)size);
        bool shift = false;
        if (m->has_amount) {
            if (m->amount != lg && !(m->amount == 0 && size > 1))
                asm_error(x->cx, m->col, "the index shift for %d-byte accesses is %s%d", size, size > 1 ? "0 or " : "", lg);
            shift = size == 1 || m->amount != 0;
        }
        a_ldst_reg(kind, size, fp, t->reg, m->base, m->index, m->ext, shift);
    } else if (unscaled) {
        if (m->off < -256 || m->off > 255) asm_error(x->cx, m->col, "offset out of range (-256..255)");
        a_ldur(kind, size, fp, t->reg, m->base, m->off);
    } else {
        if (!a_ldst_off_ok(size, m->off))
            asm_error(x->cx, m->col, "offset out of range (-256..255, or a multiple of %d up to %d)", size, 4095 * size);
        a_ldst(kind, size, fp, t->reg, m->base, m->off);
    }
}

static void i_ldp(AIns *x, int load, int sw) { // ldp stp ldpsw
    want(x, 3, 4);
    AOp *t1 = &x->op[0], *t2 = &x->op[1], *m = &x->op[2];
    bool fp = t1->k == K_FP;
    if ((t1->k != K_GP && !fp) || t2->k != t1->k || t2->sz != t1->sz) bad_ops(x);
    if (!fp && (t1->reg == A_SP || t2->reg == A_SP)) bad_ops(x);
    if (fp && t1->sz < 4) bad_ops(x);
    if (sw && t1->sz != 8) asm_error(x->cx, t1->col, "`ldpsw` loads into x registers");
    if (m->k != K_MEM || m->has_index) asm_error(x->cx, m->col, "expected `[xn]`, `[xn, #imm]` or `[xn, #imm]!`");
    int size = sw ? 4 : t1->sz, mode = m->mode;
    int64_t off = m->off;
    if (x->n == 4) {
        if (m->mode != A_OFF || m->off) bad_ops(x);
        off = imm(x, 3, -64 * size, 63 * size)->imm;
        mode = A_POST;
    }
    if (off % size || off / size < -64 || off / size > 63)
        asm_error(x->cx, x->op[x->n - 1].col, "offset out of range (a multiple of %d from %d to %d)", size, -64 * size, 63 * size);
    if (load && t1->reg == t2->reg) asm_error(x->cx, t2->col, "unpredictable: both registers are the same");
    if (!fp && mode != A_OFF && (t1->reg == m->base || t2->reg == m->base))
        asm_error(x->cx, m->col, "unpredictable: the written-back base is also a transfer register");
    if (sw) a_ldpsw(t1->reg, t2->reg, m->base, (int)off, mode);
    else a_ldp(load, size, fp, t1->reg, t2->reg, m->base, (int)off, mode);
}

static int plain_base(AIns *x, int i) { // [xn] or [xn, #0]
    AOp *m = &x->op[i];
    if (m->k != K_MEM || m->has_index || m->off || m->mode != A_OFF) asm_error(x->cx, m->col, "expected `[xn]`");
    return m->base;
}

// exclusive and ordered accesses: ldxr ldaxr stxr stlxr ldar stlr ldxp ldaxp stxp stlxp (+ b, h)
typedef struct {
    const char *name;
    uint8_t o2, l, o1, o0, status, pair, size; // size 0: from the register (4 or 8)
} Excl;

static const Excl excl[] = {
    {"ldxr", 0, 1, 0, 0, 0, 0, 0},  {"ldxrb", 0, 1, 0, 0, 0, 0, 1},  {"ldxrh", 0, 1, 0, 0, 0, 0, 2},
    {"ldaxr", 0, 1, 0, 1, 0, 0, 0}, {"ldaxrb", 0, 1, 0, 1, 0, 0, 1}, {"ldaxrh", 0, 1, 0, 1, 0, 0, 2},
    {"stxr", 0, 0, 0, 0, 1, 0, 0},  {"stxrb", 0, 0, 0, 0, 1, 0, 1},  {"stxrh", 0, 0, 0, 0, 1, 0, 2},
    {"stlxr", 0, 0, 0, 1, 1, 0, 0}, {"stlxrb", 0, 0, 0, 1, 1, 0, 1}, {"stlxrh", 0, 0, 0, 1, 1, 0, 2},
    {"ldar", 1, 1, 0, 1, 0, 0, 0},  {"ldarb", 1, 1, 0, 1, 0, 0, 1},  {"ldarh", 1, 1, 0, 1, 0, 0, 2},
    {"stlr", 1, 0, 0, 1, 0, 0, 0},  {"stlrb", 1, 0, 0, 1, 0, 0, 1},  {"stlrh", 1, 0, 0, 1, 0, 0, 2},
    {"ldxp", 0, 1, 1, 0, 0, 1, 0},  {"ldaxp", 0, 1, 1, 1, 0, 1, 0},  {"stxp", 0, 0, 1, 0, 1, 1, 0},
    {"stlxp", 0, 0, 1, 1, 1, 1, 0},
};

static void i_excl(AIns *x, const Excl *e) {
    int nregs = e->status + 1 + e->pair;
    want(x, nregs + 1, nregs + 1);
    int st = -1, k = 0;
    if (e->status) st = gpw(x, k++, 4)->reg;
    AOp *t = gp(x, k++, false, true);
    AOp *t2 = e->pair ? gp(x, k++, false, true) : NULL;
    if (t2) same_sz(x, k - 2, k - 1);
    int base = plain_base(x, k);
    if (e->size && t->sz != 4) asm_error(x->cx, t->col, "`%s` transfers a w register", x->mn);
    uint32_t size = e->size == 1 ? 0 : e->size == 2 ? 1 : t->sz == 8 ? 3 : 2;
    if (st >= 0 && (st == t->reg || (t2 && st == t2->reg) || st == base))
        asm_error(x->cx, x->op[0].col, "unpredictable: the status register is also a source or the base");
    if (e->l && t2 && t->reg == t2->reg) asm_error(x->cx, t2->col, "unpredictable: both registers are the same");
    uint32_t w = 0x08000000u | size << 30 | (uint32_t)e->o2 << 23 | (uint32_t)e->l << 22 | (uint32_t)e->o1 << 21 |
                 (uint32_t)(st >= 0 ? st : 31) << 16 | (uint32_t)e->o0 << 15 | (uint32_t)(t2 ? t2->reg : 31) << 10 |
                 (uint32_t)(base == A_SP ? 31 : base) << 5 | (uint32_t)(t->reg == A_ZR ? 31 : t->reg);
    StrBuf sb = {0};
    sb_printf(&sb, "%s ", e->name);
    if (st >= 0) sb_printf(&sb, "%s, ", a_xname(st, 4));
    sb_printf(&sb, "%s, ", a_xname(t->reg, t->sz));
    if (t2) sb_printf(&sb, "%s, ", a_xname(t2->reg, t2->sz));
    sb_printf(&sb, "[%s]", a_xname(base, 8));
    a_raw(w, sb.s);
}

// LSE atomics: ldadd ldclr ldeor ldset ldsmax ldsmin ldumax ldumin swp cas, with a/l/al and b/h
static bool i_atomic(AIns *x) {
    static const char *bases[] = {"ldadd", "ldclr", "ldeor", "ldset", "ldsmax", "ldsmin", "ldumax", "ldumin", "swp", "cas"};
    const char *mn = x->mn;
    for (int bi = 0; bi < 10; bi++) {
        size_t bl = strlen(bases[bi]);
        if (strncmp(mn, bases[bi], bl) != 0) continue;
        const char *rest = mn + bl;
        bool acq = false, rel = false;
        if (rest[0] == 'a' && rest[1] == 'l') acq = rel = true, rest += 2;
        else if (rest[0] == 'a') acq = true, rest++;
        else if (rest[0] == 'l') rel = true, rest++;
        int size = 0;
        if (rest[0] == 'b' && !rest[1]) size = 1, rest++;
        else if (rest[0] == 'h' && !rest[1]) size = 2, rest++;
        if (*rest) continue;
        want(x, 3, 3);
        AOp *s = gp(x, 0, false, true), *t = gp(x, 1, false, true);
        same_sz(x, 0, 1);
        int base = plain_base(x, 2);
        if (size && s->sz != 4) asm_error(x->cx, s->col, "`%s` works on w registers", mn);
        uint32_t sz = size == 1 ? 0 : size == 2 ? 1 : s->sz == 8 ? 3 : 2;
        uint32_t rs = s->reg == A_ZR ? 31 : (uint32_t)s->reg, rt = t->reg == A_ZR ? 31 : (uint32_t)t->reg;
        uint32_t rn = base == A_SP ? 31 : (uint32_t)base, w;
        if (bi == 9) w = 0x08a07c00u | sz << 30 | (uint32_t)acq << 22 | rs << 16 | (uint32_t)rel << 15 | rn << 5 | rt;
        else w = 0x38200000u | sz << 30 | (uint32_t)acq << 23 | (uint32_t)rel << 22 | rs << 16 | (uint32_t)(bi == 8) << 15 |
                 (uint32_t)(bi == 8 ? 0 : bi) << 12 | rn << 5 | rt;
        a_raw(w, sfmt("%s %s, %s, [%s]", mn, a_xname(s->reg, s->sz), a_xname(t->reg, t->sz), a_xname(base, 8)));
        return true;
    }
    return false;
}

// stadd stclr steor stset stsmax stsmin stumax stumin (+ l, + b/h): the ld<op> forms with the zero register
static bool i_atomic_store(AIns *x) {
    static const char *bases[] = {"stadd", "stclr", "steor", "stset", "stsmax", "stsmin", "stumax", "stumin"};
    const char *mn = x->mn;
    for (int bi = 0; bi < 8; bi++) {
        size_t bl = strlen(bases[bi]);
        if (strncmp(mn, bases[bi], bl) != 0) continue;
        const char *rest = mn + bl;
        bool rel = false;
        if (rest[0] == 'l') rel = true, rest++;
        int size = 0;
        if (rest[0] == 'b' && !rest[1]) size = 1, rest++;
        else if (rest[0] == 'h' && !rest[1]) size = 2, rest++;
        if (*rest) continue;
        want(x, 2, 2);
        AOp *s = gp(x, 0, false, true);
        int base = plain_base(x, 1);
        if (size && s->sz != 4) asm_error(x->cx, s->col, "`%s` works on w registers", mn);
        uint32_t sz = size == 1 ? 0 : size == 2 ? 1 : s->sz == 8 ? 3 : 2;
        uint32_t w = 0x38200000u | sz << 30 | (uint32_t)rel << 22 | (uint32_t)(s->reg == A_ZR ? 31 : s->reg) << 16 |
                     (uint32_t)bi << 12 | (uint32_t)(base == A_SP ? 31 : base) << 5 | 31u;
        a_raw(w, sfmt("%s %s, [%s]", mn, a_xname(s->reg, s->sz), a_xname(base, 8)));
        return true;
    }
    return false;
}

// ---------------------------------------------------------------- system

typedef struct {
    const char *name;
    uint8_t op0, op1, crn, crm, op2;
    bool writable;
} SysReg;

static const SysReg sysregs[] = {
    {"nzcv", 3, 3, 4, 2, 0, true},          {"fpcr", 3, 3, 4, 4, 0, true},         {"fpsr", 3, 3, 4, 4, 1, true},
    {"tpidr_el0", 3, 3, 13, 0, 2, true},    {"tpidrro_el0", 3, 3, 13, 0, 3, false}, {"cntfrq_el0", 3, 3, 14, 0, 0, false},
    {"cntpct_el0", 3, 3, 14, 0, 1, false},  {"cntvct_el0", 3, 3, 14, 0, 2, false}, {"ctr_el0", 3, 3, 0, 0, 1, false},
    {"dczid_el0", 3, 3, 0, 0, 7, false},    {"midr_el1", 3, 0, 0, 0, 0, false},    {"mpidr_el1", 3, 0, 0, 0, 5, false},
    {"revidr_el1", 3, 0, 0, 0, 6, false},   {"id_aa64isar0_el1", 3, 0, 0, 6, 0, false},
    {"id_aa64pfr0_el1", 3, 0, 0, 4, 0, false},
};

static const SysReg *sysreg(AIns *x, int i) {
    AOp *o = &x->op[i];
    if (o->k == K_NAME)
        for (size_t k = 0; k < sizeof sysregs / sizeof *sysregs; k++)
            if (strcmp(sysregs[k].name, o->name) == 0) return &sysregs[k];
    asm_error(x->cx, o->col, "unknown or unsupported system register (supported: nzcv fpcr fpsr tpidr_el0 tpidrro_el0 cntfrq_el0 "
                             "cntpct_el0 cntvct_el0 ctr_el0 dczid_el0 midr_el1 mpidr_el1 revidr_el1 id_aa64isar0_el1 id_aa64pfr0_el1)");
}

static void i_mrs(AIns *x, int msr, int b) {
    want(x, 2, 2);
    AOp *t = gpw(x, msr ? 1 : 0, 8);
    const SysReg *r = sysreg(x, msr ? 0 : 1);
    if (msr && !r->writable) asm_error(x->cx, x->op[0].col, "`%s` cannot be written", r->name);
    uint32_t w = 0xd5000000u | (uint32_t)!msr << 21 | (uint32_t)r->op0 << 19 | (uint32_t)r->op1 << 16 | (uint32_t)r->crn << 12 |
                 (uint32_t)r->crm << 8 | (uint32_t)r->op2 << 5 | (uint32_t)(t->reg == A_ZR ? 31 : t->reg);
    if (msr) a_raw(w, sfmt("msr %s, %s", r->name, a_xname(t->reg, 8)));
    else a_raw(w, sfmt("mrs %s, %s", a_xname(t->reg, 8), r->name));
}

static void i_barrier(AIns *x, int which, int b) { // dmb dsb (0, 1), isb (2)
    static const char *opts[16] = {0, "oshld", "oshst", "osh", 0, "nshld", "nshst", "nsh", 0, "ishld", "ishst", "ish", 0, "ld", "st", "sy"};
    want(x, which == 2 ? 0 : 1, 1);
    int crm = 15;
    if (x->n) {
        AOp *o = &x->op[0];
        crm = -1;
        for (int k = 0; k < 16 && o->k == K_NAME; k++)
            if (opts[k] && strcmp(opts[k], o->name) == 0) crm = k;
        if (crm < 0 || (which == 2 && crm != 15))
            asm_error(x->cx, o->col, which == 2 ? "`isb` takes only `sy`" : "expected a barrier option (sy ish ishld ishst osh oshld oshst nsh nshld nshst ld st)");
    }
    if (which == 2) a_raw(0xd5033fdfu, "isb");
    else a_raw((which ? 0xd503309fu : 0xd50330bfu) | (uint32_t)crm << 8, sfmt("%s %s", which ? "dsb" : "dmb", opts[crm]));
}

static void i_hint(AIns *x, int code, int b) { // nop yield wfe wfi sev sevl clrex
    want(x, 0, 0);
    if (code == 0) a_nop();
    else if (code < 0) a_raw(0xd5033f5fu, "clrex");
    else a_raw(0xd503201fu | (uint32_t)code << 5, x->mn);
}

static void i_exc(AIns *x, int which, int b) { // svc brk udf
    want(x, 1, 1);
    int v = (int)imm(x, 0, 0, 0xffff)->imm;
    if (which == 0) a_svc(v);
    else if (which == 1) a_brk(v);
    else a_udf(v);
}

static void i_cache(AIns *x, int ic, int b) { // dc zva|civac|cvac|cvau, xt; ic ivau, xt
    static const struct { const char *name; int ic, crm; } ops[] = {
        {"zva", 0, 4}, {"civac", 0, 14}, {"cvac", 0, 10}, {"cvau", 0, 11}, {"ivau", 1, 5},
    };
    want(x, 2, 2);
    AOp *o = &x->op[0];
    int crm = -1;
    for (size_t k = 0; k < sizeof ops / sizeof *ops && o->k == K_NAME; k++)
        if (ops[k].ic == ic && strcmp(ops[k].name, o->name) == 0) crm = ops[k].crm;
    if (crm < 0) asm_error(x->cx, o->col, ic ? "expected `ivau`" : "expected `zva`, `civac`, `cvac` or `cvau`");
    AOp *t = gpw(x, 1, 8);
    a_raw(0xd50b7020u | (uint32_t)crm << 8 | (uint32_t)(t->reg == A_ZR ? 31 : t->reg), sfmt("%s %s, %s", x->mn, o->name, a_xname(t->reg, 8)));
}

static void i_crc(AIns *x, int c, int sz) { // crc32b/h/w/x, crc32cb/ch/cw/cx
    want(x, 3, 3);
    AOp *d = gpw(x, 0, 4), *n = gpw(x, 1, 4), *m = gpw(x, 2, sz == 3 ? 8 : 4);
    a_raw(0x1ac04000u | (uint32_t)(sz == 3) << 31 | (uint32_t)(m->reg == A_ZR ? 31 : m->reg) << 16 | (uint32_t)c << 12 |
              (uint32_t)sz << 10 | (uint32_t)(n->reg == A_ZR ? 31 : n->reg) << 5 | (uint32_t)(d->reg == A_ZR ? 31 : d->reg),
          sfmt("%s %s, %s, %s", x->mn, a_xname(d->reg, 4), a_xname(n->reg, 4), a_xname(m->reg, sz == 3 ? 8 : 4)));
}

// ---------------------------------------------------------------- floating point and SIMD

static void fsame(AIns *x, int from, int to) {
    for (int i = from; i <= to; i++) {
        fpr(x, i);
        if (x->op[i].sz != x->op[from].sz) asm_error(x->cx, x->op[i].col, "float register sizes do not match");
    }
    if (x->op[from].sz != 4 && x->op[from].sz != 8) asm_error(x->cx, x->op[from].col, "use s or d registers");
}

static void i_fmov(AIns *x, int a, int b) {
    want(x, 2, 2);
    AOp *d = &x->op[0], *s = &x->op[1];
    if (d->k == K_FP && s->k == K_FP) {
        fsame(x, 0, 1);
        a_fmov_rr(d->sz, d->reg, s->reg);
    } else if (d->k == K_GP && s->k == K_FP) {
        if (d->reg == A_SP || (s->sz != 4 && s->sz != 8) || d->sz != s->sz) bad_ops(x);
        a_fmov_to_gp(s->sz, d->reg, s->reg);
    } else if (d->k == K_FP && s->k == K_GP) {
        if (s->reg == A_SP || (d->sz != 4 && d->sz != 8) || d->sz != s->sz) bad_ops(x);
        a_fmov_from_gp(d->sz, d->reg, s->reg);
    } else if (d->k == K_FP && (s->k == K_FIMM || s->k == K_IMM)) {
        if (d->sz != 4 && d->sz != 8) bad_ops(x);
        double v = s->k == K_FIMM ? s->f : (double)s->imm;
        int imm8;
        if (!a_fmov_imm_ok(v, &imm8))
            asm_error(x->cx, s->col, "%g is not an fmov immediate (+-n/16 * 2^e, n 16..31, e -3..4)%s", v,
                      v == 0 ? "; use `fmov dN, xzr`" : "");
        a_fmov_imm(d->sz, d->reg, imm8);
    } else {
        bad_ops(x);
    }
}

static void i_fop2(AIns *x, int op, int b) { // fadd fsub fmul fdiv fmax fmin fmaxnm fminnm fnmul
    if (vector3(x)) return;
    want(x, 3, 3);
    fsame(x, 0, 2);
    a_fop2(op, x->op[0].sz, x->op[0].reg, x->op[1].reg, x->op[2].reg);
}

static void i_fop1(AIns *x, int op, int b) { // fabs fneg fsqrt frint*
    if (vector2(x)) return;
    want(x, 2, 2);
    fsame(x, 0, 1);
    a_fop1(op, x->op[0].sz, x->op[0].reg, x->op[1].reg);
}

static void i_fcmp(AIns *x, int e, int b) {
    want(x, 2, 2);
    AOp *n = fpr(x, 0), *m = &x->op[1];
    if (n->sz != 4 && n->sz != 8) bad_ops(x);
    if ((m->k == K_FIMM && m->f == 0) || (m->k == K_IMM && m->imm == 0)) {
        a_fcmp(n->sz, n->reg, -1, e);
        return;
    }
    fsame(x, 0, 1);
    a_fcmp(n->sz, n->reg, m->reg, e);
}

static void i_fccmp(AIns *x, int a, int b) {
    want(x, 4, 4);
    fsame(x, 0, 1);
    a_fccmp(x->op[0].sz, x->op[0].reg, x->op[1].reg, (int)imm(x, 2, 0, 15)->imm, cond_of(x, 3, false));
}

static void i_fcsel(AIns *x, int a, int b) {
    want(x, 4, 4);
    fsame(x, 0, 2);
    a_fcsel(x->op[0].sz, x->op[0].reg, x->op[1].reg, x->op[2].reg, cond_of(x, 3, false));
}

static void i_fcvt(AIns *x, int a, int b) {
    want(x, 2, 2);
    AOp *d = fpr(x, 0), *n = fpr(x, 1);
    bool ok = (d->sz == 2 || d->sz == 4 || d->sz == 8) && (n->sz == 2 || n->sz == 4 || n->sz == 8) && d->sz != n->sz;
    if (!ok) asm_error(x->cx, x->mn_col, "`fcvt` converts between h, s and d registers of different sizes");
    a_fcvt(d->sz, n->sz, d->reg, n->reg);
}

static void i_fcvtint(AIns *x, int op, int b) { // scvtf ucvtf fcvt[zn pm a][su]
    if (vector2(x)) return;
    want(x, 2, 2);
    bool to_fp = op == A_SCVTF || op == A_UCVTF;
    AOp *f = fpr(x, to_fp ? 0 : 1), *g = gp(x, to_fp ? 1 : 0, false, true);
    if (f->sz != 4 && f->sz != 8) bad_ops(x);
    a_fcvt_int(op, f->sz, g->sz, x->op[0].reg, x->op[1].reg);
}

static void i_fmadd(AIns *x, int op, int b) {
    want(x, 4, 4);
    fsame(x, 0, 3);
    a_fmadd(op, x->op[0].sz, x->op[0].reg, x->op[1].reg, x->op[2].reg, x->op[3].reg);
}

static AOp *vec(AIns *x, int i) {
    AOp *o = &x->op[i];
    if (o->k != K_VEC) asm_error(x->cx, o->col, "operand %d of `%s` must be a vector such as `v0.16b`", i + 1, x->mn);
    return o;
}

static void i_vreduce(AIns *x, int op, int b) { // addv smaxv sminv umaxv uminv
    want(x, 2, 2);
    AOp *d = fpr(x, 0), *n = vec(x, 1);
    if (n->arr >= A_2S && n->arr != A_4S) asm_error(x->cx, n->col, "`%s` works on .8b .16b .4h .8h .4s", x->mn);
    if (d->sz != esize_of(n->arr)) asm_error(x->cx, d->col, "the result register must be %c", "bhsd"[n->arr >> 1]);
    a_vreduce(op, n->arr, d->reg, n->reg);
}

static void i_uaddlv(AIns *x, int a, int b) {
    want(x, 2, 2);
    AOp *d = fpr(x, 0), *n = vec(x, 1);
    if (n->arr >= A_2S && n->arr != A_4S) asm_error(x->cx, n->col, "`uaddlv` works on .8b .16b .4h .8h .4s");
    int dsz = esize_of(n->arr) * 2;
    if (d->sz != dsz) asm_error(x->cx, d->col, "the result register must be %c", "bhsd"[__builtin_ctz((unsigned)dsz)]);
    a_raw(0x2e303800u | (uint32_t)(n->arr & 1) << 30 | (uint32_t)(n->arr >> 1) << 22 | (uint32_t)n->reg << 5 | (uint32_t)d->reg,
          sfmt("uaddlv %c%d, v%d.%s", "bhsd"[__builtin_ctz((unsigned)dsz)], d->reg, n->reg, arr_names[n->arr]));
}

static void i_dup(AIns *x, int a, int b) {
    want(x, 2, 2);
    AOp *d = vec(x, 0), *s = &x->op[1];
    if (d->arr == A_1D) bad_ops(x);
    int esz = esize_of(d->arr);
    if (s->k == K_GP) {
        gp(x, 1, false, true);
        if (s->sz != (esz == 8 ? 8 : 4)) asm_error(x->cx, s->col, "the register must be %s", esz == 8 ? "x" : "w");
        a_vdup_gp(d->arr, d->reg, s->reg);
    } else if (s->k == K_ELEM) {
        if (s->sz != esz) asm_error(x->cx, s->col, "the element size does not match the arrangement");
        a_vdup_elem(d->arr, d->reg, s->reg, s->idx);
    } else {
        bad_ops(x);
    }
}

static void i_umov(AIns *x, int sign, int b) { // umov smov
    want(x, 2, 2);
    AOp *d = gp(x, 0, false, true), *s = &x->op[1];
    if (s->k != K_ELEM) bad_ops(x);
    if (sign) {
        if (d->sz != 8 || s->sz > 4) asm_error(x->cx, d->col, "`smov` writes an x register from a b, h or s element");
    } else if (d->sz != (s->sz == 8 ? 8 : 4)) {
        asm_error(x->cx, d->col, "the register must be %s", s->sz == 8 ? "x" : "w");
    }
    a_vmov_to_gp(s->sz, d->reg, s->reg, s->idx, sign);
}

static void i_ins(AIns *x, int a, int b) {
    want(x, 2, 2);
    AOp *d = &x->op[0];
    if (d->k != K_ELEM) bad_ops(x);
    i_mov(x, 0, 0);
}

static void i_movi(AIns *x, int a, int b) { // only the zero forms
    want(x, 2, 2);
    AOp *d = &x->op[0], *s = &x->op[1];
    if (s->k != K_IMM || s->imm != 0) asm_error(x->cx, s->col, "only `movi vN.2d, #0` and `movi dN, #0` are supported");
    if (d->k == K_VEC && d->arr == A_2D) a_vmovi_zero(d->reg, true);
    else if (d->k == K_FP && d->sz == 8) a_vmovi_zero(d->reg, false);
    else bad_ops(x);
}

static void i_vshift(AIns *x, int kind, int b) { // shl ushr sshr
    want(x, 3, 3);
    AOp *d = vec(x, 0), *n = vec(x, 1);
    if (d->arr != n->arr || d->arr == A_1D) bad_ops(x);
    int bits = esize_of(d->arr) * 8;
    int sh = (int)imm(x, 2, kind == A_LSL ? 0 : 1, kind == A_LSL ? bits - 1 : bits)->imm;
    a_vshift_imm(kind, d->arr, d->reg, n->reg, sh);
}

static void i_vext(AIns *x, int a, int b) {
    want(x, 4, 4);
    AOp *d = vec(x, 0), *n = vec(x, 1), *m = vec(x, 2);
    if (d->arr > A_16B || n->arr != d->arr || m->arr != d->arr) asm_error(x->cx, d->col, "`ext` works on .8b or .16b");
    a_vext(d->arr == A_16B, d->reg, n->reg, m->reg, (int)imm(x, 3, 0, d->arr == A_16B ? 15 : 7)->imm);
}

static void i_cmeq(AIns *x, int a, int b) { // cmeq with #0 is a two-register form
    if (x->n == 3 && x->op[2].k == K_IMM && x->op[2].imm == 0) {
        AOp *d = vec(x, 0), *n = vec(x, 1);
        if (d->arr != n->arr || d->arr == A_1D) bad_ops(x);
        a_vop2(A_VCMEQ0, d->arr, d->reg, n->reg);
        return;
    }
    if (!vector3(x)) bad_ops(x);
}

static void i_vec3(AIns *x, int a, int b) {
    if (!vector3(x)) asm_error(x->cx, x->mn_col, "`%s` takes three vector registers", x->mn);
}

static void i_vec2(AIns *x, int a, int b) {
    if (!vector2(x)) asm_error(x->cx, x->mn_col, "`%s` takes two vector registers", x->mn);
}

// ---------------------------------------------------------------- branches inside the block

static void i_b(AIns *x, int a, int b) {
    want(x, 1, 1);
    label(x, 0);
    if (x->cx->emit) a_b(target(x, 0));
}

static void i_bcond(AIns *x, int cc, int b) {
    want(x, 1, 1);
    label(x, 0);
    if (x->cx->emit) a_bcond(cc, target(x, 0));
}

static void i_cbz(AIns *x, int nz, int b) {
    want(x, 2, 2);
    AOp *t = gp(x, 0, false, true);
    label(x, 1);
    if (x->cx->emit) a_cbz(nz, t->sz, t->reg, target(x, 1));
}

static void i_tbz(AIns *x, int nz, int b) {
    want(x, 3, 3);
    AOp *t = gp(x, 0, false, true);
    int bit = (int)imm(x, 1, 0, t->sz * 8 - 1)->imm;
    label(x, 2);
    if (x->cx->emit) a_tbz(nz, t->reg, bit, target(x, 2));
}

static void i_adr(AIns *x, int a, int b) {
    want(x, 2, 2);
    AOp *d = gpw(x, 0, 8);
    label(x, 1);
    if (x->cx->emit) a_adr_label(d->reg, target(x, 1));
    else a_raw(0x10000000u, "adr"); // (the right size, for the check)
}

static void i_forbid(AIns *x, int a, int b) {
    asm_error(x->cx, x->mn_col, "`%s` would leave the asm block or the function; it is not allowed in inline assembly", x->mn);
}

// ---------------------------------------------------------------- the mnemonic table

typedef struct {
    const char *name;
    void (*f)(AIns *, int, int);
    int a, b;
} ADef;

static const ADef defs[] = {
    {"mov", i_mov}, {"movz", i_movw, A_MOVZ}, {"movn", i_movw, A_MOVN}, {"movk", i_movw, A_MOVK},
    {"add", i_addsub, A_ADD, 0}, {"adds", i_addsub, A_ADDS, 0}, {"sub", i_addsub, A_SUB, 0}, {"subs", i_addsub, A_SUBS, 0},
    {"cmp", i_addsub, A_SUBS, 1}, {"cmn", i_addsub, A_ADDS, 1}, {"neg", i_neg, A_SUB}, {"negs", i_neg, A_SUBS},
    {"and", i_logic, A_AND, 0}, {"orr", i_logic, A_ORR, 0}, {"eor", i_logic, A_EOR, 0}, {"ands", i_logic, A_ANDS, 0},
    {"bic", i_logic, A_BIC, 0}, {"bics", i_logic, A_BICS, 0}, {"orn", i_logic, A_ORN, 0}, {"eon", i_logic, A_EON, 0},
    {"tst", i_logic, A_ANDS, 1}, {"mvn", i_mvn}, {"not", i_vec2},
    {"adc", i_adc, 0, 0}, {"adcs", i_adc, 0, 1}, {"sbc", i_adc, 1, 0}, {"sbcs", i_adc, 1, 1},
    {"mul", i_mul, 0}, {"mneg", i_mul, 1}, {"madd", i_madd, 0}, {"msub", i_madd, 1}, {"mla", i_vec3}, {"mls", i_vec3},
    {"smull", i_mull, 1, 0}, {"umull", i_mull, 0, 0}, {"smnegl", i_mull, 1, 1}, {"umnegl", i_mull, 0, 1},
    {"smaddl", i_mull, 1, 0}, {"umaddl", i_mull, 0, 0}, {"smsubl", i_mull, 1, 1}, {"umsubl", i_mull, 0, 1},
    {"smulh", i_mulh, 1}, {"umulh", i_mulh, 0}, {"sdiv", i_div, 1}, {"udiv", i_div, 0},
    {"lsl", i_shift, A_LSL}, {"lsr", i_shift, A_LSR}, {"asr", i_shift, A_ASR}, {"ror", i_shift, A_ROR},
    {"clz", i_dp1, A_CLZ}, {"cls", i_dp1, A_CLS}, {"rbit", i_dp1, A_RBIT}, {"rev", i_dp1, A_REV},
    {"rev16", i_dp1, A_REV16}, {"rev32", i_dp1, A_REV32}, {"rev64", i_vec2},
    {"csel", i_csel, A_CSEL}, {"csinc", i_csel, A_CSINC}, {"csinv", i_csel, A_CSINV}, {"csneg", i_csel, A_CSNEG},
    {"cset", i_cset, 0}, {"csetm", i_cset, 1}, {"cinc", i_cinc, 0}, {"cinv", i_cinc, 1}, {"cneg", i_cinc, 2},
    {"ubfx", i_bfx, 0}, {"sbfx", i_bfx, 1}, {"bfxil", i_bfx, 2}, {"ubfiz", i_bfx, 3}, {"sbfiz", i_bfx, 4}, {"bfi", i_bfx, 5},
    {"sbfm", i_bfm, A_SBFM}, {"bfm", i_bfm, A_BFM}, {"ubfm", i_bfm, A_UBFM}, {"extr", i_extr},
    {"sxtb", i_ext, 1, 1}, {"sxth", i_ext, 2, 1}, {"sxtw", i_ext, 4, 1}, {"uxtb", i_ext, 1, 0}, {"uxth", i_ext, 2, 0},
    {"ccmp", i_ccmp, 0}, {"ccmn", i_ccmp, 1},
    {"ldr", i_ldst, 1, 0}, {"ldrb", i_ldst, 1, 1}, {"ldrh", i_ldst, 1, 2}, {"ldrsb", i_ldst, 2, 1},
    {"ldrsh", i_ldst, 2, 2}, {"ldrsw", i_ldst, 2, 4}, {"str", i_ldst, 0, 0}, {"strb", i_ldst, 0, 1}, {"strh", i_ldst, 0, 2},
    {"ldur", i_ldst, 1, 0x100}, {"ldurb", i_ldst, 1, 0x101}, {"ldurh", i_ldst, 1, 0x102}, {"ldursb", i_ldst, 2, 0x101},
    {"ldursh", i_ldst, 2, 0x102}, {"ldursw", i_ldst, 2, 0x104}, {"stur", i_ldst, 0, 0x100}, {"sturb", i_ldst, 0, 0x101},
    {"sturh", i_ldst, 0, 0x102},
    {"ldp", i_ldp, 1, 0}, {"stp", i_ldp, 0, 0}, {"ldpsw", i_ldp, 1, 1},
    {"mrs", i_mrs, 0}, {"msr", i_mrs, 1}, {"dmb", i_barrier, 0}, {"dsb", i_barrier, 1}, {"isb", i_barrier, 2},
    {"nop", i_hint, 0}, {"yield", i_hint, 1}, {"wfe", i_hint, 2}, {"wfi", i_hint, 3}, {"sev", i_hint, 4},
    {"sevl", i_hint, 5}, {"clrex", i_hint, -1},
    {"svc", i_exc, 0}, {"brk", i_exc, 1}, {"udf", i_exc, 2}, {"dc", i_cache, 0}, {"ic", i_cache, 1},
    {"crc32b", i_crc, 0, 0}, {"crc32h", i_crc, 0, 1}, {"crc32w", i_crc, 0, 2}, {"crc32x", i_crc, 0, 3},
    {"crc32cb", i_crc, 1, 0}, {"crc32ch", i_crc, 1, 1}, {"crc32cw", i_crc, 1, 2}, {"crc32cx", i_crc, 1, 3},
    {"fmov", i_fmov}, {"fadd", i_fop2, A_FADD}, {"fsub", i_fop2, A_FSUB}, {"fmul", i_fop2, A_FMUL},
    {"fdiv", i_fop2, A_FDIV}, {"fmax", i_fop2, A_FMAX}, {"fmin", i_fop2, A_FMIN}, {"fmaxnm", i_fop2, A_FMAXNM},
    {"fminnm", i_fop2, A_FMINNM}, {"fnmul", i_fop2, A_FNMUL},
    {"fabs", i_fop1, A_FABS}, {"fneg", i_fop1, A_FNEG}, {"fsqrt", i_fop1, A_FSQRT}, {"frintn", i_fop1, A_FRINTN},
    {"frintp", i_fop1, A_FRINTP}, {"frintm", i_fop1, A_FRINTM}, {"frintz", i_fop1, A_FRINTZ},
    {"frinta", i_fop1, A_FRINTA}, {"frintx", i_fop1, A_FRINTX}, {"frinti", i_fop1, A_FRINTI},
    {"fcmp", i_fcmp, 0}, {"fcmpe", i_fcmp, 1}, {"fccmp", i_fccmp}, {"fcsel", i_fcsel}, {"fcvt", i_fcvt},
    {"scvtf", i_fcvtint, A_SCVTF}, {"ucvtf", i_fcvtint, A_UCVTF}, {"fcvtzs", i_fcvtint, A_FCVTZS},
    {"fcvtzu", i_fcvtint, A_FCVTZU}, {"fcvtns", i_fcvtint, A_FCVTNS}, {"fcvtnu", i_fcvtint, A_FCVTNU},
    {"fcvtps", i_fcvtint, A_FCVTPS}, {"fcvtpu", i_fcvtint, A_FCVTPU}, {"fcvtms", i_fcvtint, A_FCVTMS},
    {"fcvtmu", i_fcvtint, A_FCVTMU}, {"fcvtas", i_fcvtint, A_FCVTAS}, {"fcvtau", i_fcvtint, A_FCVTAU},
    {"fmadd", i_fmadd, A_FMADD}, {"fmsub", i_fmadd, A_FMSUB}, {"fnmadd", i_fmadd, A_FNMADD}, {"fnmsub", i_fmadd, A_FNMSUB},
    {"addv", i_vreduce, A_VADDV}, {"smaxv", i_vreduce, A_VSMAXV}, {"sminv", i_vreduce, A_VSMINV},
    {"umaxv", i_vreduce, A_VUMAXV}, {"uminv", i_vreduce, A_VUMINV}, {"uaddlv", i_uaddlv},
    {"cnt", i_vec2}, {"abs", i_vec2}, {"dup", i_dup}, {"umov", i_umov, 0}, {"smov", i_umov, 1}, {"ins", i_ins},
    {"movi", i_movi}, {"shl", i_vshift, A_LSL}, {"ushr", i_vshift, A_LSR}, {"sshr", i_vshift, A_ASR}, {"ext", i_vext},
    {"cmeq", i_cmeq}, {"cmgt", i_vec3}, {"cmge", i_vec3}, {"cmhi", i_vec3}, {"cmhs", i_vec3}, {"smax", i_vec3},
    {"smin", i_vec3}, {"umax", i_vec3}, {"umin", i_vec3}, {"addp", i_vec3}, {"sshl", i_vec3}, {"ushl", i_vec3},
    {"bsl", i_vec3}, {"bit", i_vec3}, {"bif", i_vec3}, {"fmla", i_vec3}, {"fmls", i_vec3}, {"faddp", i_vec3},
    {"fcmeq", i_vec3}, {"fcmge", i_vec3}, {"fcmgt", i_vec3}, {"zip1", i_vec3}, {"zip2", i_vec3}, {"uzp1", i_vec3},
    {"uzp2", i_vec3}, {"trn1", i_vec3}, {"trn2", i_vec3},
    {"b", i_b}, {"cbz", i_cbz, 0}, {"cbnz", i_cbz, 1}, {"tbz", i_tbz, 0}, {"tbnz", i_tbz, 1}, {"adr", i_adr},
    {"bl", i_forbid}, {"blr", i_forbid}, {"br", i_forbid}, {"ret", i_forbid}, {"eret", i_forbid},
    {"hvc", i_forbid}, {"smc", i_forbid}, {"adrp", i_forbid},
};

static void a64_line(AsmCtx *cx) {
    AIns x = {.cx = cx};
    AsmTok *t = asm_next(cx);
    if (t->kind != AT_IDENT) asm_error(cx, t->col, "expected an instruction%s", asm_found(t));
    x.mn = t->text;
    x.mn_col = t->col;
    if (asm_peek(cx)->kind != AT_END) {
        for (;;) {
            if (x.n == MAXOPS) asm_error(cx, asm_peek(cx)->col, "too many operands");
            x.op[x.n++] = parse_operand(cx);
            if (!asm_punct(cx, ',')) break;
        }
        AsmTok *e = asm_peek(cx);
        if (e->kind != AT_END) asm_error(cx, e->col, "unexpected text after the operands%s", asm_found(e));
    }
    if (strncmp(x.mn, "b.", 2) == 0) { // b.eq label
        static const char *names[] = {"eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"};
        int cc = -1;
        for (int k = 0; k < 16; k++)
            if (strcmp(x.mn + 2, names[k]) == 0) cc = k;
        if (strcmp(x.mn + 2, "cs") == 0) cc = A_HS;
        if (strcmp(x.mn + 2, "cc") == 0) cc = A_LO;
        if (cc < 0 || cc == A_NV) asm_error(cx, x.mn_col, "unknown condition in `%s`", t->orig);
        i_bcond(&x, cc, 0);
        return;
    }
    for (size_t i = 0; i < sizeof excl / sizeof *excl; i++)
        if (strcmp(excl[i].name, x.mn) == 0) {
            i_excl(&x, &excl[i]);
            return;
        }
    for (size_t i = 0; i < sizeof defs / sizeof *defs; i++)
        if (strcmp(defs[i].name, x.mn) == 0) {
            defs[i].f(&x, defs[i].a, defs[i].b);
            return;
        }
    if (i_atomic(&x) || i_atomic_store(&x)) return;
    asm_error(cx, x.mn_col, "unknown or unsupported instruction `%s`", t->orig);
}

// ---------------------------------------------------------------- registers for gen.c

static bool a64_reg_name(const char *name, int *cls, int *reg) {
    char low[16];
    size_t n = strlen(name);
    if (n >= sizeof low) return false;
    for (size_t i = 0; i <= n; i++) low[i] = (char)(name[i] >= 'A' && name[i] <= 'Z' ? name[i] + 32 : name[i]);
    int sz, arr, esz;
    if (gp_name(low, reg, &sz)) return *cls = CLS_GP, true;
    if (fp_name(low, reg, &sz)) return *cls = CLS_FP, true;
    if (vec_name(low, reg, &arr, &esz) && arr < 0 && !esz) return *cls = CLS_FP, true;
    return false;
}

static const char *a64_reserved(int cls, int reg) {
    if (cls != CLS_GP) return NULL;
    if (reg == A_SP) return "`sp` is the stack pointer";
    if (reg == A_ZR) return "the zero register holds no value";
    if (reg == 18) return "x18 is the platform register (reserved on macOS)";
    if (reg == 29) return "x29 is the frame pointer";
    return NULL;
}

static const char *a64_reg_str(int cls, int reg) { return cls == CLS_FP ? sfmt("v%d", reg) : a_xname(reg, 8); }

static int a64_standin(int cls, uint64_t used) {
    if (cls == CLS_FP) {
        for (int r = 0; r < 32; r++)
            if (!(used >> (32 + r) & 1)) return r;
        return -1;
    }
    static const int gp_order[] = {0, 1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 8, 16, 17};
    for (size_t i = 0; i < sizeof gp_order / sizeof *gp_order; i++)
        if (!(used >> gp_order[i] & 1)) return gp_order[i];
    return -1;
}

const AsmArchOps asm_a64_ops = {"//", a64_line, a64_reg_name, a64_reserved, a64_reg_str, a64_standin};
