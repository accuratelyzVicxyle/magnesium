// Magnesium compiler - the loop vectorizer: innermost counted loops over arrays become
// 128-bit SIMD loops (OP_V* instructions), for targets that offer them (T->vec_ok).
//
// A loop qualifies when its blocks form one cycle through the header, joined by jumps or by
// bounds checks that leave the loop when they fail, with exactly one other exit, the loop's
// test (only checks may follow it), and every value it computes is one of
//   - an induction variable (`i = i + c`, the only change of i in the loop) or an affine
//     function of them and of loop invariants (indexes, addresses): "affine";
//   - a lane value: loaded from memory that the loop walks element by element (the address
//     advances by the element size every iteration), or computed from lane values and
//     invariants by an operation that has a lane-wise equivalent;
//   - a reduction: s = s op x (op: + - & | ^, integer min/max), read only there.
// All memory accesses must have the same element size W; the vector holds 16 / W lanes.
//
// The loop is versioned, never changed in place:
//      pre -> [checks] --fail--> scalar loop (unchanged)          -> exit
//                |ok
//             vector loop (32 bytes per access per iteration, then 16 more if needed)
//                |
//             reductions finished, induction variables advanced
//                |-- all iterations done --> exit
//                `-- else -----------------> scalar loop (the remaining iterations)
// The run-time checks: the trip count can be computed and is at least the lane count; every
// bounds check of the loop would pass on every iteration (then they can all be dropped);
// accesses through different pointers are far enough apart that doing 16 bytes at a time does
// not change what any load sees. Anything else leaves the loop scalar: the program's
// behaviour never depends on the vectorizer (docs/internals.md, "The vectorizer").
//
// Integer lanes hold only the low W bytes of the 64-bit values of the scalar code. That is
// exact for + - * & | ^ << and for stores of W bytes; operations that look at the high bits
// (>>, comparisons for min/max, reductions without truncation) need the scalar value to be
// the sign or zero extension of its lane, which is tracked per value (EXT_S, EXT_Z).
// Floating-point lanes compute exactly what the scalar instructions compute; floating-point
// reductions are refused (vectorizing them reorders the additions and changes the rounding).
//
// MAGNESIUM_VEC_LOG=1 reports every innermost loop the pass looks at, and why it said no.
#include "backend.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

bool g_no_vectorize;

#define MAX_TERMS 4
#define MAX_ACCESSES 24
#define MAX_RUNTIME_CHECKS 12
#define BIG_LIMIT ((int64_t)1 << 62) // bounds for counters that are not simple i + 1 loops

enum { EXT_S = 1, EXT_Z = 2 }; // the scalar value is the sign / zero extension of its lane

typedef struct {
    int v;
    int64_t c;
} Term;

// root + sum(c * v) + off + k * step, where root is the address of a slot or symbol (or
// nothing), v the value of a vreg on entry to the loop and k the iteration number
typedef struct {
    int slot, sym;
    Term t[MAX_TERMS];
    int nt;
    int64_t off, step;
} Aff;

enum { D_NONE, D_AFF, D_LANE, D_UFLT, D_RED0, D_RED };

typedef struct {
    int kind;
    Aff aff;   // D_AFF (step 0: a loop invariant)
    int vr;    // D_LANE: the vector vreg; D_UFLT: the scalar float vreg (fsize)
    int ext;   // D_LANE integer: EXT_S | EXT_Z
    bool fl;   // D_LANE: float lanes
    int fsize; // D_UFLT: 4 or 8
    int red;   // D_RED0 (the accumulator before its update; red = the vreg), D_RED: reduction index
} Val;

typedef struct {
    int var;      // the accumulator vreg
    int vop;      // OP_VADD, OP_VAND, OP_VOR, OP_VXOR, OP_VMIN, OP_VMAX
    bool sign;    // min/max: signed lanes; also how the reduced lane is extended
    int acc;      // vector accumulator
    int xreg;     // the vreg of the lane operand in the scalar update
    Ins chain[4]; // the scalar update and the copies / extensions after it
    int nchain;
    int ext_size; // an EXT in the chain: its size (0: none)
    int xext;     // EXT_S / EXT_Z of the lane operand
} Red;

typedef struct {
    bool store;
    Aff a; // address at k = 0
    int seq;
    int base; // vreg holding the address at k = 0
} Access;

typedef struct {
    Aff idx, len; // idx at k = 0 (step 1); len invariant
    bool late;    // after the exit test: runs in all iterations but the last
} Check;

// ---- per-loop state
static Val *cur;      // per original vreg: its value in the iteration so far
static int nv0;       // vregs before the analysis
static int *loop_defs, *iv_step;
static bool *is_iv;
static int W;         // element size, 0 until the first access
static Access acc[MAX_ACCESSES];
static int nacc, seq;
static Check checks[8];
static int nchecks;
static Red reds[4];
static int nreds;
static Ins *pend;     // instructions for the block being built (see flush)
static int npend;
static Ins *body;     // the vector loop body
static int nbody;
static Ins *setup;    // vector preheader: splats, accumulators
static int nsetup;
static const char *why;
static int off_vreg; // the byte offset of the vector loop
static const char *src_file;
static int src_line;
static Ins **def_of; // per vreg: its only definition in the function, or NULL
static char *single; // per vreg: SSA-like (one definition, which dominates every use); see find_defs
static int ndef_of;

typedef struct {
    Aff a;
    int v;
} MatCache;
static MatCache *mats;
static int nmats;
typedef struct {
    int src, size, v;
    bool fl;
} SplatCache;
static SplatCache *splats;
static int nsplats;

#define FAIL(msg)                                                                                                     \
    do {                                                                                                              \
        why = (msg);                                                                                                  \
        return false;                                                                                                 \
    } while (0)

static int new_vreg(int cls, bool vec) {
    VReg r = {0};
    r.cls = (uint8_t)cls;
    r.vec = vec;
    r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
    PUSH(F->vregs, F->nvregs, r);
    return F->nvregs - 1;
}

static Ins mk(int op) {
    Ins i = mk_ins(op);
    i.file = src_file, i.line = src_line;
    return i;
}

static void emit_to(Ins **list, int *n, Ins in) { PUSH(*list, *n, in); }
#define EMIT(in) emit_to(&pend, &npend, (in))

// ---------------------------------------------------------------- affine values

static Aff aff_const(int64_t c) {
    Aff a = {-1, -1, {{0}}, 0, c, 0};
    return a;
}

static Aff aff_vreg(int v) {
    Aff a = aff_const(0);
    a.t[0] = (Term){v, 1};
    a.nt = 1;
    return a;
}

static bool small(int64_t c) { return c > -((int64_t)1 << 31) && c < ((int64_t)1 << 31); }

static bool is_const(const Aff *a, int64_t *c) {
    if (a->slot >= 0 || a->sym >= 0 || a->nt || a->step) return false;
    if (c) *c = a->off;
    return true;
}

// x + s * y (s = 1 or -1)
static bool aff_add(Aff *x, const Aff *y, int s) {
    Aff r = *x;
    if (y->slot >= 0 || y->sym >= 0) {
        if (s > 0) {
            if (r.slot >= 0 || r.sym >= 0) return false;
            r.slot = y->slot, r.sym = y->sym;
        } else { // a pointer difference: the roots must cancel
            if (r.slot != y->slot || r.sym != y->sym) return false;
            r.slot = r.sym = -1;
        }
    }
    for (int i = 0; i < y->nt; i++) {
        int j = 0;
        while (j < r.nt && r.t[j].v != y->t[i].v) j++;
        if (j == r.nt) {
            if (r.nt == MAX_TERMS) return false;
            r.t[r.nt++] = (Term){y->t[i].v, 0};
        }
        r.t[j].c += s * y->t[i].c;
        if (!small(r.t[j].c)) return false;
        if (r.t[j].c == 0) r.t[j] = r.t[--r.nt];
    }
    r.off += s * y->off;
    r.step += s * y->step;
    if (!small(r.off) || !small(r.step)) return false;
    *x = r;
    return true;
}

static bool aff_scale(Aff *x, int64_t c) {
    if (x->slot >= 0 || x->sym >= 0) return c == 1;
    if (!small(c)) return false;
    for (int i = 0; i < x->nt; i++)
        if (!small(x->t[i].c *= c)) return false;
    x->off *= c, x->step *= c;
    return small(x->off) && small(x->step);
}

static bool aff_eq(const Aff *x, const Aff *y) {
    if (x->slot != y->slot || x->sym != y->sym || x->nt != y->nt || x->off != y->off || x->step != y->step) return false;
    for (int i = 0; i < x->nt; i++) {
        int j = 0;
        while (j < y->nt && (y->t[j].v != x->t[i].v || y->t[j].c != x->t[i].c)) j++;
        if (j == y->nt) return false;
    }
    return true;
}

// The same object and the same variable parts: then only `off` differs.
static bool same_root(const Aff *x, const Aff *y) {
    Aff a = *x, b = *y;
    a.off = b.off = 0;
    return aff_eq(&a, &b);
}

// A GP vreg holding the value at k = 0 (emitted into pend; cached).
static int mat(const Aff *a0) {
    Aff a = *a0;
    a.step = 0;
    for (int i = 0; i < nmats; i++)
        if (aff_eq(&mats[i].a, &a)) return mats[i].v;
    int r = -1;
    int64_t off = a.off;
    if (a.slot >= 0 || a.sym >= 0) {
        Ins l = mk(OP_LEA);
        l.dst = r = new_vreg(CLS_GP, false);
        l.m.slot = a.slot, l.m.sym = a.sym, l.m.disp = (int32_t)off;
        off = 0;
        EMIT(l);
    }
    for (int i = 0; i < a.nt; i++) {
        int v = a.t[i].v;
        int64_t c = a.t[i].c;
        bool sc = c == 1 || c == 2 || c == 4 || c == 8;
        if (r < 0 && c == 1) {
            r = v;
            continue;
        }
        if (r >= 0 && sc) {
            Ins l = mk(OP_LEA);
            l.dst = new_vreg(CLS_GP, false);
            l.m.base = r, l.m.index = v, l.m.scale = (int)c;
            EMIT(l);
            r = l.dst;
            continue;
        }
        Ins m = mk(OP_MUL);
        m.dst = new_vreg(CLS_GP, false), m.a = v, m.b_imm = true, m.imm = c;
        EMIT(m);
        if (r < 0) {
            r = m.dst;
        } else {
            Ins s = mk(OP_ADD);
            s.dst = new_vreg(CLS_GP, false), s.a = r, s.b = m.dst;
            EMIT(s);
            r = s.dst;
        }
    }
    if (r < 0) {
        Ins im = mk(OP_IMM);
        im.dst = r = new_vreg(CLS_GP, false), im.imm = off;
        EMIT(im);
    } else if (off) {
        Ins s = mk(OP_ADD);
        s.dst = new_vreg(CLS_GP, false), s.a = r, s.b_imm = true, s.imm = off;
        EMIT(s);
        r = s.dst;
    }
    MatCache e = {a, r};
    PUSH(mats, nmats, e);
    return r;
}

static int imm_vreg(int64_t c) {
    Aff a = aff_const(c);
    return mat(&a);
}

// ---------------------------------------------------------------- values

static Val v_aff(Aff a) {
    Val v = {0};
    v.kind = D_AFF, v.aff = a;
    return v;
}

// An invariant address or offset, expressed through what defines it outside the loop, so that
// accesses through different copies of one base are seen to share it (m[0][i] and m[1][i] with
// both row addresses hoisted). Only through vregs with a single definition: their values cannot
// differ between that definition and the loop.
static bool mem_aff(Mem m, Aff *out);
static int expand_depth;

static Aff expand(int v) {
    Aff self = aff_vreg(v);
    Ins *d = v < ndef_of && single[v] ? def_of[v] : NULL;
    if (!d || expand_depth > 4) return self;
    Aff r = self;
    expand_depth++;
    if (d->op == OP_IMM) {
        r = aff_const(d->imm);
    } else if (d->op == OP_LEA) {
        bool ok = (d->m.base < 0 || single[d->m.base]) && (d->m.index < 0 || single[d->m.index]);
        if (!ok || !mem_aff(d->m, &r) || r.step) r = self;
    } else if (d->op == OP_ADD && d->b_imm && !d->b_mem && single[d->a]) {
        r = expand(d->a);
        Aff c = aff_const(d->imm);
        if (!aff_add(&r, &c, 1)) r = self;
    }
    expand_depth--;
    return r;
}

static Val get(int v) {
    if (v >= nv0 || !loop_defs[v]) { // defined outside the loop: invariant
        Val r = {0};
        if (F->vregs[v].cls == CLS_GP) {
            return v_aff(expand(v));
        }
        r.kind = D_UFLT, r.vr = v, r.fsize = 0;
        return r;
    }
    if (cur[v].kind != D_NONE) return cur[v];
    Val r = {0};
    if (is_iv[v]) { // its value at the start of the iteration
        Aff a = aff_vreg(v);
        a.step = iv_step[v];
        return v_aff(a);
    }
    r.kind = D_RED0, r.red = v; // carried from the previous iteration: only a reduction may do that
    return r;
}

// What the 64-bit value of an invariant tells about its low W bytes.
static int uniform_ext(const Aff *a) {
    if (W == 8) return EXT_S | EXT_Z;
    int bits = 8 * W, e = 0;
    int64_t c;
    if (is_const(a, &c)) {
        if (c >= -((int64_t)1 << (bits - 1)) && c < ((int64_t)1 << (bits - 1))) e |= EXT_S;
        if (c >= 0 && c < ((int64_t)1 << bits)) e |= EXT_Z;
        return e;
    }
    if (a->nt != 1 || a->t[0].c != 1 || a->off || a->step || a->slot >= 0 || a->sym >= 0) return 0;
    int v = a->t[0].v;
    Ins *d = v < ndef_of ? def_of[v] : NULL;
    if (!d || (d->op != OP_LOAD && d->op != OP_EXT) || d->b_mem || d->size > W) return 0;
    if (d->size < W) return d->sign ? EXT_S : EXT_S | EXT_Z;
    return d->sign ? EXT_S : EXT_Z;
}

static int val_ext(const Val *v) {
    if (W == 8) return EXT_S | EXT_Z;
    if (v->kind == D_LANE) return v->ext;
    if (v->kind == D_AFF) return uniform_ext(&v->aff);
    return 0;
}

static bool val_same(const Val *x, const Val *y) {
    if (x->kind != y->kind) return false;
    switch (x->kind) {
    case D_AFF: return aff_eq(&x->aff, &y->aff);
    case D_LANE: return x->vr == y->vr;
    case D_UFLT: return x->vr == y->vr;
    case D_RED0: case D_RED: return x->red == y->red;
    default: return false;
    }
}

static bool ok_vec(Ins *in) { return T->vec_ok(in); }

// Run-time guards: invariants that must equal the extension of their low W bytes.
typedef struct {
    Aff a;
    bool sign;
} Fit;
static Fit fits[8];
static int nfits;

static int assume_ext(const Val *v, int lane_ext, bool signed_cc) {
    if (v->aff.step || is_const(&v->aff, NULL) || nfits == 8 || !lane_ext) return 0;
    int want = signed_cc ? (lane_ext & EXT_S ? EXT_S : EXT_Z) : (lane_ext & EXT_Z ? EXT_Z : EXT_S);
    fits[nfits++] = (Fit){v->aff, want == EXT_S};
    return want;
}

// The vector vreg for an operand: a lane value, or an invariant splatted into every lane.
static int as_vec(const Val *v, bool want_float) {
    if (v->kind == D_LANE) return v->vr;
    int src;
    bool fl;
    if (v->kind == D_AFF) {
        if (v->aff.step) return -1; // the induction variable itself as data: not supported
        if (want_float) return -1;
        src = mat(&v->aff), fl = false;
    } else if (v->kind == D_UFLT) {
        if (!want_float || (v->fsize && v->fsize != W)) return -1;
        src = v->vr, fl = true;
    } else {
        return -1;
    }
    for (int i = 0; i < nsplats; i++)
        if (splats[i].src == src && splats[i].size == W && splats[i].fl == fl) return splats[i].v;
    Ins s = mk(OP_VSPLAT);
    s.dst = new_vreg(CLS_FP, true), s.a = src, s.size = (uint8_t)W;
    if (!ok_vec(&s)) return -1;
    emit_to(&setup, &nsetup, s);
    SplatCache e = {src, W, s.dst, fl};
    PUSH(splats, nsplats, e);
    return s.dst;
}

static Val lane_op(int op, int a, int b, int size, bool sign, int ext, bool fl, bool *ok) {
    Ins in = mk(op);
    in.dst = new_vreg(CLS_FP, true), in.a = a, in.b = b, in.size = (uint8_t)size, in.sign = sign;
    Val r = {0};
    *ok = a >= 0 && (b >= 0 || op == OP_VFSQRT) && ok_vec(&in);
    if (!*ok) return r;
    emit_to(&body, &nbody, in);
    r.kind = D_LANE, r.vr = in.dst, r.ext = ext, r.fl = fl;
    return r;
}

static Val lane_shift(int op, int a, int64_t n, int ext, bool *ok) {
    Ins in = mk(op);
    in.dst = new_vreg(CLS_FP, true), in.a = a, in.b_imm = true, in.imm = n, in.size = (uint8_t)W;
    Val r = {0};
    *ok = a >= 0 && n >= 0 && n < 8 * W && ok_vec(&in);
    if (!*ok) return r;
    emit_to(&body, &nbody, in);
    r.kind = D_LANE, r.vr = in.dst, r.ext = ext;
    return r;
}

static bool set_width(int size) {
    if (!W) W = size;
    return W == size;
}

// The affine address of a memory operand.
static bool mem_aff(Mem m, Aff *out) {
    Aff a = aff_const(m.disp);
    if (m.slot >= 0) a.slot = m.slot;
    else if (m.sym >= 0) a.sym = m.sym;
    else {
        Val b = get(m.base);
        if (b.kind != D_AFF || !aff_add(&a, &b.aff, 1)) return false;
    }
    if (m.index >= 0) {
        Val x = get(m.index);
        if (x.kind != D_AFF) return false;
        Aff t = x.aff;
        if (!aff_scale(&t, m.scale) || !aff_add(&a, &t, 1)) return false;
    }
    *out = a;
    return true;
}

static int add_access(bool store, const Aff *a) {
    if (nacc == MAX_ACCESSES) return -1;
    Access e = {store, *a, seq++, -1};
    e.a.step = 0;
    e.base = mat(&e.a);
    acc[nacc++] = e;
    return e.base;
}

static Mem vec_mem(int base) {
    Mem m = {base, off_vreg, 1, 0, -1, -1};
    return m;
}

// ---------------------------------------------------------------- reductions

// `in` reads the accumulator r (D_RED0) and the lane value x: start reduction r.
static bool start_reduction(Ins *in, int var, int vop, bool sign, const Val *x, int xreg) {
    for (int i = 0; i < nreds; i++)
        if (reds[i].var == var) FAIL("an accumulator is read twice in one iteration");
    if (nreds == 4) FAIL("too many reductions");
    if (x->kind != D_LANE || x->fl) FAIL("reduction of something that is not an integer lane value");
    if (in->dst < 0 || in->dst >= nv0) FAIL("reduction result");
    Red r = {0};
    r.var = var, r.vop = vop, r.xreg = xreg, r.xext = val_ext(x);
    // how the combined lane becomes a 64-bit value again: like the lane operand (& | ^),
    // or as compared (min / max: the comparison and the extension must agree)
    if (vop == OP_VADD) sign = false;
    else if (vop == OP_VAND || vop == OP_VOR || vop == OP_VXOR) sign = (r.xext & EXT_S) != 0;
    else if (W < 8 && !(sign ? (r.xext & EXT_S) : (r.xext & EXT_Z))) FAIL("unsigned min / max of signed values");
    r.sign = sign;
    r.chain[r.nchain++] = *in;
    r.acc = new_vreg(CLS_FP, true);
    // the accumulator starts as the identity of the operation in every lane
    int64_t id = 0;
    int bits = 8 * W;
    if (vop == OP_VAND) id = -1;
    else if (vop == OP_VMIN) id = sign ? (W == 8 ? INT64_MAX : ((int64_t)1 << (bits - 1)) - 1) : -1;
    else if (vop == OP_VMAX) id = sign ? (W == 8 ? INT64_MIN : -((int64_t)1 << (bits - 1))) : 0;
    Ins s = mk(OP_VSPLAT);
    s.dst = r.acc, s.a = imm_vreg(id), s.size = (uint8_t)W;
    if (!ok_vec(&s)) FAIL("target: splat");
    emit_to(&setup, &nsetup, s);
    Ins u = mk(vop);
    u.dst = r.acc, u.a = r.acc, u.b = x->vr, u.size = (uint8_t)W, u.sign = sign;
    if (!ok_vec(&u)) FAIL("target: reduction operation");
    emit_to(&body, &nbody, u);
    Ins rd = mk(OP_VREDUCE);
    rd.dst = 0, rd.a = 0, rd.size = (uint8_t)W, rd.sign = sign;
    rd.cc = (uint8_t)(vop == OP_VADD ? OP_ADD : vop == OP_VAND ? OP_AND : vop == OP_VOR ? OP_OR : vop == OP_VXOR ? OP_XOR : vop);
    if (!ok_vec(&rd)) FAIL("target: horizontal reduction");
    reds[nreds] = r;
    cur[in->dst].kind = D_RED, cur[in->dst].red = nreds;
    nreds++;
    return true;
}

// ---------------------------------------------------------------- one instruction of the body

static bool vec_ins(Ins *in) {
    Val A, B, X;
    bool ok = true;
    int d = in->dst;
    if (d >= nv0) FAIL("new vreg");
    switch (in->op) {
    case OP_IMM: cur[d] = v_aff(aff_const(in->imm)); return true;
    case OP_FIMM: {
        Ins f = *in;
        f.dst = new_vreg(CLS_FP, false);
        EMIT(f);
        Val v = {0};
        v.kind = D_UFLT, v.vr = f.dst, v.fsize = in->size;
        cur[d] = v;
        return true;
    }
    case OP_MOV:
        A = get(in->a);
        if (A.kind == D_RED0) FAIL("accumulator copied");
        if (A.kind == D_RED) {
            Red *r = &reds[A.red];
            if (r->nchain == 4) FAIL("long reduction chain");
            r->chain[r->nchain++] = *in;
        }
        cur[d] = A;
        return true;
    case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR: {
        if (in->b_mem) FAIL("folded load");
        A = get(in->a);
        B = in->b_imm ? v_aff(aff_const(in->imm)) : get(in->b);
        int op = in->op;
        if (A.kind == D_RED || B.kind == D_RED) FAIL("reduction value used twice");
        if (A.kind == D_RED0 || B.kind == D_RED0) {
            int vop = op == OP_ADD || op == OP_SUB ? OP_VADD : op == OP_AND ? OP_VAND : op == OP_OR ? OP_VOR : op == OP_XOR ? OP_VXOR : -1;
            bool left = A.kind == D_RED0;
            if (vop < 0 || (op == OP_SUB && !left) || (A.kind == D_RED0 && B.kind == D_RED0)) FAIL("not a reduction");
            Val x = left ? B : A;
            return start_reduction(in, left ? A.red : B.red, vop, false, &x, left ? in->b : in->a);
        }
        if (A.kind == D_AFF && B.kind == D_AFF) {
            Aff r = A.aff;
            int64_t c;
            if (op == OP_ADD || op == OP_SUB) {
                if (!aff_add(&r, &B.aff, op == OP_ADD ? 1 : -1)) FAIL("address arithmetic");
            } else if (op == OP_MUL && is_const(&B.aff, &c)) {
                if (!aff_scale(&r, c)) FAIL("address arithmetic");
            } else if (op == OP_MUL && is_const(&A.aff, &c)) {
                r = B.aff;
                if (!aff_scale(&r, c)) FAIL("address arithmetic");
            } else if (op == OP_SHL && is_const(&B.aff, &c) && c >= 0 && c < 31) {
                if (!aff_scale(&r, (int64_t)1 << c)) FAIL("address arithmetic");
            } else if (is_const(&A.aff, NULL) && is_const(&B.aff, NULL)) {
                FAIL("constant arithmetic left in the loop");
            } else {
                FAIL("non-affine integer arithmetic on induction variables or invariants");
            }
            cur[d] = v_aff(r);
            return true;
        }
        if (A.kind != D_LANE && B.kind != D_LANE) FAIL("unsupported operands");
        if ((A.kind == D_LANE && A.fl) || (B.kind == D_LANE && B.fl)) FAIL("integer operation on float lanes");
        if (op == OP_SHL || op == OP_SHR || op == OP_SAR) {
            int64_t n;
            if (A.kind != D_LANE || B.kind != D_AFF || !is_const(&B.aff, &n)) FAIL("shift by a variable");
            int e = val_ext(&A);
            if (op == OP_SHL) cur[d] = lane_shift(OP_VSHL, A.vr, n, 0, &ok);
            else if (op == OP_SHR && (e & EXT_Z)) cur[d] = lane_shift(OP_VSHR, A.vr, n, EXT_Z, &ok);
            else if (op == OP_SAR && (e & EXT_S)) cur[d] = lane_shift(OP_VSAR, A.vr, n, EXT_S, &ok);
            else FAIL("right shift of a value without known extension");
            if (!ok) FAIL("target: vector shift");
            if (W == 8) cur[d].ext = EXT_S | EXT_Z;
            return true;
        }
        int va = as_vec(&A, false), vb = as_vec(&B, false);
        int vop = op == OP_ADD ? OP_VADD : op == OP_SUB ? OP_VSUB : op == OP_MUL ? OP_VMUL : op == OP_AND ? OP_VAND : op == OP_OR ? OP_VOR : OP_VXOR;
        int e = (op == OP_AND || op == OP_OR || op == OP_XOR) ? val_ext(&A) & val_ext(&B) : 0;
        if (op == OP_AND && ((val_ext(&A) | val_ext(&B)) & EXT_Z)) e |= (val_ext(&A) & EXT_Z) || (val_ext(&B) & EXT_Z) ? EXT_Z : 0;
        if (W == 8) e = EXT_S | EXT_Z;
        cur[d] = lane_op(vop, va, vb, W, false, e, false, &ok);
        if (!ok) FAIL(op == OP_MUL ? "target: no vector multiply of this width" : "target: vector integer operation");
        return true;
    }
    case OP_NEG: case OP_NOT: {
        A = get(in->a);
        if (A.kind == D_AFF) {
            Aff r = A.aff;
            if (in->op == OP_NOT || !aff_scale(&r, -1)) FAIL("not on an induction variable");
            cur[d] = v_aff(r);
            return true;
        }
        if (A.kind != D_LANE || A.fl) FAIL("negation of something else");
        Val k = v_aff(aff_const(in->op == OP_NEG ? 0 : -1));
        int vk = as_vec(&k, false);
        int e = in->op == OP_NOT ? A.ext & EXT_S : 0;
        if (W == 8) e = EXT_S | EXT_Z;
        cur[d] = in->op == OP_NEG ? lane_op(OP_VSUB, vk, A.vr, W, false, e, false, &ok) : lane_op(OP_VXOR, A.vr, vk, W, false, e, false, &ok);
        if (!ok) FAIL("target: negation");
        return true;
    }
    case OP_EXT: {
        A = get(in->a);
        if (A.kind == D_RED) {
            Red *r = &reds[A.red];
            if (r->nchain == 4 || r->ext_size) FAIL("long reduction chain");
            r->chain[r->nchain++] = *in;
            r->ext_size = in->size;
            cur[d] = A;
            return true;
        }
        if (A.kind != D_LANE || A.fl) FAIL("extension of something that is not a lane value");
        Val r = A;
        if (in->size == W) r.ext = in->sign ? EXT_S : EXT_Z;
        else if (in->size > W && in->sign && (A.ext & EXT_S)) r.ext = EXT_S;
        else if (in->size > W && (A.ext & EXT_Z)) r.ext = EXT_Z;
        else FAIL("widening or narrowing conversion");
        if (W == 8) r.ext = EXT_S | EXT_Z;
        cur[d] = r;
        return true;
    }
    case OP_SELECT: { // integer min / max
        if (in->b_mem || (in->a >= 0 && F->vregs[in->a].cls != CLS_GP)) FAIL("select");
        A = get(in->a);
        B = in->b_imm ? v_aff(aff_const(in->imm)) : get(in->b);
        X = get(in->args[0]);
        Val Y = get(in->args[1]);
        bool ab = val_same(&X, &A) && val_same(&Y, &B), ba = val_same(&X, &B) && val_same(&Y, &A);
        if (!ab && !ba) FAIL("select that is not min / max");
        int cc = in->cc;
        bool lt = cc == CC_LT || cc == CC_LE || cc == CC_B || cc == CC_BE;
        bool gt = cc == CC_GT || cc == CC_GE || cc == CC_A || cc == CC_AE;
        if (!lt && !gt) FAIL("select on == / !=");
        bool is_min = lt == ab;
        bool signed_cc = cc == CC_LT || cc == CC_LE || cc == CC_GT || cc == CC_GE;
        if (A.kind == D_RED0 || B.kind == D_RED0) {
            Val x = A.kind == D_RED0 ? B : A;
            int e = val_ext(&x);
            bool sg;
            if (signed_cc && (e & EXT_S)) sg = true;
            else if (!signed_cc && e) sg = false;
            else if (signed_cc && (e & EXT_Z)) sg = false;
            else FAIL("min / max of values without known extension");
            int xreg = A.kind == D_RED0 ? in->b : in->a;
            if (xreg < 0) FAIL("min / max with a constant");
            return start_reduction(in, A.kind == D_RED0 ? A.red : B.red, is_min ? OP_VMIN : OP_VMAX, sg, &x, xreg);
        }
        if (A.kind == D_RED || B.kind == D_RED) FAIL("reduction value used twice");
        int ea = val_ext(&A), eb = val_ext(&B);
        // an invariant whose extension is not known: check at run time that it fits the lanes
        if (A.kind == D_LANE && B.kind == D_AFF && !(ea & eb)) eb = assume_ext(&B, ea, signed_cc);
        if (B.kind == D_LANE && A.kind == D_AFF && !(ea & eb)) ea = assume_ext(&A, eb, signed_cc);
        int e = ea & eb;
        bool sg;
        if (signed_cc && (e & EXT_S)) sg = true;
        else if (!signed_cc && e) sg = false;
        else if (signed_cc && (e & EXT_Z)) sg = false;
        else FAIL("min / max of values without known extension");
        if (A.kind != D_LANE && B.kind != D_LANE) FAIL("select of invariants");
        int va = as_vec(&A, false), vb = as_vec(&B, false);
        cur[d] = lane_op(is_min ? OP_VMIN : OP_VMAX, va, vb, W, sg, e, false, &ok);
        if (!ok) FAIL("target: no vector min / max of this width");
        return true;
    }
    case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV: {
        if (in->b_mem) FAIL("folded load");
        A = get(in->a);
        if (in->b_imm) {
            Ins f = mk(OP_FIMM);
            f.dst = new_vreg(CLS_FP, false), f.fimm = in->fimm, f.size = in->size;
            EMIT(f);
            B = (Val){0};
            B.kind = D_UFLT, B.vr = f.dst, B.fsize = in->size;
        } else {
            B = get(in->b);
        }
        if (A.kind == D_RED0 || B.kind == D_RED0) FAIL("floating-point reduction (would change the rounding)");
        if (in->size != W) FAIL("float width differs from the element size");
        if (A.kind != D_LANE && B.kind != D_LANE) FAIL("float arithmetic on invariants");
        int va = as_vec(&A, true), vb = as_vec(&B, true);
        int vop = in->op == OP_FADD ? OP_VFADD : in->op == OP_FSUB ? OP_VFSUB : in->op == OP_FMUL ? OP_VFMUL : OP_VFDIV;
        cur[d] = lane_op(vop, va, vb, W, false, 0, true, &ok);
        if (!ok) FAIL("target: vector float operation");
        return true;
    }
    case OP_FNEG: case OP_FSQRT: {
        if (in->b_mem) FAIL("folded load");
        A = get(in->a);
        if (A.kind != D_LANE || !A.fl || in->size != W) FAIL("float operation on something else");
        if (in->op == OP_FSQRT) {
            cur[d] = lane_op(OP_VFSQRT, A.vr, -1, W, false, 0, true, &ok);
        } else { // flip the sign bits
            Val k = v_aff(aff_const(W == 8 ? INT64_MIN : (int64_t)0x80000000));
            cur[d] = lane_op(OP_VXOR, A.vr, as_vec(&k, false), W, false, 0, true, &ok);
        }
        if (!ok) FAIL("target: vector float operation");
        return true;
    }
    case OP_LOAD: {
        Aff a;
        if (!mem_aff(in->m, &a)) FAIL("load address is not affine");
        if (!set_width(in->size)) FAIL("elements of different sizes");
        if (a.step != in->size) FAIL(a.step ? "load is not contiguous" : "loop-invariant load left in the loop");
        int base = add_access(false, &a);
        if (base < 0) FAIL("too many memory accesses");
        Ins l = mk(OP_VLOAD);
        l.dst = new_vreg(CLS_FP, true), l.m = vec_mem(base), l.size = (uint8_t)W;
        if (!ok_vec(&l)) FAIL("target: vector load");
        emit_to(&body, &nbody, l);
        Val v = {0};
        v.kind = D_LANE, v.vr = l.dst;
        v.fl = F->vregs[d].cls == CLS_FP;
        v.ext = W == 8 ? EXT_S | EXT_Z : in->sign ? EXT_S : EXT_Z;
        cur[d] = v;
        return true;
    }
    case OP_STORE: {
        Aff a;
        if (!mem_aff(in->m, &a)) FAIL("store address is not affine");
        if (!set_width(in->size)) FAIL("elements of different sizes");
        if (a.step != in->size) FAIL("store is not contiguous");
        int vv;
        if (in->b_imm) {
            Val k = v_aff(aff_const(in->imm));
            vv = as_vec(&k, false);
        } else {
            A = get(in->a);
            if (A.kind == D_RED0 || A.kind == D_RED) FAIL("accumulator stored");
            bool fl = F->vregs[in->a].cls == CLS_FP;
            vv = as_vec(&A, fl);
        }
        if (vv < 0) FAIL("stored value");
        int base = add_access(true, &a);
        if (base < 0) FAIL("too many memory accesses");
        Ins s = mk(OP_VSTORE);
        s.a = vv, s.m = vec_mem(base), s.size = (uint8_t)W;
        if (!ok_vec(&s)) FAIL("target: vector store");
        emit_to(&body, &nbody, s);
        return true;
    }
    case OP_LEA: {
        Aff a;
        if (!mem_aff(in->m, &a)) FAIL("address is not affine");
        cur[d] = v_aff(a);
        return true;
    }
    default: FAIL("unsupported operation in the loop");
    }
}

// ---------------------------------------------------------------- one loop

typedef struct {
    int cc;       // continue while  X cc Y
    Aff x, y;     // x at k = 0 (affine, step s), y invariant
    int64_t s;
} ExitTest;

static int ilog2(int64_t v) {
    int n = 0;
    while (((int64_t)1 << n) < v) n++;
    return n;
}

static int cc_swap(int cc) {
    switch (cc) {
    case CC_LT: return CC_GT;
    case CC_LE: return CC_GE;
    case CC_GT: return CC_LT;
    case CC_GE: return CC_LE;
    case CC_B: return CC_A;
    case CC_BE: return CC_AE;
    case CC_A: return CC_B;
    case CC_AE: return CC_BE;
    default: return cc;
    }
}

static int cc_invert(int cc) {
    static const int inv[] = {[CC_EQ] = CC_NE, [CC_NE] = CC_EQ, [CC_LT] = CC_GE, [CC_GE] = CC_LT, [CC_LE] = CC_GT,
                              [CC_GT] = CC_LE, [CC_B] = CC_AE,  [CC_AE] = CC_B,  [CC_BE] = CC_A,  [CC_A] = CC_BE};
    return inv[cc];
}

// The condition under which `br` continues to block `cont`, as  X cc Y  with X advancing and Y fixed.
static bool branch_cond(Ins *br, int cont, int *cc, Aff *x, Aff *y) {
    if (br->op != OP_BR || br->b_mem || br->a < 0) return false;
    int c = br->cc;
    if (c == CC_TZ || c == CC_TNZ) return false;
    if (br->t2 == cont) c = cc_invert(c);
    Val A = get(br->a), B = br->b_imm ? v_aff(aff_const(br->imm)) : get(br->b);
    if (A.kind != D_AFF || B.kind != D_AFF) return false;
    if (B.aff.step && !A.aff.step) {
        Val t = A;
        A = B, B = t;
        c = cc_swap(c);
    }
    if (!A.aff.step || B.aff.step) return false;
    *cc = c, *x = A.aff, *y = B.aff;
    return true;
}

// Guard: when `br` holds, leave for the scalar loop. Starts a new block for what follows.
typedef struct {
    int *ids;
    int n;
} NewBlocks;
static NewBlocks nb;

static int add_block(void) {
    Block b = {0};
    b.code_off = -1;
    PUSH(F->blocks, F->nblocks, b);
    PUSH(nb.ids, nb.n, F->nblocks - 1);
    return F->nblocks - 1;
}

static int cur_blk, scalar_head;

static void flush(void) {
    for (int i = 0; i < npend; i++) PUSH(F->blocks[cur_blk].ins, F->blocks[cur_blk].n, pend[i]);
    npend = 0;
}

static void end_block(Ins term) {
    flush();
    PUSH(F->blocks[cur_blk].ins, F->blocks[cur_blk].n, term);
}

static void guard(int cc, int a, int b, int64_t imm, bool use_imm) {
    int next = add_block();
    Ins br = mk(OP_BR);
    br.cc = (uint8_t)cc, br.a = a;
    if (use_imm && small(imm)) br.b_imm = true, br.imm = imm;
    else br.b = use_imm ? imm_vreg(imm) : b;
    br.t1 = scalar_head, br.t2 = next;
    end_block(br);
    cur_blk = next;
}

static Ins binop(int op, int a, int b) {
    Ins in = mk(op);
    in.dst = new_vreg(CLS_GP, false), in.a = a, in.b = b;
    return in;
}

static Ins binop_i(int op, int a, int64_t imm) {
    Ins in = mk(op);
    in.dst = new_vreg(CLS_GP, false), in.a = a, in.b_imm = true, in.imm = imm;
    return in;
}

// Can the value vreg v holds on entry to block `from` be read later (a use reached before any
// new definition)? Only the uses on the way from the loop's exit matter: the vector loop does
// not compute the loop's temporaries, while the failure code of a bounds check, which reports
// the index, is only reached from the scalar loop.
static bool live_at(int v, int from) {
    char *seen = xalloc((size_t)F->nblocks + 1);
    int *work = xalloc(sizeof(int) * (size_t)(F->nblocks + 1)), sp = 0;
    bool live = false;
    work[sp++] = from, seen[from] = 1;
    while (sp && !live) {
        Block *b = &F->blocks[work[--sp]];
        bool killed = false;
        for (int i = 0; i < b->n && !live && !killed; i++) {
            int *u, nu = ins_uses(&b->ins[i], &u);
            for (int j = 0; j < nu; j++)
                if (u[j] == v) live = true;
            if (b->ins[i].dst == v) killed = true;
        }
        if (killed || live) continue;
        int *ts, n = block_succs(b, &ts);
        for (int j = 0; j < n; j++)
            if (!seen[ts[j]]) seen[ts[j]] = 1, work[sp++] = ts[j];
    }
    free(seen);
    free(work);
    return live;
}

static bool try_loop(Loop *L) {
    int h = L->header;
    why = NULL;
    // ---- the shape: a cycle of blocks through the header; one exit is the loop's test (to a
    //      block that is not cold), the others are bounds checks (to the cold failure code).
    //      Blocks after the test (before the header comes round again) may only hold checks:
    //      they guard the next iteration.
    int li = (int)(L - loops);
    int chain[64], nchain = 0, exit_blk = -1, exit_pos = -1;
    Ins *exit_br = NULL;
    for (int b = h;;) {
        if (nchain == 64) FAIL("too many blocks");
        chain[nchain++] = b;
        Block *bb = &F->blocks[b];
        Ins *last = &bb->ins[bb->n - 1];
        int next;
        if (last->op == OP_JMP) {
            next = last->t1;
        } else {
            if (last->op != OP_BR) FAIL("loop branch");
            bool in1 = in_loop(li, last->t1), in2 = in_loop(li, last->t2);
            if (in1 == in2) FAIL("branch inside the loop");
            next = in1 ? last->t1 : last->t2;
            int out = in1 ? last->t2 : last->t1;
            if (!F->blocks[out].cold) {
                if (exit_br) FAIL("several exits");
                exit_br = last, exit_blk = out, exit_pos = nchain - 1;
            }
        }
        if (!in_loop(li, next)) FAIL("loop branch");
        if (next == h) break;
        for (int i = 0; i < nchain; i++)
            if (chain[i] == next) FAIL("not a chain");
        b = next;
    }
    if (!exit_br) FAIL("no exit");
    for (int k = exit_pos + 1; k < nchain; k++)
        if (F->blocks[chain[k]].n != 1 || F->blocks[chain[k]].ins[0].op != OP_BR) FAIL("work after the exit test");
    if (nchain != L->nblocks) FAIL("loop is not a chain of blocks");

    // ---- vregs: definitions in the loop, induction variables, uses after the loop
    nv0 = F->nvregs;
    loop_defs = xalloc(sizeof(int) * (size_t)(nv0 + 1));
    iv_step = xalloc(sizeof(int) * (size_t)(nv0 + 1));
    is_iv = xalloc((size_t)nv0 + 1);
    cur = xalloc(sizeof(Val) * (size_t)(nv0 + 1));
    char *outside_use = xalloc((size_t)nv0 + 1);
    for (int k = 0; k < nchain; k++) {
        Block *bb = &F->blocks[chain[k]];
        for (int i = 0; i < bb->n; i++)
            if (bb->ins[i].dst >= 0) loop_defs[bb->ins[i].dst]++;
    }
    for (int k = 0; k < nchain; k++) {
        Block *bb = &F->blocks[chain[k]];
        for (int i = 0; i < bb->n; i++) {
            Ins *in = &bb->ins[i];
            if (in->op == OP_ADD && in->dst >= 0 && in->a == in->dst && in->b_imm && !in->b_mem && loop_defs[in->dst] == 1 &&
                F->vregs[in->dst].cls == CLS_GP && small(in->imm) && in->imm)
                is_iv[in->dst] = true, iv_step[in->dst] = (int)in->imm;
        }
    }
    for (int k = 0; k < F->norder; k++) {
        if (in_loop((int)(L - loops), F->order[k])) continue;
        Block *bb = &F->blocks[F->order[k]];
        for (int i = 0; i < bb->n; i++) {
            int *u, nu = ins_uses(&bb->ins[i], &u);
            for (int j = 0; j < nu; j++)
                if (u[j] < nv0) outside_use[u[j]] = 1;
        }
    }

    // ---- walk the body once, symbolically, building the vector code
    W = 0, nacc = seq = nchecks = nreds = nfits = 0;
    npend = nbody = nsetup = nmats = nsplats = 0;
    off_vreg = new_vreg(CLS_GP, false);
    src_file = exit_br->file, src_line = exit_br->line;
    ExitTest et = {0};
    bool ok = true;
    for (int k = 0; k < nchain && ok; k++) {
        Block *bb = &F->blocks[chain[k]];
        for (int i = 0; i < bb->n - 1 && ok; i++) {
            Ins *in = &bb->ins[i];
            if (in->dst >= 0 && is_iv[in->dst] && in->op == OP_ADD && in->a == in->dst) { // the step
                Aff a = aff_vreg(in->dst);
                a.step = iv_step[in->dst], a.off = iv_step[in->dst];
                cur[in->dst] = v_aff(a);
                continue;
            }
            ok = vec_ins(in);
        }
        if (!ok) break;
        Ins *last = &bb->ins[bb->n - 1];
        if (last->op == OP_JMP) continue;
        int cc;
        Aff x, y;
        if (last == exit_br) {
            if (!branch_cond(last, in_loop(li, last->t1) ? last->t1 : last->t2, &cc, &x, &y)) {
                why = "exit test is not a counted loop", ok = false;
                break;
            }
            if (x.step <= 0 || (x.step & (x.step - 1)) || x.step > (1 << 20)) {
                why = "counter does not step up by a power of two", ok = false;
                break;
            }
            if (cc != CC_LT && cc != CC_LE && cc != CC_B && cc != CC_BE && cc != CC_NE) {
                why = "exit condition", ok = false;
                break;
            }
            et.cc = cc, et.x = x, et.y = y, et.s = x.step;
        } else { // a bounds check: continue while idx <u len
            int cont = in_loop(li, last->t1) ? last->t1 : last->t2;
            if (!branch_cond(last, cont, &cc, &x, &y) || cc != CC_B || x.step != 1 || nchecks == 8) {
                why = "early exit that is not a bounds check on the counter", ok = false;
                break;
            }
            checks[nchecks++] = (Check){x, y, k > exit_pos};
        }
    }
    if (ok && !W) why = "no memory accesses", ok = false;
    if (ok && !nreds) {
        bool stores = false;
        for (int i = 0; i < nacc; i++) stores |= acc[i].store;
        if (!stores) why = "no stores and no reductions", ok = false;
    }
    // every reduction ends in its accumulator; nothing else computed in the loop is used after it
    for (int r = 0; ok && r < nreds; r++) {
        Red *R = &reds[r];
        if (cur[R->var].kind != D_RED || cur[R->var].red != r) why = "accumulator overwritten", ok = false;
        else if (R->vop == OP_VADD && R->ext_size != W && !(W == 8 && !R->ext_size)) why = "sum of narrow values into a wider accumulator", ok = false;
        else if (R->ext_size && R->ext_size < W) why = "reduction truncated below the element size", ok = false;
        else if (R->vop != OP_VADD && W < 8 && R->ext_size != W && !R->xext)
            why = "reduction of lanes whose 64-bit values are not known", ok = false;
    }
    for (int v = 0; ok && v < nv0; v++) {
        if (!loop_defs[v] || !outside_use[v] || is_iv[v]) continue;
        bool red = false;
        for (int r = 0; r < nreds; r++) red |= reds[r].var == v;
        if (!red && live_at(v, exit_blk)) why = "a value computed in the loop is used after it", ok = false;
    }
    // ---- dependences between the accesses (16 bytes per vector iteration)
    // Two accesses through the same base (same root and variable parts) are a constant distance
    // apart: decided now. Otherwise the distance is checked at run time, for each store against
    // each group of accesses through one other base: with the group's offsets spanning `span`
    // bytes and t = (lowest address of the group) - (store address), the vector loop is wrong
    // only for  -16 - span < t < 0  when every access of the group is a load that comes before
    // the store in the body, and for  -16 - span < t < 16  otherwise (also t = 0: harmless,
    // but not worth a second test). Both are one unsigned comparison of t + 15 + span.
    int rt[MAX_RUNTIME_CHECKS][2], nrt = 0;
    int64_t rt_off[MAX_RUNTIME_CHECKS], rt_lim[MAX_RUNTIME_CHECKS];
    for (int i = 0; ok && i < nacc; i++) {
        if (!acc[i].store) continue;
        Access *S = &acc[i];
        char grouped[MAX_ACCESSES] = {0};
        for (int j = 0; ok && j < nacc; j++) {
            if (j == i || (acc[j].store && j < i)) continue;
            Access *X = &acc[j];
            bool before = !X->store && X->seq < S->seq; // a load that comes before the store in the body
            if (same_root(&X->a, &S->a)) {
                int64_t diff = X->a.off - S->a.off;
                bool unsafe = before ? (diff < 0 && diff > -16) : (diff != 0 && diff > -16 && diff < 16);
                if (unsafe) why = "loop-carried dependence through memory", ok = false;
                grouped[j] = 1;
                continue;
            }
            bool xo = X->a.slot >= 0 || X->a.sym >= 0, so = S->a.slot >= 0 || S->a.sym >= 0;
            if (xo && so && (X->a.slot != S->a.slot || X->a.sym != S->a.sym)) grouped[j] = 1; // two different objects
        }
        for (int j = 0; ok && j < nacc; j++) {
            if (j == i || grouped[j] || (acc[j].store && j < i)) continue;
            int lo = j;
            int64_t omin = acc[j].a.off, omax = omin;
            bool all_before = true;
            for (int q = j; q < nacc; q++) {
                if (q == i || grouped[q] || (acc[q].store && q < i) || !same_root(&acc[q].a, &acc[j].a)) continue;
                grouped[q] = 1;
                if (acc[q].a.off < omin) omin = acc[q].a.off, lo = q;
                if (acc[q].a.off > omax) omax = acc[q].a.off;
                if (acc[q].store || acc[q].seq > S->seq) all_before = false;
            }
            int64_t span = omax - omin;
            if (span > (1 << 20)) {
                why = "accesses far apart", ok = false;
                break;
            }
            if (nrt == MAX_RUNTIME_CHECKS) {
                why = "too many possibly overlapping pointers", ok = false;
                break;
            }
            rt[nrt][0] = acc[lo].base, rt[nrt][1] = S->base;
            rt_off[nrt] = 15 + span, rt_lim[nrt++] = (all_before ? 15 : 31) + span;
        }
    }
    if (!ok) {
        free(loop_defs), free(iv_step), free(is_iv), free(cur), free(outside_use);
        F->nvregs = nv0;
        return false;
    }

    // ---- build it
    nb.n = 0;
    scalar_head = h;
    int pre = L->pre;
    Ins *pre_jmp = &F->blocks[pre].ins[F->blocks[pre].n - 1];
    int vc = add_block();
    pre_jmp = &F->blocks[pre].ins[F->blocks[pre].n - 1];
    pre_jmp->t1 = vc;
    cur_blk = vc;
    int VF = 16 / W;
    // the trip count N
    int x0 = mat(&et.x), y = mat(&et.y);
    bool simple = et.s == 1 && (et.cc == CC_LT || et.cc == CC_B || et.cc == CC_NE);
    if (!simple) { // keep every number far from overflow
        guard(CC_A, x0, -1, BIG_LIMIT, true);
        guard(CC_A, y, -1, BIG_LIMIT, true);
    }
    // the body runs once, then again while X cc Y: one iteration only -> scalar
    guard(cc_invert(et.cc == CC_NE ? CC_LT : et.cc), x0, y, 0, false);
    Ins dd = binop(OP_SUB, y, x0);
    EMIT(dd);
    int sh = ilog2(et.s), C = dd.dst;
    if (et.cc == CC_LT || et.cc == CC_B) {
        if (et.s > 1) {
            Ins t = binop_i(OP_ADD, C, et.s - 1);
            EMIT(t);
            Ins u = binop_i(OP_SHR, t.dst, sh);
            EMIT(u);
            C = u.dst;
        }
    } else if (et.cc == CC_LE || et.cc == CC_BE) {
        if (sh) {
            Ins u = binop_i(OP_SHR, C, sh);
            EMIT(u);
            C = u.dst;
        }
        Ins t = binop_i(OP_ADD, C, 1);
        EMIT(t);
        C = t.dst;
    } else { // !=: the distance must be a whole number of steps
        if (sh) {
            Ins m = binop_i(OP_AND, C, et.s - 1);
            EMIT(m);
            guard(CC_NE, m.dst, -1, 0, true);
            Ins u = binop_i(OP_SHR, C, sh);
            EMIT(u);
            C = u.dst;
        }
    }
    Ins nn = binop_i(OP_ADD, C, 1); // N = iterations of the body
    EMIT(nn);
    int N = nn.dst;
    guard(CC_B, N, -1, VF, true);
    guard(CC_A, N, -1, (int64_t)1 << 56, true); // (the byte counts below must not overflow)
    Ins nvi = binop_i(OP_AND, N, -VF); // iterations the vector loop does
    EMIT(nvi);
    int nv = nvi.dst;
    // bounds checks: idx, idx + 1, ..., idx + N - 1 all below len
    if (nchecks) {
        Ins n1 = binop_i(OP_ADD, N, -1), n2 = binop_i(OP_ADD, N, -2);
        EMIT(n1);
        EMIT(n2);
        for (int c = 0; c < nchecks; c++) {
            int i0 = mat(&checks[c].idx);
            Ins last = binop(OP_ADD, i0, checks[c].late ? n2.dst : n1.dst);
            EMIT(last);
            guard(CC_A, i0, last.dst, 0, false);
            int64_t lc;
            if (is_const(&checks[c].len, &lc)) guard(CC_AE, last.dst, -1, lc, true);
            else guard(CC_AE, last.dst, mat(&checks[c].len), 0, false);
        }
    }
    // invariants assumed to fit the lanes
    for (int f = 0; f < nfits; f++) {
        int k = mat(&fits[f].a);
        Ins e = mk(OP_EXT);
        e.dst = new_vreg(CLS_GP, false), e.a = k, e.size = (uint8_t)W, e.sign = fits[f].sign;
        EMIT(e);
        guard(CC_NE, e.dst, k, 0, false);
    }
    // pointers that may be close together
    for (int r = 0; r < nrt; r++) {
        Ins df = binop(OP_SUB, rt[r][0], rt[r][1]);
        EMIT(df);
        Ins t = binop_i(OP_ADD, df.dst, rt_off[r]);
        EMIT(t);
        guard(CC_B, t.dst, -1, rt_lim[r], true);
    }
    // vector preheader: two vectors per iteration (separate accumulators), then one more
    // vector when an odd number of them is left
    int acc2[4];
    for (int r = 0; r < nreds; r++) {
        acc2[r] = new_vreg(CLS_FP, true);
        for (int i = 0; i < nsetup; i++)
            if (setup[i].dst == reds[r].acc) {
                Ins c = setup[i];
                c.dst = acc2[r];
                emit_to(&setup, &nsetup, c);
                break;
            }
    }
    for (int i = 0; i < nsetup; i++) EMIT(setup[i]);
    Ins z = mk(OP_IMM);
    z.dst = off_vreg, z.imm = 0;
    EMIT(z);
    Ins nv2 = binop_i(OP_AND, N, -2 * VF);
    EMIT(nv2);
    Ins nb2 = binop_i(OP_SHL, nv2.dst, ilog2(W)); // bytes done two vectors at a time
    EMIT(nb2);
    int vb = add_block(), vt = add_block();
    Ins j0 = mk(OP_BR);
    j0.cc = CC_EQ, j0.a = nv2.dst, j0.b_imm = true, j0.imm = 0, j0.t1 = vt, j0.t2 = vb;
    end_block(j0);
    // the vector loop
    cur_blk = vb;
    for (int i = 0; i < nbody; i++) EMIT(body[i]);
    // the second vector: the next 16 bytes (a second index rather than a displacement, which
    // AArch64 cannot add to a register index), its own accumulators and temporaries
    Ins o16 = binop_i(OP_ADD, off_vreg, 16);
    EMIT(o16);
    int from[256], to[256], nmap = 0;
    for (int r = 0; r < nreds; r++) from[nmap] = reds[r].acc, to[nmap++] = acc2[r];
    for (int i = 0; i < nbody; i++) {
        Ins c = body[i];
        int **us, nus = use_slots(&c, &us);
        for (int q = 0; q < nus; q++)
            for (int z2 = 0; z2 < nmap; z2++)
                if (*us[q] == from[z2]) *us[q] = to[z2];
        if (c.op == OP_VLOAD || c.op == OP_VSTORE) c.m.index = o16.dst;
        if (c.dst >= 0) {
            int z2 = 0;
            while (z2 < nmap && from[z2] != c.dst) z2++;
            if (z2 == nmap) {
                if (nmap == 256) fatal("vectorizer: loop body too large");
                from[nmap] = c.dst, to[nmap++] = new_vreg(CLS_FP, true);
            }
            c.dst = to[z2];
        }
        EMIT(c);
    }
    Ins step = binop_i(OP_ADD, off_vreg, 32);
    step.dst = off_vreg;
    EMIT(step);
    Ins br = mk(OP_BR);
    br.cc = CC_B, br.a = off_vreg, br.b = nb2.dst, br.t1 = vb, br.t2 = vt;
    end_block(br);
    // one vector more?
    cur_blk = vt;
    int vs = add_block(), vx = add_block();
    Ins odd = binop_i(OP_AND, N, VF);
    EMIT(odd);
    Ins b1 = mk(OP_BR);
    b1.cc = CC_EQ, b1.a = odd.dst, b1.b_imm = true, b1.imm = 0, b1.t1 = vx, b1.t2 = vs;
    end_block(b1);
    cur_blk = vs;
    for (int i = 0; i < nbody; i++) EMIT(body[i]);
    Ins jx = mk(OP_JMP);
    jx.t1 = vx;
    end_block(jx);
    // after it: reductions, induction variables, and on to the exit or the remaining iterations
    cur_blk = vx;
    for (int r = 0; r < nreds; r++) {
        Ins c = mk(reds[r].vop);
        c.dst = c.a = reds[r].acc, c.b = acc2[r], c.size = (uint8_t)W, c.sign = reds[r].sign;
        EMIT(c);
    }
    for (int r = 0; r < nreds; r++) {
        Red *R = &reds[r];
        Ins rd = mk(OP_VREDUCE);
        rd.dst = new_vreg(CLS_GP, false), rd.a = R->acc, rd.size = (uint8_t)W, rd.sign = R->sign;
        rd.cc = (uint8_t)(R->vop == OP_VADD ? OP_ADD : R->vop == OP_VAND ? OP_AND : R->vop == OP_VOR ? OP_OR : R->vop == OP_VXOR ? OP_XOR : R->vop);
        EMIT(rd);
        // the scalar update once more, with the combined lanes in place of the element
        for (int c = 0; c < R->nchain; c++) {
            Ins u = R->chain[c];
            if (u.nargs) { // (a select: its own copy of the operand list)
                int *args = xalloc(sizeof(int) * (size_t)u.nargs);
                memcpy(args, u.args, sizeof(int) * (size_t)u.nargs);
                u.args = args;
            }
            int **us, nus = use_slots(&u, &us);
            if (c == 0)
                for (int q = 0; q < nus; q++)
                    if (*us[q] == R->xreg) *us[q] = rd.dst;
            u.file = src_file, u.line = src_line;
            EMIT(u);
        }
    }
    for (int v = 0; v < nv0; v++) {
        if (!is_iv[v]) continue;
        int t = nv;
        if (iv_step[v] != 1) {
            Ins m = iv_step[v] > 0 && !(iv_step[v] & (iv_step[v] - 1)) ? binop_i(OP_SHL, nv, ilog2(iv_step[v])) : binop_i(OP_MUL, nv, iv_step[v]);
            EMIT(m);
            t = m.dst;
        }
        Ins a = binop(OP_ADD, v, t);
        a.dst = v;
        EMIT(a);
    }
    Ins fin = mk(OP_BR);
    fin.cc = CC_EQ, fin.a = nv, fin.b = N, fin.t1 = exit_blk, fin.t2 = h;
    end_block(fin);
    // layout: the new blocks right before the scalar loop's header
    int *order = NULL, n = 0;
    for (int k = 0; k < F->norder; k++) {
        if (F->order[k] == h)
            for (int i = 0; i < nb.n; i++) PUSH(order, n, nb.ids[i]);
        PUSH(order, n, F->order[k]);
    }
    F->order = order, F->norder = n;
    free(loop_defs), free(iv_step), free(is_iv), free(cur), free(outside_use);
    return true;
}

// ---------------------------------------------------------------- the pass

// def_of: the single defining instruction of each vreg; single: SSA-like, i.e. exactly one
// definition (an instruction or a parameter) and it dominates every use, so the vreg holds the
// same value wherever it is read (also across loop iterations: a value redefined in a cycle
// would have a use the definition does not dominate). Needs dominators (build_loops).
static void find_defs(void) {
    free(def_of);
    ndef_of = F->nvregs;
    def_of = xalloc(sizeof(Ins *) * (size_t)(ndef_of + 1));
    int *cnt = xalloc(sizeof(int) * (size_t)(ndef_of + 1));
    int *dblk = xalloc(sizeof(int) * (size_t)(ndef_of + 1)), *didx = xalloc(sizeof(int) * (size_t)(ndef_of + 1));
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->dst >= 0) cnt[in->dst]++, def_of[in->dst] = in, dblk[in->dst] = F->order[k], didx[in->dst] = i;
            if (in->op == OP_ENTRY)
                for (int j = 0; j < in->nargs; j++) {
                    int v = in->args[j];
                    cnt[v] += 2, dblk[v] = F->order[k], didx[v] = i;
                }
        }
    }
    free(single);
    single = xalloc((size_t)ndef_of + 1);
    for (int v = 0; v < ndef_of; v++) {
        single[v] = cnt[v] == 1 || (cnt[v] == 2 && !def_of[v]);
        if (cnt[v] != 1) def_of[v] = NULL;
    }
    for (int k = 0; k < F->norder; k++) {
        int bid = F->order[k];
        Block *b = &F->blocks[bid];
        for (int i = 0; i < b->n; i++) {
            int *u, nu = ins_uses(&b->ins[i], &u);
            for (int j = 0; j < nu; j++) {
                int v = u[j];
                if (v >= ndef_of || !single[v]) continue;
                if (dblk[v] == bid ? didx[v] >= i : !block_dominates(dblk[v], bid)) single[v] = 0;
            }
        }
    }
    free(cnt);
    free(dblk);
    free(didx);
}

bool vectorize(void) {
    static bool log_init, log_on;
    if (!log_init) log_init = true, log_on = getenv("MAGNESIUM_VEC_LOG") != NULL;
    bool any = false;
    char *done = NULL; // per block id: a loop header already looked at
    int ndone = 0;
    for (int round = 0; round < 64; round++) {
        build_loops(true);
        if (ndone < F->nblocks) {
            char *d = xalloc((size_t)F->nblocks + 1);
            if (done) memcpy(d, done, (size_t)ndone);
            free(done);
            done = d, ndone = F->nblocks;
        }
        find_defs();
        bool changed = false;
        for (int l = 0; l < nloops && !changed; l++) {
            Loop *L = &loops[l];
            if (done[L->header]) continue;
            done[L->header] = 1;
            bool innermost = true;
            for (int o = 0; o < nloops; o++)
                if (loops[o].parent == l) innermost = false;
            if (!innermost || L->pre < 0 || F->blocks[L->header].cold) continue;
            Block *hb = &F->blocks[L->header];
            const char *file = hb->ins[0].file, *slash = file ? strrchr(file, '/') : NULL;
            if (slash) file = slash + 1;
            int line = hb->ins[0].line;
            if (try_loop(L)) {
                changed = any = true;
                if (log_on) fprintf(stderr, "%s:%d: vectorized (%s, %d-byte elements)\n", file ? file : "?", line, F->name, W);
            } else if (log_on && why) {
                fprintf(stderr, "%s:%d: not vectorized (%s): %s\n", file ? file : "?", line, F->name, why);
            }
        }
        if (!changed) break;
        // new blocks: mark the vector loops as done too
        if (ndone < F->nblocks) {
            char *d = xalloc((size_t)F->nblocks + 1);
            memcpy(d, done, (size_t)ndone);
            free(done);
            done = d;
            for (int i = ndone; i < F->nblocks; i++) d[i] = 1;
            ndone = F->nblocks;
        }
    }
    free(done);
    free(def_of);
    free(single);
    def_of = NULL, single = NULL, ndef_of = 0;
    if (any) build_loops(false);
    return any;
}
