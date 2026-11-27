// Magnesium compiler - backend: IR -> x86-64 machine code.
//
// Per function:
//   1. clean up the control-flow graph (jump threading, unreachable blocks)
//   2. liveness analysis and dead-code elimination
//   3. live intervals + linear-scan register allocation
//   4. instruction selection straight into machine code
//
// Register conventions (System V-like, but private to Magnesium):
//   integer args  rdi rsi rdx rcx r8 r9, then the stack; result in rax
//   float args    xmm0-xmm7, then the stack;            result in xmm0
//   callee-saved  rbx rbp r12 r13 r14 r15
//   scratch       r10 r11 xmm14 xmm15 (never hold a vreg)
// Frames are addressed from rsp; rbp is an ordinary register.
#include "x64.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define XMM14 14
#define XMM15 15
#define INLINE_COPY_MAX 128

static Func *F;

static const int gp_arg_regs[6] = {RDI, RSI, RDX, RCX, R8, R9};
static const int sys_arg_regs[7] = {RAX, RDI, RSI, RDX, R10, R8, R9};
static const int gp_order[13] = {RAX, RDI, RSI, RDX, RCX, R8, R9, RBX, R12, R13, R14, R15, RBP};

#define BIT(r) (1u << (r))
#define GP_CALLER_SAVED (BIT(RAX) | BIT(RCX) | BIT(RDX) | BIT(RSI) | BIT(RDI) | BIT(R8) | BIT(R9) | BIT(R10) | BIT(R11))
#define GP_CALLEE_SAVED (BIT(RBX) | BIT(RBP) | BIT(R12) | BIT(R13) | BIT(R14) | BIT(R15))
#define GP_ALLOCATABLE ((GP_CALLER_SAVED | GP_CALLEE_SAVED) & ~(BIT(R10) | BIT(R11)))
#define XMM_ALL 0xffffu
#define XMM_ALLOCATABLE 0x3fffu // xmm0-xmm13
// forbid masks keep GP registers in bits 0-15 and XMM registers in bits 16-31
#define XSHIFT 16

// ---------------------------------------------------------------- IR helpers

static bool is_pure(int op) {
    switch (op) {
    case OP_IMM: case OP_FIMM: case OP_MOV: case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR:
    case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR: case OP_SDIV: case OP_UDIV: case OP_SREM: case OP_UREM:
    case OP_SMULHI: case OP_UMULHI: case OP_NEG: case OP_NOT: case OP_EXT: case OP_SETCC: case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV:
    case OP_FNEG: case OP_FSQRT: case OP_FSETCC: case OP_SI2F: case OP_UI2F: case OP_F2SI: case OP_F2UI:
    case OP_F2F: case OP_LOAD: case OP_LEA: case OP_FNADDR:
        return true;
    default: return false;
    }
}

// Collect the vregs read by an instruction. Returns the count.
static int ins_uses(Ins *i, int **out) {
    static int *buf;
    static int cap;
    int need = 8 + i->nargs;
    if (need > cap) {
        cap = need * 2;
        buf = realloc(buf, sizeof(int) * (size_t)cap);
    }
    int n = 0;
    if (i->a >= 0) buf[n++] = i->a;
    if (i->b >= 0) buf[n++] = i->b;
    if (i->m.base >= 0) buf[n++] = i->m.base;
    if (i->m.index >= 0) buf[n++] = i->m.index;
    if (i->m2.base >= 0) buf[n++] = i->m2.base;
    if (i->m2.index >= 0) buf[n++] = i->m2.index;
    if (i->op != OP_ENTRY)
        for (int k = 0; k < i->nargs; k++) buf[n++] = i->args[k];
    *out = buf;
    return n;
}

static int ins_succs(Ins *last, int ts[2]) {
    if (last->op == OP_JMP) return ts[0] = last->t1, 1;
    if (last->op == OP_BR || last->op == OP_FBR) return ts[0] = last->t1, ts[1] = last->t2, 2;
    return 0;
}

// ---------------------------------------------------------------- CFG cleanup

static int thread_target(int t) {
    for (int hops = 0; hops < 16; hops++) {
        Block *b = &F->blocks[t];
        if (b->keep || b->n != 1 || b->ins[0].op != OP_JMP || b->ins[0].t1 == t) break;
        t = b->ins[0].t1;
    }
    return t;
}

static void cleanup_cfg(void) {
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        if (!b->n) continue;
        Ins *last = &b->ins[b->n - 1];
        if (last->t1 >= 0) last->t1 = thread_target(last->t1);
        if (last->t2 >= 0) last->t2 = thread_target(last->t2);
        if ((last->op == OP_BR || last->op == OP_FBR) && last->t1 == last->t2) { // both ways lead to the same place
            int t = last->t1;
            *last = (Ins){.op = OP_JMP, .dst = -1, .a = -1, .b = -1, .t1 = t, .t2 = -1, .fn = -1,
                          .m = {-1, -1, 1, 0, -1, -1}, .m2 = {-1, -1, 1, 0, -1, -1}};
        }
    }
    int *stack = xalloc(sizeof(int) * (size_t)(F->nblocks + 1));
    int sp = 0;
    for (int i = 0; i < F->nblocks; i++) F->blocks[i].reachable = false;
    stack[sp++] = F->order[0];
    F->blocks[F->order[0]].reachable = true;
    while (sp) {
        Block *b = &F->blocks[stack[--sp]];
        int ts[2], n = b->n ? ins_succs(&b->ins[b->n - 1], ts) : 0;
        for (int i = 0; i < n; i++)
            if (!F->blocks[ts[i]].reachable) F->blocks[ts[i]].reachable = true, stack[sp++] = ts[i];
    }
    int n = 0;
    for (int k = 0; k < F->norder; k++)
        if (F->blocks[F->order[k]].reachable) F->order[n++] = F->order[k];
    F->norder = n;
    free(stack);
}

// ---------------------------------------------------------------- loop-invariant code motion
//
// A computation inside a loop whose inputs never change in that loop is moved
// to the loop's preheader, so it runs once instead of on every iteration.
// Loops are visited innermost first, so a value can climb out of a whole nest.

static bool can_hoist(Ins *in) {
    switch (in->op) {
    case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR:
    case OP_SAR: case OP_NEG: case OP_NOT: case OP_EXT: case OP_SMULHI: case OP_UMULHI: case OP_SETCC: case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV:
    case OP_FNEG: case OP_FSQRT: case OP_SI2F: case OP_UI2F: case OP_F2SI: case OP_F2UI: case OP_F2F:
        return true;
    case OP_LEA: return in->m.index >= 0 || in->m.base >= 0; // a real address computation
    default: return false; // loads (aliasing), divisions (traps) and cheap constants stay put
    }
}

static void licm(void) {
    if (!F->nloops) return;
    int *pos = xalloc(sizeof(int) * (size_t)(F->nblocks + 1));
    int *ndefs = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    int *in_loop = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    for (int i = 0; i < F->nblocks; i++) pos[i] = -1;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        pos[F->order[k]] = k;
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->dst >= 0) ndefs[in->dst]++;
            if (in->op == OP_ENTRY)
                for (int j = 0; j < in->nargs; j++) ndefs[in->args[j]]++;
        }
    }
    for (int l = 0; l < F->nloops; l++) {
        LoopInfo *L = &F->loops[l];
        int lo = pos[L->first], hi = pos[L->last];
        Block *pre = &F->blocks[L->pre];
        if (lo < 0 || hi < lo || pos[L->pre] < 0 || pos[L->pre] >= lo || !pre->n || pre->ins[pre->n - 1].op != OP_JMP)
            continue;
        memset(in_loop, 0, sizeof(int) * (size_t)F->nvregs);
        for (int k = lo; k <= hi; k++) {
            Block *b = &F->blocks[F->order[k]];
            for (int i = 0; i < b->n; i++)
                if (b->ins[i].dst >= 0) in_loop[b->ins[i].dst]++;
        }
        for (bool changed = true; changed;) {
            changed = false;
            for (int k = lo; k <= hi; k++) {
                Block *b = &F->blocks[F->order[k]];
                for (int i = 0; i < b->n; i++) {
                    Ins in = b->ins[i];
                    if (!can_hoist(&in) || in.dst < 0 || ndefs[in.dst] != 1) continue;
                    int *u, nu = ins_uses(&in, &u);
                    bool invariant = true;
                    for (int j = 0; j < nu; j++)
                        if (in_loop[u[j]]) invariant = false;
                    if (!invariant) continue;
                    memmove(&b->ins[i], &b->ins[i + 1], sizeof(Ins) * (size_t)(b->n - 1 - i));
                    b->n--;
                    i--;
                    Ins jmp = pre->ins[pre->n - 1]; // insert before the preheader's jump
                    pre->ins[pre->n - 1] = in;
                    PUSH(pre->ins, pre->n, jmp);
                    in_loop[in.dst] = 0;
                    changed = true;
                }
            }
        }
    }
    free(pos);
    free(ndefs);
    free(in_loop);
}

// ---------------------------------------------------------------- common subexpressions
//
// Within a block, a computation identical to an earlier one (same operation,
// same inputs, inputs unchanged in between) reuses the earlier result.

static void rename_uses(Ins *in, int *repl) {
#define RN(x) if ((x) >= 0 && repl[x] >= 0) (x) = repl[x]
    RN(in->a);
    RN(in->b);
    RN(in->m.base);
    RN(in->m.index);
    RN(in->m2.base);
    RN(in->m2.index);
    if (in->op != OP_ENTRY)
        for (int k = 0; k < in->nargs; k++) RN(in->args[k]);
#undef RN
}

static bool same_expr(Ins *x, Ins *y) {
    return x->op == y->op && x->cc == y->cc && x->size == y->size && x->sign == y->sign && x->b_imm == y->b_imm &&
           x->b_mem == y->b_mem &&
           x->a == y->a && x->b == y->b && x->imm == y->imm && memcmp(&x->fimm, &y->fimm, sizeof(double)) == 0 &&
           memcmp(&x->m, &y->m, sizeof(Mem)) == 0;
}

static void local_cse(void) {
    int *ndefs = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    int *repl = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    int *avail = NULL, navail = 0, cap = 0;
    bool any = false;
    for (int v = 0; v < F->nvregs; v++) repl[v] = -1;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            if (b->ins[i].dst >= 0) ndefs[b->ins[i].dst]++;
            if (b->ins[i].op == OP_ENTRY)
                for (int j = 0; j < b->ins[i].nargs; j++) ndefs[b->ins[i].args[j]]++;
        }
    }
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        navail = 0;
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            rename_uses(in, repl);
            if (can_hoist(in) && in->dst >= 0 && ndefs[in->dst] == 1) {
                int found = -1;
                for (int j = 0; j < navail && found < 0; j++)
                    if (same_expr(&b->ins[avail[j]], in)) found = avail[j];
                if (found >= 0) { // both values are defined exactly once: one name is enough
                    repl[in->dst] = b->ins[found].dst;
                    memmove(in, in + 1, sizeof(Ins) * (size_t)(b->n - 1 - i));
                    b->n--;
                    i--;
                    any = true;
                    continue;
                }
                if (navail == cap) {
                    cap = cap ? cap * 2 : 64;
                    avail = realloc(avail, sizeof(int) * (size_t)cap);
                }
                avail[navail++] = i;
                continue;
            }
            if (in->dst >= 0) { // a variable changed: forget everything computed from it
                int n = 0;
                for (int j = 0; j < navail; j++) {
                    Ins *e = &b->ins[avail[j]];
                    int *u, nu = ins_uses(e, &u);
                    bool hit = false;
                    for (int q = 0; q < nu; q++)
                        if (u[q] == in->dst) hit = true;
                    if (!hit) avail[n++] = avail[j];
                }
                navail = n;
            }
        }
    }
    if (any)
        for (int k = 0; k < F->norder; k++) {
            Block *b = &F->blocks[F->order[k]];
            for (int i = 0; i < b->n; i++) rename_uses(&b->ins[i], repl);
        }
    free(ndefs);
    free(repl);
    free(avail);
}

// ---------------------------------------------------------------- load folding
//
// x86 instructions can read their second operand straight from memory. When a
// loaded value is used once, by the very next instruction, the load is merged
// into that instruction:   t = [m]; d = a + t   becomes   d = a + [m].

static int swapped_cc(int cc) {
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

static void fold_loads(void) {
    int *nuses = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    int *ndefs = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            int *u, nu = ins_uses(&b->ins[i], &u);
            for (int j = 0; j < nu; j++) nuses[u[j]]++;
            if (b->ins[i].dst >= 0) ndefs[b->ins[i].dst]++;
        }
    }
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i + 1 < b->n; i++) {
            Ins *ld = &b->ins[i], *in = &b->ins[i + 1];
            int t = ld->dst;
            if (ld->op != OP_LOAD || nuses[t] != 1 || ndefs[t] != 1 || in->b_imm || in->b_mem) continue;
            bool isf = F->vregs[t].cls == CLS_XMM, commutative = false, compare = false;
            switch (in->op) {
            case OP_ADD: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: commutative = true; // fallthrough
            case OP_SUB:
                if (isf || ld->size != 8) continue;
                break;
            case OP_SETCC: case OP_BR:
                if (isf || ld->size != 8) continue;
                compare = true;
                break;
            case OP_FADD: case OP_FMUL: commutative = true; // fallthrough
            case OP_FSUB: case OP_FDIV:
                if (!isf || ld->size != in->size) continue;
                break;
            case OP_FSETCC: case OP_FBR:
                if (!isf || ld->size != in->size) continue;
                compare = true;
                break;
            default: continue;
            }
            if (in->a == t && in->b != t && in->b >= 0 && (commutative || compare)) { // bring the load to the right
                in->a = in->b;
                in->b = t;
                if (compare) in->cc = (uint8_t)swapped_cc(in->cc);
            }
            if (in->b != t || in->a == t) continue;
            // float `<` and `<=` compare with the operands reversed, which needs both in registers
            if ((in->op == OP_FSETCC || in->op == OP_FBR) && (in->cc == CC_LT || in->cc == CC_LE)) continue;
            in->b = -1;
            in->b_mem = true;
            in->m = ld->m;
            memmove(ld, ld + 1, sizeof(Ins) * (size_t)(b->n - 1 - i));
            b->n--;
        }
    }
    free(nuses);
    free(ndefs);
}

// ---------------------------------------------------------------- liveness

static int nwords;
#define BS_SET(s, i) ((s)[(i) >> 6] |= 1ull << ((i) & 63))
#define BS_CLR(s, i) ((s)[(i) >> 6] &= ~(1ull << ((i) & 63)))
#define BS_HAS(s, i) (((s)[(i) >> 6] >> ((i) & 63)) & 1)

static void liveness(void) {
    nwords = (F->nvregs + 63) / 64 + 1;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        b->live_in = xalloc(sizeof(uint64_t) * (size_t)nwords * 4);
        b->live_out = b->live_in + nwords;
        b->gen = b->live_out + nwords;
        b->kill = b->gen + nwords;
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            int *u, nu = ins_uses(in, &u);
            for (int j = 0; j < nu; j++)
                if (!BS_HAS(b->kill, u[j])) BS_SET(b->gen, u[j]);
            if (in->dst >= 0) BS_SET(b->kill, in->dst);
            if (in->op == OP_ENTRY)
                for (int j = 0; j < in->nargs; j++) BS_SET(b->kill, in->args[j]);
        }
    }
    for (bool changed = true; changed;) {
        changed = false;
        for (int k = F->norder - 1; k >= 0; k--) {
            Block *b = &F->blocks[F->order[k]];
            int ts[2], n = ins_succs(&b->ins[b->n - 1], ts);
            for (int w = 0; w < nwords; w++) {
                uint64_t out = 0;
                for (int i = 0; i < n; i++) out |= F->blocks[ts[i]].live_in[w];
                uint64_t in = b->gen[w] | (out & ~b->kill[w]);
                if (out != b->live_out[w] || in != b->live_in[w]) changed = true;
                b->live_out[w] = out;
                b->live_in[w] = in;
            }
        }
    }
}

// Remove computations whose result is never used. Returns true if anything changed.
static bool dead_code(void) {
    bool any = false;
    uint64_t *live = xalloc(sizeof(uint64_t) * (size_t)nwords);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        memcpy(live, b->live_out, sizeof(uint64_t) * (size_t)nwords);
        for (int i = b->n - 1; i >= 0; i--) {
            Ins *in = &b->ins[i];
            if (is_pure(in->op) && in->dst >= 0 && !BS_HAS(live, in->dst)) {
                memmove(in, in + 1, sizeof(Ins) * (size_t)(b->n - 1 - i));
                b->n--;
                any = true;
                continue;
            }
            if (in->op == OP_MOV && in->dst == in->a) { // self-move
                memmove(in, in + 1, sizeof(Ins) * (size_t)(b->n - 1 - i));
                b->n--;
                continue;
            }
            if (in->dst >= 0) BS_CLR(live, in->dst);
            int *u, nu = ins_uses(in, &u);
            for (int j = 0; j < nu; j++) BS_SET(live, u[j]);
        }
    }
    free(live);
    return any;
}

// ---------------------------------------------------------------- register allocation

static int stack_arg_bytes; // outgoing stack arguments (max over all calls)
static bool has_calls;

static void touch(int v, int pos, int depth) {
    VReg *r = &F->vregs[v];
    if (pos < r->start) r->start = pos;
    if (pos > r->end) r->end = pos;
    double w = 1;
    for (int i = 0; i < depth && i < 8; i++) w *= 8;
    r->weight += w;
}

static void extend(int v, int pos) {
    VReg *r = &F->vregs[v];
    if (pos < r->start) r->start = pos;
    if (pos > r->end) r->end = pos;
}

static void hint(int v, int reg) {
    if (v >= 0 && F->vregs[v].hint_reg < 0) F->vregs[v].hint_reg = reg;
}

// Which registers does the instruction destroy (for values that live across it)?
static uint32_t clobbers(Ins *in) {
    switch (in->op) {
    case OP_CALL: case OP_CALLI: case OP_SYSCALL: return GP_CALLER_SAVED | XMM_ALL << XSHIFT;
    case OP_SDIV: case OP_UDIV: case OP_SREM: case OP_UREM: case OP_SMULHI: case OP_UMULHI: return BIT(RAX) | BIT(RDX);
    case OP_SHL: case OP_SHR: case OP_SAR: return in->b_imm ? 0 : BIT(RCX);
    case OP_MEMCPY: return in->imm > INLINE_COPY_MAX ? BIT(RSI) | BIT(RDI) | BIT(RCX) : 0;
    case OP_MEMZERO: return in->imm > INLINE_COPY_MAX ? BIT(RAX) | BIT(RDI) | BIT(RCX) : 0;
    case OP_REPMOVS: return BIT(RSI) | BIT(RDI) | BIT(RCX);
    case OP_REPSTOS: return BIT(RAX) | BIT(RDI) | BIT(RCX);
    default: return 0;
    }
}

// Assign each argument its register (>= 0) or stack index (-1 - index).
static void classify_args(int *args, int nargs, int *where) {
    int gi = 0, fi = 0, si = 0;
    for (int i = 0; i < nargs; i++) {
        if (F->vregs[args[i]].cls == CLS_GP) where[i] = gi < 6 ? gp_arg_regs[gi++] : -1 - si++;
        else where[i] = fi < 8 ? fi++ : -1 - si++;
    }
    if (si * 8 > stack_arg_bytes) stack_arg_bytes = si * 8;
}

static int cmp_start(const void *a, const void *b) {
    const VReg *x = &F->vregs[*(const int *)a], *y = &F->vregs[*(const int *)b];
    return x->start != y->start ? (x->start < y->start ? -1 : 1) : *(const int *)a - *(const int *)b;
}

static void allocate(void) {
    typedef struct {
        int pos;
        uint32_t mask;
    } Clobber;
    Clobber *clob = NULL;
    int nclob = 0, idx = 0;
    stack_arg_bytes = 0;
    has_calls = false;

    for (int v = 0; v < F->nvregs; v++) {
        VReg *r = &F->vregs[v];
        r->start = INT_MAX, r->end = -1, r->reg = -1, r->forbid = 0, r->weight = 0, r->spill_slot = -1;
    }
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        b->first_pos = 2 * idx;
        for (int v = 0; v < F->nvregs; v++) {
            if (BS_HAS(b->live_in, v)) extend(v, 2 * idx);
            if (BS_HAS(b->live_out, v)) extend(v, 2 * (idx + b->n - 1) + 1);
        }
        for (int i = 0; i < b->n; i++, idx++) {
            Ins *in = &b->ins[i];
            int *u, nu = ins_uses(in, &u);
            for (int j = 0; j < nu; j++) touch(u[j], 2 * idx, b->depth);
            if (in->dst >= 0) touch(in->dst, 2 * idx + 1, b->depth);
            uint32_t m = clobbers(in);
            if (m) {
                Clobber c = {2 * idx, m};
                PUSH(clob, nclob, c);
            }
            int *where;
            switch (in->op) {
            case OP_ENTRY:
            case OP_CALL:
            case OP_CALLI:
                where = xalloc(sizeof(int) * (size_t)(in->nargs + 1));
                {
                    int saved = stack_arg_bytes; // incoming arguments need no outgoing space
                    classify_args(in->args, in->nargs, where);
                    if (in->op == OP_ENTRY) stack_arg_bytes = saved;
                }
                for (int j = 0; j < in->nargs; j++) {
                    if (in->op == OP_ENTRY) touch(in->args[j], 2 * idx + 1, 0);
                    if (where[j] >= 0) hint(in->args[j], where[j]);
                }
                if (in->op != OP_ENTRY) has_calls = true;
                hint(in->dst, in->dst >= 0 && F->vregs[in->dst].cls == CLS_XMM ? 0 : RAX);
                break;
            case OP_SYSCALL:
                for (int j = 0; j < in->nargs; j++)
                    if (sys_arg_regs[j] != R10) hint(in->args[j], sys_arg_regs[j]);
                hint(in->dst, RAX);
                break;
            case OP_RET: hint(in->a, in->a >= 0 && F->vregs[in->a].cls == CLS_XMM ? 0 : RAX); break;
            case OP_SDIV: case OP_UDIV: hint(in->dst, RAX), hint(in->a, RAX); break;
            case OP_SREM: case OP_UREM: case OP_SMULHI: case OP_UMULHI: hint(in->dst, RDX), hint(in->a, RAX); break;
            case OP_SHL: case OP_SHR: case OP_SAR: hint(in->b, RCX); break;
            default: break;
            }
            if (in->dst >= 0 && in->a >= 0 && F->vregs[in->dst].cls == F->vregs[in->a].cls &&
                F->vregs[in->dst].hint_vreg < 0)
                F->vregs[in->dst].hint_vreg = in->a;
        }
    }

    int *ivs = xalloc(sizeof(int) * (size_t)(F->nvregs + 1)), n = 0;
    for (int v = 0; v < F->nvregs; v++) {
        VReg *r = &F->vregs[v];
        if (r->end < 0) continue;
        ivs[n++] = v;
        for (int c = 0; c < nclob; c++) // live across the clobbering instruction?
            if (r->start <= clob[c].pos && r->end > clob[c].pos) r->forbid |= clob[c].mask;
    }
    qsort(ivs, (size_t)n, sizeof(int), cmp_start);

    int *active = xalloc(sizeof(int) * (size_t)(n + 1)), nactive = 0;
    uint32_t free_gp = GP_ALLOCATABLE, free_xmm = XMM_ALLOCATABLE;
    for (int k = 0; k < n; k++) {
        int v = ivs[k];
        VReg *cur = &F->vregs[v];
        int na = 0;
        for (int i = 0; i < nactive; i++) { // expire finished intervals
            VReg *a = &F->vregs[active[i]];
            if (a->end < cur->start) {
                if (a->cls == CLS_GP) free_gp |= BIT(a->reg);
                else free_xmm |= BIT(a->reg);
            } else {
                active[na++] = active[i];
            }
        }
        nactive = na;

        bool gp = cur->cls == CLS_GP;
        uint32_t forbid = gp ? cur->forbid & 0xffff : cur->forbid >> XSHIFT;
        uint32_t avail = (gp ? free_gp : free_xmm) & ~forbid;
        int reg = -1;
        if (avail) {
            int hv = cur->hint_vreg;
            if (cur->hint_reg >= 0 && (avail & BIT(cur->hint_reg))) reg = cur->hint_reg;
            else if (hv >= 0 && F->vregs[hv].reg >= 0 && (avail & BIT(F->vregs[hv].reg))) reg = F->vregs[hv].reg;
            else if (gp) {
                for (int i = 0; i < 13 && reg < 0; i++)
                    if (avail & BIT(gp_order[i])) reg = gp_order[i];
            } else {
                for (int i = 0; i < 14 && reg < 0; i++)
                    if (avail & BIT(i)) reg = i;
            }
        } else { // everything is taken: evict the cheapest value, possibly this one
            double cur_cost = cur->weight / (cur->end - cur->start + 1);
            int victim = -1;
            double victim_cost = cur_cost;
            for (int i = 0; i < nactive; i++) {
                VReg *a = &F->vregs[active[i]];
                if (a->cls != cur->cls || (forbid & BIT(a->reg))) continue;
                double cost = a->weight / (a->end - a->start + 1);
                if (cost < victim_cost) victim_cost = cost, victim = i;
            }
            if (victim >= 0) {
                VReg *a = &F->vregs[active[victim]];
                reg = a->reg;
                a->reg = -1;
                active[victim] = active[--nactive];
                if (gp) free_gp |= BIT(reg);
                else free_xmm |= BIT(reg);
            }
        }
        if (reg >= 0) {
            cur->reg = reg;
            if (gp) free_gp &= ~BIT(reg);
            else free_xmm &= ~BIT(reg);
            active[nactive++] = v;
        }
    }
    for (int k = 0; k < n; k++) { // spilled values get a stack slot
        VReg *r = &F->vregs[ivs[k]];
        if (r->reg >= 0) continue;
        Slot s = {8, 8, 0};
        PUSH(F->slots, F->nslots, s);
        r->spill_slot = F->nslots - 1;
    }
    free(ivs);
    free(active);
}

// ---------------------------------------------------------------- code generation

LineRow *g_lines;
int g_nlines;
const char **g_dbg_files;
int g_ndbg_files;

// Record that the code emitted from here on comes from `file`:`line`.
static void note_line(const char *file, int line) {
    if (!file || line <= 0) return;
    int fi = 0;
    for (int i = 0; i < g_ndbg_files && !fi; i++)
        if (g_dbg_files[i] == file || strcmp(g_dbg_files[i], file) == 0) fi = i + 1;
    if (!fi) {
        PUSH(g_dbg_files, g_ndbg_files, file);
        fi = g_ndbg_files;
    }
    LineRow *last = g_nlines ? &g_lines[g_nlines - 1] : NULL;
    if (last && last->file == fi && last->line == line) return;
    if (last && last->off == x_pos()) { // nothing was emitted for the previous line
        last->file = fi, last->line = line;
        return;
    }
    LineRow r = {x_pos(), fi, line};
    PUSH(g_lines, g_nlines, r);
}

static int frame_size, npushed;
static int pushed[6];
static int *block_label;
static Map fconst_pool;

static bool live(int v) { return v >= 0 && F->vregs[v].end >= 0; }
static int reg_of(int v) { return F->vregs[v].reg; }
static bool is_xmm(int v) { return F->vregs[v].cls == CLS_XMM; }

static XMem rsp_mem(int64_t off) { return (XMem){RSP, -1, 1, (int32_t)off, -1, -1}; }
static XMem spill_mem(int v) { return rsp_mem(F->slots[F->vregs[v].spill_slot].off); }
static XMem sym_mem(int sym) {
    g_mod.syms[sym].used = true;
    return (XMem){-1, -1, 1, 0, sym, -1};
}

// The register holding integer vreg v; a spilled value is loaded into `scratch`.
static int gp_use(int v, int scratch) {
    if (reg_of(v) >= 0) return reg_of(v);
    x_load(scratch, spill_mem(v), 8, false);
    return scratch;
}

static int xmm_use(int v, int scratch) {
    if (reg_of(v) >= 0) return reg_of(v);
    x_fload(scratch, spill_mem(v), 8);
    return scratch;
}

// Where to compute vreg v: its register, or `scratch` (then call def_done).
static int def_reg(int v, int scratch) { return reg_of(v) >= 0 ? reg_of(v) : scratch; }

static void def_done(int v, int reg) {
    if (reg_of(v) >= 0) return;
    if (is_xmm(v)) x_fstore(spill_mem(v), reg, 8);
    else x_store(spill_mem(v), reg, 8);
}

// reg = v
static void gp_get(int reg, int v) {
    if (reg_of(v) >= 0) x_mov_rr(reg, reg_of(v));
    else x_load(reg, spill_mem(v), 8, false);
}

static void xmm_get(int reg, int v) {
    if (reg_of(v) >= 0) x_fmov_rr(reg, reg_of(v));
    else x_fload(reg, spill_mem(v), 8);
}

static bool mem_has_spill(Mem m) {
    return (m.base >= 0 && reg_of(m.base) < 0) || (m.index >= 0 && reg_of(m.index) < 0);
}

// Translate an IR memory operand; spilled base/index registers are loaded into s1/s2.
static XMem xmem(Mem m, int s1, int s2) {
    XMem x = {-1, -1, m.scale, m.disp, -1, -1};
    if (m.sym >= 0) {
        x = sym_mem(m.sym);
        x.disp = m.disp;
        return x;
    }
    if (m.slot >= 0) {
        x.base = RSP;
        x.disp += (int32_t)F->slots[m.slot].off;
    } else {
        x.base = gp_use(m.base, s1);
    }
    if (m.index >= 0) x.index = gp_use(m.index, s2);
    return x;
}

// reg = address of m, touching no other register (reg must not be a vreg's home).
static void addr_into(int reg, Mem m) {
    if (!mem_has_spill(m)) {
        x_lea(reg, xmem(m, reg, reg));
        return;
    }
    if (m.index >= 0) {
        gp_get(reg, m.index);
        if (m.scale > 1) x_shift_ri(SH_SHL, reg, m.scale == 8 ? 3 : m.scale == 4 ? 2 : 1);
        if (m.slot >= 0) {
            x_lea(reg, (XMem){RSP, reg, 1, (int32_t)F->slots[m.slot].off + m.disp, -1, -1});
        } else if (reg_of(m.base) >= 0) {
            x_lea(reg, (XMem){reg_of(m.base), reg, 1, m.disp, -1, -1});
        } else {
            x_alu_rm(ALU_ADD, reg, spill_mem(m.base));
            if (m.disp) x_alu_ri(ALU_ADD, reg, m.disp);
        }
    } else {
        gp_get(reg, m.base);
        if (m.disp) x_alu_ri(ALU_ADD, reg, m.disp);
    }
}

// A memory operand for block copies: needs no scratch register beyond `scratch`.
static XMem copy_mem(Mem m, int scratch) {
    if (!mem_has_spill(m)) return xmem(m, scratch, scratch);
    addr_into(scratch, m);
    return (XMem){scratch, -1, 1, 0, -1, -1};
}

static XMem fconst(double v, int size) {
    uint8_t bytes[8];
    float f = (float)v;
    memcpy(bytes, size == 4 ? (void *)&f : (void *)&v, (size_t)size);
    uint64_t bits = 0;
    memcpy(&bits, bytes, (size_t)size);
    const char *key = sfmt("%d:%llx", size, (unsigned long long)bits);
    intptr_t id = (intptr_t)map_get(&fconst_pool, key);
    if (!id) {
        id = add_sym(NULL, SEC_RODATA, size, size, bytes) + 1;
        map_put(&fconst_pool, key, (void *)id);
    }
    return sym_mem((int)id - 1);
}

// Perform dst[i] <- src[i] for all i at once (registers of one class).
static void parallel_move(int n, int *dst, int *src, bool xmm) {
    int tmp = xmm ? XMM15 : R11;
    bool *done = xalloc((size_t)n + 1);
    for (int i = 0; i < n; i++) done[i] = dst[i] == src[i];
    for (;;) {
        bool progress = false, pending = false;
        for (int i = 0; i < n; i++) {
            if (done[i]) continue;
            bool blocked = false; // is dst[i] still needed as a source?
            for (int j = 0; j < n; j++)
                if (!done[j] && j != i && src[j] == dst[i]) blocked = true;
            if (blocked) {
                pending = true;
                continue;
            }
            if (xmm) x_fmov_rr(dst[i], src[i]);
            else x_mov_rr(dst[i], src[i]);
            done[i] = progress = true;
        }
        if (!pending) break;
        if (!progress) { // a cycle: park one source in the scratch register
            for (int i = 0; i < n; i++) {
                if (done[i]) continue;
                if (xmm) x_fmov_rr(tmp, src[i]);
                else x_mov_rr(tmp, src[i]);
                int old = src[i];
                for (int j = 0; j < n; j++)
                    if (!done[j] && src[j] == old) src[j] = tmp;
                break;
            }
        }
    }
    free(done);
}

// Move argument vregs into fixed registers: register sources in parallel, then spilled ones.
static void load_fixed(int n, int *vregs, int *targets, bool xmm) {
    int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
    for (int i = 0; i < n; i++)
        if (targets[i] >= 0 && is_xmm(vregs[i]) == xmm && reg_of(vregs[i]) >= 0)
            dst[m] = targets[i], src[m++] = reg_of(vregs[i]);
    parallel_move(m, dst, src, xmm);
    for (int i = 0; i < n; i++) {
        if (targets[i] < 0 || is_xmm(vregs[i]) != xmm || reg_of(vregs[i]) >= 0) continue;
        if (xmm) x_fload(targets[i], spill_mem(vregs[i]), 8);
        else x_load(targets[i], spill_mem(vregs[i]), 8, false);
    }
}

static void epilogue(void) {
    if (frame_size) x_alu_ri(ALU_ADD, RSP, frame_size);
    for (int i = npushed - 1; i >= 0; i--) x_pop(pushed[i]);
    x_ret();
}

static int xcc_of(int cc) {
    static const int map[] = {XE, XNE, XL, XLE, XG, XGE, XB, XBE, XA, XAE};
    return map[cc];
}

static void branch_to(int xcc, int t1, int t2, int next) {
    if (t1 == next) {
        x_jcc(xcc ^ 1, block_label[t2]);
    } else {
        x_jcc(xcc, block_label[t1]);
        if (t2 != next) x_jmp(block_label[t2]);
    }
}

// Set flags for the integer comparison of an instruction (a vs b|imm).
static void int_compare(Ins *in) {
    int a = gp_use(in->a, R10);
    if (in->b_mem) {
        x_alu_rm(ALU_CMP, a, copy_mem(in->m, R11));
    } else if (in->b_imm) {
        if (in->imm == 0) x_test_rr(a, a);
        else x_alu_ri(ALU_CMP, a, (int32_t)in->imm);
    } else if (reg_of(in->b) >= 0) {
        x_alu_rr(ALU_CMP, a, reg_of(in->b));
    } else {
        x_alu_rm(ALU_CMP, a, spill_mem(in->b));
    }
}

// Set flags for a float comparison. Returns the x86 condition that means "true"
// for the ordered relations; EQ and NE additionally need the parity flag.
static int float_compare(Ins *in) {
    int size = in->size, a = xmm_use(in->a, XMM15);
    bool swap = in->cc == CC_LT || in->cc == CC_LE; // a < b  <=>  b > a
    if (swap) {
        int b;
        if (in->b_imm) x_fload(b = XMM14, fconst(in->fimm, size), size);
        else b = xmm_use(in->b, XMM14);
        x_ucomi_rr(b, a, size);
    } else if (in->b_mem) {
        x_ucomi_rm(a, copy_mem(in->m, R11), size);
    } else if (in->b_imm) {
        x_ucomi_rm(a, fconst(in->fimm, size), size);
    } else if (reg_of(in->b) >= 0) {
        x_ucomi_rr(a, reg_of(in->b), size);
    } else {
        x_ucomi_rm(a, spill_mem(in->b), size);
    }
    switch (in->cc) {
    case CC_EQ: return XE;
    case CC_NE: return XNE;
    case CC_LT: case CC_GT: return XA;
    default: return XAE;
    }
}

static void gen_int_binop(Ins *in) {
    static const int alu[] = {[OP_ADD] = ALU_ADD, [OP_SUB] = ALU_SUB, [OP_AND] = ALU_AND, [OP_OR] = ALU_OR, [OP_XOR] = ALU_XOR};
    int op = in->op, a = in->a, b = in->b;
    int D = reg_of(in->dst), W = D >= 0 ? D : R10;
    bool commutative = op != OP_SUB;
    if (in->b_mem) {
        XMem x = copy_mem(in->m, R11);
        if ((W == x.base || W == x.index) && reg_of(a) != W) W = R10; // dst shares an address register
        gp_get(W, a);
        if (op == OP_MUL) x_imul_rm(W, x);
        else x_alu_rm(alu[op], W, x);
        if (W != D) {
            if (D >= 0) x_mov_rr(D, W);
            else def_done(in->dst, W);
        }
        return;
    }
    if (!in->b_imm && reg_of(b) >= 0 && W == reg_of(b) && reg_of(a) != W) {
        if (commutative) {
            int t = a;
            a = b;
            b = t;
        } else {
            W = R10; // dst shares b's register: compute elsewhere
        }
    }
    int A = reg_of(a);
    if (op == OP_MUL && in->b_imm) {
        if (A < 0) gp_get(W, a), A = W;
        x_imul_rri(W, A, (int32_t)in->imm);
    } else if (op == OP_ADD && A >= 0 && A != W && (in->b_imm || reg_of(b) >= 0)) {
        // three-operand add
        if (in->b_imm) x_lea(W, (XMem){A, -1, 1, (int32_t)in->imm, -1, -1});
        else x_lea(W, (XMem){A, reg_of(b), 1, 0, -1, -1});
    } else {
        gp_get(W, a);
        if (in->b_imm) x_alu_ri(alu[op], W, (int32_t)in->imm);
        else if (op == OP_MUL) {
            if (reg_of(b) >= 0) x_imul_rr(W, reg_of(b));
            else x_imul_rm(W, spill_mem(b));
        } else if (reg_of(b) >= 0) x_alu_rr(alu[op], W, reg_of(b));
        else x_alu_rm(alu[op], W, spill_mem(b));
    }
    if (W != D) {
        if (D >= 0) x_mov_rr(D, W);
        else def_done(in->dst, W);
    }
}

static void gen_float_binop(Ins *in) {
    int fop = in->op == OP_FADD ? F_ADD : in->op == OP_FSUB ? F_SUB : in->op == OP_FMUL ? F_MUL : F_DIV;
    int a = in->a, b = in->b, size = in->size;
    int D = reg_of(in->dst), W = D >= 0 ? D : XMM15;
    if (!in->b_imm && !in->b_mem && reg_of(b) >= 0 && W == reg_of(b) && reg_of(a) != W) {
        if (fop == F_ADD || fop == F_MUL) {
            int t = a;
            a = b;
            b = t;
        } else {
            W = XMM15;
        }
    }
    xmm_get(W, a);
    if (in->b_mem) x_fop_rm(fop, W, copy_mem(in->m, R11), size);
    else if (in->b_imm) x_fop_rm(fop, W, fconst(in->fimm, size), size);
    else if (reg_of(b) >= 0) x_fop_rr(fop, W, reg_of(b), size);
    else x_fop_rm(fop, W, spill_mem(b), size);
    if (W != D) {
        if (D >= 0) x_fmov_rr(D, W);
        else def_done(in->dst, W);
    }
}

static void gen_call(Ins *in) {
    int n = in->nargs;
    int *where = xalloc(sizeof(int) * (size_t)(n + 1));
    classify_args(in->args, n, where);
    for (int i = 0; i < n; i++) { // stack arguments first: they only need scratch registers
        if (where[i] >= 0) continue;
        XMem slot = rsp_mem(8 * (-1 - where[i]));
        if (is_xmm(in->args[i])) x_fstore(slot, xmm_use(in->args[i], XMM15), 8);
        else x_store(slot, gp_use(in->args[i], R11), 8);
    }
    if (in->op == OP_CALLI) gp_get(R10, in->a); // before the argument registers are overwritten
    load_fixed(n, in->args, where, false);
    load_fixed(n, in->args, where, true);
    if (in->op == OP_CALLI) x_call_r(R10);
    else x_call_fn(in->fn);
    if (live(in->dst)) {
        if (is_xmm(in->dst)) {
            if (reg_of(in->dst) >= 0) x_fmov_rr(reg_of(in->dst), 0);
            else def_done(in->dst, 0);
        } else if (reg_of(in->dst) >= 0) x_mov_rr(reg_of(in->dst), RAX);
        else def_done(in->dst, RAX);
    }
    free(where);
}

static void gen_entry(Ins *in) {
    int n = in->nargs;
    if (!n) return;
    int *where = xalloc(sizeof(int) * (size_t)(n + 1));
    int saved = stack_arg_bytes;
    classify_args(in->args, n, where);
    stack_arg_bytes = saved; // incoming, not outgoing
    // 1. register arguments whose home is a stack slot
    for (int i = 0; i < n; i++) {
        int v = in->args[i];
        if (where[i] < 0 || !live(v) || reg_of(v) >= 0) continue;
        if (is_xmm(v)) x_fstore(spill_mem(v), where[i], 8);
        else x_store(spill_mem(v), where[i], 8);
    }
    // 2. register to register, in parallel
    for (int xmm = 0; xmm < 2; xmm++) {
        int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
        for (int i = 0; i < n; i++) {
            int v = in->args[i];
            if (where[i] >= 0 && live(v) && reg_of(v) >= 0 && is_xmm(v) == (bool)xmm) dst[m] = reg_of(v), src[m++] = where[i];
        }
        parallel_move(m, dst, src, xmm);
    }
    // 3. arguments passed on the stack
    for (int i = 0; i < n; i++) {
        int v = in->args[i];
        if (where[i] >= 0 || !live(v)) continue;
        XMem m = rsp_mem(frame_size + 8 * npushed + 8 + 8 * (-1 - where[i]));
        if (is_xmm(v)) {
            int r = def_reg(v, XMM15);
            x_fload(r, m, 8);
            def_done(v, r);
        } else {
            int r = def_reg(v, R11);
            x_load(r, m, 8, false);
            def_done(v, r);
        }
    }
    free(where);
}

static void gen_memcpy(Ins *in) {
    int64_t n = in->imm;
    if (n > INLINE_COPY_MAX) {
        addr_into(R10, in->m);
        addr_into(R11, in->m2);
        x_mov_rr(RDI, R10);
        x_mov_rr(RSI, R11);
        x_mov_ri(RCX, n);
        x_rep_movsb();
        return;
    }
    XMem d = copy_mem(in->m, R10), s = copy_mem(in->m2, R11);
    int64_t off = 0;
#define CHUNK16(o) (s.disp += (int32_t)(o), d.disp += (int32_t)(o), x_movups_load(XMM15, s), x_movups_store(d, XMM15), \
                    s.disp -= (int32_t)(o), d.disp -= (int32_t)(o))
#define CHUNK8(o) (s.disp += (int32_t)(o), d.disp += (int32_t)(o), x_fload(XMM15, s, 8), x_fstore(d, XMM15, 8), \
                   s.disp -= (int32_t)(o), d.disp -= (int32_t)(o))
    if (n >= 16) {
        for (; off + 16 <= n; off += 16) CHUNK16(off);
        if (off < n) CHUNK16(n - 16); // overlapping tail
    } else { // 9..15 bytes (smaller copies are expanded by the front end)
        CHUNK8(0);
        CHUNK8(n - 8);
    }
}

static void gen_memzero(Ins *in) {
    int64_t n = in->imm;
    if (n > INLINE_COPY_MAX) {
        addr_into(R10, in->m);
        x_mov_rr(RDI, R10);
        x_mov_ri(RAX, 0);
        x_mov_ri(RCX, n);
        x_rep_stosb();
        return;
    }
    XMem d = copy_mem(in->m, R10);
    x_xorps(XMM15, XMM15);
    int64_t off = 0;
#define ZERO16(o) (d.disp += (int32_t)(o), x_movups_store(d, XMM15), d.disp -= (int32_t)(o))
#define ZERO8(o) (d.disp += (int32_t)(o), x_fstore(d, XMM15, 8), d.disp -= (int32_t)(o))
    if (n >= 16) {
        for (; off + 16 <= n; off += 16) ZERO16(off);
        if (off < n) ZERO16(n - 16);
    } else {
        ZERO8(0);
        ZERO8(n - 8);
    }
}

static void gen_ins(Ins *in, int next) {
    int D = in->dst >= 0 ? reg_of(in->dst) : -1, W, A, l1, l2;
    XMem m;
    switch (in->op) {
    case OP_ENTRY: gen_entry(in); break;
    case OP_IMM:
        if (D >= 0) x_mov_ri(D, in->imm);
        else if (in->imm >= INT32_MIN && in->imm <= INT32_MAX) x_store_imm(spill_mem(in->dst), (int32_t)in->imm, 8);
        else x_mov_ri(R10, in->imm), def_done(in->dst, R10);
        break;
    case OP_FIMM: {
        W = def_reg(in->dst, XMM15);
        uint64_t bits;
        memcpy(&bits, &in->fimm, 8);
        if (bits == 0) x_xorps(W, W);
        else x_fload(W, fconst(in->fimm, in->size), in->size);
        def_done(in->dst, W);
        break;
    }
    case OP_MOV:
        if (is_xmm(in->dst)) {
            if (D >= 0) xmm_get(D, in->a);
            else def_done(in->dst, xmm_use(in->a, XMM15));
        } else if (D >= 0) gp_get(D, in->a);
        else def_done(in->dst, gp_use(in->a, R10));
        break;
    case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: gen_int_binop(in); break;
    case OP_SHL: case OP_SHR: case OP_SAR: {
        int kind = in->op == OP_SHL ? SH_SHL : in->op == OP_SHR ? SH_SHR : SH_SAR;
        if (in->b_imm) {
            W = def_reg(in->dst, R10);
            gp_get(W, in->a);
            x_shift_ri(kind, W, (int)in->imm);
            def_done(in->dst, W);
            break;
        }
        int B = reg_of(in->b);
        W = D >= 0 && D != RCX && D != B ? D : R10;
        if (D == B && reg_of(in->a) == D) W = D == RCX ? R10 : D; // a and b are the same value
        gp_get(W, in->a);
        gp_get(RCX, in->b);
        x_shift_cl(kind, W);
        if (W != D) {
            if (D >= 0) x_mov_rr(D, W);
            else def_done(in->dst, W);
        }
        break;
    }
    case OP_SDIV: case OP_UDIV: case OP_SREM: case OP_UREM: {
        bool sg = in->op == OP_SDIV || in->op == OP_SREM, rem = in->op == OP_SREM || in->op == OP_UREM;
        int B = gp_use(in->b, R11);
        if (B == RAX || B == RDX) x_mov_rr(R11, B), B = R11;
        gp_get(RAX, in->a);
        if (!sg) x_mov_ri(RDX, 0);
        else if (in->size == 8) x_cqo();
        else x_cdq();
        x_div(B, sg, in->size);
        int res = rem ? RDX : RAX;
        if (D >= 0) {
            if (in->size == 4) x_ext(D, res, 4, false); // only the low half is defined
            else x_mov_rr(D, res);
        } else {
            if (in->size == 4) x_ext(res, res, 4, false);
            def_done(in->dst, res);
        }
        break;
    }
    case OP_SMULHI: case OP_UMULHI: {
        int B = gp_use(in->b, R11);
        if (B == RAX || B == RDX) x_mov_rr(R11, B), B = R11;
        gp_get(RAX, in->a);
        x_mul1(B, in->op == OP_SMULHI);
        if (D >= 0) x_mov_rr(D, RDX);
        else def_done(in->dst, RDX);
        break;
    }
    case OP_NEG: case OP_NOT:
        W = def_reg(in->dst, R10);
        gp_get(W, in->a);
        if (in->op == OP_NEG) x_neg(W);
        else x_not(W);
        def_done(in->dst, W);
        break;
    case OP_EXT:
        W = def_reg(in->dst, R10);
        x_ext(W, gp_use(in->a, R10), in->size, in->sign);
        def_done(in->dst, W);
        break;
    case OP_SETCC:
        int_compare(in);
        W = def_reg(in->dst, R10);
        x_setcc(xcc_of(in->cc), W);
        x_movzx8(W, W);
        def_done(in->dst, W);
        break;
    case OP_FSETCC: {
        int xcc = float_compare(in);
        W = def_reg(in->dst, R10);
        x_setcc(xcc, W);
        x_movzx8(W, W);
        if (in->cc == CC_EQ || in->cc == CC_NE) { // unordered (NaN) sets the parity flag
            x_setcc(in->cc == CC_EQ ? XNP : XP, R11);
            x_movzx8(R11, R11);
            x_alu_rr(in->cc == CC_EQ ? ALU_AND : ALU_OR, W, R11);
        }
        def_done(in->dst, W);
        break;
    }
    case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV: gen_float_binop(in); break;
    case OP_FNEG:
        W = def_reg(in->dst, XMM15);
        xmm_get(W, in->a);
        x_fload(XMM14, fconst(-0.0, in->size), in->size); // just the sign bit
        x_xorps(W, XMM14);
        def_done(in->dst, W);
        break;
    case OP_FSQRT:
        W = def_reg(in->dst, XMM15);
        if (reg_of(in->a) >= 0) x_fop_rr(F_SQRT, W, reg_of(in->a), in->size);
        else x_fop_rm(F_SQRT, W, spill_mem(in->a), in->size);
        def_done(in->dst, W);
        break;
    case OP_SI2F:
        A = gp_use(in->a, R10);
        W = def_reg(in->dst, XMM15);
        x_xorps(W, W); // break the dependency on the register's old value
        x_cvtsi2f(W, A, in->size);
        def_done(in->dst, W);
        break;
    case OP_UI2F: // u64 -> float: values >= 2^63 are halved (rounding to odd), converted and doubled
        A = gp_use(in->a, R10);
        W = def_reg(in->dst, XMM15);
        l1 = x_new_label(), l2 = x_new_label();
        x_xorps(W, W);
        x_test_rr(A, A);
        x_jcc(XS, l1);
        x_cvtsi2f(W, A, in->size);
        x_jmp(l2);
        x_bind(l1);
        x_mov_rr(R11, A);
        x_shift_ri(SH_SHR, R11, 1);
        x_mov_rr(R10, A);
        x_alu_ri(ALU_AND, R10, 1);
        x_alu_rr(ALU_OR, R11, R10);
        x_cvtsi2f(W, R11, in->size);
        x_fop_rr(F_ADD, W, W, in->size);
        x_bind(l2);
        def_done(in->dst, W);
        break;
    case OP_F2SI:
        W = def_reg(in->dst, R10);
        x_cvttf2si(W, xmm_use(in->a, XMM15), in->size);
        def_done(in->dst, W);
        break;
    case OP_F2UI: // float -> u64: values >= 2^63 are converted after subtracting 2^63
        A = xmm_use(in->a, XMM15);
        W = def_reg(in->dst, R10);
        l1 = x_new_label(), l2 = x_new_label();
        x_fload(XMM14, fconst(9223372036854775808.0, in->size), in->size);
        x_ucomi_rr(A, XMM14, in->size);
        x_jcc(XAE, l1);
        x_cvttf2si(W, A, in->size);
        x_jmp(l2);
        x_bind(l1);
        x_fmov_rr(XMM15, A);
        x_fop_rr(F_SUB, XMM15, XMM14, in->size);
        x_cvttf2si(W, XMM15, in->size);
        x_mov_ri(R11, INT64_MIN);
        x_alu_rr(ALU_XOR, W, R11);
        x_bind(l2);
        def_done(in->dst, W);
        break;
    case OP_F2F:
        W = def_reg(in->dst, XMM15);
        x_cvtf2f(W, xmm_use(in->a, XMM15), in->size == 8 ? 4 : 8);
        def_done(in->dst, W);
        break;
    case OP_LOAD:
        m = xmem(in->m, R10, R11);
        if (is_xmm(in->dst)) {
            W = def_reg(in->dst, XMM15);
            x_fload(W, m, in->size);
        } else {
            W = def_reg(in->dst, R10);
            x_load(W, m, in->size, in->sign);
        }
        def_done(in->dst, W);
        break;
    case OP_STORE:
        m = xmem(in->m, R10, R11);
        if (in->b_imm) {
            x_store_imm(m, (int32_t)in->imm, in->size);
        } else if (is_xmm(in->a)) {
            x_fstore(m, xmm_use(in->a, XMM15), in->size);
        } else if (reg_of(in->a) >= 0) {
            x_store(m, reg_of(in->a), in->size);
        } else { // spilled value: find a free scratch register
            bool used10 = m.base == R10 || m.index == R10, used11 = m.base == R11 || m.index == R11;
            if (used10 && used11) {
                x_lea(R10, m);
                m = (XMem){R10, -1, 1, 0, -1, -1};
                used11 = false;
            }
            int s = used11 ? R10 : R11;
            x_load(s, spill_mem(in->a), 8, false);
            x_store(m, s, in->size);
        }
        break;
    case OP_LEA:
        m = xmem(in->m, R10, R11);
        W = def_reg(in->dst, R10);
        if (m.base >= 0 && m.index < 0 && m.disp == 0) x_mov_rr(W, m.base);
        else x_lea(W, m);
        def_done(in->dst, W);
        break;
    case OP_FNADDR:
        W = def_reg(in->dst, R10);
        x_lea(W, (XMem){-1, -1, 1, 0, -1, in->fn});
        def_done(in->dst, W);
        break;
    case OP_CALL: case OP_CALLI: gen_call(in); break;
    case OP_SYSCALL: {
        int targets[7];
        for (int i = 0; i < in->nargs; i++) targets[i] = sys_arg_regs[i];
        load_fixed(in->nargs, in->args, targets, false);
        x_syscall();
        if (g_target_os == OS_MACOS) { // macOS flags errors with carry; normalise to -errno like Linux
            l1 = x_new_label();
            x_jcc(XAE, l1);
            x_neg(RAX);
            x_bind(l1);
        }
        if (live(in->dst)) {
            if (D >= 0) x_mov_rr(D, RAX);
            else def_done(in->dst, RAX);
        }
        break;
    }
    case OP_MEMCPY: gen_memcpy(in); break;
    case OP_MEMZERO: gen_memzero(in); break;
    case OP_REPMOVS: {
        int targets[3] = {RDI, RSI, RCX};
        load_fixed(3, in->args, targets, false);
        x_rep_movsb();
        break;
    }
    case OP_REPSTOS: {
        int targets[3] = {RDI, RAX, RCX};
        load_fixed(3, in->args, targets, false);
        x_rep_stosb();
        break;
    }
    case OP_JMP:
        if (in->t1 != next) x_jmp(block_label[in->t1]);
        break;
    case OP_BR:
        int_compare(in);
        branch_to(xcc_of(in->cc), in->t1, in->t2, next);
        break;
    case OP_FBR: {
        int xcc = float_compare(in);
        if (in->cc == CC_EQ) { // equal and not unordered
            x_jcc(XP, block_label[in->t2]);
            branch_to(XE, in->t1, in->t2, next);
        } else if (in->cc == CC_NE) { // not equal, or unordered
            x_jcc(XP, block_label[in->t1]);
            branch_to(XNE, in->t1, in->t2, next);
        } else {
            branch_to(xcc, in->t1, in->t2, next);
        }
        break;
    }
    case OP_RET:
        if (in->b_imm) x_mov_ri(RAX, in->imm);
        else if (in->a >= 0 && is_xmm(in->a)) xmm_get(0, in->a);
        else if (in->a >= 0) gp_get(RAX, in->a);
        epilogue();
        break;
    }
}

static void gen_func(void) {
    cleanup_cfg();
    licm();
    local_cse();
    fold_loads();
    liveness();
    for (int round = 0; round < 8 && dead_code(); round++) liveness();
    allocate();

    // frame layout: [outgoing stack args][slots...]
    uint32_t used = 0;
    for (int v = 0; v < F->nvregs; v++)
        if (F->vregs[v].end >= 0 && F->vregs[v].reg >= 0 && F->vregs[v].cls == CLS_GP) used |= BIT(F->vregs[v].reg);
    npushed = 0;
    static const int callee_saved[6] = {RBX, RBP, R12, R13, R14, R15};
    for (int i = 0; i < 6; i++)
        if (used & BIT(callee_saved[i])) pushed[npushed++] = callee_saved[i];
    int64_t off = stack_arg_bytes;
    for (int i = 0; i < F->nslots; i++) {
        Slot *s = &F->slots[i];
        int64_t al = s->align > 16 ? 16 : s->align;
        off = (off + al - 1) / al * al;
        s->off = off;
        off += s->size;
    }
    if (off > 0 || has_calls) // keep rsp 16-byte aligned at calls
        while ((off + 8 * npushed + 8) % 16) off++;
    if (off > INT32_MAX / 2) fatal("stack frame of `%s` is too large", F->name);
    frame_size = (int)off;

    x_reset_labels();
    block_label = xalloc(sizeof(int) * (size_t)(F->nblocks + 1));
    for (int i = 0; i < F->nblocks; i++) block_label[i] = x_new_label();
    F->code_off = x_pos();
    x_text("\n%s:", x_fn_name(F->id));
    size_t listing_start = g_asm.len;
    note_line(F->file, F->line);
    for (int i = 0; i < npushed; i++) x_push(pushed[i]);
    if (frame_size) x_alu_ri(ALU_SUB, RSP, frame_size);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        if (k > 0) x_bind(block_label[F->order[k]]);
        int next = k + 1 < F->norder ? F->order[k + 1] : -1;
        for (int i = 0; i < b->n; i++) {
            note_line(b->ins[i].file, b->ins[i].line);
            gen_ins(&b->ins[i], next);
        }
    }
    F->code_len = x_pos() - F->code_off;
    x_prune_labels(listing_start);
    for (int k = 0; k < F->norder; k++) free(F->blocks[F->order[k]].live_in);
    free(block_label);
}

// ---------------------------------------------------------------- inlining
//
// A call to a small, non-recursive function is replaced by a copy of that
// function's body: its blocks, registers and stack slots are duplicated into
// the caller, arguments become plain moves, and every `return` becomes a jump
// to the code after the call. Functions are processed callees-first, so a
// body that gets copied has already had its own calls expanded.

#define INLINE_MAX_INS 20      // callees up to this many IR instructions are always inlined
#define INLINE_MAX_SINGLE 300  // a function with exactly one call site may be this big
#define INLINE_MAX_CALLER 6000

bool g_no_inline;
static int *call_sites; // per function: number of direct calls to it in the whole program

static int func_size(Func *f) {
    int n = 0;
    for (int k = 0; k < f->norder; k++) n += f->blocks[f->order[k]].n;
    return n;
}

static int add_block(Func *f, int depth) {
    Block b = {0};
    b.depth = depth;
    b.code_off = -1;
    PUSH(f->blocks, f->nblocks, b);
    return f->nblocks - 1;
}

// Replace the call at instruction `ii` of block `bi` in `f` with the body of `g`.
// Returns the block that now holds the instructions after the call.
static int inline_call(Func *f, int bi, int ii, Func *g) {
    Ins call = f->blocks[bi].ins[ii];
    int depth = f->blocks[bi].depth;
    int *vmap = xalloc(sizeof(int) * (size_t)(g->nvregs + 1));
    int *smap = xalloc(sizeof(int) * (size_t)(g->nslots + 1));
    int *bmap = xalloc(sizeof(int) * (size_t)(g->nblocks + 1));
    for (int v = 0; v < g->nvregs; v++) {
        VReg r = {0};
        r.cls = g->vregs[v].cls;
        r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
        PUSH(f->vregs, f->nvregs, r);
        vmap[v] = f->nvregs - 1;
    }
    for (int s = 0; s < g->nslots; s++) {
        PUSH(f->slots, f->nslots, g->slots[s]);
        smap[s] = f->nslots - 1;
    }
    for (int b = 0; b < g->nblocks; b++) bmap[b] = -1;
    for (int k = 0; k < g->norder; k++) {
        int gb = g->order[k];
        bmap[gb] = add_block(f, depth + g->blocks[gb].depth);
        f->blocks[bmap[gb]].keep = g->blocks[gb].keep;
    }
    int cont = add_block(f, depth);

    // split the calling block: everything after the call moves to `cont`
    for (int j = ii + 1; j < f->blocks[bi].n; j++) PUSH(f->blocks[cont].ins, f->blocks[cont].n, f->blocks[bi].ins[j]);
    f->blocks[bi].n = ii;
    f->blocks[cont].keep = f->blocks[bi].keep;
    f->blocks[bi].keep = false;

#define BLANK ((Ins){.dst = -1, .a = -1, .b = -1, .t1 = -1, .t2 = -1, .fn = -1, .m = {-1, -1, 1, 0, -1, -1}, .m2 = {-1, -1, 1, 0, -1, -1}})
    // arguments become the callee's parameters
    Ins *entry = &g->blocks[g->order[0]].ins[0];
    for (int k = 0; k < call.nargs; k++) {
        Ins mv = BLANK;
        mv.op = OP_MOV, mv.dst = vmap[entry->args[k]], mv.a = call.args[k];
        PUSH(f->blocks[bi].ins, f->blocks[bi].n, mv);
    }
    Ins jmp = BLANK;
    jmp.op = OP_JMP, jmp.t1 = bmap[g->order[0]];
    PUSH(f->blocks[bi].ins, f->blocks[bi].n, jmp);

    // copy the body, renaming everything it refers to
    for (int k = 0; k < g->norder; k++) {
        Block *src = &g->blocks[g->order[k]];
        int nb = bmap[g->order[k]];
        for (int i = 0; i < src->n; i++) {
            Ins in = src->ins[i];
            if (in.op == OP_ENTRY) continue;
#define MAPV(x) if ((x) >= 0) (x) = vmap[x]
            MAPV(in.a);
            MAPV(in.b);
            MAPV(in.m.base);
            MAPV(in.m.index);
            MAPV(in.m2.base);
            MAPV(in.m2.index);
            if (in.m.slot >= 0) in.m.slot = smap[in.m.slot];
            if (in.m2.slot >= 0) in.m2.slot = smap[in.m2.slot];
            if (in.op == OP_RET) { // hand the result to the caller and continue after the call
                if (call.dst >= 0 && (in.b_imm || in.a >= 0)) {
                    Ins res = BLANK;
                    res.dst = call.dst;
                    if (in.b_imm) res.op = OP_IMM, res.imm = in.imm;
                    else res.op = OP_MOV, res.a = in.a;
                    PUSH(f->blocks[nb].ins, f->blocks[nb].n, res);
                }
                Ins back = BLANK;
                back.op = OP_JMP, back.t1 = cont;
                PUSH(f->blocks[nb].ins, f->blocks[nb].n, back);
                continue;
            }
            MAPV(in.dst);
            if (in.t1 >= 0) in.t1 = bmap[in.t1];
            if (in.t2 >= 0) in.t2 = bmap[in.t2];
            if (in.nargs) {
                int *args = xalloc(sizeof(int) * (size_t)in.nargs);
                for (int a = 0; a < in.nargs; a++) args[a] = vmap[in.args[a]];
                in.args = args;
            }
#undef MAPV
            PUSH(f->blocks[nb].ins, f->blocks[nb].n, in);
        }
    }

    // layout: the copied blocks and the continuation follow the calling block
    int *order = xalloc(sizeof(int) * (size_t)(f->norder + g->norder + 2) * 2), n = 0;
    for (int k = 0; k < f->norder; k++) {
        order[n++] = f->order[k];
        if (f->order[k] != bi) continue;
        for (int j = 0; j < g->norder; j++) order[n++] = bmap[g->order[j]];
        order[n++] = cont;
    }
    f->order = NULL, f->norder = 0;
    for (int k = 0; k < n; k++) PUSH(f->order, f->norder, order[k]);
    free(order);

    // loops: the caller's loops that ended at (or were entered from) the split block now
    // do so at its second half; the callee's loops come along, innermost first
    for (int l = 0; l < f->nloops; l++) {
        if (f->loops[l].last == bi) f->loops[l].last = cont;
        if (f->loops[l].pre == bi) f->loops[l].pre = cont;
    }
    LoopInfo *loops = NULL;
    int nloops = 0;
    for (int l = 0; l < g->nloops; l++) {
        LoopInfo li = g->loops[l];
        if (bmap[li.pre] < 0 || bmap[li.first] < 0 || bmap[li.last] < 0) continue;
        li.pre = bmap[li.pre], li.first = bmap[li.first], li.last = bmap[li.last];
        PUSH(loops, nloops, li);
    }
    for (int l = 0; l < f->nloops; l++) PUSH(loops, nloops, f->loops[l]);
    f->loops = loops, f->nloops = nloops;
    free(vmap);
    free(smap);
    free(bmap);
    return cont;
}

static void inline_into(int fid) {
    Module *M = &g_mod;
    Func *f = M->funcs[fid];
    f->inline_state = 1;
    for (int i = 0; i < f->nrefs; i++)
        if (M->funcs[f->refs[i]]->inline_state == 0) inline_into(f->refs[i]);

    bool recursive = false;
    int original = f->nblocks; // copied bodies are not scanned again
    for (int start = 0; start < original; start++) {
        int bi = start;
        for (int ii = 0; ii < f->blocks[bi].n; ii++) {
            Ins *in = &f->blocks[bi].ins[ii];
            if (in->op != OP_CALL) continue;
            if (in->fn == fid) {
                recursive = true;
                continue;
            }
            Func *g = M->funcs[in->fn];
            if (g_no_inline || g->inline_state != 2 || !g->inline_ok || func_size(f) > INLINE_MAX_CALLER) continue;
            bi = inline_call(f, bi, ii, g);
            ii = -1; // carry on in the continuation block
        }
    }
    int size = func_size(f);
    f->inline_ok = !recursive && (size <= INLINE_MAX_INS || (call_sites[fid] == 1 && size <= INLINE_MAX_SINGLE));
    f->inline_state = 2;
}

// After inlining, find out again which functions are still called at all.
static void rebuild_refs(Func *f) {
    f->refs = NULL, f->nrefs = 0;
    for (int k = 0; k < f->norder; k++) {
        Block *b = &f->blocks[f->order[k]];
        for (int i = 0; i < b->n; i++) {
            int fn = b->ins[i].op == OP_CALL || b->ins[i].op == OP_FNADDR ? b->ins[i].fn : -1;
            bool have = fn < 0;
            for (int j = 0; j < f->nrefs && !have; j++) have = f->refs[j] == fn;
            if (!have) PUSH(f->refs, f->nrefs, fn);
        }
    }
}

void backend_run(bool want_asm) {
    Module *M = &g_mod;
    x_listing = want_asm;

    // only functions reachable from main (or stored in global data) are compiled
    int *stack = xalloc(sizeof(int) * (size_t)(M->nfuncs + 1)), sp = 0;
#define ROOT(f)                                                   \
    do {                                                          \
        if ((f) >= 0 && !M->funcs[f]->reachable) M->funcs[f]->reachable = true, stack[sp++] = (f); \
    } while (0)
    ROOT(M->main_fn);
    ROOT(M->exit_fn);
    for (int i = 0; i < M->ndrelocs; i++) ROOT(M->drelocs[i].target_fn);
    while (sp) {
        Func *f = M->funcs[stack[--sp]];
        for (int i = 0; i < f->nrefs; i++) ROOT(f->refs[i]);
    }
    // inline, then work out again what is still reachable: fully inlined functions disappear
    call_sites = xalloc(sizeof(int) * (size_t)(M->nfuncs + 1));
    for (int i = 0; i < M->nfuncs; i++) {
        Func *f = M->funcs[i];
        if (!f->reachable) continue;
        for (int k = 0; k < f->norder; k++)
            for (int j = 0; j < f->blocks[f->order[k]].n; j++)
                if (f->blocks[f->order[k]].ins[j].op == OP_CALL) call_sites[f->blocks[f->order[k]].ins[j].fn]++;
    }
    for (int i = 0; i < M->nfuncs; i++)
        if (M->funcs[i]->reachable && M->funcs[i]->inline_state == 0) inline_into(i);
    for (int i = 0; i < M->nfuncs; i++) {
        if (M->funcs[i]->reachable) rebuild_refs(M->funcs[i]);
        M->funcs[i]->reachable = false;
    }
    ROOT(M->main_fn);
    ROOT(M->exit_fn);
    for (int i = 0; i < M->ndrelocs; i++) ROOT(M->drelocs[i].target_fn);
    while (sp) {
        Func *f = M->funcs[stack[--sp]];
        for (int i = 0; i < f->nrefs; i++) ROOT(f->refs[i]);
    }

    // entry stub: the kernel jumps here with argc at [rsp] and argv right after it
    x_text("_start:");
    x_load(RDI, rsp_mem(0), 8, false);
    x_lea(RSI, rsp_mem(8));
    x_alu_ri(ALU_AND, RSP, -16);
    x_call_fn(M->main_fn);
    if (M->main_returns_value) x_mov_rr(RDI, RAX);
    else x_mov_ri(RDI, 0);
    if (M->exit_fn >= 0) {
        x_call_fn(M->exit_fn);
    } else {
        x_mov_ri(RAX, g_target_os == OS_MACOS ? 0x2000001 : 60);
        x_syscall();
    }
    x_ud2(); // exit does not return; this also tells disassemblers where the stub ends

    for (int i = 0; i < M->nfuncs; i++) {
        if (!M->funcs[i]->reachable) continue;
        F = M->funcs[i];
        gen_func();
    }
}
