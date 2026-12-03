// Magnesium compiler - liveness and register allocation, for every target.
//
// liveness() and dead_code() work on vregs; allocate() colours the interference graph
// with the target's registers (T->allocatable, ...), taking its constraints from
// T->clobbers, T->ra_def and T->ra_hints; remove_noop_moves() drops the copies that
// ended up between two vregs in the same place.
#include "backend.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------- liveness

static int nwords;
#define BS_SET(s, i) ((s)[(i) >> 6] |= 1ull << ((i) & 63))
#define BS_CLR(s, i) ((s)[(i) >> 6] &= ~(1ull << ((i) & 63)))
#define BS_HAS(s, i) (((s)[(i) >> 6] >> ((i) & 63)) & 1)

// Which vregs are needed at the start and end of each block. A value that is
// only read by a computation whose own result is not needed does not count
// (so a counter that merely keeps incrementing itself is dead).
void liveness(void) {
    nwords = (F->nvregs + 63) / 64 + 1;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        free(b->live_in);
        b->live_in = xalloc(sizeof(uint64_t) * (size_t)nwords * 4);
        b->live_out = b->live_in + nwords;
        b->gen = b->live_out + nwords;
        b->kill = b->gen + nwords;
    }
    uint64_t *live = xalloc(sizeof(uint64_t) * (size_t)nwords);
    for (bool changed = true; changed;) {
        changed = false;
        for (int k = F->norder - 1; k >= 0; k--) {
            Block *b = &F->blocks[F->order[k]];
            int *ts, n = block_succs(b, &ts);
            for (int w = 0; w < nwords; w++) {
                uint64_t out = 0;
                for (int i = 0; i < n; i++) out |= F->blocks[ts[i]].live_in[w];
                b->live_out[w] = out;
                live[w] = out;
            }
            for (int i = b->n - 1; i >= 0; i--) {
                Ins *in = &b->ins[i];
                if (is_pure(in->op) && in->dst >= 0 && !BS_HAS(live, in->dst)) continue; // contributes nothing
                if (in->dst >= 0) BS_CLR(live, in->dst);
                if (in->op == OP_ENTRY)
                    for (int j = 0; j < in->nargs; j++) BS_CLR(live, in->args[j]);
                int *u, nu = ins_uses(in, &u);
                for (int j = 0; j < nu; j++) BS_SET(live, u[j]);
            }
            for (int w = 0; w < nwords; w++)
                if (live[w] != b->live_in[w]) b->live_in[w] = live[w], changed = true;
        }
    }
    free(live);
}

// Remove computations whose result is never used. Returns true if anything changed.
bool dead_code(void) {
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
//
// Graph colouring. Two vregs interfere when one is assigned while the other
// is live; interfering vregs need different registers. Instructions that
// destroy fixed registers (calls; on x86-64 also division, shifts by cl, ...) forbid those
// registers to everything that lives across them (T->clobbers). Copies and two-address
// operations ask for their operands to share a register: such pairs are
// merged when that provably keeps the graph colourable (Briggs), and
// otherwise still steer the choice of colour. What cannot be coloured lives
// in a stack slot, or - when it is a constant or a fixed address - is simply
// computed again in front of each use.
// The target describes its registers (T->allocatable, callee_saved, gp_order), what each
// instruction destroys (T->clobbers) and which registers values would like to be in
// (T->ra_def, T->ra_hints, the argument registers from T->classify_args).

int stack_arg_bytes; // outgoing stack arguments (max over all calls)

// Assign each argument its register (>= 0) or stack index (-1 - index).
void classify_args(int *args, int nargs, int *where) {
    int bytes = T->classify_args(args, nargs, where);
    if (bytes > stack_arg_bytes) stack_arg_bytes = bytes;
}

typedef struct {
    int a, b; // nodes
    double w;
    int seq;
} Affinity;

static int cmp_affinity(const void *x, const void *y) {
    const Affinity *a = x, *b = y;
    if (a->w != b->w) return a->w > b->w ? -1 : 1;
    return a->seq - b->seq;
}

static int *uf_parent;
static int uf_find(int x) {
    while (uf_parent[x] != x) x = uf_parent[x] = uf_parent[uf_parent[x]];
    return x;
}

// The state of the allocation that the target's constraint callbacks (ra_hint, ...) add to.
static int *node;      // vreg -> its node in the interference graph, or -1
static int aw;         // words per row of the graph
static uint64_t *adj;  // the graph: one bit row per node
static uint64_t *forbid; // per node: registers it must not get (packed mask)
static double *pref;   // per node and register: how much the node would like that register
static Affinity *aff;  // pairs that would like to share a register
static int naff;
#define NREG TARGET_MAX_REGS
#define ROW(i) (adj + (size_t)(i) * (size_t)aw)
#define SETB(s, i) ((s)[(i) >> 6] |= 1ull << ((i) & 63))
#define CLRB(s, i) ((s)[(i) >> 6] &= ~(1ull << ((i) & 63)))
#define HASB(s, i) (((s)[(i) >> 6] >> ((i) & 63)) & 1)

void ra_affinity(int x, int y, double wt) {
    if (x >= 0 && y >= 0 && x != y && F->vregs[x].cls == F->vregs[y].cls) {
        Affinity af = {node[x], node[y], wt, naff};
        PUSH(aff, naff, af);
    }
}

void ra_hint(int v, int reg, double wt) {
    if (v >= 0 && node[v] >= 0) pref[node[v] * NREG + reg] += wt;
}

void ra_interfere(int x, int y) { SETB(ROW(node[x]), node[y]); }

void ra_forbid(int v, uint64_t packed) { forbid[node[v]] |= packed; }

// Returns true when it rewrote the code instead (rematerialization): liveness
// must then be recomputed and the allocation repeated.
bool allocate(bool allow_remat) {
    int nv = F->nvregs;
    stack_arg_bytes = 0;
    has_calls = false;

    // ---- nodes: the vregs that occur in the code
    node = xalloc(sizeof(int) * (size_t)(nv + 1));
    int *vreg_of = xalloc(sizeof(int) * (size_t)(nv + 1)), nn = 0;
    int *ndef = xalloc(sizeof(int) * (size_t)(nv + 1));
    Ins **defp = xalloc(sizeof(Ins *) * (size_t)(nv + 1));
    for (int v = 0; v < nv; v++) {
        VReg *r = &F->vregs[v];
        node[v] = -1;
        r->start = INT_MAX, r->end = -1, r->reg = -1, r->forbid = 0, r->weight = 0, r->spill_slot = -1;
    }
#define NODE(v) (node[v] >= 0 ? node[v] : (vreg_of[nn] = (v), node[v] = nn++))
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            int *u, nu = ins_uses(in, &u);
            for (int j = 0; j < nu; j++) (void)NODE(u[j]);
            if (in->dst >= 0) (void)NODE(in->dst), ndef[in->dst]++, defp[in->dst] = in;
            if (in->op == OP_ENTRY)
                for (int j = 0; j < in->nargs; j++) ndef[in->args[j]]++;
        }
    }
#undef NODE
    for (int i = 0; i < nn; i++) F->vregs[vreg_of[i]].end = 0; // "occurs"; see live()
    aw = (nn + 63) / 64 + 1;
    adj = xalloc(sizeof(uint64_t) * (size_t)aw * (size_t)(nn + 1));
    uint64_t *live = xalloc(sizeof(uint64_t) * (size_t)aw);
    forbid = xalloc(sizeof(uint64_t) * (size_t)(nn + 1));
    double *weight = xalloc(sizeof(double) * (size_t)(nn + 1));
    pref = xalloc(sizeof(double) * NREG * (size_t)(nn + 1));
    aff = NULL;
    naff = 0;

    // ---- interference, forbidden registers, spill weights, preferences
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        memset(live, 0, sizeof(uint64_t) * (size_t)aw);
        for (int w = 0; w < nwords; w++)
            for (uint64_t bits = b->live_out[w]; bits; bits &= bits - 1) {
                int v = w * 64 + CTZ(bits);
                if (v < nv && node[v] >= 0) SETB(live, node[v]);
            }
        double wt = 1;
        for (int i = 0; i < b->depth && i < 8; i++) wt *= 8;
        if (b->cold) wt = 1.0 / 64;
        for (int i = b->n - 1; i >= 0; i--) {
            Ins *in = &b->ins[i];
            int d = in->dst >= 0 ? node[in->dst] : -1;
            if (in->op == OP_ENTRY) {
                for (int j = 0; j < in->nargs; j++)
                    if (node[in->args[j]] >= 0) CLRB(live, node[in->args[j]]);
                for (int j = 0; j < in->nargs; j++) {
                    int x = node[in->args[j]];
                    if (x < 0) continue;
                    for (int w = 0; w < aw; w++) ROW(x)[w] |= live[w];
                    for (int q = 0; q < in->nargs; q++)
                        if (q != j && node[in->args[q]] >= 0) SETB(ROW(x), node[in->args[q]]);
                    weight[x] += 1;
                }
            }
            if (d >= 0) CLRB(live, d);
            uint64_t clob = in->op == OP_ASM ? g_mod.asms[in->imm].fixed_mask : T->clobbers(in);
            if (clob)
                for (int w = 0; w < aw; w++)
                    for (uint64_t bits = live[w]; bits; bits &= bits - 1) forbid[w * 64 + CTZ(bits)] |= clob;
            if (d >= 0) {
                int skip = in->op == OP_MOV ? node[in->a] : -1; // a copy does not conflict with its source
                bool had = skip >= 0 && HASB(live, skip);
                if (had) CLRB(live, skip);
                for (int w = 0; w < aw; w++) ROW(d)[w] |= live[w];
                if (had) SETB(live, skip);
                weight[d] += wt;
                T->ra_def(in);
            }
            int *u, nu = ins_uses(in, &u);
            for (int j = 0; j < nu; j++) SETB(live, node[u[j]]), weight[node[u[j]]] += wt;

            int *where;
            bool fdst = in->dst >= 0 && F->vregs[in->dst].cls == CLS_FP;
            switch (in->op) {
            case OP_ENTRY: case OP_CALL: case OP_CALLI:
                where = xalloc(sizeof(int) * (size_t)(in->nargs + 1));
                {
                    int saved = stack_arg_bytes; // incoming arguments need no outgoing space
                    classify_args(in->args, in->nargs, where);
                    if (in->op == OP_ENTRY) stack_arg_bytes = saved;
                }
                for (int j = 0; j < in->nargs; j++)
                    if (where[j] >= 0) ra_hint(in->args[j], where[j], wt);
                free(where);
                if (in->op != OP_ENTRY) {
                    has_calls = true;
                    ra_hint(in->dst, T->ret_reg[fdst ? CLS_FP : CLS_GP], wt);
                }
                break;
            case OP_RET:
                if (in->a >= 0) ra_hint(in->a, T->ret_reg[F->vregs[in->a].cls], wt);
                break;
            case OP_MOV:
                if (!in->sign) ra_affinity(in->dst, in->a, 4 * wt); // (sign marks a deliberate split)
                break;
            case OP_SELECT: ra_affinity(in->dst, in->args[1], wt); ra_affinity(in->dst, in->args[0], wt / 2); break;
            case OP_ASMOUT: break; // (OP_ASM, just before it, takes care of its outputs)
            case OP_ASM: {
                // Inline assembly (asm_prepare in back.c has given every `reg`/`freg` operand a vreg of
                // its own): fixed operands would like their register; the others must stay out of the
                // block's fixed registers, are expensive to spill, and get registers distinct from
                // every other operand.
                const AsmBlock *ab = &g_mod.asms[in->imm];
                for (int j = 0; j < ab->nops; j++) {
                    const AsmOp *op = &ab->ops[j];
                    int vi = op->in_idx >= 0 ? in->args[op->in_idx] : -1;
                    int vo = op->out_idx >= 0 ? b->ins[i + 1 + op->out_idx].dst : -1;
                    if (op->dir == AD_CONST) continue;
                    if (op->fixed != AK_CLASS) {
                        ra_hint(vi, op->fixed, wt);
                        ra_hint(vo, op->fixed, wt);
                        continue;
                    }
                    for (int side = 0; side < 2; side++) {
                        int v = side ? vo : vi;
                        if (v < 0) continue;
                        ra_forbid(v, ab->fixed_mask);
                        weight[node[v]] += 1e6;
                        for (int q = 0; q < ab->nout; q++) { // vs. every output
                            int o = b->ins[i + 1 + q].dst;
                            if (o >= 0 && o != v) ra_interfere(v, o), ra_interfere(o, v);
                        }
                        if (side == 1)
                            for (int q = 0; q < ab->nops; q++) { // a register output vs. register inputs
                                const AsmOp *iq = &ab->ops[q];
                                int t = iq->in_idx >= 0 && iq->fixed == AK_CLASS ? in->args[iq->in_idx] : -1;
                                if (t >= 0 && t != v) ra_interfere(v, t), ra_interfere(t, v);
                            }
                    }
                }
                break;
            }
            default: T->ra_hints(in, wt); break;
            }
        }
    }
    // only vregs of the same class compete; make the relation symmetric
    uint64_t *cmask = xalloc(sizeof(uint64_t) * (size_t)aw * 2);
    for (int i = 0; i < nn; i++) SETB(cmask + (F->vregs[vreg_of[i]].cls == CLS_FP ? aw : 0), i);
    for (int i = 0; i < nn; i++) {
        uint64_t *m = cmask + (F->vregs[vreg_of[i]].cls == CLS_FP ? aw : 0);
        for (int w = 0; w < aw; w++) ROW(i)[w] &= m[w];
        CLRB(ROW(i), i);
    }
    for (int i = 0; i < nn; i++)
        for (int w = 0; w < aw; w++)
            for (uint64_t bits = ROW(i)[w]; bits; bits &= bits - 1) SETB(ROW(w * 64 + CTZ(bits)), i);
    int *deg = xalloc(sizeof(int) * (size_t)(nn + 1));
    uint32_t *avail = xalloc(sizeof(uint32_t) * (size_t)(nn + 1));
    for (int i = 0; i < nn; i++) {
        bool gp = F->vregs[vreg_of[i]].cls == CLS_GP;
        avail[i] = gp ? T->allocatable[CLS_GP] & ~(uint32_t)forbid[i] : T->allocatable[CLS_FP] & ~(uint32_t)(forbid[i] >> RMASK_FP_SHIFT);
        for (int w = 0; w < aw; w++) deg[i] += POPCNT(ROW(i)[w]);
    }

    // ---- coalescing
    uf_parent = xalloc(sizeof(int) * (size_t)(nn + 1));
    int *members = xalloc(sizeof(int) * (size_t)(nn + 1));
    for (int i = 0; i < nn; i++) uf_parent[i] = i, members[i] = 1;
    qsort(aff, (size_t)naff, sizeof(Affinity), cmp_affinity);
    for (int pass = 0; pass < 2; pass++) {
        bool merged_any = false;
        for (int q = 0; q < naff; q++) {
            int a = uf_find(aff[q].a), b = uf_find(aff[q].b);
            if (a == b || HASB(ROW(a), b)) continue;
            uint32_t both = avail[a] & avail[b];
            int kk = POPCNT(both);
            if (!kk) continue;
            // a value that wants a particular register (an argument, a result) is not tied to
            // one that can never be there
            bool blocked = false;
            for (int side = 0; side < 2 && !blocked; side++) {
                int x = side ? b : a;
                uint32_t wanted = 0;
                for (int r = 0; r < NREG; r++)
                    if (pref[x * NREG + r] > 0 && (avail[x] & RBIT(r))) wanted |= RBIT(r);
                if (wanted && !(wanted & both)) blocked = true;
            }
            if (blocked) continue;
            // never trade a register choice away: a value that could sit in a caller-saved
            // register must not be tied to one that has to survive calls unless it is safe below
            int significant = 0;
            for (int w = 0; w < aw && significant < kk; w++)
                for (uint64_t bits = ROW(a)[w] | ROW(b)[w]; bits && significant < kk; bits &= bits - 1) {
                    int n = w * 64 + CTZ(bits);
                    int dn = deg[n] - (HASB(ROW(a), n) && HASB(ROW(b), n) ? 1 : 0);
                    if (dn >= POPCNT(avail[n])) significant++;
                }
            if (significant >= kk) continue;
            // merge b into a
            for (int w = 0; w < aw; w++)
                for (uint64_t bits = ROW(b)[w]; bits; bits &= bits - 1) {
                    int n = w * 64 + CTZ(bits);
                    CLRB(ROW(n), b);
                    if (HASB(ROW(n), a)) deg[n]--;
                    else SETB(ROW(n), a);
                }
            deg[a] = 0;
            for (int w = 0; w < aw; w++) ROW(a)[w] |= ROW(b)[w], ROW(b)[w] = 0, deg[a] += POPCNT(ROW(a)[w]);
            deg[b] = 0;
            avail[a] = both;
            weight[a] += weight[b];
            for (int r = 0; r < NREG; r++) pref[a * NREG + r] += pref[b * NREG + r];
            members[a] += members[b];
            uf_parent[b] = a;
            merged_any = true;
        }
        if (!merged_any) break;
    }

    // ---- simplify: take out nodes that are certain to get a colour; when none is left,
    //      optimistically take out the cheapest one to spill
    int *stack = xalloc(sizeof(int) * (size_t)(nn + 1)), sp = 0;
    int *queue = xalloc(sizeof(int) * (size_t)(nn + 1) * 2), qh = 0, qt = 0;
    char *state = xalloc((size_t)nn + 1); // 0 = in the graph, 1 = queued, 2 = removed, 3 = merged away
    int *cur = xalloc(sizeof(int) * (size_t)(nn + 1)), remaining = 0;
    for (int i = 0; i < nn; i++) {
        if (uf_parent[i] != i) {
            state[i] = 3;
            continue;
        }
        cur[i] = deg[i];
        remaining++;
        if (cur[i] < POPCNT(avail[i])) state[i] = 1, queue[qt++] = i;
    }
    while (remaining) {
        int x;
        if (qh < qt) {
            x = queue[qh++];
        } else {
            x = -1;
            double best = 0;
            for (int i = 0; i < nn; i++) {
                if (state[i] != 0) continue;
                Ins *dp = members[i] == 1 && ndef[vreg_of[i]] == 1 ? defp[vreg_of[i]] : NULL;
                double cost = weight[i] * (dp && rematerializable(dp) ? 0.3 : 1.0) / (cur[i] + 1);
                if (!POPCNT(avail[i])) cost = -1; // cannot have a register anyway
                if (x < 0 || cost < best) x = i, best = cost;
            }
        }
        state[x] = 2;
        stack[sp++] = x;
        remaining--;
        for (int w = 0; w < aw; w++)
            for (uint64_t bits = ROW(x)[w]; bits; bits &= bits - 1) {
                int n = w * 64 + CTZ(bits);
                if (state[n] >= 2) continue;
                cur[n]--;
                if (state[n] == 0 && cur[n] < POPCNT(avail[n])) state[n] = 1, queue[qt++] = n;
            }
    }

    // ---- select
    int *color = xalloc(sizeof(int) * (size_t)(nn + 1));
    for (int i = 0; i < nn; i++) color[i] = -1;
    // affinity partners per node, for biased colouring
    int *aoff = xalloc(sizeof(int) * (size_t)(nn + 2)), *alist = xalloc(sizeof(int) * (size_t)(naff * 2 + 1));
    for (int q = 0; q < naff; q++) {
        int a = uf_find(aff[q].a), b = uf_find(aff[q].b);
        if (a != b) aoff[a + 1]++, aoff[b + 1]++;
    }
    for (int i = 0; i < nn; i++) aoff[i + 1] += aoff[i];
    int *afill = xalloc(sizeof(int) * (size_t)(nn + 1));
    for (int q = 0; q < naff; q++) {
        int a = uf_find(aff[q].a), b = uf_find(aff[q].b);
        if (a != b) alist[aoff[a] + afill[a]++] = q, alist[aoff[b] + afill[b]++] = q;
    }
    uint32_t used_callee = 0;
    bool any_spill = false;
    uint32_t *wanted = xalloc(sizeof(uint32_t) * (size_t)(nn + 1)); // registers each node has asked for
    for (int i = 0; i < nn; i++)
        for (int r = 0; r < NREG; r++)
            if (pref[i * NREG + r] > 0 && (avail[i] & RBIT(r))) wanted[i] |= RBIT(r);
    while (sp) {
        int x = stack[--sp];
        bool gp = F->vregs[vreg_of[x]].cls == CLS_GP;
        uint32_t ok = avail[x], leave = 0; // leave: what neighbours still to be coloured would like to have
        for (int w = 0; w < aw && ok; w++)
            for (uint64_t bits = ROW(x)[w]; bits; bits &= bits - 1) {
                int n = w * 64 + CTZ(bits);
                if (color[n] >= 0) ok &= ~RBIT(color[n]);
                else leave |= wanted[n];
            }
        if (!ok) {
            any_spill = true;
            continue;
        }
        double score[NREG];
        for (int r = 0; r < NREG; r++) score[r] = pref[x * NREG + r];
        for (int p = aoff[x]; p < aoff[x + 1]; p++) {
            Affinity *af = &aff[alist[p]];
            int a = uf_find(af->a), o = a == x ? uf_find(af->b) : a;
            if (color[o] >= 0) score[color[o]] += af->w;
        }
        int best = -1;
        for (int r = 0; r < NREG; r++)
            if ((ok & RBIT(r)) && score[r] > 0 && (best < 0 || score[r] > score[best])) best = r;
        if (best < 0 && gp) {
            // caller-saved registers first (callee-saved ones cost a push and a pop, unless already in
            // use); among them, preferably one no neighbour is waiting for
            for (int pass = 0; pass < 2 && best < 0; pass++) {
                uint32_t pick = pass == 0 ? ok & ~leave : ok;
                for (int i = 0; i < T->ngp_order && best < 0; i++) {
                    uint32_t r = RBIT(T->gp_order[i]);
                    if ((pick & r) && (!(T->callee_saved[CLS_GP] & r) || (used_callee & r))) best = T->gp_order[i];
                }
            }
            for (int i = 0; i < T->ngp_order && best < 0; i++)
                if (ok & RBIT(T->gp_order[i])) best = T->gp_order[i];
        } else if (best < 0) {
            best = CTZ(ok & ~leave ? ok & ~leave : ok);
        }
        color[x] = best;
        if (gp) used_callee |= RBIT(best) & T->callee_saved[CLS_GP];
    }

    // ---- results
    bool redo = false;
    if (any_spill && allow_remat) {
        // constants and fixed addresses without a register: recompute them at each use
        char *remat = xalloc((size_t)nv + 1);
        int nremat = 0;
        for (int i = 0; i < nn; i++) {
            int v = vreg_of[i];
            if (uf_parent[i] != i || color[i] >= 0 || members[i] != 1 || ndef[v] != 1 || !defp[v] || !rematerializable(defp[v])) continue;
            remat[v] = 1, nremat++;
        }
        if (nremat) {
            Ins *defs = xalloc(sizeof(Ins) * (size_t)(nv + 1));
            for (int v = 0; v < nv; v++)
                if (remat[v]) defs[v] = *defp[v];
            for (int k = 0; k < F->norder; k++) {
                Block *b = &F->blocks[F->order[k]];
                for (int i = 0; i < b->n; i++) {
                    if (b->ins[i].dst >= 0 && remat[b->ins[i].dst]) { // the original definition goes away
                        ins_remove(b, i--);
                        continue;
                    }
                    int **us, nu = use_slots(&b->ins[i], &us), fresh_for = -1, fresh = -1, added = 0;
                    for (int j = 0; j < nu; j++) {
                        int v = *us[j];
                        if (!remat[v]) continue;
                        if (fresh_for != v) {
                            VReg r = {0};
                            r.cls = F->vregs[v].cls, r.vec = F->vregs[v].vec;
                            r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
                            PUSH(F->vregs, F->nvregs, r);
                            fresh = F->nvregs - 1, fresh_for = v;
                            Ins copy = defs[v];
                            copy.dst = fresh;
                            copy.file = b->ins[i].file, copy.line = b->ins[i].line;
                            ins_insert(b, i, copy);
                            added++;
                            i++;
                            nu = use_slots(&b->ins[i], &us); // the instruction moved
                        }
                        *us[j] = fresh;
                    }
                    (void)added;
                }
            }
            free(defs);
            redo = true;
        }
        free(remat);
    }
    if (!redo) {
        int *slot_of = xalloc(sizeof(int) * (size_t)(nn + 1));
        char *wide = xalloc((size_t)nn + 1); // a vector in the coalesced group: a 16-byte slot
        for (int i = 0; i < nn; i++) slot_of[i] = -1;
        for (int i = 0; i < nn; i++)
            if (F->vregs[vreg_of[i]].vec) wide[uf_find(i)] = 1;
        for (int i = 0; i < nn; i++) {
            int rep = uf_find(i);
            VReg *r = &F->vregs[vreg_of[i]];
            r->weight = weight[rep];
            if (color[rep] >= 0) {
                r->reg = color[rep];
                continue;
            }
            if (slot_of[rep] < 0) {
                Slot s = {wide[rep] ? 16 : 8, wide[rep] ? 16 : 8, 0};
                PUSH(F->slots, F->nslots, s);
                slot_of[rep] = F->nslots - 1;
            }
            r->spill_slot = slot_of[rep];
        }
        free(slot_of);
        free(wide);
    }
    free(node), free(vreg_of), free(ndef), free(defp), free(adj), free(live), free(forbid), free(weight), free(pref);
    free(aff), free(cmask), free(deg), free(avail), free(uf_parent), free(members), free(stack), free(queue);
    free(state), free(cur), free(color), free(aoff), free(alist), free(afill), free(wanted);
    uf_parent = NULL, node = NULL, adj = NULL, forbid = NULL, pref = NULL, aff = NULL;
    return redo;
}

// After allocation: copies between two vregs that ended up in the same place are
// dropped, and blocks left empty by that are bypassed.
void remove_noop_moves(void) {
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        b->keep = false;
        int n = 0;
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->op == OP_MOV) {
                VReg *d = &F->vregs[in->dst], *s = &F->vregs[in->a];
                if (d->reg >= 0 ? d->reg == s->reg : (s->reg < 0 && d->spill_slot == s->spill_slot)) continue;
            }
            b->ins[n++] = *in;
        }
        b->n = n;
    }
    cleanup_cfg();
    // a jump to a block that only returns becomes the return itself: one jump less, and
    // (see gen_func) the chance to turn a preceding call into a tail call
    bool any = false;
    for (int k = 0; k < F->norder && !opt_off("dupret"); k++) {
        Block *b = &F->blocks[F->order[k]];
        Ins *last = &b->ins[b->n - 1];
        if (last->op != OP_JMP) continue;
        Block *r = &F->blocks[last->t1];
        if (r->n != 1 || r->ins[0].op != OP_RET) continue;
        const char *file = last->file;
        int line = last->line;
        *last = r->ins[0];
        last->file = file, last->line = line;
        any = true;
    }
    if (any) cleanup_cfg();
}
