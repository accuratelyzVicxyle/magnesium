// Magnesium compiler - the optimizer: IR -> better IR, for every target.
//
// Whole program (driven by backend_run() in back.c): find the functions that never return,
// then inline (callees first; every function is cleaned up before its callers look at it).
//
// Per function (optimize()):
//   1. clean-up to a fixed point: jump threading, block merging, constants and
//      copies, folding, dead code, common subexpressions, memory value
//      forwarding, dead stores
//   2. loops: rotation, invariant code motion, induction variables
//   3. if-conversion (conditional moves)              [targets with TF_SELECT]
//   4. target forms: read-modify-write, test, load folding, jump tables
//                                                     [TF_RMW, TF_TEST_CC, TF_LOAD_OPERAND, TF_SWITCH]
//   5. cold code, parameter splitting, loop depths for the register allocator
// The IR is three-address code over mutable virtual registers (not SSA); the
// passes rely on "SSA-like" vregs (one definition that dominates all uses).
// Nothing here names a machine register or emits code: the target is consulted
// only through T->forms.
//
// Debugging aids (environment): MAGNESIUM_DUMP_IR=<function|*> prints the IR
// after each stage, MAGNESIUM_NO=<names> switches optimizations off (see
// opt_off), MAGNESIUM_INLINE_LOG=1 lists inlining sizes.
#include "backend.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------- IR helpers

bool is_pure(int op) {
    switch (op) {
    case OP_IMM: case OP_FIMM: case OP_MOV: case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR:
    case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR: case OP_SDIV: case OP_UDIV: case OP_SREM: case OP_UREM:
    case OP_SMULHI: case OP_UMULHI: case OP_NEG: case OP_NOT: case OP_EXT: case OP_SETCC: case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV:
    case OP_FNEG: case OP_FSQRT: case OP_FSETCC: case OP_SI2F: case OP_UI2F: case OP_F2SI: case OP_F2UI:
    case OP_F2F: case OP_LOAD: case OP_LEA: case OP_FNADDR: case OP_SELECT:
    case OP_VLOAD: case OP_VSPLAT: case OP_VADD: case OP_VSUB: case OP_VMUL: case OP_VAND: case OP_VOR: case OP_VXOR:
    case OP_VSHL: case OP_VSHR: case OP_VSAR: case OP_VMIN: case OP_VMAX: case OP_VFADD: case OP_VFSUB: case OP_VFMUL:
    case OP_VFDIV: case OP_VFSQRT: case OP_VREDUCE:
        return true;
    default: return false;
    }
}

// Collect the vregs read by an instruction. Returns the count.
int ins_uses(Ins *i, int **out) {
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
    if (i->op != OP_ENTRY && i->op != OP_SWITCH)
        for (int k = 0; k < i->nargs; k++) buf[n++] = i->args[k];
    *out = buf;
    return n;
}

// The blocks control can go to after block `b` (a pointer into a shared buffer).
int block_succs(Block *b, int **out) {
    static int *buf;
    static int cap;
    Ins *last = b->n ? &b->ins[b->n - 1] : NULL;
    int need = 2 + (last ? last->nargs : 0);
    if (need > cap) {
        cap = need * 2;
        buf = realloc(buf, sizeof(int) * (size_t)cap);
    }
    int n = 0;
    if (last) {
        if (last->op == OP_JMP) buf[n++] = last->t1;
        else if (last->op == OP_BR || last->op == OP_FBR) buf[n++] = last->t1, buf[n++] = last->t2;
        else if (last->op == OP_SWITCH) {
            for (int i = 0; i < last->nargs; i++) buf[n++] = last->args[i];
            buf[n++] = last->t1;
        }
    }
    *out = buf;
    return n;
}

#define NOMEM_INIT {-1, -1, 1, 0, -1, -1}

// Debugging aid: MAGNESIUM_NO="licm,ifconv,..." switches individual optimizations off.
bool opt_off(const char *name) {
    const char *list = getenv("MAGNESIUM_NO");
    if (!list) return false;
    size_t n = strlen(name);
    for (const char *p = list; (p = strstr(p, name)) != NULL; p += n)
        if ((p == list || p[-1] == ',') && (p[n] == 0 || p[n] == ',')) return true;
    return false;
}

Ins mk_ins(int op) {
    Ins i = {.op = (uint8_t)op, .dst = -1, .a = -1, .b = -1, .t1 = -1, .t2 = -1, .fn = -1, .m = NOMEM_INIT, .m2 = NOMEM_INIT};
    return i;
}

bool fits32(int64_t v) { return v >= INT32_MIN && v <= INT32_MAX; }

// Pointers to every vreg field an instruction reads, so that uses can be rewritten in place.
int use_slots(Ins *i, int ***out) {
    static int **buf;
    static int cap;
    int need = 8 + i->nargs;
    if (need > cap) {
        cap = need * 2;
        buf = realloc(buf, sizeof(int *) * (size_t)cap);
    }
    int n = 0;
    if (i->a >= 0) buf[n++] = &i->a;
    if (i->b >= 0) buf[n++] = &i->b;
    if (i->m.base >= 0) buf[n++] = &i->m.base;
    if (i->m.index >= 0) buf[n++] = &i->m.index;
    if (i->m2.base >= 0) buf[n++] = &i->m2.base;
    if (i->m2.index >= 0) buf[n++] = &i->m2.index;
    if (i->op != OP_ENTRY && i->op != OP_SWITCH)
        for (int k = 0; k < i->nargs; k++) buf[n++] = &i->args[k];
    *out = buf;
    return n;
}

void ins_remove(Block *b, int i) {
    memmove(&b->ins[i], &b->ins[i + 1], sizeof(Ins) * (size_t)(b->n - 1 - i));
    b->n--;
}

void ins_insert(Block *b, int i, Ins in) {
    PUSH(b->ins, b->n, in);
    memmove(&b->ins[i + 1], &b->ins[i], sizeof(Ins) * (size_t)(b->n - 1 - i));
    b->ins[i] = in;
}

// Does the instruction read memory (besides a folded b_mem operand)?
bool reads_memory(int op) { return op == OP_LOAD || op == OP_VLOAD || op == OP_LOADV || op == OP_ASM; }

// Does the instruction write memory (or do something else that is not a plain computation)?
bool writes_memory(int op) {
    switch (op) {
    case OP_STORE: case OP_RMW: case OP_CALL: case OP_CALLI: case OP_SYSCALL: case OP_MEMCPY: case OP_MEMZERO:
    case OP_REPMOVS: case OP_REPSTOS: case OP_VSTORE:
    // asm blocks (even `nomem` ones) and volatile accesses keep their place among the memory
    // accesses around them in the passes that ask this (write_effect is more precise)
    case OP_ASM: case OP_LOADV: case OP_STOREV:
        return true;
    default: return false;
    }
}

// ---------------------------------------------------------------- IR listing (MAGNESIUM_DUMP_IR=<function>)

static const char *op_names[] = {
    [OP_ENTRY] = "entry", [OP_IMM] = "imm", [OP_FIMM] = "fimm", [OP_MOV] = "mov", [OP_ADD] = "add", [OP_SUB] = "sub",
    [OP_MUL] = "mul", [OP_AND] = "and", [OP_OR] = "or", [OP_XOR] = "xor", [OP_SHL] = "shl", [OP_SHR] = "shr",
    [OP_SAR] = "sar", [OP_SDIV] = "sdiv", [OP_UDIV] = "udiv", [OP_SREM] = "srem", [OP_UREM] = "urem",
    [OP_SMULHI] = "smulhi", [OP_UMULHI] = "umulhi", [OP_NEG] = "neg", [OP_NOT] = "not", [OP_EXT] = "ext",
    [OP_SETCC] = "setcc", [OP_FADD] = "fadd", [OP_FSUB] = "fsub", [OP_FMUL] = "fmul", [OP_FDIV] = "fdiv",
    [OP_FNEG] = "fneg", [OP_FSQRT] = "fsqrt", [OP_FSETCC] = "fsetcc", [OP_SI2F] = "si2f", [OP_UI2F] = "ui2f",
    [OP_F2SI] = "f2si", [OP_F2UI] = "f2ui", [OP_F2F] = "f2f", [OP_LOAD] = "load", [OP_STORE] = "store",
    [OP_LEA] = "lea", [OP_FNADDR] = "fnaddr", [OP_CALL] = "call", [OP_CALLI] = "calli", [OP_SYSCALL] = "syscall",
    [OP_MEMCPY] = "memcpy", [OP_MEMZERO] = "memzero", [OP_REPMOVS] = "repmovs", [OP_REPSTOS] = "repstos",
    [OP_JMP] = "jmp", [OP_BR] = "br", [OP_FBR] = "fbr", [OP_RET] = "ret", [OP_SWITCH] = "switch",
    [OP_SELECT] = "select", [OP_RMW] = "rmw", [OP_VLOAD] = "vload", [OP_VSTORE] = "vstore", [OP_VSPLAT] = "vsplat",
    [OP_VADD] = "vadd", [OP_VSUB] = "vsub", [OP_VMUL] = "vmul", [OP_VAND] = "vand", [OP_VOR] = "vor", [OP_VXOR] = "vxor",
    [OP_VSHL] = "vshl", [OP_VSHR] = "vshr", [OP_VSAR] = "vsar", [OP_VMIN] = "vmin", [OP_VMAX] = "vmax",
    [OP_VFADD] = "vfadd", [OP_VFSUB] = "vfsub", [OP_VFMUL] = "vfmul", [OP_VFDIV] = "vfdiv", [OP_VFSQRT] = "vfsqrt",
    [OP_VREDUCE] = "vreduce", [OP_ASM] = "asm", [OP_ASMOUT] = "asmout", [OP_LOADV] = "loadv", [OP_STOREV] = "storev",
};
static const char *cc_names[] = {"==", "!=", "<", "<=", ">", ">=", "<u", "<=u", ">u", ">=u", "&==0", "&!=0"};

static void dump_mem(Mem m) {
    fprintf(stderr, "[");
    if (m.slot >= 0) fprintf(stderr, "slot%d", m.slot);
    else if (m.sym >= 0) fprintf(stderr, "sym%d", m.sym);
    else fprintf(stderr, "v%d", m.base);
    if (m.index >= 0) fprintf(stderr, " + v%d*%d", m.index, m.scale);
    if (m.disp) fprintf(stderr, " %+d", m.disp);
    fprintf(stderr, "]");
}

void dump_ir(const char *when) {
    const char *want = getenv("MAGNESIUM_DUMP_IR");
    if (!want || (strcmp(want, F->name) != 0 && strcmp(want, "*") != 0)) return;
    fprintf(stderr, "---- %s: %s\n", F->name, when);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        fprintf(stderr, "B%d: (depth %d%s)\n", F->order[k], b->depth, b->keep ? ", keep" : "");
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            fprintf(stderr, "    ");
            if (in->dst >= 0) fprintf(stderr, "%s%d = ", F->vregs[in->dst].vec ? "x" : F->vregs[in->dst].cls == CLS_FP ? "f" : "v", in->dst);
            fprintf(stderr, "%s", op_names[in->op]);
            if (in->op == OP_VREDUCE) fprintf(stderr, "(%s)", op_names[in->cc]);
            if (in->op == OP_SETCC || in->op == OP_FSETCC || in->op == OP_BR || in->op == OP_FBR || in->op == OP_SELECT)
                fprintf(stderr, "(%s)", cc_names[in->cc]);
            if (in->size) fprintf(stderr, ".%d%s", in->size, in->sign ? "s" : "");
            if (in->a >= 0) fprintf(stderr, " v%d", in->a);
            if (in->b >= 0) fprintf(stderr, ", v%d", in->b);
            if (in->b_imm) {
                if (in->op >= OP_FADD && in->op <= OP_FSETCC) fprintf(stderr, ", #%g", in->fimm);
                else if (in->op == OP_FBR) fprintf(stderr, ", #%g", in->fimm);
                else fprintf(stderr, ", #%lld", (long long)in->imm);
            } else if (in->op == OP_IMM || in->op == OP_MEMCPY || in->op == OP_MEMZERO || in->op == OP_ASM || in->op == OP_ASMOUT) {
                fprintf(stderr, " #%lld", (long long)in->imm);
            } else if (in->op == OP_FIMM) {
                fprintf(stderr, " #%g", in->fimm);
            }
            if (in->b_mem || in->op == OP_LOAD || in->op == OP_STORE || in->op == OP_LEA || in->op == OP_MEMCPY ||
                in->op == OP_MEMZERO || in->op == OP_RMW || in->op == OP_VLOAD || in->op == OP_VSTORE || in->op == OP_LOADV ||
                in->op == OP_STOREV)
                fprintf(stderr, " "), dump_mem(in->m);
            if (in->op == OP_MEMCPY) fprintf(stderr, " <- "), dump_mem(in->m2);
            if (in->op == OP_CALL || in->op == OP_FNADDR) fprintf(stderr, " %s", g_mod.funcs[in->fn]->name);
            if (in->op == OP_SWITCH) {
                fprintf(stderr, " base %lld:", (long long)in->imm);
                for (int j = 0; j < in->nargs; j++) fprintf(stderr, " B%d", in->args[j]);
            } else if (in->nargs) {
                fprintf(stderr, " (");
                for (int j = 0; j < in->nargs; j++) fprintf(stderr, "%sv%d", j ? ", " : "", in->args[j]);
                fprintf(stderr, ")");
            }
            if (in->t1 >= 0) fprintf(stderr, " -> B%d", in->t1);
            if (in->t2 >= 0) fprintf(stderr, ", B%d", in->t2);
            fprintf(stderr, "\n");
        }
    }
}

static void count_uses_defs(int **nuses_out, int **ndefs_out);

// ---------------------------------------------------------------- CFG cleanup

static int thread_target(int t) {
    for (int hops = 0; hops < 16; hops++) {
        Block *b = &F->blocks[t];
        if (b->keep || b->n != 1 || b->ins[0].op != OP_JMP || b->ins[0].t1 == t) break;
        t = b->ins[0].t1;
    }
    return t;
}

void cleanup_cfg(void) {
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        if (!b->n) continue;
        Ins *last = &b->ins[b->n - 1];
        if (last->t1 >= 0) last->t1 = thread_target(last->t1);
        if (last->t2 >= 0) last->t2 = thread_target(last->t2);
        if (last->op == OP_SWITCH)
            for (int i = 0; i < last->nargs; i++) last->args[i] = thread_target(last->args[i]);
        if ((last->op == OP_BR || last->op == OP_FBR) && last->t1 == last->t2) { // both ways lead to the same place
            Ins j = mk_ins(OP_JMP);
            j.t1 = last->t1, j.file = last->file, j.line = last->line;
            *last = j;
        }
    }
    int *stack = xalloc(sizeof(int) * (size_t)(F->nblocks + 1));
    int sp = 0;
    for (int i = 0; i < F->nblocks; i++) F->blocks[i].reachable = false;
    stack[sp++] = F->order[0];
    F->blocks[F->order[0]].reachable = true;
    while (sp) {
        Block *b = &F->blocks[stack[--sp]];
        int *ts, n = block_succs(b, &ts);
        for (int i = 0; i < n; i++)
            if (!F->blocks[ts[i]].reachable) F->blocks[ts[i]].reachable = true, stack[sp++] = ts[i];
    }
    int n = 0;
    for (int k = 0; k < F->norder; k++)
        if (F->blocks[F->order[k]].reachable) F->order[n++] = F->order[k];
    F->norder = n;
    free(stack);
}

// ---------------------------------------------------------------- cold code
//
// Some functions never return: `exit`, `panic`, the handlers behind failed
// run-time checks. A block from which every path ends in a call to such a
// function runs at most once per program. Those blocks are "cold": they do
// not count when registers are handed out, loops are not optimized for their
// sake, and they are laid out behind the rest of the function so that the
// normal path runs straight through.

static bool dead_end(Block *b, int id) { // control never leaves this block for another one
    for (int i = 0; i < b->n; i++)
        if (b->ins[i].op == OP_CALL && g_mod.funcs[b->ins[i].fn]->noreturn) return true;
    return b->n == 1 && b->ins[0].op == OP_JMP && b->ins[0].t1 == id; // `loop { }`
}

static bool func_can_return(Func *f) {
    int *stack = xalloc(sizeof(int) * (size_t)(f->nblocks + 1)), sp = 0;
    char *seen = xalloc((size_t)f->nblocks + 1);
    bool found = false;
    stack[sp++] = f->order[0];
    seen[f->order[0]] = 1;
    while (sp && !found) {
        int id = stack[--sp];
        Block *b = &f->blocks[id];
        if (!b->n || dead_end(b, id)) continue;
        if (b->ins[b->n - 1].op == OP_RET) found = true;
        int *ts, n = block_succs(b, &ts);
        for (int i = 0; i < n; i++)
            if (!seen[ts[i]]) seen[ts[i]] = 1, stack[sp++] = ts[i];
    }
    free(stack);
    free(seen);
    return found;
}

static void mark_cold(void) {
    char *dead = xalloc((size_t)F->nblocks + 1);
    for (int k = 0; k < F->norder; k++) dead[F->order[k]] = dead_end(&F->blocks[F->order[k]], F->order[k]);
    for (bool changed = true; changed;) {
        changed = false;
        for (int k = F->norder - 1; k >= 0; k--) {
            int id = F->order[k];
            if (dead[id]) continue;
            int *ts, n = block_succs(&F->blocks[id], &ts);
            bool all = n > 0;
            for (int i = 0; i < n; i++)
                if (!dead[ts[i]]) all = false;
            if (all) dead[id] = 1, changed = true;
        }
    }
    bool whole = dead[F->order[0]]; // a function that never returns: its code is as hot as any
    for (int k = 0; k < F->norder; k++) F->blocks[F->order[k]].cold = !whole && dead[F->order[k]];
    free(dead);
}

// ---------------------------------------------------------------- CFG analysis
//
// Predecessors, dominators and natural loops are recomputed from the blocks
// whenever a pass needs them: the loop notes of the front end are not used.

int *pred_off, *pred_list; // predecessors of block b: pred_list[pred_off[b] .. pred_off[b + 1])
static int *layout_pos;           // position of a block in the layout order, -1 if it is gone

void build_preds(void) {
    free(pred_off);
    free(pred_list);
    free(layout_pos);
    pred_off = xalloc(sizeof(int) * (size_t)(F->nblocks + 2));
    layout_pos = xalloc(sizeof(int) * (size_t)(F->nblocks + 1));
    for (int i = 0; i < F->nblocks; i++) layout_pos[i] = -1;
    int total = 0;
    for (int k = 0; k < F->norder; k++) {
        layout_pos[F->order[k]] = k;
        int *ts, n = block_succs(&F->blocks[F->order[k]], &ts);
        for (int i = 0; i < n; i++) pred_off[ts[i] + 1]++, total++;
    }
    for (int i = 0; i < F->nblocks; i++) pred_off[i + 1] += pred_off[i];
    pred_list = xalloc(sizeof(int) * (size_t)(total + 1));
    int *fill = xalloc(sizeof(int) * (size_t)(F->nblocks + 1));
    for (int k = 0; k < F->norder; k++) {
        int *ts, n = block_succs(&F->blocks[F->order[k]], &ts);
        for (int i = 0; i < n; i++) pred_list[pred_off[ts[i]] + fill[ts[i]]++] = F->order[k];
    }
    free(fill);
}

int npreds(int b) { return pred_off[b + 1] - pred_off[b]; }

static int *idom, *dom_in, *dom_out, *rpo, nrpo;

static int dom_intersect(int a, int b, const int *num) {
    while (a != b) {
        while (num[a] > num[b]) a = idom[a];
        while (num[b] > num[a]) b = idom[b];
    }
    return a;
}

// Dominator tree (Cooper, Harvey, Kennedy). Needs build_preds().
static void build_doms(void) {
    int nb = F->nblocks, entry = F->order[0];
    free(idom);
    free(dom_in);
    free(dom_out);
    free(rpo);
    idom = xalloc(sizeof(int) * (size_t)(nb + 1));
    dom_in = xalloc(sizeof(int) * (size_t)(nb + 1));
    dom_out = xalloc(sizeof(int) * (size_t)(nb + 1));
    rpo = xalloc(sizeof(int) * (size_t)(nb + 1));
    int *num = xalloc(sizeof(int) * (size_t)(nb + 1));
    int *stack = xalloc(sizeof(int) * (size_t)(nb + 1) * 2);
    char *seen = xalloc((size_t)nb + 1);
    int sp = 0, npost = 0;
    // iterative depth-first search; postorder numbers are filled in as blocks finish
    stack[sp++] = entry, stack[sp++] = 0;
    seen[entry] = 1;
    while (sp) {
        int b = stack[sp - 2], i = stack[sp - 1];
        int *ts, n = block_succs(&F->blocks[b], &ts);
        if (i < n) {
            stack[sp - 1] = i + 1;
            int t = ts[i];
            if (!seen[t]) seen[t] = 1, stack[sp++] = t, stack[sp++] = 0;
        } else {
            rpo[npost++] = b;
            sp -= 2;
        }
    }
    nrpo = npost;
    for (int i = 0; i < nrpo / 2; i++) {
        int t = rpo[i];
        rpo[i] = rpo[nrpo - 1 - i];
        rpo[nrpo - 1 - i] = t;
    }
    for (int i = 0; i < nb; i++) idom[i] = -1, num[i] = -1;
    for (int i = 0; i < nrpo; i++) num[rpo[i]] = i;
    idom[entry] = entry;
    for (bool changed = true; changed;) {
        changed = false;
        for (int i = 1; i < nrpo; i++) {
            int b = rpo[i], best = -1;
            for (int p = pred_off[b]; p < pred_off[b + 1]; p++) {
                int q = pred_list[p];
                if (idom[q] < 0) continue;
                best = best < 0 ? q : dom_intersect(q, best, num);
            }
            if (best != idom[b]) idom[b] = best, changed = true;
        }
    }
    // number the tree so that "a dominates b" is an interval test
    int *child_off = xalloc(sizeof(int) * (size_t)(nb + 2)), *child = xalloc(sizeof(int) * (size_t)(nb + 1));
    int *fill = xalloc(sizeof(int) * (size_t)(nb + 1));
    for (int i = 1; i < nrpo; i++) child_off[idom[rpo[i]] + 1]++;
    for (int i = 0; i < nb; i++) child_off[i + 1] += child_off[i];
    for (int i = 1; i < nrpo; i++) child[child_off[idom[rpo[i]]] + fill[idom[rpo[i]]]++] = rpo[i];
    int clock = 0;
    sp = 0;
    stack[sp++] = entry, stack[sp++] = 0;
    dom_in[entry] = clock++;
    while (sp) {
        int b = stack[sp - 2], i = stack[sp - 1];
        if (i < child_off[b + 1] - child_off[b]) {
            stack[sp - 1] = i + 1;
            int c = child[child_off[b] + i];
            dom_in[c] = clock++;
            stack[sp++] = c, stack[sp++] = 0;
        } else {
            dom_out[b] = clock++;
            sp -= 2;
        }
    }
    free(num);
    free(stack);
    free(seen);
    free(child_off);
    free(child);
    free(fill);
}

static bool dominates(int a, int b) { return dom_in[a] <= dom_in[b] && dom_out[b] <= dom_out[a]; }
bool block_dominates(int a, int b) { return dominates(a, b); } // (for vectorize.c)

// Natural loops (the type is in backend.h).
Loop *loops;
int nloops;
static int *loop_of; // innermost loop of each block, or -1

bool in_loop(int l, int b) {
    for (int x = loop_of[b]; x >= 0; x = loops[x].parent)
        if (x == l) return true;
    return false;
}

static int cmp_loop(const void *a, const void *b) {
    const Loop *x = a, *y = b;
    return x->nblocks != y->nblocks ? x->nblocks - y->nblocks : x->header - y->header;
}

static void free_loops(void) {
    for (int l = 0; l < nloops; l++) free(loops[l].blocks);
    free(loops);
    free(loop_of);
    loops = NULL, loop_of = NULL, nloops = 0;
}

// Find the loops; when `preheaders` is set, give every loop a preheader block
// (this may add blocks and edges). Leaves preds, dominators and loops up to date.
void build_loops(bool preheaders) {
    for (;;) {
        build_preds();
        build_doms();
        free_loops();
        int nb = F->nblocks;
        loop_of = xalloc(sizeof(int) * (size_t)(nb + 1));
        int *mark = xalloc(sizeof(int) * (size_t)(nb + 1)), *work = xalloc(sizeof(int) * (size_t)(nb + 1));
        for (int i = 0; i < nb; i++) loop_of[i] = -1, mark[i] = -1;
        int cap = 0;
        for (int r = 0; r < nrpo; r++) {
            int h = rpo[r], sp = 0, count = 0;
            for (int p = pred_off[h]; p < pred_off[h + 1]; p++) {
                int q = pred_list[p];
                if (idom[q] < 0 || !dominates(h, q)) continue; // not a back edge
                if (mark[h] != h) mark[h] = h, count++;
                if (mark[q] != h) mark[q] = h, count++, work[sp++] = q;
            }
            if (!count) continue;
            while (sp) {
                int b = work[--sp];
                for (int p = pred_off[b]; p < pred_off[b + 1]; p++) {
                    int q = pred_list[p];
                    if (idom[q] >= 0 && mark[q] != h) mark[q] = h, count++, work[sp++] = q;
                }
            }
            Loop L = {h, -1, -1, 0, xalloc(sizeof(int) * (size_t)count), 0};
            for (int k = 0; k < F->norder; k++)
                if (mark[F->order[k]] == h) L.blocks[L.nblocks++] = F->order[k];
            if (nloops == cap) {
                cap = cap ? cap * 2 : 8;
                loops = realloc(loops, sizeof(Loop) * (size_t)cap);
            }
            loops[nloops++] = L;
        }
        free(mark);
        free(work);
        qsort(loops, (size_t)nloops, sizeof(Loop), cmp_loop);
        for (int l = 0; l < nloops; l++)
            for (int i = 0; i < loops[l].nblocks; i++)
                if (loop_of[loops[l].blocks[i]] < 0) loop_of[loops[l].blocks[i]] = l;
        for (int l = 0; l < nloops; l++) { // the parent is the smallest other loop that contains the header
            for (int o = l + 1; o < nloops && loops[l].parent < 0; o++)
                for (int i = 0; i < loops[o].nblocks; i++)
                    if (loops[o].blocks[i] == loops[l].header) {
                        loops[l].parent = o;
                        break;
                    }
        }
        for (int l = nloops - 1; l >= 0; l--) loops[l].depth = loops[l].parent < 0 ? 1 : loops[loops[l].parent].depth + 1;
        for (int k = 0; k < F->norder; k++) {
            int b = F->order[k];
            F->blocks[b].depth = loop_of[b] < 0 ? 0 : loops[loop_of[b]].depth;
        }
        // preheaders
        bool added = false;
        for (int l = 0; l < nloops; l++) {
            int h = loops[l].header, outside = 0, last_out = -1;
            if (F->blocks[h].cold) continue; // (e.g. the `loop { }` behind a failure handler: left alone)
            for (int p = pred_off[h]; p < pred_off[h + 1]; p++) {
                int q = pred_list[p];
                if (in_loop(l, q)) continue;
                outside++;
                if (last_out < 0 || layout_pos[q] > layout_pos[last_out]) last_out = q;
            }
            if (outside == 1 && F->blocks[last_out].ins[F->blocks[last_out].n - 1].op == OP_JMP) {
                loops[l].pre = last_out;
                F->blocks[last_out].keep = true;
                continue;
            }
            if (!preheaders || outside == 0) continue;
            // a new block that every entry into the loop passes through
            Block nbk = {0};
            nbk.code_off = -1;
            nbk.keep = true;
            Ins j = mk_ins(OP_JMP);
            j.t1 = h;
            j.file = F->blocks[h].ins[0].file, j.line = F->blocks[h].ins[0].line;
            PUSH(nbk.ins, nbk.n, j);
            PUSH(F->blocks, F->nblocks, nbk);
            int id = F->nblocks - 1;
            for (int p = pred_off[h]; p < pred_off[h + 1]; p++) {
                int q = pred_list[p];
                if (in_loop(l, q)) continue;
                Ins *last = &F->blocks[q].ins[F->blocks[q].n - 1];
                if (last->t1 == h) last->t1 = id;
                if (last->t2 == h) last->t2 = id;
                if (last->op == OP_SWITCH)
                    for (int i = 0; i < last->nargs; i++)
                        if (last->args[i] == h) last->args[i] = id;
            }
            // layout: right before the header when control falls into it from outside, else after the last entry
            int hp = layout_pos[h], at = layout_pos[last_out] + 1;
            if (hp > 0 && !in_loop(l, F->order[hp - 1])) at = hp;
            int *order = NULL, n = 0;
            for (int k = 0; k <= F->norder; k++) {
                if (k == at) PUSH(order, n, id);
                if (k < F->norder) PUSH(order, n, F->order[k]);
            }
            F->order = order, F->norder = n;
            added = true;
            break; // positions and predecessor lists are stale now: start over
        }
        if (!added) break; // one new preheader per round; the rounds are bounded by the number of loops
    }
}

// ---------------------------------------------------------------- definitions
//
// The IR is not SSA, but most vregs are assigned exactly once. A vreg is
// "SSA-like" when it has one definition and that definition dominates every
// use: such a value never changes while it is visible, so facts about it hold
// everywhere it is used.

static int *ndefs;    // number of instructions defining each vreg
static int *def_blk;  // block of the (last seen) definition
static Ins **def_ins; // the defining instruction; only meaningful while no pass inserts or removes instructions
static char *ssa;     // SSA-like?
static int *nuses;    // number of reading operands
static int nanalyzed;
static Ins *def_snapshot;

// Needs dominators.
static void analyze_defs(void) {
    free(ndefs);
    free(def_blk);
    free(def_ins);
    free(ssa);
    free(nuses);
    int nv = F->nvregs;
    nanalyzed = nv;
    nuses = xalloc(sizeof(int) * (size_t)(nv + 1));
    ndefs = xalloc(sizeof(int) * (size_t)(nv + 1));
    def_blk = xalloc(sizeof(int) * (size_t)(nv + 1));
    def_ins = xalloc(sizeof(Ins *) * (size_t)(nv + 1));
    ssa = xalloc((size_t)nv + 1);
    int *def_idx = xalloc(sizeof(int) * (size_t)(nv + 1));
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->dst >= 0) ndefs[in->dst]++, def_blk[in->dst] = F->order[k], def_ins[in->dst] = in, def_idx[in->dst] = i;
            if (in->op == OP_ENTRY)
                for (int j = 0; j < in->nargs; j++) {
                    int v = in->args[j];
                    ndefs[v]++, def_blk[v] = F->order[k], def_ins[v] = in, def_idx[v] = i;
                }
        }
    }
    for (int v = 0; v < nv; v++) ssa[v] = ndefs[v] == 1;
    for (int k = 0; k < F->norder; k++) {
        int bid = F->order[k];
        Block *b = &F->blocks[bid];
        for (int i = 0; i < b->n; i++) {
            int *u, nu = ins_uses(&b->ins[i], &u);
            for (int j = 0; j < nu; j++) {
                int v = u[j];
                nuses[v]++;
                if (!ssa[v]) continue;
                if (def_blk[v] == bid ? def_idx[v] >= i : !dominates(def_blk[v], bid)) ssa[v] = 0;
            }
        }
    }
    free(def_idx);
}

// The same, but def_ins points to copies of the defining instructions: the result stays
// usable while a pass moves instructions around (a single definition means the same
// wherever it stands).
static void analyze_defs_frozen(void) {
    analyze_defs();
    free(def_snapshot);
    def_snapshot = xalloc(sizeof(Ins) * (size_t)(nanalyzed + 1));
    for (int v = 0; v < nanalyzed; v++)
        if (ndefs[v] == 1 && def_ins[v]) def_snapshot[v] = *def_ins[v], def_ins[v] = &def_snapshot[v];
}

// ---------------------------------------------------------------- constants and copies
//
// One forward walk over each block that
//   - replaces a copy by its source (v = a; use v  ->  use a),
//   - turns operands with a known constant value into immediates and folds
//     operations on constants,
//   - applies simple identities (x + 0, x * 1, x * 8 -> x << 3, ...),
//   - branches straight on a comparison instead of on its stored 0/1 result.
// Within a block the walk knows the current definition of every vreg; across
// blocks it relies on SSA-like values.

static int *ld_stamp, *ld_pos, ld_epoch, ld_cap;
static Block *cur_b;

static void ld_reset(void) {
    if (ld_cap < F->nvregs + 1) {
        free(ld_stamp);
        free(ld_pos);
        ld_cap = F->nvregs + 64;
        ld_stamp = xalloc(sizeof(int) * (size_t)ld_cap);
        ld_pos = xalloc(sizeof(int) * (size_t)ld_cap);
        ld_epoch = 0;
    }
    ld_epoch++;
}

static void ld_note(Ins *in, int pos) {
    if (in->dst >= 0) ld_stamp[in->dst] = ld_epoch, ld_pos[in->dst] = pos;
    if (in->op == OP_ENTRY)
        for (int j = 0; j < in->nargs; j++) ld_stamp[in->args[j]] = ld_epoch, ld_pos[in->args[j]] = pos;
}

// Was v assigned in the current block at position >= pos (among the instructions walked so far)?
static bool redefined_since(int v, int pos) { return ld_stamp[v] == ld_epoch && ld_pos[v] >= pos; }

// The instruction that produced the value v holds right now, if known. *local is
// set to its position when it is in the current block, else to -1.
static Ins *cur_def(int v, int *local) {
    if (ld_stamp[v] == ld_epoch) {
        Ins *d = &cur_b->ins[ld_pos[v]];
        *local = ld_pos[v];
        return d->dst == v ? d : NULL; // (parameters are defined by the entry instruction)
    }
    *local = -1;
    if (v < nanalyzed && ndefs[v] == 1 && def_ins[v]->dst == v) return def_ins[v];
    return NULL;
}

// Is the value that `d` (the current definition of some vreg, found by cur_def) read
// from operand x still what x holds now?
static bool operand_stable(int x, int local) {
    if (x < 0) return true;
    if (local >= 0) return !redefined_since(x, local);
    return x < nanalyzed && ssa[x];
}

static bool known_const(int v, int64_t *c) {
    int local;
    Ins *d = cur_def(v, &local);
    if (!d || d->op != OP_IMM) return false;
    *c = d->imm;
    return true;
}

static bool known_fconst(int v, double *c, int *size) {
    int local;
    Ins *d = cur_def(v, &local);
    if (!d || d->op != OP_FIMM) return false;
    *c = d->fimm, *size = d->size;
    return true;
}

static int resolve_copy(int v) {
    for (int hops = 0; hops < 16; hops++) {
        int local;
        Ins *d = cur_def(v, &local);
        if (!d || d->op != OP_MOV || d->a == v) break;
        if (local < 0 && !ssa[v]) break;
        if (!operand_stable(d->a, local)) break;
        v = d->a;
    }
    return v;
}

static int inverted_cc(int cc) {
    static const int inv[] = {[CC_EQ] = CC_NE, [CC_NE] = CC_EQ, [CC_LT] = CC_GE, [CC_GE] = CC_LT, [CC_LE] = CC_GT,
                              [CC_GT] = CC_LE, [CC_B] = CC_AE,  [CC_AE] = CC_B,  [CC_BE] = CC_A,  [CC_A] = CC_BE,
                              [CC_TZ] = CC_TNZ, [CC_TNZ] = CC_TZ};
    return inv[cc];
}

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

static bool eval_cc(int cc, int64_t x, int64_t y) {
    switch (cc) {
    case CC_EQ: return x == y;
    case CC_NE: return x != y;
    case CC_LT: return x < y;
    case CC_LE: return x <= y;
    case CC_GT: return x > y;
    case CC_GE: return x >= y;
    case CC_B: return (uint64_t)x < (uint64_t)y;
    case CC_BE: return (uint64_t)x <= (uint64_t)y;
    case CC_A: return (uint64_t)x > (uint64_t)y;
    case CC_TZ: return (x & y) == 0;
    case CC_TNZ: return (x & y) != 0;
    default: return (uint64_t)x >= (uint64_t)y;
    }
}

static int64_t eval_bin(int op, int64_t x, int64_t y) {
    uint64_t a = (uint64_t)x, b = (uint64_t)y;
    switch (op) {
    case OP_ADD: return (int64_t)(a + b);
    case OP_SUB: return (int64_t)(a - b);
    case OP_MUL: return (int64_t)(a * b);
    case OP_AND: return (int64_t)(a & b);
    case OP_OR: return (int64_t)(a | b);
    case OP_XOR: return (int64_t)(a ^ b);
    case OP_SHL: return (int64_t)(a << (b & 63));
    case OP_SHR: return (int64_t)(a >> (b & 63));
    default: return x < 0 ? (int64_t)~(~a >> (b & 63)) : (int64_t)(a >> (b & 63)); // OP_SAR
    }
}

static int64_t ext_val(int64_t v, int size, bool sign) {
    switch (size) {
    case 1: return sign ? (int64_t)(int8_t)(uint8_t)v : (int64_t)(uint8_t)v;
    case 2: return sign ? (int64_t)(int16_t)(uint16_t)v : (int64_t)(uint16_t)v;
    case 4: return sign ? (int64_t)(int32_t)(uint32_t)v : (int64_t)(uint32_t)v;
    default: return v;
    }
}

static void to_imm(Ins *in, int64_t c) {
    in->op = OP_IMM, in->imm = c, in->a = in->b = -1, in->b_imm = in->b_mem = false, in->size = 0, in->sign = false;
}

static void to_mov(Ins *in) { // dst = a
    in->op = OP_MOV, in->b = -1, in->b_imm = in->b_mem = false, in->imm = 0, in->size = 0, in->sign = false;
}

static void to_jmp(Ins *in, int target) {
    Ins j = mk_ins(OP_JMP);
    j.t1 = target, j.file = in->file, j.line = in->line;
    *in = j;
}

// Is extending v from `size` bytes a no-op, given how v was computed?
static bool ext_is_noop(int v, int size, bool sign) {
    int local;
    Ins *d = cur_def(v, &local);
    if (!d) return false;
    int bits = 8 * size - (sign ? 1 : 0); // v is unchanged when 0 <= v < 2^bits
    switch (d->op) {
    case OP_LOAD: case OP_EXT:
        if (d->size >= 8) return false;
        if (d->sign) return sign && d->size <= size; // a negative value changes under zero-extension
        return d->size < size || (d->size == size && !sign);
    case OP_SETCC: case OP_FSETCC: return true;
    case OP_AND: return d->b_imm && d->imm >= 0 && d->imm < (int64_t)1 << bits;
    case OP_SHR: return d->b_imm && 64 - (d->imm & 63) <= bits;
    case OP_IMM: return ext_val(d->imm, size, sign) == d->imm;
    default: return false;
    }
}

static bool fold_ins(Ins *in, int pos) {
    int64_t ca = 0, cb = 0;
    bool ka, kb, changed = false;
    // constant index -> displacement
    for (int w = 0; w < 2; w++) {
        Mem *m = w ? &in->m2 : &in->m;
        int64_t c;
        if (m->index >= 0 && known_const(m->index, &c) && fits32((int64_t)m->disp + c * m->scale)) {
            m->disp += (int32_t)(c * m->scale), m->index = -1, m->scale = 1;
            changed = true;
        }
    }
    // address arithmetic that fits into the addressing mode
    for (int w = 0; w < 2; w++) {
        Mem *m = w ? &in->m2 : &in->m;
        for (int rep = 0; rep < 4; rep++) {
            bool did = false;
            int local;
            Ins *d = m->base >= 0 ? cur_def(m->base, &local) : NULL;
            if (d && (local >= 0 || ssa[m->base])) {
                bool sole = m->base < nanalyzed && nuses[m->base] == 1 && !opt_off("addr"); // then the computation disappears
                if (d->op == OP_ADD && d->b_imm && !d->b_mem && operand_stable(d->a, local) && fits32((int64_t)m->disp + d->imm)) {
                    m->disp += (int32_t)d->imm, m->base = d->a, did = true;
                } else if (d->op == OP_LEA && sole && operand_stable(d->m.base, local) && operand_stable(d->m.index, local) &&
                           fits32((int64_t)m->disp + d->m.disp)) {
                    Mem s = d->m;
                    int32_t disp = m->disp + s.disp;
                    if (m->index < 0) {
                        *m = s, m->disp = disp, did = true;
                    } else if (s.index < 0 && s.sym < 0) {
                        m->base = s.base, m->slot = s.slot, m->disp = disp, did = true;
                    }
                } else if (d->op == OP_ADD && sole && !d->b_imm && !d->b_mem && m->index < 0 && operand_stable(d->a, local) &&
                           operand_stable(d->b, local)) {
                    m->base = d->a, m->index = d->b, m->scale = 1, did = true;
                }
            }
            d = !did && m->index >= 0 ? cur_def(m->index, &local) : NULL;
            if (d && (local >= 0 || ssa[m->index])) {
                if (d->op == OP_ADD && d->b_imm && !d->b_mem && operand_stable(d->a, local) &&
                    fits32((int64_t)m->disp + d->imm * m->scale)) {
                    m->disp += (int32_t)(d->imm * m->scale), m->index = d->a, did = true;
                } else if (d->op == OP_SHL && d->b_imm && d->imm >= 1 && d->imm <= 3 && (m->scale << d->imm) <= 8 &&
                           operand_stable(d->a, local)) {
                    m->scale <<= d->imm, m->index = d->a, did = true;
                }
            }
            if (!did) break;
            changed = true;
        }
    }
    switch (in->op) {
    case OP_MOV:
        if (F->vregs[in->dst].cls == CLS_GP) {
            if (known_const(in->a, &ca)) return to_imm(in, ca), true;
        } else {
            double d;
            int size;
            if (known_fconst(in->a, &d, &size)) {
                in->op = OP_FIMM, in->fimm = d, in->size = (uint8_t)size, in->a = -1;
                return true;
            }
        }
        break;
    case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR:
    case OP_SHL: case OP_SHR: case OP_SAR: {
        if (in->b_mem) break;
        bool shift = in->op == OP_SHL || in->op == OP_SHR || in->op == OP_SAR;
        ka = known_const(in->a, &ca);
        kb = in->b_imm ? (cb = in->imm, true) : known_const(in->b, &cb);
        if (kb && shift) cb &= 63;
        if (ka && kb) return to_imm(in, eval_bin(in->op, ca, cb)), true;
        if (!in->b_imm && kb && fits32(cb)) {
            in->b = -1, in->b_imm = true, in->imm = cb, changed = true;
        } else if (!in->b_imm && ka && fits32(ca) && !shift && in->op != OP_SUB) { // commutative: constant to the right
            in->a = in->b, in->b = -1, in->b_imm = true, in->imm = ca, changed = true;
        }
        if (!in->b_imm) break;
        int64_t c = in->imm;
        switch (in->op) {
        case OP_ADD: case OP_SUB: case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR:
            if (c == 0) return to_mov(in), true;
            break;
        case OP_MUL:
            if (c == 0) return to_imm(in, 0), true;
            if (c == 1) return to_mov(in), true;
            if (c > 1 && (c & (c - 1)) == 0) {
                int k = 0;
                while ((int64_t)1 << k != c) k++;
                in->op = OP_SHL, in->imm = k;
                return true;
            }
            break;
        case OP_AND:
            if (c == 0) return to_imm(in, 0), true;
            if (c == -1) return to_mov(in), true;
            break;
        default: break;
        }
        break;
    }
    case OP_NEG: case OP_NOT:
        if (known_const(in->a, &ca)) return to_imm(in, in->op == OP_NEG ? (int64_t)(0 - (uint64_t)ca) : ~ca), true;
        break;
    case OP_EXT:
        if (known_const(in->a, &ca)) return to_imm(in, ext_val(ca, in->size, in->sign)), true;
        if (ext_is_noop(in->a, in->size, in->sign)) return to_mov(in), true;
        break;
    case OP_SETCC: case OP_BR: {
        if (in->b_mem) break;
        ka = known_const(in->a, &ca);
        kb = in->b_imm ? (cb = in->imm, true) : known_const(in->b, &cb);
        if (ka && kb) {
            bool r = eval_cc(in->cc, ca, cb);
            if (in->op == OP_SETCC) to_imm(in, r);
            else to_jmp(in, r ? in->t1 : in->t2);
            return true;
        }
        if (!in->b_imm && kb && fits32(cb)) {
            in->b = -1, in->b_imm = true, in->imm = cb, changed = true;
        } else if (!in->b_imm && ka && fits32(ca)) {
            in->a = in->b, in->b = -1, in->b_imm = true, in->imm = ca, in->cc = (uint8_t)swapped_cc(in->cc), changed = true;
        }
        // `if flag` where flag = (x < y): branch on the comparison itself
        if (in->op == OP_BR && in->b_imm && in->imm == 0 && (in->cc == CC_EQ || in->cc == CC_NE)) {
            int local;
            Ins *d = cur_def(in->a, &local);
            if (d && (d->op == OP_SETCC || d->op == OP_FSETCC) && !d->b_mem && (local >= 0 || ssa[in->a]) &&
                operand_stable(d->a, local) && operand_stable(d->b, local)) {
                bool negate = in->cc == CC_EQ;
                in->a = d->a, in->b = d->b, in->b_imm = d->b_imm, in->imm = d->imm, in->fimm = d->fimm, in->size = d->size;
                if (d->op == OP_SETCC) {
                    in->cc = (uint8_t)(negate ? inverted_cc(d->cc) : d->cc);
                } else { // float conditions cannot be inverted (NaN): swap the targets instead
                    in->op = OP_FBR, in->cc = d->cc;
                    if (negate) {
                        int t = in->t1;
                        in->t1 = in->t2, in->t2 = t;
                    }
                }
                return true;
            }
        }
        break;
    }
    case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV: case OP_FSETCC: case OP_FBR: {
        double d;
        int size;
        if (in->b_imm || in->b_mem || in->b < 0) break;
        if (known_fconst(in->b, &d, &size) && size == in->size) {
            in->b = -1, in->b_imm = true, in->fimm = d;
            return true;
        }
        if (known_fconst(in->a, &d, &size) && size == in->size && in->op != OP_FSUB && in->op != OP_FDIV) {
            in->a = in->b, in->b = -1, in->b_imm = true, in->fimm = d;
            if (in->op == OP_FSETCC || in->op == OP_FBR) in->cc = (uint8_t)swapped_cc(in->cc);
            return true;
        }
        break;
    }
    case OP_STORE:
        if (in->b_imm || F->vregs[in->a].cls != CLS_GP) break;
        if (known_const(in->a, &ca) && (in->size < 8 || fits32(ca))) {
            in->a = -1, in->b_imm = true, in->imm = in->size < 8 ? (int64_t)(int32_t)(uint32_t)ca : ca;
            return true;
        }
        if (in->size < 8) { // storing a narrowed value: the extension does not matter
            int local;
            Ins *d = cur_def(in->a, &local);
            if (d && d->op == OP_EXT && d->size >= in->size && (local >= 0 || ssa[in->a]) && operand_stable(d->a, local)) {
                in->a = d->a;
                return true;
            }
        }
        break;
    case OP_CALLI: { // a call through a pointer that is known to be one particular function
        int local;
        Ins *d = cur_def(in->a, &local);
        if (d && d->op == OP_FNADDR) {
            in->op = OP_CALL, in->fn = d->fn, in->a = -1;
            return true;
        }
        break;
    }
    case OP_RET:
        if (!in->b_imm && in->a >= 0 && F->vregs[in->a].cls == CLS_GP && known_const(in->a, &ca)) {
            in->a = -1, in->b_imm = true, in->imm = ca;
            return true;
        }
        break;
    default: break;
    }
    return changed;
}

static bool simplify(void) {
    bool changed = false;
    analyze_defs();
    for (int k = 0; k < F->norder; k++) {
        cur_b = &F->blocks[F->order[k]];
        ld_reset();
        for (int i = 0; i < cur_b->n; i++) {
            Ins *in = &cur_b->ins[i];
            int **us, nu = use_slots(in, &us);
            for (int j = 0; j < nu; j++) {
                int r = resolve_copy(*us[j]);
                if (r != *us[j]) *us[j] = r, changed = true;
            }
            if (fold_ins(in, i)) changed = true;
            ld_note(in, i);
        }
    }
    return changed;
}

// Remove pure computations whose result is never read. A value that only feeds
// its own update (i = i + 1 with no other reader) counts as unread.
static bool dce_simple(void) {
    bool any = false;
    int *uses = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    for (bool again = true; again;) {
        again = false;
        memset(uses, 0, sizeof(int) * (size_t)F->nvregs);
        for (int k = 0; k < F->norder; k++) {
            Block *b = &F->blocks[F->order[k]];
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                int *u, nu = ins_uses(in, &u);
                bool pure = is_pure(in->op);
                for (int j = 0; j < nu; j++)
                    if (!(pure && u[j] == in->dst)) uses[u[j]]++;
            }
        }
        for (int k = 0; k < F->norder; k++) {
            Block *b = &F->blocks[F->order[k]];
            int n = 0;
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                bool dead = (is_pure(in->op) && in->dst >= 0 && uses[in->dst] == 0) || (in->op == OP_MOV && in->dst == in->a);
                if (dead) again = any = true;
                else b->ins[n++] = *in;
            }
            b->n = n;
        }
    }
    free(uses);
    return any;
}

// When a block ends by jumping to a block that only tests a value the first
// block has just set, jump straight to where that test will lead.
static bool thread_known_branches(void) {
    bool any = false;
    for (int k = 0; k < F->norder; k++) {
        int aid = F->order[k];
        Block *a = &F->blocks[aid];
        Ins *last = &a->ins[a->n - 1];
        if (last->op != OP_JMP && last->op != OP_BR && last->op != OP_FBR) continue;
        for (int w = 0; w < 2; w++) {
            int *slot = w ? &last->t2 : &last->t1;
            for (int hops = 0; hops < 4 && *slot >= 0 && *slot != aid; hops++) {
                Block *m = &F->blocks[*slot];
                if (m->n != 1 || m->ins[0].op != OP_BR || !m->ins[0].b_imm) break;
                Ins *test = &m->ins[0], *d = NULL;
                int di = -1;
                for (int i = a->n - 2; i >= 0 && !d; i--)
                    if (a->ins[i].dst == test->a) d = &a->ins[i], di = i;
                if (!d) break;
                if (d->op == OP_IMM) {
                    *slot = eval_cc(test->cc, d->imm, test->imm) ? test->t1 : test->t2;
                    any = true;
                    continue;
                }
                // a comparison result tested for zero: branch on the comparison here
                bool stable = true;
                for (int i = di; i < a->n - 1 && stable; i++)
                    if ((a->ins[i].dst >= 0 && (a->ins[i].dst == d->a || a->ins[i].dst == d->b))) stable = false;
                if (last->op == OP_JMP && (d->op == OP_SETCC || d->op == OP_FSETCC) && !d->b_mem && stable && test->imm == 0 &&
                    (test->cc == CC_EQ || test->cc == CC_NE)) {
                    bool negate = test->cc == CC_EQ;
                    Ins br = mk_ins(d->op == OP_SETCC ? OP_BR : OP_FBR);
                    br.a = d->a, br.b = d->b, br.b_imm = d->b_imm, br.imm = d->imm, br.fimm = d->fimm, br.size = d->size;
                    br.cc = d->cc, br.t1 = test->t1, br.t2 = test->t2;
                    br.file = last->file, br.line = last->line;
                    if (negate) {
                        if (d->op == OP_SETCC) br.cc = (uint8_t)inverted_cc(d->cc);
                        else br.t1 = test->t2, br.t2 = test->t1;
                    }
                    *last = br;
                    any = true;
                }
                break;
            }
            if (last->op == OP_JMP) break;
        }
    }
    return any;
}

// Join a block with its only successor when that successor has no other predecessor.
static bool merge_blocks(void) {
    bool any = false;
    build_preds();
    for (int k = 0; k < F->norder; k++) F->blocks[F->order[k]].reachable = true;
    for (int k = 0; k < F->norder; k++) {
        int aid = F->order[k];
        if (!F->blocks[aid].reachable) continue;
        for (;;) {
            Block *a = &F->blocks[aid];
            Ins *last = &a->ins[a->n - 1];
            if (last->op != OP_JMP) break;
            int bid = last->t1;
            if (bid == aid || bid == F->order[0] || npreds(bid) != 1) break;
            Block *b = &F->blocks[bid];
            a->n--;
            for (int i = 0; i < b->n; i++) PUSH(a->ins, a->n, b->ins[i]);
            a->keep = b->keep;
            b->reachable = false;
            b->n = 0;
            any = true;
        }
    }
    if (any) {
        int n = 0;
        for (int k = 0; k < F->norder; k++)
            if (F->blocks[F->order[k]].reachable) F->order[n++] = F->order[k];
        F->norder = n;
    }
    return any;
}

// ---------------------------------------------------------------- memory: what can overlap what
//
// An address is described as  root + offset + k * stride  (k any integer),
// where the root is a stack slot, a data symbol, or an SSA-like vreg treated
// as an opaque pointer. Two accesses cannot overlap when
//   - their roots are different objects (two symbols, two slots, a slot whose
//     address never leaves the function versus any pointer), or
//   - they have the same root and their offsets, taken modulo the common
//     stride, keep the two byte ranges apart (a[i].x versus a[j].y).
// This assumes that indexing stays inside the object it starts from and that
// address arithmetic does not wrap around 2^64.

enum { A_UNKNOWN, A_SLOT, A_SYM, A_VREG };

typedef struct {
    int kind, root;
    int64_t off, stride; // stride 0: the offset is exact
} Addr;

static char *slot_escaped; // per slot: its address may be held by something other than a direct access

static int64_t gcd64(int64_t a, int64_t b) {
    if (a < 0) a = -a;
    if (b < 0) b = -b;
    while (b) {
        int64_t t = a % b;
        a = b, b = t;
    }
    return a;
}

// A constant every value of v is a multiple of.
static int64_t multiple_of(int v, int depth) {
    if (v >= nanalyzed || ndefs[v] != 1 || depth > 4) return 1;
    Ins *d = def_ins[v];
    if (d->dst != v) return 1;
    switch (d->op) {
    case OP_MUL: return d->b_imm && d->imm > 0 && d->imm < (1 << 30) ? d->imm : 1;
    case OP_SHL: return d->b_imm && d->imm < 30 ? (int64_t)1 << d->imm : 1;
    case OP_MOV: return multiple_of(d->a, depth + 1);
    default: return 1;
    }
}

static Addr addr_of_vreg(int v, int depth);

static Addr addr_of_mem(Mem m, int depth) {
    Addr a;
    if (m.slot >= 0) a = (Addr){A_SLOT, m.slot, m.disp, 0};
    else if (m.sym >= 0) a = (Addr){A_SYM, m.sym, m.disp, 0};
    else {
        a = addr_of_vreg(m.base, depth + 1);
        a.off += m.disp;
    }
    if (m.index >= 0 && a.kind != A_UNKNOWN) a.stride = gcd64(a.stride, m.scale * multiple_of(m.index, 0));
    return a;
}

static Addr addr_of_vreg(int v, int depth) {
    Addr unknown = {A_UNKNOWN, -1, 0, 0}, self = {A_VREG, v, 0, 0};
    if (v >= nanalyzed || !ssa[v]) return unknown;
    Ins *d = def_ins[v];
    if (d->dst != v || depth > 6) return self; // a parameter, or too long a chain
    Addr a, b;
    switch (d->op) {
    case OP_LEA:
        a = addr_of_mem(d->m, depth + 1);
        if (a.kind != A_UNKNOWN) return a;
        break;
    case OP_MOV:
        a = addr_of_vreg(d->a, depth + 1);
        if (a.kind != A_UNKNOWN) return a;
        break;
    case OP_ADD: case OP_SUB:
        if (d->b_mem) break;
        if (d->b_imm) {
            a = addr_of_vreg(d->a, depth + 1);
            if (a.kind == A_UNKNOWN) break;
            a.off += d->op == OP_ADD ? d->imm : -d->imm;
            return a;
        }
        if (d->op == OP_ADD) { // object address + integer
            a = addr_of_vreg(d->a, depth + 1), b = addr_of_vreg(d->b, depth + 1);
            bool ao = a.kind == A_SLOT || a.kind == A_SYM, bo = b.kind == A_SLOT || b.kind == A_SYM;
            if (ao && !bo) return a.stride = gcd64(a.stride, multiple_of(d->b, 0)), a;
            if (bo && !ao) return b.stride = gcd64(b.stride, multiple_of(d->a, 0)), b;
        }
        break;
    default: break;
    }
    return self;
}

static bool may_alias(Addr x, int64_t nx, Addr y, int64_t ny) {
    if (x.kind == A_UNKNOWN || y.kind == A_UNKNOWN) {
        Addr o = x.kind == A_UNKNOWN ? y : x;
        return !(o.kind == A_SLOT && !slot_escaped[o.root]);
    }
    if (x.kind != y.kind) {
        Addr s = x.kind == A_SLOT ? x : y, o = x.kind == A_SLOT ? y : x;
        if (s.kind != A_SLOT) return true; // a symbol and a pointer
        return o.kind == A_VREG && slot_escaped[s.root];
    }
    if (x.root != y.root) return x.kind == A_VREG;
    int64_t g = gcd64(x.stride, y.stride);
    if (g == 0) return x.off < y.off + ny && y.off < x.off + nx;
    if (nx >= g || ny >= g) return true;
    int64_t d = ((y.off - x.off) % g + g) % g;
    return !(d >= nx && d + ny <= g);
}

// Which slots have their address taken for more than direct accesses? Needs analyze_defs().
static void find_escapes(void) {
    free(slot_escaped);
    slot_escaped = xalloc((size_t)F->nslots + 1);
    char *other_use = xalloc((size_t)F->nvregs + 1); // used as anything but the base of an access
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->a >= 0) other_use[in->a] = 1;
            if (in->b >= 0) other_use[in->b] = 1;
            if (in->m.index >= 0) other_use[in->m.index] = 1;
            if (in->m2.index >= 0) other_use[in->m2.index] = 1;
            if (in->op == OP_LEA && in->m.base >= 0) other_use[in->m.base] = 1;
            if (in->op != OP_ENTRY && in->op != OP_SWITCH)
                for (int j = 0; j < in->nargs; j++) other_use[in->args[j]] = 1;
        }
    }
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->op == OP_LEA && in->m.slot >= 0 && (!ssa[in->dst] || other_use[in->dst])) slot_escaped[in->m.slot] = 1;
        }
    }
    free(other_use);
}

// The memory an instruction may write: returns 0 for none, 1 for the range [*a, *a + *n), 2 for "anything".
static int write_effect(Ins *in, Addr *a, int64_t *n) {
    switch (in->op) {
    case OP_STORE: case OP_RMW:
        *a = addr_of_mem(in->m, 0), *n = in->size;
        return 1;
    case OP_MEMCPY: case OP_MEMZERO:
        *a = addr_of_mem(in->m, 0), *n = in->imm;
        return 1;
    case OP_VSTORE:
        *a = addr_of_mem(in->m, 0), *n = 16;
        return 1;
    case OP_STOREV:
        *a = addr_of_mem(in->m, 0), *n = in->size;
        return 1;
    case OP_ASM: return g_mod.asms[in->imm].nomem ? 0 : 2;
    case OP_CALL: case OP_CALLI: case OP_SYSCALL: case OP_REPMOVS: case OP_REPSTOS: return 2;
    default: return 0;
    }
}

// ---------------------------------------------------------------- memory: reuse of loaded and stored values
//
// A load from a location whose content is already known - from an earlier
// load of the same location, or from the value just stored there - becomes a
// plain copy. "Known" is tracked across the whole function: a fact holds at a
// point when it holds on every path leading there and nothing in between may
// have written the location or changed a vreg the fact mentions.

typedef struct {
    Mem m;
    uint8_t size, sign;
    bool from_store, is_imm;
    int holder; // vreg with the value (or -1 for an immediate)
    int64_t imm;
    Addr addr;
} MemFact;

// The facts a write to [wa, wa + wn) invalidates. Facts are indexed by the root of their
// address so that only those on the same object need an offset comparison.
static MemFact *fm_facts;
static int fm_fw, *fm_next, *fm_head_slot, *fm_head_sym, *fm_head_vreg;
static uint64_t *fm_unknown, *fm_vreg, *fm_sym, *fm_slot_esc; // facts by kind of root

static int64_t fm_budget; // comparisons left for the function being compiled (keeps huge functions fast)

static void fm_kills(Addr wa, int64_t wn, uint64_t *out) {
    int fw = fm_fw, head = -1;
    fm_budget -= fw;
    memset(out, 0, sizeof(uint64_t) * (size_t)fw);
    switch (wa.kind) {
    case A_UNKNOWN: // anything but a local whose address is not around
        for (int w = 0; w < fw; w++) out[w] = fm_unknown[w] | fm_vreg[w] | fm_sym[w] | fm_slot_esc[w];
        return;
    case A_SLOT:
        if (slot_escaped[wa.root])
            for (int w = 0; w < fw; w++) out[w] = fm_unknown[w] | fm_vreg[w];
        head = fm_head_slot[wa.root];
        break;
    case A_SYM:
        for (int w = 0; w < fw; w++) out[w] = fm_unknown[w] | fm_vreg[w];
        head = fm_head_sym[wa.root];
        break;
    default: // a pointer: other pointers, globals, escaped locals; its own object by offset
        for (int w = 0; w < fw; w++) out[w] = fm_unknown[w] | fm_vreg[w] | fm_sym[w] | fm_slot_esc[w];
        head = fm_head_vreg[wa.root];
        for (int f = head; f >= 0; f = fm_next[f], fm_budget--)
            if (!may_alias(wa, wn, fm_facts[f].addr, fm_facts[f].size)) out[f >> 6] &= ~(1ull << (f & 63));
        return;
    }
    for (int f = head; f >= 0; f = fm_next[f], fm_budget--)
        if (may_alias(wa, wn, fm_facts[f].addr, fm_facts[f].size)) out[f >> 6] |= 1ull << (f & 63);
}

static bool same_mem(Mem a, Mem b) {
    return a.base == b.base && a.index == b.index && a.disp == b.disp && a.slot == b.slot && a.sym == b.sym &&
           (a.index < 0 || a.scale == b.scale);
}

static bool forward_memory(void) {
    // ---- the facts: one per load and per store
    int nf = 0, nwrites = 0;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            int op = b->ins[i].op;
            if (op == OP_LOAD || op == OP_STORE) nf++;
            if (writes_memory(op)) nwrites++;
        }
    }
    if (nf < 2 || nf > 40000 || fm_budget <= 0) return false;
    (void)nwrites;
    analyze_defs();
    find_escapes();
    MemFact *facts = xalloc(sizeof(MemFact) * (size_t)nf);
    int fw = (nf + 63) / 64;
    int nb = F->nblocks;
    // per block: in, out, gen, kill
    uint64_t *sets = xalloc(sizeof(uint64_t) * (size_t)fw * 4 * (size_t)(nb + 1));
#define FIN(b) (sets + (size_t)(b) * 4 * fw)
#define FOUT(b) (FIN(b) + fw)
#define FGEN(b) (FIN(b) + 2 * fw)
#define FKILL(b) (FIN(b) + 3 * fw)
    // facts that mention each vreg (as address part or as holder)
    int *dep_off = xalloc(sizeof(int) * (size_t)(F->nvregs + 2)), *dep = NULL;
    int id = 0;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->op != OP_LOAD && in->op != OP_STORE) continue;
            MemFact *f = &facts[id++];
            f->m = in->m, f->size = in->size, f->sign = in->sign, f->from_store = in->op == OP_STORE;
            f->is_imm = in->op == OP_STORE && in->b_imm, f->imm = in->imm;
            f->holder = in->op == OP_LOAD ? in->dst : in->b_imm ? -1 : in->a;
            f->addr = addr_of_mem(in->m, 0);
        }
    }
    for (int pass = 0; pass < 2; pass++) { // count, then fill
        int *fill = pass ? xalloc(sizeof(int) * (size_t)(F->nvregs + 1)) : NULL;
        for (int i = 0; i < nf; i++) {
            int vs[3] = {facts[i].m.base, facts[i].m.index, facts[i].holder};
            for (int j = 0; j < 3; j++) {
                if (vs[j] < 0 || (j == 1 && vs[1] == vs[0]) || (j == 2 && (vs[2] == vs[0] || vs[2] == vs[1]))) continue;
                if (pass) dep[dep_off[vs[j]] + fill[vs[j]]++] = i;
                else dep_off[vs[j] + 1]++;
            }
        }
        if (!pass) {
            for (int v = 0; v < F->nvregs; v++) dep_off[v + 1] += dep_off[v];
            dep = xalloc(sizeof(int) * (size_t)(dep_off[F->nvregs] + 1));
        }
        free(fill);
    }
    uint64_t *call_kill = xalloc(sizeof(uint64_t) * (size_t)fw); // everything a call may overwrite
    for (int i = 0; i < nf; i++)
        if (!(facts[i].addr.kind == A_SLOT && !slot_escaped[facts[i].addr.root])) call_kill[i >> 6] |= 1ull << (i & 63);
    // index for fm_kills
    fm_facts = facts, fm_fw = fw;
    fm_next = xalloc(sizeof(int) * (size_t)nf);
    fm_head_slot = xalloc(sizeof(int) * (size_t)(F->nslots + 1));
    fm_head_sym = xalloc(sizeof(int) * (size_t)(g_mod.nsyms + 1));
    fm_head_vreg = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    for (int i = 0; i < F->nslots; i++) fm_head_slot[i] = -1;
    for (int i = 0; i < g_mod.nsyms; i++) fm_head_sym[i] = -1;
    for (int i = 0; i < F->nvregs; i++) fm_head_vreg[i] = -1;
    fm_unknown = xalloc(sizeof(uint64_t) * (size_t)fw * 5);
    fm_vreg = fm_unknown + fw, fm_sym = fm_vreg + fw, fm_slot_esc = fm_sym + fw;
    uint64_t *wkill = fm_slot_esc + fw; // scratch
    for (int i = 0; i < nf; i++) {
        Addr a = facts[i].addr;
        uint64_t bit = 1ull << (i & 63);
        int *head = a.kind == A_SLOT ? &fm_head_slot[a.root] : a.kind == A_SYM ? &fm_head_sym[a.root]
                    : a.kind == A_VREG ? &fm_head_vreg[a.root] : NULL;
        if (head) fm_next[i] = *head, *head = i;
        if (a.kind == A_UNKNOWN) fm_unknown[i >> 6] |= bit;
        else if (a.kind == A_VREG) fm_vreg[i >> 6] |= bit;
        else if (a.kind == A_SYM) fm_sym[i >> 6] |= bit;
        else if (slot_escaped[a.root]) fm_slot_esc[i >> 6] |= bit;
    }

    // Apply one instruction to the set `cur`; `kill` (optional) collects what it invalidates.
    // `fact` is the fact number of the instruction if it is a load or store.
#define KILL_BIT(i)                                      \
    do {                                                 \
        cur[(i) >> 6] &= ~(1ull << ((i) & 63));          \
        if (kill) kill[(i) >> 6] |= 1ull << ((i) & 63);  \
    } while (0)
#define STEP(in, fact)                                                                                   \
    do {                                                                                                 \
        Addr wa_;                                                                                        \
        int64_t wn_;                                                                                     \
        int eff_ = write_effect((in), &wa_, &wn_);                                                       \
        if (eff_ == 2) {                                                                                 \
            for (int w_ = 0; w_ < fw; w_++) {                                                            \
                cur[w_] &= ~call_kill[w_];                                                               \
                if (kill) kill[w_] |= call_kill[w_];                                                     \
            }                                                                                            \
        } else if (eff_ == 1) {                                                                          \
            fm_kills(wa_, wn_, wkill);                                                                   \
            for (int w_ = 0; w_ < fw; w_++) {                                                            \
                cur[w_] &= ~wkill[w_];                                                                   \
                if (kill) kill[w_] |= wkill[w_];                                                         \
            }                                                                                            \
        }                                                                                                \
        int dsts_[1] = {(in)->dst};                                                                      \
        int nd_ = (in)->dst >= 0 ? 1 : 0, *dp_ = dsts_;                                                  \
        if ((in)->op == OP_ENTRY) nd_ = (in)->nargs, dp_ = (in)->args;                                   \
        for (int q_ = 0; q_ < nd_; q_++)                                                                 \
            for (int p_ = dep_off[dp_[q_]]; p_ < dep_off[dp_[q_] + 1]; p_++) KILL_BIT(dep[p_]);          \
        if ((fact) >= 0) {                                                                               \
            MemFact *f_ = &facts[fact];                                                                  \
            bool self_ = (in)->dst >= 0 && ((in)->dst == f_->m.base || (in)->dst == f_->m.index);        \
            if (!self_) cur[(fact) >> 6] |= 1ull << ((fact) & 63);                                       \
        }                                                                                                \
    } while (0)

    // ---- local sets
    id = 0;
    for (int k = 0; k < F->norder; k++) {
        int bid = F->order[k];
        Block *b = &F->blocks[bid];
        uint64_t *cur = FGEN(bid), *kill = FKILL(bid);
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            int fact = in->op == OP_LOAD || in->op == OP_STORE ? id++ : -1;
            STEP(in, fact);
        }
    }
    // ---- availability at block boundaries
    for (int k = 1; k < F->norder; k++) memset(FOUT(F->order[k]), 0xff, sizeof(uint64_t) * (size_t)fw);
    memcpy(FOUT(F->order[0]), FGEN(F->order[0]), sizeof(uint64_t) * (size_t)fw);
    build_preds();
    for (bool changed = true; changed;) {
        changed = false;
        for (int k = 1; k < F->norder; k++) {
            int bid = F->order[k];
            uint64_t *in = FIN(bid), *out = FOUT(bid), *gen = FGEN(bid), *kl = FKILL(bid);
            for (int w = 0; w < fw; w++) {
                uint64_t v = npreds(bid) ? ~0ull : 0;
                for (int p = pred_off[bid]; p < pred_off[bid + 1]; p++) v &= FOUT(pred_list[p])[w];
                in[w] = v;
                uint64_t o = gen[w] | (v & ~kl[w]);
                if (o != out[w]) out[w] = o, changed = true;
            }
        }
    }
    // ---- rewrite
    bool any = false;
    uint64_t *cur = xalloc(sizeof(uint64_t) * (size_t)fw), *kill = NULL;
    id = 0;
    for (int k = 0; k < F->norder; k++) {
        int bid = F->order[k];
        Block *b = &F->blocks[bid];
        memcpy(cur, FIN(bid), sizeof(uint64_t) * (size_t)fw);
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            int fact = in->op == OP_LOAD || in->op == OP_STORE ? id++ : -1;
            if (in->op == OP_LOAD) {
                bool isf = F->vregs[in->dst].cls == CLS_FP;
                for (int w = 0; w < fw && in->op == OP_LOAD; w++)
                    for (uint64_t bits = cur[w]; bits; bits &= bits - 1) {
                        MemFact *f = &facts[w * 64 + CTZ(bits)];
                        if (f->size != in->size || !same_mem(f->m, in->m)) continue;
                        if (f->is_imm) {
                            if (isf) continue;
                            in->op = OP_IMM, in->imm = ext_val(f->imm, in->size, in->sign), in->m = (Mem)NOMEM_INIT;
                            in->size = 0, in->sign = false;
                        } else {
                            if (F->vregs[f->holder].cls != F->vregs[in->dst].cls || f->holder == in->dst) continue;
                            bool exact = isf || in->size == 8 || (!f->from_store && f->sign == in->sign);
                            in->op = exact ? OP_MOV : OP_EXT;
                            in->a = f->holder, in->m = (Mem)NOMEM_INIT;
                            if (exact) in->size = 0, in->sign = false;
                        }
                        any = true;
                        break;
                    }
            }
            STEP(in, fact); // (a replaced load still leaves its destination equal to the location's content)
        }
    }
#undef STEP
#undef KILL_BIT
#undef FIN
#undef FOUT
#undef FGEN
#undef FKILL
    free(facts), free(sets), free(dep_off), free(dep), free(call_kill), free(cur);
    free(fm_next), free(fm_head_slot), free(fm_head_sym), free(fm_head_vreg), free(fm_unknown);
    return any;
}

// ---------------------------------------------------------------- dead stores
//
// A store that is overwritten later in the same block, with nothing in between
// that could read memory, never had an observer and is dropped.

static bool dead_stores(void) {
    bool any = false;
    typedef struct {
        Mem m;
        int size;
    } Cell;
    Cell *pending = NULL;
    int cap = 0;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        int np = 0; // locations that are overwritten further down, before any read
        for (int i = b->n - 1; i >= 0; i--) {
            Ins *in = &b->ins[i];
            if (in->op == OP_STORE) {
                bool dead = false;
                for (int q = 0; q < np && !dead; q++)
                    if (same_mem(pending[q].m, in->m) && pending[q].size >= in->size) dead = true;
                if (dead) {
                    ins_remove(b, i);
                    any = true;
                    continue;
                }
                if (np == cap) {
                    cap = cap ? cap * 2 : 16;
                    pending = realloc(pending, sizeof(Cell) * (size_t)cap);
                }
                pending[np++] = (Cell){in->m, in->size};
            } else if (in->op != OP_MEMZERO && in->op != OP_LEA && (reads_memory(in->op) || in->b_mem || writes_memory(in->op) || in->op == OP_RET)) {
                np = 0; // it may read (or, for a return, expose) anything
            }
            // above a redefinition of an address part, the same name means another place
            int nd = in->op == OP_ENTRY ? in->nargs : in->dst >= 0 ? 1 : 0;
            for (int d = 0; d < nd; d++) {
                int v = in->op == OP_ENTRY ? in->args[d] : in->dst, n = 0;
                for (int q = 0; q < np; q++)
                    if (pending[q].m.base != v && pending[q].m.index != v) pending[n++] = pending[q];
                np = n;
            }
        }
    }
    free(pending);
    return any;
}

// ---------------------------------------------------------------- common subexpressions across blocks
//
// A computation whose inputs are SSA-like always yields the same value, so a
// second copy of it in a block dominated by the first is replaced by the
// first result. (Loads are handled by forward_memory instead.)

static bool same_expr(Ins *x, Ins *y) {
    return x->op == y->op && x->cc == y->cc && x->size == y->size && x->sign == y->sign && x->b_imm == y->b_imm &&
           x->b_mem == y->b_mem &&
           x->a == y->a && x->b == y->b && x->imm == y->imm && memcmp(&x->fimm, &y->fimm, sizeof(double)) == 0 &&
           memcmp(&x->m, &y->m, sizeof(Mem)) == 0;
}

static bool can_hoist(Ins *in) {
    switch (in->op) {
    case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR:
    case OP_SAR: case OP_NEG: case OP_NOT: case OP_EXT: case OP_SMULHI: case OP_UMULHI: case OP_SETCC: case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV:
    case OP_FNEG: case OP_FSQRT: case OP_FSETCC: case OP_SI2F: case OP_UI2F: case OP_F2SI: case OP_F2UI: case OP_F2F:
        return !in->b_mem;
    case OP_LEA: return true;
    default: return false; // loads (aliasing), divisions (traps) and cheap constants need more care
    }
}

static uint32_t expr_hash(Ins *in) {
    uint32_t h = in->op * 31u + in->cc;
    h = h * 131u + (uint32_t)in->a;
    h = h * 131u + (uint32_t)in->b;
    h = h * 131u + (uint32_t)in->imm + (uint32_t)((uint64_t)in->imm >> 32);
    h = h * 131u + (uint32_t)in->m.base;
    h = h * 131u + (uint32_t)in->m.index * 7u + (uint32_t)in->m.disp;
    h = h * 131u + (uint32_t)in->m.slot * 3u + (uint32_t)in->m.sym;
    return h;
}

// Needs dominators.
static bool global_cse(void) {
    analyze_defs();
    typedef struct {
        Ins key;
        int blk, next;
    } Entry;
    int cap = 256, n = 0, nbuckets = 1024;
    Entry *tab = xalloc(sizeof(Entry) * (size_t)cap);
    int *bucket = xalloc(sizeof(int) * (size_t)nbuckets);
    for (int i = 0; i < nbuckets; i++) bucket[i] = -1;
    bool any = false;
    for (int r = 0; r < nrpo; r++) {
        int bid = rpo[r];
        Block *b = &F->blocks[bid];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (!can_hoist(in) || in->dst < 0 || !ssa[in->dst]) continue;
            int *u, nu = ins_uses(in, &u);
            bool fixed = true;
            for (int j = 0; j < nu; j++)
                if (!ssa[u[j]]) fixed = false;
            if (!fixed) continue;
            uint32_t h = expr_hash(in) % (uint32_t)nbuckets;
            int found = -1;
            for (int e = bucket[h]; e >= 0 && found < 0; e = tab[e].next)
                if (same_expr(&tab[e].key, in) && F->vregs[tab[e].key.dst].cls == F->vregs[in->dst].cls &&
                    dominates(tab[e].blk, bid))
                    found = e;
            if (found >= 0) {
                in->a = tab[found].key.dst;
                in->m = (Mem)NOMEM_INIT;
                to_mov(in);
                any = true;
                continue;
            }
            if (n == cap) {
                cap *= 2;
                tab = realloc(tab, sizeof(Entry) * (size_t)cap);
            }
            tab[n] = (Entry){*in, bid, bucket[h]};
            bucket[h] = n++;
        }
    }
    free(tab);
    free(bucket);
    return any;
}

// ---------------------------------------------------------------- loop rotation
//
// The front end enters a loop by jumping to its test at the bottom. Copying
// that test into the block in front of the loop gives
//      if (cond) { do { body } while (cond); }
// so the block before the body (the new preheader) only runs when the loop
// runs at least once. That is what allows hoisting loads and divisions out
// of the loop body, and it saves the entry jump.

#define ROTATE_MAX 8

static bool rotate_loops(void) {
    build_loops(true);
    bool any = false;
    int nl = nloops, nb0 = F->nblocks, nv_start = F->nvregs;
    char *touched = xalloc((size_t)nb0 + 1); // blocks changed by an earlier rotation in this pass
    int *tot_uses, *tot_defs; // per vreg (of those that exist now), kept up to date below
    count_uses_defs(&tot_uses, &tot_defs);
    for (int l = 0; l < nl; l++) {
        int h = loops[l].header, p = loops[l].pre;
        if (p < 0 || touched[h] || touched[p]) continue;
        Block *hb = &F->blocks[h];
        Ins *last = &hb->ins[hb->n - 1];
        if ((last->op != OP_BR && last->op != OP_FBR) || hb->n > ROTATE_MAX) continue;
        if (last->t1 >= nb0 || last->t2 >= nb0) continue;
        touched[p] = 1;
        bool in1 = in_loop(l, last->t1), in2 = in_loop(l, last->t2);
        if (in1 == in2) continue;
        int body = in1 ? last->t1 : last->t2;
        if (body == h) continue; // a one-block loop is already in the right shape
        if (F->blocks[in1 ? last->t2 : last->t1].cold) continue; // not the loop's test, but a check that failed
        bool copyable = true;
        for (int i = 0; i < hb->n - 1; i++)
            if (!is_pure(hb->ins[i].op) || hb->ins[i].dst < 0) copyable = false;
        if (!copyable) continue;
        // temporaries of the test that nothing else reads get fresh names in the copy
        int from[ROTATE_MAX], to[ROTATE_MAX], nmap = 0;
        // the new preheader
        Block nbk = {0};
        nbk.code_off = -1;
        nbk.keep = true;
        Ins j = mk_ins(OP_JMP);
        j.t1 = body, j.file = last->file, j.line = last->line;
        PUSH(nbk.ins, nbk.n, j);
        PUSH(F->blocks, F->nblocks, nbk);
        int nid = F->nblocks - 1;
        hb = &F->blocks[h]; // the block array may have moved
        Block *pb = &F->blocks[p];
        pb->n--; // drop the jump to the test
        for (int i = 0; i < hb->n; i++) {
            Ins in = hb->ins[i];
            int d = in.dst, uses_here = 0;
            for (int z = 0; d >= 0 && z < hb->n; z++) { // (counted before the copy adds its own readers)
                int *u, n2 = ins_uses(&hb->ins[z], &u);
                for (int q = 0; q < n2; q++)
                    if (u[q] == d) uses_here++;
            }
            bool local = d >= 0 && d < nv_start && tot_defs[d] == 1 && tot_uses[d] == uses_here; // read by the test only
            int **us, nu = use_slots(&in, &us);
            for (int q = 0; q < nu; q++) {
                bool renamed = false;
                for (int z = nmap - 1; z >= 0 && !renamed; z--)
                    if (from[z] == *us[q]) *us[q] = to[z], renamed = true;
                if (!renamed && *us[q] < nv_start) tot_uses[*us[q]]++;
            }
            if (local) {
                VReg r = {0};
                r.cls = F->vregs[d].cls, r.vec = F->vregs[d].vec;
                r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
                PUSH(F->vregs, F->nvregs, r);
                from[nmap] = d, to[nmap++] = F->nvregs - 1;
                in.dst = F->nvregs - 1;
            } else if (d >= 0 && d < nv_start) {
                tot_defs[d]++;
            }
            if (i == hb->n - 1) {
                if (in.t1 == body) in.t1 = nid;
                else in.t2 = nid;
            }
            PUSH(pb->ins, pb->n, in);
        }
        pb->keep = false;
        // layout: the new preheader directly follows the old one
        int *order = NULL, n = 0;
        for (int k = 0; k < F->norder; k++) {
            PUSH(order, n, F->order[k]);
            if (F->order[k] == p) PUSH(order, n, nid);
        }
        F->order = order, F->norder = n;
        any = true;
    }
    free(tot_uses);
    free(tot_defs);
    free(touched);
    return any;
}

// ---------------------------------------------------------------- loop-invariant code motion
//
// A computation inside a loop whose inputs never change in that loop is moved
// to the loop's preheader, so it runs once instead of on every iteration.
// Loops are visited innermost first, so a value can climb out of a whole nest.
// Loads move only when nothing in the loop can write the location, and only
// when they cannot fault where they did not before: either the address is a
// fixed place in a global or a local, or the load sits in the first block of
// the loop, which runs whenever the preheader does. The same holds for
// divisions (which can trap).

static bool licm(void) {
    build_loops(true);
    if (!nloops) return false;
    bool any = false;
    int *in_loop_defs = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    char *load_ok = xalloc((size_t)F->nvregs + 1);  // per load (by its destination), see below
    int *moved = NULL, nmoved = 0, moved_cap = 0;   // what was hoisted out of the current loop
    char *wants_reg = xalloc((size_t)F->nvregs + 1); // constants worth keeping in a register
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            switch (in->op) {
            case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: case OP_SETCC: case OP_BR:
            case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV: case OP_FSETCC: case OP_FBR: case OP_STORE:
            case OP_SDIV: case OP_UDIV: case OP_SREM: case OP_UREM: case OP_FSQRT:
                if (in->a >= 0) wants_reg[in->a] = 1;
                if (in->b >= 0) wants_reg[in->b] = 1;
                break;
            case OP_SELECT: wants_reg[in->args[0]] = wants_reg[in->args[1]] = 1; break;
            default: break;
            }
        }
    }
    analyze_defs_frozen(); // (instructions move below; what they compute does not change)
    find_escapes();
    for (int l = 0; l < nloops; l++) {
        Loop *L = &loops[l];
        if (L->pre < 0) continue;
        // what the loop writes
        Addr *waddr = NULL;
        int64_t *wsize = NULL;
        int nw = 0, nw2 = 0;
        bool wild = false;
        for (int k = 0; k < L->nblocks; k++) {
            Block *b = &F->blocks[L->blocks[k]];
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                if (in->dst >= 0) in_loop_defs[in->dst]++;
                Addr a;
                int64_t n;
                int eff = write_effect(in, &a, &n);
                if (eff == 2) wild = true;
                if (eff == 1) {
                    PUSH(waddr, nw, a);
                    PUSH(wsize, nw2, n);
                }
            }
        }
        // decide about every load before anything moves
        // load_ok: 1 = may move from anywhere, 2 = only from the header
        for (int k = 0; k < L->nblocks; k++) {
            Block *b = &F->blocks[L->blocks[k]];
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                if (in->op != OP_LOAD || ndefs[in->dst] != 1) continue;
                Addr a = addr_of_mem(in->m, 0);
                bool clobbered = wild && !(a.kind == A_SLOT && !slot_escaped[a.root]);
                for (int w = 0; w < nw && !clobbered; w++)
                    if (may_alias(a, in->size, waddr[w], wsize[w])) clobbered = true;
                if (clobbered) continue;
                bool fixed_place = (a.kind == A_SLOT || a.kind == A_SYM) && a.stride == 0 && in->m.base < 0 && in->m.index < 0;
                load_ok[in->dst] = fixed_place ? 1 : 2;
            }
        }
        free(waddr);
        free(wsize);
        for (bool changed = true; changed;) {
            changed = false;
            for (int k = 0; k < L->nblocks; k++) {
                int bid = L->blocks[k];
                Block *b = &F->blocks[bid];
                bool effects_before = false; // a call earlier in this block
                for (int i = 0; i < b->n; i++) {
                    Ins in = b->ins[i];
                    if (in.op == OP_CALL || in.op == OP_CALLI || in.op == OP_SYSCALL || in.op == OP_ASM || in.op == OP_LOADV ||
                        in.op == OP_STOREV)
                        effects_before = true;
                    if (in.dst < 0 || ndefs[in.dst] != 1) continue;
                    bool ok = can_hoist(&in);
                    if (in.op == OP_LOAD) ok = load_ok[in.dst] == 1 || (load_ok[in.dst] == 2 && bid == L->header && !wild);
                    if (in.op == OP_SDIV || in.op == OP_UDIV || in.op == OP_SREM || in.op == OP_UREM)
                        ok = bid == L->header && !effects_before;
                    if (in.op == OP_IMM || in.op == OP_FIMM) ok = wants_reg[in.dst];
                    if (!ok) continue;
                    int *u, nu = ins_uses(&in, &u);
                    bool invariant = true;
                    for (int j = 0; j < nu; j++)
                        if (in_loop_defs[u[j]]) invariant = false;
                    if (!invariant) continue;
                    ins_remove(b, i);
                    i--;
                    Block *pre = &F->blocks[L->pre];
                    ins_insert(pre, pre->n - 1, in); // before the preheader's jump
                    in_loop_defs[in.dst] = 0;
                    if (nmoved == moved_cap) {
                        moved_cap = moved_cap ? moved_cap * 2 : 32;
                        moved = realloc(moved, sizeof(int) * (size_t)moved_cap);
                    }
                    moved[nmoved++] = in.dst;
                    changed = any = true;
                }
            }
        }
        for (int k = 0; k < L->nblocks; k++) { // leave the tables clean for the next loop
            Block *b = &F->blocks[L->blocks[k]];
            for (int i = 0; i < b->n; i++)
                if (b->ins[i].dst >= 0) in_loop_defs[b->ins[i].dst] = 0, load_ok[b->ins[i].dst] = 0;
        }
        for (int i = 0; i < nmoved; i++) load_ok[moved[i]] = 0;
        nmoved = 0;
    }
    free(load_ok);
    free(moved);
    free(in_loop_defs);
    free(wants_reg);
    return any;
}

// ---------------------------------------------------------------- induction variables
//
// In a loop where i only ever changes by `i = i + c`:
//   - t = i * K (or i << k) is replaced by a second counter s that starts at
//     i * K before the loop and is bumped by c * K next to every bump of i;
//   - an address  base + (inv + i) * scale  with inv and base fixed in the
//     loop is re-associated to  (base + inv * scale) + i * scale, the first
//     part computed once in the preheader;
//   - (phase 1) t = fixed + i, when that is the only place i is read, becomes
//     the counter itself: a running pointer.

static bool strength_reduce(int phase) {
    build_loops(true);
    if (!nloops) return false;
    bool any = false;
    // vregs created below (new counters) are not looked at again in this pass: nv stays fixed
    const int nv = F->nvregs;
    int *loop_defs = xalloc(sizeof(int) * (size_t)(nv + 1)), *all_defs = xalloc(sizeof(int) * (size_t)(nv + 1));
    char *not_iv = xalloc((size_t)nv + 1);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            if (b->ins[i].dst >= 0) all_defs[b->ins[i].dst]++;
            if (b->ins[i].op == OP_ENTRY)
                for (int j = 0; j < b->ins[i].nargs; j++) all_defs[b->ins[i].args[j]]++;
        }
    }
    for (int l = 0; l < nloops; l++) {
        Loop *L = &loops[l];
        if (L->pre < 0) continue;
        for (int k = 0; k < L->nblocks; k++) {
            Block *b = &F->blocks[L->blocks[k]];
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                if (in->dst < 0 || in->dst >= nv) continue;
                loop_defs[in->dst]++;
                if (!(in->op == OP_ADD && in->b_imm && in->a == in->dst && fits32(in->imm))) not_iv[in->dst] = 1;
            }
        }
#define IS_IV(v) ((v) < nv && loop_defs[v] > 0 && !not_iv[v])
#define INVARIANT(v) ((v) >= nv ? false : loop_defs[v] == 0)

        // ---- address re-association
        typedef struct {
            int base, inv, scale, nb;
        } Reassoc;
        Reassoc *ra = NULL;
        int nra = 0;
        for (int k = 0; k < L->nblocks; k++) {
            Block *b = &F->blocks[L->blocks[k]];
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                for (int w = 0; w < 2; w++) {
                    Mem *m = w ? &in->m2 : &in->m;
                    if (m->base < 0 || m->index < 0 || m->base >= nv || m->index >= nv) continue;
                    int t = m->index;
                    if (!INVARIANT(m->base) || all_defs[t] != 1 || loop_defs[t] != 1) continue;
                    // find t = x + y in this block, with y unchanged up to here
                    int di = -1;
                    for (int q = i - 1; q >= 0 && di < 0; q--)
                        if (b->ins[q].dst == t) di = q;
                    if (di < 0) continue;
                    Ins *d = &b->ins[di];
                    if (d->op != OP_ADD || d->b_imm || d->b_mem || d->a >= nv || d->b >= nv) continue;
                    int x = d->a, y = d->b;
                    if (!INVARIANT(x)) x = d->b, y = d->a;
                    if (!INVARIANT(x) || INVARIANT(y)) continue;
                    bool stable = true;
                    for (int q = di + 1; q < i && stable; q++)
                        if (b->ins[q].dst == y) stable = false;
                    if (!stable) continue;
                    int nb = -1;
                    for (int q = 0; q < nra && nb < 0; q++)
                        if (ra[q].base == m->base && ra[q].inv == x && ra[q].scale == m->scale) nb = ra[q].nb;
                    if (nb < 0) {
                        VReg r = {0};
                        r.cls = CLS_GP;
                        r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
                        PUSH(F->vregs, F->nvregs, r);
                        nb = F->nvregs - 1;
                        Ins lea = mk_ins(OP_LEA);
                        lea.dst = nb, lea.m.base = m->base, lea.m.index = x, lea.m.scale = m->scale;
                        lea.file = in->file, lea.line = in->line;
                        Block *pre = &F->blocks[L->pre];
                        ins_insert(pre, pre->n - 1, lea);
                        Reassoc e = {m->base, x, m->scale, nb};
                        PUSH(ra, nra, e);
                        b = &F->blocks[L->blocks[k]];
                        in = &b->ins[i];
                        m = w ? &in->m2 : &in->m;
                    }
                    m->base = nb, m->index = y;
                    any = true;
                }
            }
        }
        free(ra);

        // ---- a second counter in place of a multiplication (phase 0) or of an add (phase 1)
        typedef struct {
            int iv, s;
            int64_t mul; // the new counter advances by `mul` for every 1 the old one does
            Ins init;
        } Derived;
        Derived *dv = NULL;
        int ndv = 0;
        for (int k = 0; k < L->nblocks; k++) {
            Block *b = &F->blocks[L->blocks[k]];
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                if (in->dst < 0 || in->dst >= nv || all_defs[in->dst] != 1) continue;
                int iv = -1;
                int64_t mul = 0;
                if (phase == 0) {
                    if (in->op == OP_MUL && in->b_imm && IS_IV(in->a)) iv = in->a, mul = in->imm;
                    else if (in->op == OP_SHL && in->b_imm && in->imm < 31 && IS_IV(in->a)) iv = in->a, mul = (int64_t)1 << in->imm;
                    if (iv < 0 || mul == 0) continue;
                } else {
                    if (in->op == OP_LEA && in->m.sym < 0 && in->m.index >= 0) {
                        int bs = in->m.base, ix = in->m.index;
                        bool base_fixed = bs < 0 ? in->m.slot >= 0 : INVARIANT(bs);
                        if (IS_IV(ix) && base_fixed) iv = ix, mul = in->m.scale;
                        else if (bs >= 0 && IS_IV(bs) && INVARIANT(ix)) iv = bs, mul = 1;
                    } else if (in->op == OP_ADD && !in->b_imm && !in->b_mem) {
                        if (IS_IV(in->a) && INVARIANT(in->b)) iv = in->a, mul = 1;
                        else if (IS_IV(in->b) && INVARIANT(in->a)) iv = in->b, mul = 1;
                    }
                    if (iv < 0) continue;
                    // only when this is the counter's single reader: the counter then disappears
                    int readers = 0;
                    for (int kk = 0; kk < F->norder; kk++) {
                        Block *bb = &F->blocks[F->order[kk]];
                        for (int q = 0; q < bb->n; q++) {
                            int *u, nu = ins_uses(&bb->ins[q], &u);
                            for (int j = 0; j < nu; j++)
                                if (u[j] == iv && bb->ins[q].dst != iv) readers++;
                        }
                    }
                    if (readers != 1) continue;
                }
                int s = -1;
                for (int q = 0; q < ndv && s < 0; q++)
                    if (phase == 0 && dv[q].iv == iv && dv[q].mul == mul) s = dv[q].s;
                if (s < 0) {
                    VReg r = {0};
                    r.cls = CLS_GP;
                    r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
                    PUSH(F->vregs, F->nvregs, r);
                    s = F->nvregs - 1;
                    Derived e = {iv, s, mul, *in};
                    e.init.dst = s;
                    PUSH(dv, ndv, e);
                }
                in->a = s, in->m = (Mem)NOMEM_INIT;
                to_mov(in);
                any = true;
            }
        }
        // initial values in the preheader, steps next to the steps of the original counter
        for (int q = 0; q < ndv; q++) {
            Block *pre = &F->blocks[L->pre];
            ins_insert(pre, pre->n - 1, dv[q].init);
            for (int k = 0; k < L->nblocks; k++) {
                Block *b = &F->blocks[L->blocks[k]];
                for (int i = 0; i < b->n; i++) {
                    Ins *in = &b->ins[i];
                    if (!(in->op == OP_ADD && in->b_imm && in->dst == dv[q].iv && in->a == dv[q].iv)) continue;
                    Ins step = mk_ins(OP_ADD);
                    step.dst = step.a = dv[q].s, step.b_imm = true, step.imm = in->imm * dv[q].mul;
                    if (!fits32(step.imm)) step = dv[q].init; // (no such immediate: recompute from the counter)
                    step.file = in->file, step.line = in->line;
                    ins_insert(b, i + 1, step);
                    i++;
                }
            }
        }
        free(dv);
        for (int k = 0; k < L->nblocks; k++) { // leave the tables clean for the next loop
            Block *b = &F->blocks[L->blocks[k]];
            for (int i = 0; i < b->n; i++)
                if (b->ins[i].dst >= 0 && b->ins[i].dst < nv) loop_defs[b->ins[i].dst] = 0, not_iv[b->ins[i].dst] = 0;
        }
    }
#undef IS_IV
#undef INVARIANT
    free(loop_defs);
    free(all_defs);
    free(not_iv);
    return any;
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

// ---------------------------------------------------------------- if-conversion
//
// A branch around one or two cheap register computations
//      if (c) x = a;                 if (c) x = a; else x = b;
// becomes straight-line code ending in a conditional move, which costs
// nothing to mispredict:
//      t = a; x = select(c, t, x)

#define IFCONV_MAX_INS 3
#define IFCONV_MAX_SELECTS 2

static bool speculable(Ins *in) {
    if (in->dst < 0 || F->vregs[in->dst].cls != CLS_GP || in->b_mem) return false;
    switch (in->op) {
    case OP_IMM: case OP_MOV: case OP_ADD: case OP_SUB: case OP_AND: case OP_OR: case OP_XOR: case OP_NEG: case OP_NOT:
    case OP_EXT: case OP_LEA: case OP_SETCC:
        return true;
    case OP_SHL: case OP_SHR: case OP_SAR: return in->b_imm;
    default: return false;
    }
}

static int new_vreg_like(int v) {
    VReg r = {0};
    r.cls = F->vregs[v].cls, r.vec = F->vregs[v].vec;
    r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
    PUSH(F->vregs, F->nvregs, r);
    return F->nvregs - 1;
}

// Needs dominators (for analyze_defs).
static bool if_convert(void) {
    bool any = false;
    build_preds();
    analyze_defs();
    // Values that end up in an address. Inside a loop these are left to branch prediction: a
    // conditional move would make every later load wait for the comparison (think of the
    // program counter of an interpreter, or of a cursor walking a list).
    char *addr_like = xalloc((size_t)F->nvregs + 1);
    for (int round = 0; round < 4; round++)
        for (int k = 0; k < F->norder; k++) {
            Block *b = &F->blocks[F->order[k]];
            for (int i = 0; i < b->n; i++) {
                Ins *in = &b->ins[i];
                if (in->m.base >= 0) addr_like[in->m.base] = 1;
                if (in->m.index >= 0) addr_like[in->m.index] = 1;
                if (in->m2.base >= 0) addr_like[in->m2.base] = 1;
                if (in->m2.index >= 0) addr_like[in->m2.index] = 1;
                bool derives = in->op == OP_MOV || in->op == OP_ADD || in->op == OP_SUB || in->op == OP_MUL || in->op == OP_SHL;
                if (derives && in->dst >= 0 && addr_like[in->dst]) {
                    if (in->a >= 0) addr_like[in->a] = 1;
                    if (in->b >= 0) addr_like[in->b] = 1;
                }
            }
        }
    int nv_addr = F->nvregs;
    for (int k = 0; k < F->norder; k++) {
        int aid = F->order[k];
        Block *a = &F->blocks[aid];
        Ins br = a->ins[a->n - 1];
        if ((br.op != OP_BR && br.op != OP_FBR) || br.b_mem || br.t1 == br.t2) continue;
        if (br.op == OP_FBR && (br.cc == CC_EQ || br.cc == CC_NE) && !(T->forms & TF_SELECT_FEQ)) continue; // (x86: these need the parity flag as well)
        int sides[2] = {-1, -1}, join = -1; // sides[0]: runs when the condition holds
        for (int w = 0; w < 2; w++) {
            int s = w ? br.t2 : br.t1;
            Block *sb = &F->blocks[s];
            if (s != aid && npreds(s) == 1 && sb->n >= 1 && sb->ins[sb->n - 1].op == OP_JMP) sides[w] = s;
        }
#define JT(s) (F->blocks[s].ins[F->blocks[s].n - 1].t1)
        if (sides[0] >= 0 && sides[1] >= 0 && JT(sides[0]) == JT(sides[1])) join = JT(sides[0]);
        else if (sides[0] >= 0 && JT(sides[0]) == br.t2) join = br.t2, sides[1] = -1;
        else if (sides[1] >= 0 && JT(sides[1]) == br.t1) join = br.t1, sides[0] = -1;
        else continue;
#undef JT
        if (join == aid || join == sides[0] || join == sides[1]) continue;
        int total = 0;
        bool ok = true;
        for (int w = 0; w < 2 && ok; w++) {
            if (sides[w] < 0) continue;
            Block *sb = &F->blocks[sides[w]];
            total += sb->n - 1;
            for (int i = 0; i < sb->n - 1; i++)
                if (!speculable(&sb->ins[i])) ok = false;
        }
        if (!ok || total == 0 || total > IFCONV_MAX_INS) continue;

        // plan: the instructions of both sides with renamed results, then the selects
        Ins hoisted[IFCONV_MAX_INS];
        int nh = 0, nv0 = F->nvregs;
        struct {
            int d, val[2];
        } out[IFCONV_MAX_INS];
        int nout = 0;
        for (int w = 0; w < 2; w++) {
            if (sides[w] < 0) continue;
            Block *sb = &F->blocks[sides[w]];
            int from[IFCONV_MAX_INS], to[IFCONV_MAX_INS], nmap = 0;
            for (int i = 0; i < sb->n - 1; i++) {
                Ins in = sb->ins[i];
                int **us, nu = use_slots(&in, &us);
                for (int j = 0; j < nu; j++)
                    for (int q = nmap - 1; q >= 0; q--)
                        if (from[q] == *us[j]) {
                            *us[j] = to[q];
                            break;
                        }
                int d = in.dst;
                // a temporary only this side reads keeps its name; anything else is decided by a select
                int uses_here = 0;
                for (int q = i + 1; q < sb->n; q++) {
                    int *u, n2 = ins_uses(&sb->ins[q], &u);
                    for (int j = 0; j < n2; j++)
                        if (u[j] == d) uses_here++;
                }
                bool local = d < nanalyzed && ndefs[d] == 1 && nuses[d] == uses_here;
                if (!local) {
                    int fresh = new_vreg_like(d);
                    from[nmap] = d, to[nmap++] = fresh;
                    in.dst = fresh;
                    int slot = -1;
                    for (int q = 0; q < nout; q++)
                        if (out[q].d == d) slot = q;
                    if (slot < 0) slot = nout++, out[slot].d = d, out[slot].val[0] = out[slot].val[1] = d;
                    out[slot].val[w] = fresh;
                }
                hoisted[nh++] = in;
            }
        }
        int clobbers_cond = 0;
        for (int q = 0; q < nout; q++)
            if (out[q].d == br.a || out[q].d == br.b) clobbers_cond++;
        bool feeds_address = false;
        for (int q = 0; q < nout; q++)
            if (out[q].d < nv_addr && addr_like[out[q].d] && F->blocks[aid].depth > 0) feeds_address = true;
        if (nout > IFCONV_MAX_SELECTS || clobbers_cond > 1 || feeds_address) {
            F->nvregs = nv0; // forget the fresh names
            continue;
        }
        a = &F->blocks[aid];
        a->n--;
        for (int i = 0; i < nh; i++) PUSH(a->ins, a->n, hoisted[i]);
        for (int pass = 0; pass < 2; pass++) // a select that overwrites an operand of the comparison goes last
            for (int q = 0; q < nout; q++) {
                bool clob = out[q].d == br.a || out[q].d == br.b;
                if (clob != (pass == 1)) continue;
                Ins sel = mk_ins(OP_SELECT);
                sel.dst = out[q].d, sel.cc = br.cc, sel.a = br.a, sel.b = br.b, sel.b_imm = br.b_imm, sel.imm = br.imm;
                sel.fimm = br.fimm, sel.size = br.size, sel.file = br.file, sel.line = br.line;
                sel.nargs = 2;
                sel.args = xalloc(sizeof(int) * 2);
                sel.args[0] = out[q].val[0], sel.args[1] = out[q].val[1];
                PUSH(a->ins, a->n, sel);
            }
        Ins j = mk_ins(OP_JMP);
        j.t1 = join, j.file = br.file, j.line = br.line;
        PUSH(a->ins, a->n, j);
        any = true; // (the predecessor counts are now too high for the join block: that only loses chances)
    }
    free(addr_like);
    return any;
}

// select(c, 1, 0) is just the comparison result
static bool selects_to_setcc(void) {
    bool any = false;
    analyze_defs();
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->op != OP_SELECT) continue;
            int x = in->args[0], y = in->args[1];
            if (ndefs[x] != 1 || ndefs[y] != 1 || def_ins[x]->op != OP_IMM || def_ins[y]->op != OP_IMM) continue;
            int64_t cx = def_ins[x]->imm, cy = def_ins[y]->imm;
            bool isf = in->a >= 0 && F->vregs[in->a].cls == CLS_FP;
            if (cx == 1 && cy == 0) {
                in->op = isf ? OP_FSETCC : OP_SETCC, in->nargs = 0, in->args = NULL;
                any = true;
            } else if (cx == 0 && cy == 1 && !isf && in->cc < CC_TZ) {
                in->op = OP_SETCC, in->cc = (uint8_t)inverted_cc(in->cc), in->nargs = 0, in->args = NULL;
                any = true;
            }
        }
    }
    return any;
}

// ---------------------------------------------------------------- target forms: read-modify-write, test
//
// These run last on the IR: they produce forms only the code generator understands, and only
// for targets that ask for them (Target.forms: TF_RMW, TF_TEST_CC).

static void count_uses_defs(int **nuses_out, int **ndefs_out) {
    int *nu = xalloc(sizeof(int) * (size_t)(F->nvregs + 1)), *nd = xalloc(sizeof(int) * (size_t)(F->nvregs + 1));
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            int *u, n = ins_uses(&b->ins[i], &u);
            for (int j = 0; j < n; j++) nu[u[j]]++;
            if (b->ins[i].dst >= 0) nd[b->ins[i].dst]++;
            if (b->ins[i].op == OP_ENTRY)
                for (int j = 0; j < b->ins[i].nargs; j++) nd[b->ins[i].args[j]]++;
        }
    }
    *nuses_out = nu, *ndefs_out = nd;
}

// Is vreg v assigned by any of the instructions from..to-1 of block b?
static bool defined_between(Block *b, int from, int to, int v) {
    if (v < 0) return false;
    for (int q = from; q < to; q++)
        if (b->ins[q].dst == v) return true;
    return false;
}

// x = [m]; y = x op v; [m] = y   ->   [m] op= v
static void form_rmw(void) {
    int *nu, *nd;
    count_uses_defs(&nu, &nd);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int j = 2; j < b->n; j++) {
            Ins *st = &b->ins[j];
            if (st->op != OP_STORE || st->b_imm || F->vregs[st->a].cls != CLS_GP) continue;
            int t2 = st->a, q = -1, li = -1;
            if (nu[t2] != 1 || nd[t2] != 1) continue;
            for (int i = j - 1; i >= 0 && q < 0; i--) {
                if (b->ins[i].dst == t2) q = i;
                else if (writes_memory(b->ins[i].op)) break;
            }
            if (q < 0) continue;
            Ins *d = &b->ins[q];
            if (d->b_mem || !(d->op == OP_ADD || d->op == OP_SUB || d->op == OP_AND || d->op == OP_OR || d->op == OP_XOR)) continue;
            int t = d->a, x = d->b;
            for (int attempt = 0; attempt < 2 && li < 0; attempt++) {
                if (attempt == 1) {
                    if (d->b_imm || d->op == OP_SUB) break;
                    t = d->b, x = d->a;
                }
                if (t < 0 || t == x || nu[t] != 1 || nd[t] != 1) continue;
                for (int i = q - 1; i >= 0; i--) {
                    if (b->ins[i].dst == t) {
                        if (b->ins[i].op == OP_LOAD && same_mem(b->ins[i].m, st->m) && b->ins[i].size == st->size) li = i;
                        break;
                    }
                    if (writes_memory(b->ins[i].op)) break;
                }
            }
            if (li < 0) continue;
            if (defined_between(b, li + 1, j, st->m.base) || defined_between(b, li + 1, j, st->m.index) ||
                defined_between(b, q + 1, j, x))
                continue;
            st->op = OP_RMW, st->cc = d->op, st->a = d->b_imm ? -1 : x, st->b_imm = d->b_imm, st->imm = d->imm;
            ins_remove(b, q);
            ins_remove(b, li);
            j -= 2;
        }
    }
    free(nu);
    free(nd);
}

// t = x & y; if (t == 0)   ->   if (test(x, y) is zero)
static void form_tests(void) {
    int *nu, *nd;
    count_uses_defs(&nu, &nd);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int j = 1; j < b->n; j++) {
            Ins *in = &b->ins[j];
            if (in->op != OP_BR && in->op != OP_SETCC && in->op != OP_SELECT) continue;
            if (!in->b_imm || in->imm != 0 || in->b_mem || in->a < 0 || (in->cc != CC_EQ && in->cc != CC_NE)) continue;
            int t = in->a, q = -1;
            if (F->vregs[t].cls != CLS_GP || nu[t] != 1 || nd[t] != 1) continue;
            for (int i = j - 1; i >= 0 && q < 0; i--)
                if (b->ins[i].dst == t) q = i;
            if (q < 0) continue;
            Ins *d = &b->ins[q];
            if (d->op != OP_AND || d->b_mem || defined_between(b, q + 1, j, d->a) || defined_between(b, q + 1, j, d->b)) continue;
            in->a = d->a, in->b = d->b, in->b_imm = d->b_imm, in->imm = d->imm;
            in->cc = in->cc == CC_EQ ? CC_TZ : CC_TNZ;
            ins_remove(b, q);
            j--;
        }
    }
    free(nu);
    free(nd);
}

// Comparing a narrow value loaded from memory with a constant, directly in memory:
// can it be done at the width of the load, and with which condition?
static bool narrow_compare(int *cc, int size, bool sign, int64_t imm) {
    if (size == 8) return true;
    int bits = 8 * size;
    if (*cc == CC_TZ || *cc == CC_TNZ) return imm >= 0 && imm < (int64_t)1 << (bits - 1);
    if (sign) return imm >= -((int64_t)1 << (bits - 1)) && imm < (int64_t)1 << (bits - 1);
    if (imm < 0 || imm >= (int64_t)1 << bits) return false;
    switch (*cc) { // both sides are non-negative: order them as unsigned numbers of that width
    case CC_LT: *cc = CC_B; break;
    case CC_LE: *cc = CC_BE; break;
    case CC_GT: *cc = CC_A; break;
    case CC_GE: *cc = CC_AE; break;
    default: break;
    }
    return true;
}

// ---------------------------------------------------------------- load folding
//
// x86 instructions can read one operand straight from memory (TF_LOAD_OPERAND). A loaded value
// with a single reader in the same block is merged into that reader when
// nothing in between can change the memory or the address:
//      t = [m]; d = a + t     ->   d = a + [m]
//      t = [m]; if (t == 5)   ->   if ([m] == 5)

static void fold_loads(void) {
    int *nu, *nd;
    count_uses_defs(&nu, &nd);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int j = 1; j < b->n; j++) {
            Ins *in = &b->ins[j];
            if (in->b_mem) continue;
            bool commutative = false, compare = false, fl = false, unary = false;
            switch (in->op) {
            case OP_ADD: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: commutative = true; break;
            case OP_SUB: break;
            case OP_SETCC: case OP_BR: compare = true; break;
            case OP_SELECT:
                compare = true;
                fl = in->a >= 0 && F->vregs[in->a].cls == CLS_FP;
                break;
            case OP_FADD: case OP_FMUL: commutative = fl = true; break;
            case OP_FSUB: case OP_FDIV: fl = true; break;
            case OP_FSETCC: case OP_FBR: compare = fl = true; break;
            case OP_FSQRT: fl = unary = true; break;
            default: continue;
            }
            for (int attempt = 0; attempt < 2; attempt++) { // the right operand first, then the left
                int t = attempt == 0 ? in->b : in->a;
                if (unary && attempt == 0) continue;
                if (t < 0 || in->a == in->b || nu[t] != 1 || nd[t] != 1) continue;
                int li = -1;
                for (int q = j - 1; q >= 0; q--) {
                    if (b->ins[q].dst == t) {
                        if (b->ins[q].op == OP_LOAD) li = q;
                        break;
                    }
                    if (writes_memory(b->ins[q].op)) break;
                }
                if (li < 0) continue;
                Ins *ld = &b->ins[li];
                if (defined_between(b, li + 1, j, ld->m.base) || defined_between(b, li + 1, j, ld->m.index)) continue;
                bool isf = F->vregs[t].cls == CLS_FP;
                if (isf != fl) continue;
                int cc = in->cc;
                if (unary) {
                    if (ld->size != in->size) continue;
                    in->a = -1;
                } else if (attempt == 1 && in->b_imm) {
                    // [m] compared with a constant
                    if (!compare || fl || !narrow_compare(&cc, ld->size, ld->sign, in->imm)) continue;
                    in->a = -1, in->size = ld->size, in->sign = ld->sign;
                } else {
                    if (fl ? ld->size != in->size : ld->size != 8) continue;
                    if (attempt == 1) { // bring the load to the right
                        if (in->b < 0 || !(commutative || compare)) continue;
                        if (compare) cc = swapped_cc(cc);
                        in->a = in->b;
                    }
                    // float `<` and `<=` compare with the operands reversed, which needs both in registers
                    if (fl && compare && (cc == CC_LT || cc == CC_LE)) {
                        if (attempt == 1) in->a = t; // undo
                        continue;
                    }
                    in->b = -1;
                }
                in->cc = (uint8_t)cc;
                in->b_mem = true;
                in->m = ld->m;
                ins_remove(b, li);
                j--;
                break;
            }
        }
    }
    free(nu);
    free(nd);
}

// Can the value be computed again anywhere, from nothing?
bool rematerializable(Ins *d) {
    return d->op == OP_IMM || d->op == OP_FIMM || d->op == OP_FNADDR || (d->op == OP_LEA && d->m.base < 0 && d->m.index < 0);
}

// A constant or address that is set up before a call but only needed after it would
// occupy a callee-saved register across the call: compute it where it is used instead.
static void sink_constants(void) {
    int *nu, *nd;
    count_uses_defs(&nu, &nd);
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = b->n - 2; i >= 0; i--) {
            Ins in = b->ins[i];
            if (in.dst < 0 || !rematerializable(&in) || nu[in.dst] != 1 || nd[in.dst] != 1) continue;
            int use = -1;
            bool call_between = false;
            for (int j = i + 1; j < b->n && use < 0; j++) {
                int *u, n = ins_uses(&b->ins[j], &u);
                for (int q = 0; q < n; q++)
                    if (u[q] == in.dst) use = j;
                if (use < 0 && (b->ins[j].op == OP_CALL || b->ins[j].op == OP_CALLI || b->ins[j].op == OP_SYSCALL)) call_between = true;
            }
            if (use < 0 || !call_between) continue;
            memmove(&b->ins[i], &b->ins[i + 1], sizeof(Ins) * (size_t)(use - 1 - i));
            b->ins[use - 1] = in;
        }
    }
    free(nu);
    free(nd);
}

// ---------------------------------------------------------------- jump tables
//
// `match` arrives as a chain of "if (v == c) goto arm" tests. A long chain
// over a compact range of constants becomes one indexed jump (TF_SWITCH).

#define SWITCH_MIN_CASES 4

static bool form_switches(void) {
    bool any = false;
    build_preds();
    for (int k = 0; k < F->norder; k++) {
        int aid = F->order[k];
        Block *a = &F->blocks[aid];
        Ins *last = &a->ins[a->n - 1];
#define IS_CASE(i) ((i)->op == OP_BR && (i)->cc == CC_EQ && (i)->b_imm && !(i)->b_mem && (i)->a >= 0)
        if (!IS_CASE(last)) continue;
        int v = last->a, n = 0, n2 = 0, deflt = -1;
        int64_t *vals = NULL;
        int *targets = NULL;
        for (Ins *c = last;;) {
            PUSH(vals, n, c->imm);
            PUSH(targets, n2, c->t1);
            deflt = c->t2;
            Block *nb = &F->blocks[deflt];
            if (deflt == aid || nb->n != 1 || !IS_CASE(&nb->ins[0]) || nb->ins[0].a != v || npreds(deflt) != 1) break;
            c = &nb->ins[0];
        }
#undef IS_CASE
        int64_t lo = vals[0], hi = vals[0];
        for (int i = 1; i < n; i++) {
            if (vals[i] < lo) lo = vals[i];
            if (vals[i] > hi) hi = vals[i];
        }
        int64_t range = hi - lo + 1;
        if (n >= SWITCH_MIN_CASES && range <= 3 * (int64_t)n + 8 && range <= 4096 && fits32(lo) && fits32(-lo)) {
            Ins sw = mk_ins(OP_SWITCH);
            sw.a = v, sw.imm = lo, sw.t1 = deflt, sw.file = last->file, sw.line = last->line;
            sw.nargs = (int)range;
            sw.args = xalloc(sizeof(int) * (size_t)range);
            for (int i = 0; i < range; i++) sw.args[i] = deflt;
            for (int i = n - 1; i >= 0; i--) sw.args[vals[i] - lo] = targets[i]; // the first test of a value wins
            *last = sw;
            any = true;
        }
        free(vals);
        free(targets);
    }
    return any;
}

// ---------------------------------------------------------------- block layout
//
// Blocks that sit between the blocks of a loop without belonging to it (the
// code of an early `return` or `break`) are moved behind the loop, so the
// loop body is contiguous. Needs build_loops().

void layout_blocks(void) {
    for (int l = 0; l < nloops; l++) {
        Loop *L = &loops[l];
        int first = INT_MAX, last = -1;
        for (int k = 0; k < F->norder; k++)
            if (in_loop(l, F->order[k])) {
                if (k < first) first = k;
                last = k;
            }
        if (last < 0) continue;
        int *order = xalloc(sizeof(int) * (size_t)(F->norder + 1)), n = 0, *moved = xalloc(sizeof(int) * (size_t)(F->norder + 1)), nm = 0;
        for (int k = 0; k < F->norder; k++) {
            int b = F->order[k];
            if (k > first && k < last && !in_loop(l, b)) moved[nm++] = b;
            else order[n++] = b;
            if (k == last)
                for (int i = 0; i < nm; i++) order[n++] = moved[i];
        }
        memcpy(F->order, order, sizeof(int) * (size_t)n);
        free(order);
        free(moved);
        (void)L;
    }
    // cold blocks go behind everything else
    int *order = xalloc(sizeof(int) * (size_t)(F->norder + 1)), n = 0;
    for (int pass = 0; pass < 2; pass++)
        for (int k = 0; k < F->norder; k++)
            if (F->blocks[F->order[k]].cold == (pass == 1)) order[n++] = F->order[k];
    memcpy(F->order, order, sizeof(int) * (size_t)n);
    free(order);
}

// ---------------------------------------------------------------- parameters on the fast path
//
// Many functions start with a quick test that returns early (`if n < 2 {
// return n; }`) before doing work that involves calls. A parameter that is
// needed after those calls must live in a callee-saved register, which would
// force saving that register even on the early-return path. So the parameter
// is split: one vreg for the call-free blocks at the start of the function
// (it can stay in the register it arrived in), and the original vreg, set by
// a copy on the edges that leave this region. Together with shrink-wrapping
// the early return then runs without touching the stack.

static void split_params(void) {
    Block *eb = &F->blocks[F->order[0]];
    if (eb->ins[0].op != OP_ENTRY || !eb->ins[0].nargs) return;
    build_preds();
    build_doms();
    int nb = F->nblocks;
    char *fast = xalloc((size_t)nb + 1);
    bool has_ret = false, all = true;
    for (int r = 0; r < nrpo; r++) {
        int bid = rpo[r];
        Block *b = &F->blocks[bid];
        bool ok = true;
        for (int i = 0; i < b->n && ok; i++)
            if (b->ins[i].op == OP_CALL || b->ins[i].op == OP_CALLI) ok = false;
        for (int p = pred_off[bid]; p < pred_off[bid + 1] && ok; p++)
            if (!fast[pred_list[p]]) ok = false;
        fast[bid] = ok;
        if (ok && b->ins[b->n - 1].op == OP_RET) has_ret = true;
        if (!ok) all = false;
    }
    if (!has_ret || all || !fast[F->order[0]]) {
        free(fast);
        return;
    }
    int *nu, *nd;
    count_uses_defs(&nu, &nd);
    int nargs = eb->ins[0].nargs, nv0 = F->nvregs;
    int *twin = xalloc(sizeof(int) * (size_t)(nv0 + 1)); // parameter -> its fast-path vreg
    for (int v = 0; v < nv0; v++) twin[v] = -1;
    char *used_slow = xalloc((size_t)nv0 + 1);
    for (int k = 0; k < F->norder; k++) {
        if (fast[F->order[k]]) continue;
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            int *u, n = ins_uses(&b->ins[i], &u);
            for (int j = 0; j < n; j++) used_slow[u[j]] = 1;
        }
    }
    int nsplit = 0;
    for (int j = 0; j < nargs; j++) {
        int p = F->blocks[F->order[0]].ins[0].args[j];
        if (nd[p] != 1 || !used_slow[p] || twin[p] >= 0) continue;
        twin[p] = new_vreg_like(p);
        F->blocks[F->order[0]].ins[0].args[j] = twin[p];
        nsplit++;
    }
    if (nsplit) {
        for (int k = 0; k < F->norder; k++) {
            if (!fast[F->order[k]]) continue;
            Block *b = &F->blocks[F->order[k]];
            for (int i = 0; i < b->n; i++) {
                int **us, n = use_slots(&b->ins[i], &us);
                for (int j = 0; j < n; j++)
                    if (*us[j] < nv0 && twin[*us[j]] >= 0) *us[j] = twin[*us[j]];
            }
        }
        // a block with the copies on every edge that leaves the fast region
        int norder0 = F->norder;
        int *order0 = xalloc(sizeof(int) * (size_t)(norder0 + 1));
        memcpy(order0, F->order, sizeof(int) * (size_t)norder0);
        typedef struct {
            int at, blk;
            bool before;
        } Place;
        Place *places = NULL;
        int nplaces = 0;
        for (int k = 0; k < norder0; k++) {
            int aid = order0[k];
            if (!fast[aid]) continue;
            Ins *last = &F->blocks[aid].ins[F->blocks[aid].n - 1];
            int nslots = (last->t1 >= 0) + (last->t2 >= 0) + (last->op == OP_SWITCH ? last->nargs : 0);
            for (int w = 0; w < nslots; w++) {
                last = &F->blocks[aid].ins[F->blocks[aid].n - 1];
                int *slot = w == 0 && last->t1 >= 0 ? &last->t1
                            : w < (last->t1 >= 0) + (last->t2 >= 0) ? &last->t2
                            : &last->args[w - (last->t1 >= 0) - (last->t2 >= 0)];
                int t = *slot;
                if (t >= nb || fast[t]) continue;
                Block nbk = {0};
                nbk.code_off = -1;
                nbk.reachable = true;
                for (int j = 0; j < nargs; j++) {
                    int p2 = F->blocks[F->order[0]].ins[0].args[j], p = -1;
                    for (int v = 0; v < nv0 && p < 0; v++)
                        if (twin[v] == p2) p = v;
                    if (p < 0) continue;
                    Ins mv = mk_ins(OP_MOV);
                    mv.dst = p, mv.a = p2;
                    mv.sign = true; // a live-range split: the allocator must not merge the two
                    mv.file = last->file, mv.line = last->line;
                    PUSH(nbk.ins, nbk.n, mv);
                }
                Ins j = mk_ins(OP_JMP);
                j.t1 = t, j.file = last->file, j.line = last->line;
                PUSH(nbk.ins, nbk.n, j);
                PUSH(F->blocks, F->nblocks, nbk);
                int id = F->nblocks - 1;
                last = &F->blocks[aid].ins[F->blocks[aid].n - 1];
                slot = w == 0 && last->t1 >= 0 ? &last->t1
                       : w < (last->t1 >= 0) + (last->t2 >= 0) ? &last->t2
                       : &last->args[w - (last->t1 >= 0) - (last->t2 >= 0)];
                *slot = id;
                // placement: directly in front of the target unless the block laid out before the target
                // runs into it; then behind the source
                int tp = layout_pos[t];
                bool falls = false;
                if (tp > 0 && order0[tp - 1] != aid) {
                    int *ts, n = block_succs(&F->blocks[order0[tp - 1]], &ts);
                    for (int q = 0; q < n; q++)
                        if (ts[q] == t) falls = true;
                }
                Place pl = {falls ? k : tp, id, !falls};
                PUSH(places, nplaces, pl);
            }
        }
        int *order = NULL, n = 0;
        for (int k = 0; k < norder0; k++) {
            for (int q = 0; q < nplaces; q++)
                if (places[q].before && places[q].at == k) PUSH(order, n, places[q].blk);
            PUSH(order, n, order0[k]);
            for (int q = 0; q < nplaces; q++)
                if (!places[q].before && places[q].at == k) PUSH(order, n, places[q].blk);
        }
        F->order = order, F->norder = n;
        free(order0);
    }
    free(fast), free(nu), free(nd), free(twin), free(used_slow);
}

// Cleanups that feed each other, repeated until nothing changes.
static void simplify_loop(bool memory) {
    for (int round = 0; round < 8; round++) {
        merge_blocks();
        build_preds();
        build_doms();
        bool changed = simplify();
        changed |= dce_simple();
        if (!opt_off("thread")) changed |= thread_known_branches();
        cleanup_cfg();
        build_preds();
        build_doms();
        if (!opt_off("gcse")) changed |= global_cse();
        if (memory && round < 2 && !opt_off("fwd")) changed |= forward_memory();
        if (!changed) break;
    }
}

#define FM_BUDGET 20000000

void optimize(void) {
    fm_budget = FM_BUDGET;
    cleanup_cfg();
    mark_cold();
    dump_ir("input");
    simplify_loop(true);
    if (!opt_off("dse") && dead_stores()) simplify_loop(true);
    dump_ir("simplified");
    if (!opt_off("rotate") && rotate_loops()) simplify_loop(true);
    if (!opt_off("licm") && licm()) simplify_loop(true);
    dump_ir("after licm");
    if (!opt_off("sr0") && strength_reduce(0)) simplify_loop(false);
    if (!opt_off("sr1") && strength_reduce(1)) simplify_loop(false);
    build_preds();
    build_doms();
    if ((T->forms & TF_SELECT) && !opt_off("ifconv") && if_convert()) {
        cleanup_cfg();
        simplify_loop(false);
        build_preds();
        build_doms();
        if (selects_to_setcc()) dce_simple();
        if (!opt_off("licm") && licm()) simplify_loop(false); // constants the selects need go in front of the loops
    }
    if (!opt_off("lcse")) local_cse();
    // SIMD loops (vectorize.c), on the clean IR before any target form
    if (!g_no_vectorize && T->vec_ok && !opt_off("vec")) {
        dump_ir("before vectorizing");
        if (vectorize()) dump_ir("vectorized");
    }
    // from here on: forms that only the code generator understands, those the target asks for
    if ((T->forms & TF_RMW) && !opt_off("rmw")) form_rmw();
    if ((T->forms & TF_TEST_CC) && !opt_off("tests")) form_tests();
    if ((T->forms & TF_LOAD_OPERAND) && !opt_off("fold")) fold_loads();
    if ((T->forms & TF_SWITCH) && !opt_off("switch") && form_switches()) cleanup_cfg();
    if (!opt_off("sink")) sink_constants();
    mark_cold();
    if (opt_off("cold"))
        for (int k = 0; k < F->norder; k++) F->blocks[F->order[k]].cold = false;
    if (!opt_off("split")) split_params();
    build_loops(false); // loop depths for the register allocator
    dump_ir("optimized");
}

// ---------------------------------------------------------------- inlining
//
// A call to a small, non-recursive function is replaced by a copy of that
// function's body: its blocks, registers and stack slots are duplicated into
// the caller, arguments become plain moves, and every `return` becomes a jump
// to the code after the call. Functions are processed callees-first, so a
// body that gets copied has already had its own calls expanded.

#define INLINE_MAX_INS 14      // callees up to this many IR instructions (after cleanup) are always inlined
#define INLINE_MAX_LOOP 48     // ... up to this many when the call sits inside a loop and the callee calls nothing
#define INLINE_MAX_SINGLE 300  // a function with exactly one call site may be this big
#define INLINE_MAX_CALLER 6000

bool g_no_inline;
static int *call_sites; // per function: number of direct calls to it in the whole program

static int func_size(Func *f) {
    int n = 0;
    for (int k = 0; k < f->norder; k++) {
        Block *b = &f->blocks[f->order[k]];
        n += b->n;
        for (int i = 0; i < b->n; i++) // an asm block counts as many instructions as it has lines
            if (b->ins[i].op == OP_ASM && g_mod.asms[b->ins[i].imm].nlines > 1) n += g_mod.asms[b->ins[i].imm].nlines - 1;
    }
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
        r.cls = g->vregs[v].cls, r.vec = g->vregs[v].vec;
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
    // arguments become the callee's parameters (a call through a closure value passes one more,
    // the closure's address, which a plain function ignores)
    Ins *entry = &g->blocks[g->order[0]].ins[0];
    for (int k = 0; k < call.nargs && k < entry->nargs; k++) {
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

static int inline_small = INLINE_MAX_INS, inline_loop = INLINE_MAX_LOOP, inline_single = INLINE_MAX_SINGLE, inline_rounds = 2;

static void inline_into(int fid) {
    Module *M = &g_mod;
    Func *f = M->funcs[fid];
    f->inline_state = 1;
    for (int i = 0; i < f->nrefs; i++)
        if (M->funcs[f->refs[i]]->inline_state == 0) inline_into(f->refs[i]);

    bool recursive = false;
    for (int round = 0; round < inline_rounds; round++) {
        int original = f->nblocks; // copied bodies are not scanned again
        bool inlined = false;
        for (int start = 0; start < original; start++) {
            int bi = start;
            if (round > 0 && !f->blocks[bi].reachable) continue; // (dropped by the cleanup of round 0)
            for (int ii = 0; ii < f->blocks[bi].n; ii++) {
                Ins *in = &f->blocks[bi].ins[ii];
                if (in->op != OP_CALL) continue;
                if (in->fn == fid) {
                    recursive = true;
                    continue;
                }
                Func *g = M->funcs[in->fn];
                if (g_no_inline || g->inline_state != 2 || !g->inline_ok || g->noreturn || func_size(f) > INLINE_MAX_CALLER) continue;
                int limit = call_sites[in->fn] == 1 ? inline_single
                            : round == 0 && f->blocks[bi].depth > 0 && g->inline_leaf ? inline_loop
                            : inline_small;
                if (g->inline_size > limit) continue;
                bi = inline_call(f, bi, ii, g);
                ii = -1; // carry on in the continuation block
                inlined = true;
            }
        }
        if (g_no_inline || opt_off("early") || (round > 0 && !inlined)) break;
        // clean up now: callers copy the tidy version, and its size is what counts. Calls through
        // constant function pointers may have become direct calls: one more round picks those up.
        int indirect = 0, indirect_after = 0;
        for (int k = 0; k < f->norder; k++)
            for (int j = 0; j < f->blocks[f->order[k]].n; j++) indirect += f->blocks[f->order[k]].ins[j].op == OP_CALLI;
        F = f;
        fm_budget = FM_BUDGET;
        cleanup_cfg();
        simplify_loop(true);
        for (int k = 0; k < f->norder; k++)
            for (int j = 0; j < f->blocks[f->order[k]].n; j++) indirect_after += f->blocks[f->order[k]].ins[j].op == OP_CALLI;
        if (indirect_after == indirect) break;
    }
    f->inline_size = func_size(f);
    f->inline_ok = !recursive;
    f->inline_leaf = true;
    for (int k = 0; k < f->norder; k++)
        for (int j = 0; j < f->blocks[f->order[k]].n; j++) {
            int op = f->blocks[f->order[k]].ins[j].op;
            if (op == OP_CALL || op == OP_CALLI || op == OP_SYSCALL) f->inline_leaf = false;
        }
    if (getenv("MAGNESIUM_INLINE_LOG"))
        fprintf(stderr, "inline: %-24s size %4d, %d call site(s)%s\n", f->name, f->inline_size, call_sites[fid], recursive ? ", recursive" : "");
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

// Which functions never return? (A call to one of them ends the block it is in.) A fixed point
// over the reachable functions.
void find_noreturn(void) {
    Module *M = &g_mod;
    for (bool changed = true; changed;) {
        changed = false;
        for (int i = 0; i < M->nfuncs; i++) {
            Func *f = M->funcs[i];
            if (f->reachable && !f->noreturn && f->norder && !func_can_return(f)) f->noreturn = changed = true;
        }
    }
}

// Inline into every reachable function, callees first; afterwards each function's `refs` lists
// what it still calls, and nothing is marked reachable (the caller works that out again).
void inline_all(void) {
    Module *M = &g_mod;
    if (getenv("MAGNESIUM_INLINE")) // debugging aid: "small,loop,single,rounds"
        sscanf(getenv("MAGNESIUM_INLINE"), "%d,%d,%d,%d", &inline_small, &inline_loop, &inline_single, &inline_rounds);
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
}
