// Magnesium compiler - the AArch64 (ARM64) target: registers, calling convention,
// register-allocation constraints, instruction selection straight into machine code
// (through the encoder in a64.c), frames and unwind notes, the entry stub, relocations.
// The interface it implements is struct Target (target.h).
//
// Register conventions (AAPCS64-like, private to Magnesium: only Magnesium code is called):
//   integer args  x0-x7, then the stack; result in x0
//   float args    v0-v7, then the stack; result in v0
//   callee-saved  x19-x28, d8-d15 (x29 frame pointer, x30 link register: saved when calling)
//   scratch       x8 x16 x17, v30 v31 (never hold a vreg); x18 is never touched (Apple's
//                 platform register)
// Frames are addressed from sp, which stays 16-byte aligned:
//   sp -> [outgoing stack arguments][slots, smallest first][x29 x30][x19..x28][d8..d15] <- CFA
//
// IR forms it accepts: TF_SELECT (csel), TF_SELECT_FEQ, TF_TEST_CC (tst), TF_SWITCH; no memory
// operands on arithmetic (load/store architecture), no read-modify-write.
//
// Integer division: sdiv/udiv do not trap, so division by zero and MIN / -1 are checked and
// end the program with SIGFPE like the x86-64 instruction does (rt_sigfpe, after the entry stub).
#include "a64.h"
#include "target.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define S1 16 // scratch registers
#define S2 17
#define S3 8
#define V1 31 // scratch FP registers
#define V2 30
#define INLINE_COPY_MAX 256 // block copies and clears up to this size are unrolled

#define BIT(r) (1u << (r))
#define GP_ARGS 0xffu
#define GP_CALLEE_SAVED (BIT(19) | BIT(20) | BIT(21) | BIT(22) | BIT(23) | BIT(24) | BIT(25) | BIT(26) | BIT(27) | BIT(28))
#define FP_CALLEE_SAVED 0xff00u // v8-v15 (their low 64 bits, d8-d15)
// x0-x7, x9-x15, x19-x28 (x8 x16 x17 scratch, x18 platform, x29 frame pointer, x30 link register)
#define GP_ALLOCATABLE ((0xffffu & ~BIT(8)) | GP_CALLEE_SAVED)
#define FP_ALLOCATABLE 0x3fffffffu // v0-v29

// Relocation kinds (CodeReloc.kind)
enum { R_CALL26 = 1, R_ADRP, R_ADD12, R_LDST12 /* + log2(access size) */ };

static const int gp_order[] = {0, 1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15,
                               19, 20, 21, 22, 23, 24, 25, 26, 27, 28};

static int log2i(int v) {
    int n = 0;
    while ((1 << n) < v) n++;
    return n;
}

// ---------------------------------------------------------------- calling convention

static int a64_classify_args(const int *args, int nargs, int *where) {
    int gi = 0, fi = 0, si = 0;
    for (int i = 0; i < nargs; i++) {
        if (F->vregs[args[i]].cls == CLS_GP) where[i] = gi < 8 ? gi++ : -1 - si++;
        else where[i] = fi < 8 ? fi++ : -1 - si++;
    }
    return si * 8;
}

// ---------------------------------------------------------------- register-allocation constraints

#define GP_CALLER_SAVED (0x7fffffffu & ~GP_CALLEE_SAVED)
#define FP_CALLER_SAVED (0xffffffffu & ~FP_CALLEE_SAVED)

static uint64_t a64_clobbers(Ins *in) {
    switch (in->op) {
    case OP_CALL: case OP_CALLI: return GP_CALLER_SAVED | (uint64_t)FP_CALLER_SAVED << RMASK_FP_SHIFT;
    case OP_SYSCALL:
        // Linux preserves every register but x0; the arguments are loaded into x0..x5. The
        // macOS kernel is not documented to preserve anything: treat it like a call.
        if (g_target_os == OS_MACOS) return GP_CALLER_SAVED | (uint64_t)FP_CALLER_SAVED << RMASK_FP_SHIFT;
        return (1u << (in->nargs > 1 ? in->nargs - 1 : 1)) - 1;
    case OP_MEMCPY: case OP_MEMZERO: return in->imm > INLINE_COPY_MAX ? 0xfu : 0;
    case OP_REPMOVS: case OP_REPSTOS: return 0xfu; // x0-x3
    default: return 0;
    }
}

// The callee-saved v8-v15 are only saved as d8-d15 (their low halves): a vector must not live there.
static void a64_ra_def(Ins *in) {
    if (F->vregs[in->dst].vec) ra_forbid(in->dst, (uint64_t)FP_CALLEE_SAVED << RMASK_FP_SHIFT);
}

static void a64_ra_hints(Ins *in, double wt) {
    switch (in->op) {
    case OP_SYSCALL:
        for (int j = 1; j < in->nargs; j++) ra_hint(in->args[j], j - 1, wt);
        ra_hint(in->dst, 0, wt);
        break;
    case OP_REPMOVS: case OP_REPSTOS:
        for (int j = 0; j < 3; j++) ra_hint(in->args[j], j, wt);
        break;
    default: break;
    }
}

// ---------------------------------------------------------------- frames and unwind notes

static int nsave;       // registers in the save area: saved[0..nsave) (GP numbers, FP as 64 + n)
static int saved[24];
static bool save_lr;    // the first pair is x29, x30
static int save_size;   // bytes of the save area (multiple of 16)
static int locals;      // bytes below it (outgoing arguments and slots; multiple of 16)
static int cfi_state;   // 0 = as at entry, 1 = frame set up

static int dwarf_of(int r) { return r >= 64 ? 64 + (r - 64) : r; } // x0-x30 = 0-30, v0-v31 = 64-95

static int total_frame(void) { return save_size + locals; }

// sp += delta (any multiple of 16 up to +-16 MiB), with unwind notes left to the caller
static void sp_add(int64_t delta) {
    int op = delta < 0 ? A_SUB : A_ADD;
    int64_t v = delta < 0 ? -delta : delta;
    if (v >= (1 << 24)) fatal("stack frame of `%s` is too large", F ? F->name : "?");
    if (v >> 12) a_addsub_imm(op, 8, A_SP, A_SP, (uint32_t)(v >> 12), true);
    if (v & 0xfff || !v) a_addsub_imm(op, 8, A_SP, A_SP, (uint32_t)(v & 0xfff), false);
}

static void save_pair(bool load, int i, int off, int mode) {
    int r1 = saved[i], r2 = i + 1 < nsave ? saved[i + 1] : -1;
    bool fp = r1 >= 64;
    if (r2 >= 0 && (r2 >= 64) == fp) {
        a_ldp(load, 8, fp, fp ? r1 - 64 : r1, fp ? r2 - 64 : r2, A_SP, off, mode);
    } else if (mode == A_OFF) {
        a_ldst(load ? A_LD : A_ST, 8, fp, fp ? r1 - 64 : r1, A_SP, off);
    } else {
        a_ldst_idx(load ? A_LD : A_ST, 8, fp, fp ? r1 - 64 : r1, A_SP, off, mode == A_PRE);
    }
}

// Saved-register pairs: positions 0-1, 2-3, ... (a GP/FP boundary inside a pair is avoided by
// frame_layout, which pads the GP list to an even count).
static void cfi_saves(void) {
    for (int i = 0; i < nsave; i++)
        if (saved[i] >= 0) cfi_note(CFI_SAVE, dwarf_of(saved[i]), save_size - 8 * i);
}

static void a64_cfi_switch(int state) {
    if (state == cfi_state || !total_frame()) return;
    if (state) {
        cfi_saves();
        cfi_note(CFI_CFA_OFFSET, 31, total_frame());
    } else {
        cfi_note(CFI_CFA_OFFSET, 31, 0);
        for (int i = 0; i < nsave; i++)
            if (saved[i] >= 0) cfi_note(CFI_RESTORE, dwarf_of(saved[i]), 0);
    }
    cfi_state = state;
}

static void a64_prologue(void) {
    if (save_size) {
        save_pair(false, 0, -save_size, A_PRE);
        cfi_note(CFI_CFA_OFFSET, 31, save_size);
        for (int i = 2; i < nsave; i += 2) save_pair(false, i, 8 * i, A_OFF);
        cfi_saves();
        if (save_lr) a_mov_rr(8, A_FP, A_SP); // x29 -> the frame record {caller's x29, x30}
    }
    if (locals) {
        sp_add(-locals);
        cfi_note(CFI_CFA_OFFSET, 31, total_frame());
    }
    cfi_state = 1;
}

// Undo the prologue (the `ret` or tail jump follows).
static bool leave_frame(void) {
    if (!in_frame || !total_frame()) return false;
    cfi_note(CFI_REMEMBER, 0, 0);
    if (locals) {
        sp_add(locals);
        cfi_note(CFI_CFA_OFFSET, 31, save_size);
    }
    if (save_size) {
        for (int i = 2; i < nsave; i += 2) save_pair(true, i, 8 * i, A_OFF);
        save_pair(true, 0, save_size, A_POST);
        cfi_note(CFI_CFA_OFFSET, 31, 0);
        for (int i = 0; i < nsave; i++)
            if (saved[i] >= 0) cfi_note(CFI_RESTORE, dwarf_of(saved[i]), 0);
    }
    return true;
}

static void epilogue(void) {
    bool had_frame = leave_frame();
    a_ret();
    if (had_frame) cfi_note(CFI_RECALL, 0, 0); // what follows is inside the frame again
}

static int slot_cmp(const void *x, const void *y) {
    const Slot *a = &F->slots[*(const int *)x], *b = &F->slots[*(const int *)y];
    if (a->size != b->size) return a->size < b->size ? -1 : 1;
    return *(const int *)x - *(const int *)y;
}

static bool a64_frame_layout(const uint32_t used_regs[2]) {
    nsave = 0;
    save_lr = has_calls;
    if (save_lr) saved[nsave++] = A_FP, saved[nsave++] = A_LR;
    for (int r = 19; r <= 28; r++)
        if (used_regs[CLS_GP] & BIT(r)) saved[nsave++] = r;
    if (nsave & 1) saved[nsave++] = -1; // keep FP pairs aligned (a hole)
    for (int r = 8; r <= 15; r++)
        if (used_regs[CLS_FP] & BIT(r)) saved[nsave++] = 64 + r;
    if (nsave & 1) saved[nsave++] = -1;
    // a hole in a pair: shift the lone register into the pair's first position
    for (int i = 0; i < nsave; i += 2)
        if (saved[i] < 0 && saved[i + 1] >= 0) saved[i] = saved[i + 1], saved[i + 1] = -1;
    save_size = 8 * nsave;

    // slots from small to large, so that spill slots stay within reach of ldr/str immediates
    int *idx = xalloc(sizeof(int) * (size_t)(F->nslots + 1));
    for (int i = 0; i < F->nslots; i++) idx[i] = i;
    qsort(idx, (size_t)F->nslots, sizeof(int), slot_cmp);
    int64_t off = stack_arg_bytes;
    for (int k = 0; k < F->nslots; k++) {
        Slot *s = &F->slots[idx[k]];
        int64_t al = s->align > 16 ? 16 : s->align < 1 ? 1 : s->align;
        off = (off + al - 1) / al * al;
        s->off = off;
        off += s->size;
    }
    free(idx);
    off = (off + 15) / 16 * 16;
    if (off + save_size >= (1 << 24)) fatal("stack frame of `%s` is too large", F->name);
    locals = (int)off;
    cfi_state = 0;
    return total_frame() > 0;
}

// ---------------------------------------------------------------- operands

static bool live(int v) { return v >= 0 && F->vregs[v].end >= 0; }
static int reg_of(int v) { return F->vregs[v].reg; }
static bool is_fp(int v) { return F->vregs[v].cls == CLS_FP; }

static int spill_off(int v) {
    int64_t off = F->slots[F->vregs[v].spill_slot].off;
    if (off > 8 * 4095) fatal("internal error: aarch64: spill slot out of reach in `%s`", F->name);
    return (int)off;
}

// The register holding integer vreg v; a spilled value is loaded into `scratch`.
static int gp_use(int v, int scratch) {
    if (reg_of(v) >= 0) return reg_of(v);
    a_ldst(A_LD, 8, false, scratch, A_SP, spill_off(v));
    return scratch;
}

static bool is_vec(int v) { return F->vregs[v].vec; } // a 128-bit vector (q register, 16-byte slot)

static int fp_use(int v, int scratch) {
    if (reg_of(v) >= 0) return reg_of(v);
    a_ldst(A_LD, is_vec(v) ? 16 : 8, true, scratch, A_SP, spill_off(v));
    return scratch;
}

// Where to compute vreg v: its register, or `scratch` (then call def_done).
static int def_reg(int v, int scratch) { return reg_of(v) >= 0 ? reg_of(v) : scratch; }

static void def_done(int v, int reg) {
    if (reg_of(v) >= 0) return;
    a_ldst(A_ST, is_vec(v) ? 16 : 8, is_fp(v), reg, A_SP, spill_off(v));
}

// reg = v
static void gp_get(int reg, int v) {
    if (reg_of(v) >= 0) a_mov_rr(8, reg, reg_of(v));
    else a_ldst(A_LD, 8, false, reg, A_SP, spill_off(v));
}

static void fp_get(int reg, int v) {
    if (reg_of(v) >= 0) {
        if (reg != reg_of(v)) {
            if (is_vec(v)) a_vmov(reg, reg_of(v), true);
            else a_fmov_rr(8, reg, reg_of(v));
        }
    } else {
        a_ldst(A_LD, is_vec(v) ? 16 : 8, true, reg, A_SP, spill_off(v));
    }
}

// The result `w` of an integer instruction goes to dst.
static void put_gp(int dst, int w) {
    int D = reg_of(dst);
    if (D >= 0) a_mov_rr(8, D, w);
    else def_done(dst, w);
}

// ---------------------------------------------------------------- symbols and relocations

static void reloc(int kind, int sym, int fn, int64_t addend) {
    CodeReloc r = {code_pos(), sym, fn, addend, (uint8_t)kind};
    PUSH(g_crelocs, g_ncrelocs, r);
}

// A name as the listing writes it: quoted when an assembler would read it as something else
// (a register such as `sp` or `x1`, or `V2.add` with its vector-arrangement look).
static const char *lname(const char *name) {
    bool plain = !strchr(name, '.');
    if (plain) {
        static const char *regs[] = {"sp", "wsp", "xzr", "wzr", "lr", "fp", "ip0", "ip1"};
        for (int i = 0; i < 8; i++)
            if (!strcmp(name, regs[i])) plain = false;
        if (strchr("xwvbhsdqXWVBHSDQ", name[0]) && name[1]) { // x0 .. x30, v31, d7, ...
            const char *p = name + 1;
            while (*p >= '0' && *p <= '9') p++;
            if (!*p) plain = false;
        }
    }
    return plain ? name : sfmt("\"%s\"", name);
}

static const char *fn_text(int fn) { return lname(asm_fn_name(fn)); }

static const char *target_text(int sym, int fn, int64_t addend) {
    const char *name = lname(fn >= 0 ? asm_fn_name(fn) : asm_sym_name(sym));
    if (!addend) return name;
    return sfmt("%s%+lld", name, (long long)addend);
}

// d = address of a data symbol or function (+ addend), pc-relative: adrp + add
static void addr_of(int d, int sym, int fn, int64_t addend) {
    if (sym >= 0) g_mod.syms[sym].used = true;
    const char *t = target_text(sym, fn, addend);
    reloc(R_ADRP, sym, fn, addend);
    a_adrp_sym(d, t);
    reloc(R_ADD12, sym, fn, addend);
    a_add_lo12_sym(d, d, t);
}

// d = n + imm (any value; d may be n). Uses `tmp` only for values beyond +-16 MiB.
static void add_imm(int d, int n, int64_t imm, int tmp) {
    if (imm == 0) {
        a_mov_rr(8, d, n);
        return;
    }
    int op = imm < 0 ? A_SUB : A_ADD;
    uint64_t v = imm < 0 ? -(uint64_t)imm : (uint64_t)imm;
    if (v < (1u << 24)) {
        if (v >> 12) {
            a_addsub_imm(op, 8, d, n, (uint32_t)(v >> 12), true);
            n = d;
        }
        if (v & 0xfff) a_addsub_imm(op, 8, d, n, (uint32_t)(v & 0xfff), false);
        return;
    }
    if (tmp < 0 || tmp == n) fatal("internal error: aarch64: offset out of range");
    a_mov_imm(8, tmp, (uint64_t)imm);
    if (n == A_SP || d == A_SP) a_addsub_ext(A_ADD, 8, d, n, tmp, A_UXTX, 0);
    else a_addsub_rr(A_ADD, 8, d, n, tmp, A_LSL, 0);
}

// A machine addressing mode: [base, #off], [base, index{, lsl #log2 size}], or
// [base, #:lo12:sym+off] after an adrp of base (sym >= 0).
typedef struct {
    int base, index;
    bool shift;
    int64_t off;
    int sym;
} AM;

// Translate an IR memory operand for an access of `size` bytes, using the scratch
// registers s1 and s2 (both free to clobber; the result may refer to them).
static AM amem(Mem m, int size, int s1, int s2) {
    AM am = {-1, -1, false, m.disp, -1};
    if (m.sym >= 0) {
        Sym *s = &g_mod.syms[m.sym];
        s->used = true;
        if (m.index < 0 && s->align % size == 0 && m.disp % size == 0) {
            const char *t = target_text(m.sym, -1, m.disp);
            reloc(R_ADRP, m.sym, -1, m.disp);
            a_adrp_sym(s1, t);
            am.base = s1, am.sym = m.sym, am.off = m.disp;
            return am;
        }
        addr_of(s1, m.sym, -1, 0);
        am.base = s1;
    } else if (m.slot >= 0) {
        am.base = A_SP;
        am.off += F->slots[m.slot].off;
    } else {
        am.base = gp_use(m.base, s1);
    }
    if (m.index >= 0) {
        int idx = gp_use(m.index, am.base == s1 ? s2 : s1);
        int sh = log2i(m.scale);
        if (am.off == 0 && (sh == 0 || m.scale == size)) {
            am.index = idx, am.shift = sh != 0;
            return am;
        }
        a_addsub_rr(A_ADD, 8, s1, am.base, idx, A_LSL, sh); // (sp as base: extended form)
        am.base = s1;
    }
    if (!a_ldst_off_ok(size, am.off)) {
        int t = am.base == s1 ? s2 : s1;
        a_mov_imm(8, t, (uint64_t)am.off);
        am.index = t, am.shift = false, am.off = 0;
    }
    return am;
}

static void ldst(int kind, int size, bool fp, int t, AM am) {
    if (am.sym >= 0) {
        const char *text = target_text(am.sym, -1, am.off);
        reloc(R_LDST12 + log2i(size), am.sym, -1, am.off);
        a_ldst_lo12_sym(kind, size, fp, t, am.base, text);
    } else if (am.index >= 0) {
        a_ldst_reg(kind, size, fp, t, am.base, am.index, A_UXTX, am.shift);
    } else {
        a_ldst(kind, size, fp, t, am.base, am.off);
    }
}

// reg = address of m (reg is a scratch register; tmp another one).
static void addr_into(int reg, Mem m, int tmp) {
    if (m.sym >= 0) {
        addr_of(reg, m.sym, -1, m.disp);
        if (m.index >= 0) a_addsub_rr(A_ADD, 8, reg, reg, gp_use(m.index, tmp), A_LSL, log2i(m.scale));
        return;
    }
    int base = m.slot >= 0 ? A_SP : gp_use(m.base, reg);
    int64_t off = m.disp + (m.slot >= 0 ? F->slots[m.slot].off : 0);
    if (m.index >= 0) {
        a_addsub_rr(A_ADD, 8, reg, base, gp_use(m.index, tmp), A_LSL, log2i(m.scale));
        base = reg;
    }
    add_imm(reg, base, off, tmp);
}

// addr_into writes `reg` before it reads the index register when the address starts from a
// symbol or from a spilled base (reloaded into `reg`). The register allocator may give a LEA's
// result the register of an index that dies there, so then the address is computed in a
// scratch register instead (seen as `ldr x0, [sp, #8]; add x0, x0, x0` in -g code).
static bool lea_clobbers_index(Mem m, int reg) {
    if (m.index < 0 || reg_of(m.index) != reg) return false;
    return m.sym >= 0 || (m.slot < 0 && reg_of(m.base) < 0);
}

// ---------------------------------------------------------------- moves into fixed registers

// Perform dst[i] <- src[i] for all i at once (registers of one class).
static void parallel_move(int n, int *dst, int *src, bool fp) {
    int tmp = fp ? V1 : S1;
    bool *done = xalloc((size_t)n + 1);
    for (int i = 0; i < n; i++) done[i] = dst[i] == src[i];
    for (;;) {
        bool progress = false, pending = false;
        for (int i = 0; i < n; i++) {
            if (done[i]) continue;
            bool blocked = false;
            for (int j = 0; j < n; j++)
                if (!done[j] && j != i && src[j] == dst[i]) blocked = true;
            if (blocked) {
                pending = true;
                continue;
            }
            if (fp) a_fmov_rr(8, dst[i], src[i]);
            else a_mov_rr(8, dst[i], src[i]);
            done[i] = progress = true;
        }
        if (!pending) break;
        if (!progress) { // a cycle: park one source in the scratch register
            for (int i = 0; i < n; i++) {
                if (done[i]) continue;
                if (fp) a_fmov_rr(8, tmp, src[i]);
                else a_mov_rr(8, tmp, src[i]);
                int old = src[i];
                for (int j = 0; j < n; j++)
                    if (!done[j] && src[j] == old) src[j] = tmp;
                break;
            }
        }
    }
    free(done);
}

// Move vregs into fixed registers: register sources in parallel, then spilled ones.
static void load_fixed(int n, int *vregs, int *targets, bool fp) {
    int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
    for (int i = 0; i < n; i++)
        if (targets[i] >= 0 && is_fp(vregs[i]) == fp && reg_of(vregs[i]) >= 0) dst[m] = targets[i], src[m++] = reg_of(vregs[i]);
    parallel_move(m, dst, src, fp);
    for (int i = 0; i < n; i++) {
        if (targets[i] < 0 || is_fp(vregs[i]) != fp || reg_of(vregs[i]) >= 0) continue;
        a_ldst(A_LD, 8, fp, targets[i], A_SP, spill_off(vregs[i]));
    }
    free(dst);
    free(src);
}

// ---------------------------------------------------------------- comparisons

static int cc_of(int cc) {
    static const int map[] = {A_EQ, A_NE, A_LT, A_LE, A_GT, A_GE, A_LO, A_LS, A_HI, A_HS, A_EQ, A_NE};
    return map[cc];
}

// After fcmp, unordered sets C and V: these are false on NaN except NE.
static int fcc_of(int cc) {
    static const int map[] = {A_EQ, A_NE, A_MI, A_LS, A_GT, A_GE};
    return map[cc];
}

// Set the flags for `a cc (b | imm)`; returns the condition to test.
static int int_compare(Ins *in) {
    bool test = in->cc == CC_TZ || in->cc == CC_TNZ;
    int a = gp_use(in->a, S1);
    if (test) {
        if (in->b_imm && a_bitmask_imm((uint64_t)in->imm, 8, NULL)) {
            a_logic_ri(A_ANDS, 8, A_ZR, a, (uint64_t)in->imm);
        } else {
            int b;
            if (in->b_imm) a_mov_imm(8, b = S2, (uint64_t)in->imm);
            else b = gp_use(in->b, S2);
            a_logic_rr(A_ANDS, 8, A_ZR, a, b, A_LSL, 0);
        }
    } else if (in->b_imm) {
        int64_t v = in->imm;
        if (a_addsub_imm_ok(v)) a_addsub_ri(A_SUBS, 8, A_ZR, a, v);
        else if (v != INT64_MIN && a_addsub_imm_ok(-v)) a_addsub_ri(A_ADDS, 8, A_ZR, a, -v);
        else a_mov_imm(8, S2, (uint64_t)v), a_addsub_rr(A_SUBS, 8, A_ZR, a, S2, A_LSL, 0);
    } else {
        a_addsub_rr(A_SUBS, 8, A_ZR, a, gp_use(in->b, S2), A_LSL, 0);
    }
    return cc_of(in->cc);
}

// The 64-bit pattern of a float constant of the given size.
static uint64_t fbits(double v, int size) {
    uint64_t bits = 0;
    if (size == 4) {
        float f = (float)v;
        uint32_t b32;
        memcpy(&b32, &f, 4);
        bits = b32;
    } else {
        memcpy(&bits, &v, 8);
    }
    return bits;
}

// reg (an FP scratch) = the float constant v
static void fconst_into(int reg, double v, int size) {
    uint64_t bits = fbits(v, size);
    int imm8;
    if (bits == 0) {
        a_fmov_zero(size, reg);
    } else if (a_fmov_imm_ok(v, &imm8) && (size == 8 || (double)(float)v == v)) {
        a_fmov_imm(size, reg, imm8);
    } else if (a_mov_imm_len(size, bits) <= 2) {
        a_mov_imm(size, S3, bits);
        a_fmov_from_gp(size, reg, S3);
    } else {
        int sym = fconst_sym(v, size);
        AM am = amem((Mem){-1, -1, 1, 0, -1, sym}, size, S3, S3);
        ldst(A_LD, size, true, reg, am);
    }
}

static int float_compare(Ins *in) {
    int size = in->size, a = fp_use(in->a, V1);
    if (in->b_imm) {
        if (fbits(in->fimm, 8) == 0) {
            a_fcmp(size, a, -1, false);
        } else {
            fconst_into(V2, in->fimm, size);
            a_fcmp(size, a, V2, false);
        }
    } else {
        a_fcmp(size, a, fp_use(in->b, V2), false);
    }
    return fcc_of(in->cc);
}

static void branch_to(int cc, int t1, int t2, int next) {
    if (t1 == next) {
        a_bcond(cc ^ 1, block_label[t2]);
    } else {
        a_bcond(cc, block_label[t1]);
        if (t2 != next) a_b(block_label[t2]);
    }
}

// ---------------------------------------------------------------- the SIGFPE trap

static int fpe_off = -1; // code offset of rt_sigfpe

// bl to rt_sigfpe (a fixed code offset, so no relocation is needed)
static void call_fpe(void) {
    int here = code_pos();
    a_bl_sym("rt_sigfpe");
    uint32_t w = 0x94000000u | ((uint32_t)((fpe_off - here) >> 2) & 0x3ffffff);
    for (int i = 0; i < 4; i++) g_code[here + i] = (uint8_t)(w >> (8 * i));
}

// Integer division and remainder. Division by zero and MIN / -1 end the program with SIGFPE.
static void gen_div(Ins *in) {
    bool sg = in->op == OP_SDIV || in->op == OP_SREM, rem = in->op == OP_SREM || in->op == OP_UREM;
    int sz = in->size == 4 ? 4 : 8;
    int a = gp_use(in->a, S1), b = gp_use(in->b, S2);
    int ok = a_new_label();
    a_cbz(true, sz, b, ok);
    call_fpe();
    a_bind(ok);
    if (sg) {
        int ok2 = a_new_label();
        a_addsub_imm(A_ADDS, sz, A_ZR, b, 1, false); // b == -1 ?
        a_bcond(A_NE, ok2);
        a_addsub_rr(A_SUBS, sz, A_ZR, A_ZR, a, A_LSL, 0); // 0 - a overflows only for MIN
        a_bcond(A_VC, ok2);
        call_fpe();
        a_bind(ok2);
    }
    int W = def_reg(in->dst, S3);
    if (rem) {
        a_div(sg, sz, S3, a, b);
        a_madd(true, sz, W, S3, b, a); // a - (a / b) * b
    } else {
        a_div(sg, sz, W, a, b);
    }
    def_done(in->dst, W);
}

// ---------------------------------------------------------------- float -> integer

// W = A (float of `size`) truncated to i64, with the x86-64 result for NaN and out-of-range
// values (INT64_MIN), which is also what the constant folder computes (gen.c): fcvtzs
// saturates instead and gives 0 for NaN.
static void f2si(int W, int A, int size) {
    a_fcvt_int(A_FCVTZS, size, 8, W, A);
    a_addsub_imm(A_ADDS, 8, A_ZR, W, 1, false); // V: the result saturated at INT64_MAX
    a_fccmp(size, A, A, 1, A_VC);               // else V: A is NaN
    a_movw(A_MOVZ, 8, S2, 0x8000, 48);
    a_csel(A_CSEL, 8, W, S2, W, A_VS);
}

// u64 conversion, as x86-64 does it: values >= 2^63 are converted after subtracting 2^63
// (then the top bit is set again); below that (and NaN) the signed conversion.
static void f2ui(int W, int A, int size) {
    int big = a_new_label(), done = a_new_label();
    fconst_into(V2, 9223372036854775808.0, size);
    a_fcmp(size, A, V2, false);
    a_bcond(A_GE, big); // (false for NaN)
    f2si(W, A, size);
    a_b(done);
    a_bind(big);
    a_fop2(A_FSUB, size, V1, A, V2);
    f2si(W, V1, size);
    a_logic_ri(A_EOR, 8, W, W, 0x8000000000000000ull);
    a_bind(done);
}

// ---------------------------------------------------------------- integer arithmetic

static void gen_int_binop(Ins *in) {
    int W = def_reg(in->dst, S1);
    int a = gp_use(in->a, S1);
    if (in->b_imm) {
        int64_t v = in->imm;
        switch (in->op) {
        case OP_ADD: case OP_SUB:
            if (in->op == OP_SUB) v = -v;
            if (v > -(1 << 24) && v < (1 << 24)) add_imm(W, a, v, -1);
            else a_mov_imm(8, S2, (uint64_t)v), a_addsub_rr(A_ADD, 8, W, a, S2, A_LSL, 0);
            break;
        case OP_AND: case OP_OR: case OP_XOR: {
            int op = in->op == OP_AND ? A_AND : in->op == OP_OR ? A_ORR : A_EOR;
            if (a_bitmask_imm((uint64_t)v, 8, NULL)) a_logic_ri(op, 8, W, a, (uint64_t)v);
            else if (v == 0) {
                if (in->op == OP_AND) a_mov_imm(8, W, 0);
                else a_mov_rr(8, W, a);
            } else if (v == -1 && in->op != OP_OR) {
                if (in->op == OP_AND) a_mov_rr(8, W, a);
                else a_logic_rr(A_ORN, 8, W, A_ZR, a, A_LSL, 0);
            } else if (v == -1) {
                a_mov_imm(8, W, ~0ull);
            } else {
                a_mov_imm(8, S2, (uint64_t)v);
                a_logic_rr(op, 8, W, a, S2, A_LSL, 0);
            }
            break;
        }
        case OP_MUL:
            if (v > 0 && (v & (v - 1)) == 0) {
                a_lsl_ri(8, W, a, log2i((int)v));
            } else {
                a_mov_imm(8, S2, (uint64_t)v);
                a_mul(8, W, a, S2);
            }
            break;
        case OP_SHL: a_lsl_ri(8, W, a, (int)(v & 63)); break;
        case OP_SHR: a_lsr_ri(8, W, a, (int)(v & 63)); break;
        case OP_SAR: a_asr_ri(8, W, a, (int)(v & 63)); break;
        }
    } else {
        int b = gp_use(in->b, S2);
        switch (in->op) {
        case OP_ADD: a_addsub_rr(A_ADD, 8, W, a, b, A_LSL, 0); break;
        case OP_SUB: a_addsub_rr(A_SUB, 8, W, a, b, A_LSL, 0); break;
        case OP_AND: a_logic_rr(A_AND, 8, W, a, b, A_LSL, 0); break;
        case OP_OR: a_logic_rr(A_ORR, 8, W, a, b, A_LSL, 0); break;
        case OP_XOR: a_logic_rr(A_EOR, 8, W, a, b, A_LSL, 0); break;
        case OP_MUL: a_mul(8, W, a, b); break;
        case OP_SHL: a_shift_rr(A_LSL, 8, W, a, b); break;
        case OP_SHR: a_shift_rr(A_LSR, 8, W, a, b); break;
        case OP_SAR: a_shift_rr(A_ASR, 8, W, a, b); break;
        }
    }
    def_done(in->dst, W);
}

static void gen_float_binop(Ins *in) {
    static const int fop[] = {[OP_FADD] = A_FADD, [OP_FSUB] = A_FSUB, [OP_FMUL] = A_FMUL, [OP_FDIV] = A_FDIV};
    int size = in->size;
    int a = fp_use(in->a, V1), b;
    if (in->b_imm) fconst_into(b = V2, in->fimm, size);
    else b = fp_use(in->b, V2);
    int W = def_reg(in->dst, V1);
    a_fop2(fop[in->op], size, W, a, b);
    def_done(in->dst, W);
}

// ---------------------------------------------------------------- calls and the entry

// `tail`: the call's result is returned as it is, so the callee can return to our caller directly.
static bool gen_call(Ins *in, bool tail) {
    int n = in->nargs;
    int *where = xalloc(sizeof(int) * (size_t)(n + 1));
    classify_args(in->args, n, where);
    for (int i = 0; i < n; i++)
        if (where[i] < 0) tail = false; // stack arguments would live in our frame
    for (int i = 0; i < n; i++) { // stack arguments first: they only need scratch registers
        if (where[i] >= 0) continue;
        int off = 8 * (-1 - where[i]);
        if (is_fp(in->args[i])) a_ldst(A_ST, 8, true, fp_use(in->args[i], V1), A_SP, off);
        else a_ldst(A_ST, 8, false, gp_use(in->args[i], S1), A_SP, off);
    }
    if (in->op == OP_CALLI) gp_get(S2, in->a); // before the argument registers are overwritten
    load_fixed(n, in->args, where, false);
    load_fixed(n, in->args, where, true);
    if (tail) {
        bool had_frame = leave_frame();
        if (in->op == OP_CALLI) {
            a_br(S2);
        } else {
            reloc(R_CALL26, -1, in->fn, 0);
            a_b_sym(fn_text(in->fn));
        }
        if (had_frame) cfi_note(CFI_RECALL, 0, 0);
        free(where);
        return true;
    }
    if (in->op == OP_CALLI) {
        a_blr(S2);
    } else {
        reloc(R_CALL26, -1, in->fn, 0);
        a_bl_sym(fn_text(in->fn));
    }
    if (live(in->dst)) {
        if (is_fp(in->dst)) {
            if (reg_of(in->dst) > 0) a_fmov_rr(8, reg_of(in->dst), 0);
            else if (reg_of(in->dst) < 0) def_done(in->dst, 0);
        } else {
            put_gp(in->dst, 0);
        }
    }
    free(where);
    return false;
}

static void gen_entry(Ins *in) {
    int n = in->nargs;
    if (!n) return;
    int *where = xalloc(sizeof(int) * (size_t)(n + 1));
    int saved_bytes = stack_arg_bytes;
    classify_args(in->args, n, where);
    stack_arg_bytes = saved_bytes; // incoming, not outgoing
    // 1. register arguments whose home is a stack slot
    for (int i = 0; i < n; i++) {
        int v = in->args[i];
        if (where[i] < 0 || !live(v) || reg_of(v) >= 0) continue;
        a_ldst(A_ST, 8, is_fp(v), where[i], A_SP, spill_off(v));
    }
    // 2. register to register, in parallel
    for (int fp = 0; fp < 2; fp++) {
        int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
        for (int i = 0; i < n; i++) {
            int v = in->args[i];
            if (where[i] >= 0 && live(v) && reg_of(v) >= 0 && is_fp(v) == (bool)fp) dst[m] = reg_of(v), src[m++] = where[i];
        }
        parallel_move(m, dst, src, fp);
        free(dst);
        free(src);
    }
    // 3. arguments passed on the stack (at the caller's sp)
    for (int i = 0; i < n; i++) {
        int v = in->args[i];
        if (where[i] >= 0 || !live(v)) continue;
        int64_t off = (in_frame ? total_frame() : 0) + 8 * (-1 - where[i]);
        int r = def_reg(v, is_fp(v) ? V1 : S1);
        if (a_ldst_off_ok(8, off)) {
            a_ldst(A_LD, 8, is_fp(v), r, A_SP, off);
        } else {
            add_imm(S2, A_SP, off, S3);
            a_ldst(A_LD, 8, is_fp(v), r, S2, 0);
        }
        def_done(v, r);
    }
    free(where);
}

// ---------------------------------------------------------------- block copies

// Copy or clear n bytes at [d] (from [s]) with 16- and 8-byte accesses through V1.
static void copy_bytes(int d, int s, int64_t n) {
    int64_t off = 0;
#define CHUNK(sz, o)                                                \
    do {                                                            \
        if (s >= 0) a_ldst(A_LD, sz, true, V1, s, (o));             \
        a_ldst(A_ST, sz, true, V1, d, (o));                         \
    } while (0)
    if (s < 0) a_vmovi_zero(V1, true);
    if (n >= 16) {
        for (; off + 16 <= n; off += 16) CHUNK(16, off);
        if (off < n) CHUNK(16, n - 16); // overlapping tail
    } else if (n >= 8) {
        CHUNK(8, 0);
        if (n > 8) CHUNK(8, n - 8);
    } else {
        for (; off < n; off++) CHUNK(1, off);
    }
#undef CHUNK
}

// A loop over x0 = dst, x1 = src (or none), x2 = byte count, using x3 for the data:
// the forward, byte-at-a-time semantics of OP_REPMOVS / OP_REPSTOS.
static void byte_loop(bool copy) {
    int done = a_new_label(), top = a_new_label();
    a_cbz(false, 8, 2, done);
    a_bind(top);
    if (copy) a_ldst_idx(A_LD, 1, false, 3, 1, 1, false);
    a_ldst_idx(A_ST, 1, false, copy ? 3 : 1, 0, 1, false);
    a_addsub_imm(A_SUBS, 8, 2, 2, 1, false);
    a_bcond(A_NE, top);
    a_bind(done);
}

// A large copy or clear (registers x0-x3 are free: clobbers): 16-byte steps, then the tail.
static void block_loop(bool copy, int64_t n) {
    a_mov_imm(8, 2, (uint64_t)(n / 16));
    int top = a_new_label();
    a_bind(top);
    if (copy) a_ldst_idx(A_LD, 16, true, V1, 1, 16, false);
    a_ldst_idx(A_ST, 16, true, V1, 0, 16, false);
    a_addsub_imm(A_SUBS, 8, 2, 2, 1, false);
    a_bcond(A_NE, top);
    if (n % 16) {
        if (copy) a_ldst(A_LD, 16, true, V1, 1, n % 16 - 16);
        a_ldst(A_ST, 16, true, V1, 0, n % 16 - 16);
    }
}

static void gen_memcpy(Ins *in) {
    int64_t n = in->imm;
    if (n > INLINE_COPY_MAX) {
        addr_into(S1, in->m, S2);
        addr_into(S3, in->m2, S2);
        a_mov_rr(8, 0, S1);
        a_mov_rr(8, 1, S3);
        block_loop(true, n);
        return;
    }
    addr_into(S1, in->m, S2);
    addr_into(S3, in->m2, S2);
    copy_bytes(S1, S3, n);
}

static void gen_memzero(Ins *in) {
    int64_t n = in->imm;
    addr_into(S1, in->m, S2);
    if (n > INLINE_COPY_MAX) {
        a_mov_rr(8, 0, S1);
        a_vmovi_zero(V1, true);
        block_loop(false, n);
        return;
    }
    copy_bytes(S1, -1, n);
}

// ---------------------------------------------------------------- instruction selection

// ---------------------------------------------------------------- vectors (Advanced SIMD)

static int varr(int size) { return size == 1 ? A_16B : size == 2 ? A_8H : size == 4 ? A_4S : A_2D; }

static bool a64_vec_ok(const Ins *in) {
    int s = in->size;
    if (s != 1 && s != 2 && s != 4 && s != 8) return false;
    switch (in->op) {
    case OP_VMUL: return s <= 4; // no mul .2d
    case OP_VFADD: case OP_VFSUB: case OP_VFMUL: case OP_VFDIV: case OP_VFSQRT: return s == 4 || s == 8;
    case OP_VLOAD: case OP_VSTORE: case OP_VSPLAT: case OP_VADD: case OP_VSUB: case OP_VAND: case OP_VOR: case OP_VXOR:
    case OP_VSHL: case OP_VSHR: case OP_VSAR:
        return true;
    case OP_VMIN: case OP_VMAX: return s <= 4; // no smin .2d (and compare + select needs a third scratch)
    case OP_VREDUCE:
        return in->cc == OP_ADD || in->cc == OP_AND || in->cc == OP_OR || in->cc == OP_XOR ||
               ((in->cc == OP_VMIN || in->cc == OP_VMAX) && s <= 4);
    default: return false;
    }
}


static void gen_vec(Ins *in) {
    int D = in->dst >= 0 ? reg_of(in->dst) : -1, W = D >= 0 ? D : V1, size = in->size, arr = varr(size);
    switch (in->op) {
    case OP_VLOAD: {
        AM am = amem(in->m, 16, S1, S2);
        ldst(A_LD, 16, true, W, am);
        def_done(in->dst, W);
        return;
    }
    case OP_VSTORE: {
        int a = fp_use(in->a, V1);
        AM am = amem(in->m, 16, S1, S2);
        ldst(A_ST, 16, true, a, am);
        return;
    }
    case OP_VSPLAT:
        if (is_fp(in->a)) a_vdup_elem(arr, W, fp_use(in->a, V2), 0);
        else a_vdup_gp(arr, W, gp_use(in->a, S1));
        def_done(in->dst, W);
        return;
    case OP_VSHL: case OP_VSHR: case OP_VSAR: {
        int a = fp_use(in->a, V2);
        if (in->imm == 0) {
            if (W != a) a_vmov(W, a, true);
        } else {
            a_vshift_imm(in->op == OP_VSHL ? A_LSL : in->op == OP_VSHR ? A_LSR : A_ASR, arr, W, a, (int)in->imm);
        }
        def_done(in->dst, W);
        return;
    }
    case OP_VFSQRT:
        a_vop2(A_VFSQRT, arr, W, fp_use(in->a, V2));
        def_done(in->dst, W);
        return;
    case OP_VREDUCE: {
        int a = fp_use(in->a, V2), G = def_reg(in->dst, S1);
        bool sign = in->sign;
        if (in->cc == OP_ADD && size < 8) {
            a_vreduce(A_VADDV, arr, V1, a);
            a_vmov_to_gp(size, G, V1, 0, sign && size < 8);
        } else if (in->cc == OP_ADD) {
            a_vpair(false, 8, V1, a);
            a_vmov_to_gp(8, G, V1, 0, false);
        } else if (in->cc == OP_VMIN || in->cc == OP_VMAX) {
            bool max = in->cc == OP_VMAX;
            a_vreduce(max ? (sign ? A_VSMAXV : A_VUMAXV) : (sign ? A_VSMINV : A_VUMINV), arr, V1, a);
            a_vmov_to_gp(size, G, V1, 0, sign);
        } else { // & | ^: halves in the vector, then in a general register
            int op = in->cc == OP_AND ? A_VAND : in->cc == OP_OR ? A_VORR : A_VEOR;
            int lop = in->cc == OP_AND ? A_AND : in->cc == OP_OR ? A_ORR : A_EOR;
            a_vext(true, V1, a, a, 8);
            a_vop3(op, A_16B, V1, a, V1);
            a_vmov_to_gp(8, G, V1, 0, false);
            for (int w = 32; w >= 8 * size; w /= 2) a_logic_rr(lop, 8, G, G, G, A_LSR, w);
            if (size < 8) {
                if (sign) a_sxt(8, G, G, size);
                else if (size == 4) a_mov_rr(4, G, G);
                else a_uxt(G, G, size);
            }
        }
        def_done(in->dst, G);
        return;
    }
    default: break;
    }
    int a = fp_use(in->a, V1), b = fp_use(in->b, V2);
    switch (in->op) {
    case OP_VADD: a_vop3(A_VADD, arr, W, a, b); break;
    case OP_VSUB: a_vop3(A_VSUB, arr, W, a, b); break;
    case OP_VMUL: a_vop3(A_VMUL, arr, W, a, b); break;
    case OP_VAND: a_vop3(A_VAND, A_16B, W, a, b); break;
    case OP_VOR: a_vop3(A_VORR, A_16B, W, a, b); break;
    case OP_VXOR: a_vop3(A_VEOR, A_16B, W, a, b); break;
    case OP_VMIN: a_vop3(in->sign ? A_VSMIN : A_VUMIN, arr, W, a, b); break;
    case OP_VMAX: a_vop3(in->sign ? A_VSMAX : A_VUMAX, arr, W, a, b); break;
    case OP_VFADD: a_vop3(A_VFADD, arr, W, a, b); break;
    case OP_VFSUB: a_vop3(A_VFSUB, arr, W, a, b); break;
    case OP_VFMUL: a_vop3(A_VFMUL, arr, W, a, b); break;
    case OP_VFDIV: a_vop3(A_VFDIV, arr, W, a, b); break;
    default: fatal("internal error: aarch64: vector operation %d", in->op);
    }
    def_done(in->dst, W);
}

// ---------------------------------------------------------------- inline assembly

// dst[i] <- src[i] at once, for the moves around an asm block. `tmp` is a free register of the
// class for cycles, or -1: then a cycle is broken by exchanging the two registers (three eors).
static void asm_pmove(int n, int *dst, int *src, bool fp, int tmp) {
    bool *done = xalloc((size_t)n + 1);
    for (int i = 0; i < n; i++) done[i] = dst[i] == src[i];
    for (;;) {
        bool progress = false, pending = false;
        for (int i = 0; i < n; i++) {
            if (done[i]) continue;
            bool blocked = false;
            for (int j = 0; j < n; j++)
                if (!done[j] && j != i && src[j] == dst[i]) blocked = true;
            if (blocked) {
                pending = true;
                continue;
            }
            if (fp) a_fmov_rr(8, dst[i], src[i]);
            else a_mov_rr(8, dst[i], src[i]);
            done[i] = progress = true;
        }
        if (!pending) break;
        if (progress) continue;
        int i = 0;
        while (done[i]) i++;
        if (tmp >= 0) {
            if (fp) a_fmov_rr(8, tmp, src[i]);
            else a_mov_rr(8, tmp, src[i]);
            int old = src[i];
            for (int j = 0; j < n; j++)
                if (!done[j] && src[j] == old) src[j] = tmp;
            continue;
        }
        int a = dst[i], b = src[i];
        if (fp) {
            a_vop3(A_VEOR, A_16B, a, a, b), a_vop3(A_VEOR, A_16B, b, b, a), a_vop3(A_VEOR, A_16B, a, a, b);
        } else {
            a_logic_rr(A_EOR, 8, a, a, b, A_LSL, 0), a_logic_rr(A_EOR, 8, b, b, a, A_LSL, 0), a_logic_rr(A_EOR, 8, a, a, b, A_LSL, 0);
        }
        done[i] = true;
        for (int j = 0; j < n; j++)
            if (!done[j] && src[j] == a) src[j] = b;
    }
    free(done);
}

static int asm_free_scratch(bool fp, uint64_t busy) {
    static const int gp[] = {S1, S2, S3}, fpr[] = {V1, V2};
    const int *c = fp ? fpr : gp;
    int n = fp ? 2 : 3, sh = fp ? 32 : 0;
    for (int i = 0; i < n; i++)
        if (!(busy >> (c[i] + sh) & 1)) return c[i];
    return -1;
}

// OP_ASM and the OP_ASMOUTs after it: inputs into place, the block, outputs into place.
static void gen_asm(Ins *in) {
    const AsmBlock *ab = &g_mod.asms[in->imm];
    Ins *outs = in + 1;
    int n = ab->nops;
    int *opreg = xalloc(sizeof(int) * (size_t)(n + 1));
    bool *scratch_used = xalloc((size_t)n + 1);
    uint64_t busy = ab->fixed_mask; // packed: GP bits 0-31, FP bits 32-63
    for (int j = 0; j < n; j++) {
        const AsmOp *op = &ab->ops[j];
        opreg[j] = op->dir == AD_CONST ? -1 : op->fixed;
        if (op->dir == AD_CONST || op->fixed != AK_CLASS) continue;
        int v = op->in_idx >= 0 ? in->args[op->in_idx] : outs[op->out_idx].dst;
        opreg[j] = reg_of(v);
        if (opreg[j] >= 0) busy |= (uint64_t)1 << (opreg[j] + (op->cls == CLS_FP ? 32 : 0));
    }
    for (int j = 0; j < n; j++) { // spilled register operands work in scratch registers
        const AsmOp *op = &ab->ops[j];
        if (op->dir == AD_CONST || op->fixed != AK_CLASS || opreg[j] >= 0) continue;
        opreg[j] = asm_free_scratch(op->cls == CLS_FP, busy);
        if (opreg[j] < 0) fatal("inline assembly in `%s` needs more registers than are free", F->name);
        busy |= (uint64_t)1 << (opreg[j] + (op->cls == CLS_FP ? 32 : 0));
        scratch_used[j] = true;
    }
    for (int fp = 0; fp < 2; fp++) { // fixed inputs: registers in parallel, then spilled ones
        int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
        for (int j = 0; j < n; j++) {
            const AsmOp *op = &ab->ops[j];
            if (op->in_idx < 0 || op->fixed == AK_CLASS || (op->cls == CLS_FP) != (bool)fp) continue;
            int v = in->args[op->in_idx];
            if (reg_of(v) >= 0) dst[m] = op->fixed, src[m++] = reg_of(v);
        }
        asm_pmove(m, dst, src, fp, asm_free_scratch(fp, busy));
        for (int j = 0; j < n; j++) {
            const AsmOp *op = &ab->ops[j];
            if (op->in_idx < 0 || op->fixed == AK_CLASS || (op->cls == CLS_FP) != (bool)fp) continue;
            int v = in->args[op->in_idx];
            if (reg_of(v) < 0) a_ldst(A_LD, 8, fp, op->fixed, A_SP, spill_off(v));
        }
        free(dst), free(src);
    }
    for (int j = 0; j < n; j++) // spilled register inputs
        if (scratch_used[j] && ab->ops[j].in_idx >= 0)
            a_ldst(A_LD, 8, ab->ops[j].cls == CLS_FP, opreg[j], A_SP, spill_off(in->args[ab->ops[j].in_idx]));
    asm_emit(ab, opreg);
    for (int j = 0; j < n; j++) // spilled register outputs
        if (scratch_used[j] && ab->ops[j].out_idx >= 0 && live(outs[ab->ops[j].out_idx].dst))
            def_done(outs[ab->ops[j].out_idx].dst, opreg[j]);
    for (int j = 0; j < n; j++) { // fixed outputs: the spilled ones first, then the rest in parallel
        const AsmOp *op = &ab->ops[j];
        if (op->out_idx < 0 || op->fixed == AK_CLASS) continue;
        int d = outs[op->out_idx].dst;
        if (live(d) && reg_of(d) < 0) def_done(d, op->fixed);
    }
    for (int fp = 0; fp < 2; fp++) {
        int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
        for (int j = 0; j < n; j++) {
            const AsmOp *op = &ab->ops[j];
            if (op->out_idx < 0 || op->fixed == AK_CLASS || (op->cls == CLS_FP) != (bool)fp) continue;
            int d = outs[op->out_idx].dst;
            if (live(d) && reg_of(d) >= 0) dst[m] = reg_of(d), src[m++] = op->fixed;
        }
        asm_pmove(m, dst, src, fp, asm_free_scratch(fp, ab->fixed_mask));
        free(dst), free(src);
    }
    free(opreg);
    free(scratch_used);
}

static void gen_ins(Ins *in, int next) {
    int D = in->dst >= 0 ? reg_of(in->dst) : -1, W, A;
    AM am;
    switch (in->op) {
    case OP_ENTRY: gen_entry(in); break;
    case OP_ASM: gen_asm(in); break;
    case OP_ASMOUT: break; // done by the OP_ASM before it
    case OP_VLOAD: case OP_VSTORE: case OP_VSPLAT: case OP_VADD: case OP_VSUB: case OP_VMUL: case OP_VAND: case OP_VOR:
    case OP_VXOR: case OP_VSHL: case OP_VSHR: case OP_VSAR: case OP_VMIN: case OP_VMAX: case OP_VFADD: case OP_VFSUB:
    case OP_VFMUL: case OP_VFDIV: case OP_VFSQRT: case OP_VREDUCE:
        gen_vec(in);
        break;
    case OP_IMM:
        if (D >= 0) a_mov_imm(8, D, (uint64_t)in->imm);
        else if (in->imm == 0) def_done(in->dst, A_ZR);
        else a_mov_imm(8, S1, (uint64_t)in->imm), def_done(in->dst, S1);
        break;
    case OP_FIMM:
        W = def_reg(in->dst, V1);
        fconst_into(W, in->fimm, in->size);
        def_done(in->dst, W);
        break;
    case OP_MOV:
        if (is_fp(in->dst)) {
            if (D >= 0) fp_get(D, in->a);
            else def_done(in->dst, fp_use(in->a, V1));
        } else if (D >= 0) {
            gp_get(D, in->a);
        } else {
            def_done(in->dst, gp_use(in->a, S1));
        }
        break;
    case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR:
        gen_int_binop(in);
        break;
    case OP_SDIV: case OP_UDIV: case OP_SREM: case OP_UREM: gen_div(in); break;
    case OP_SMULHI: case OP_UMULHI:
        W = def_reg(in->dst, S1);
        a_mulh(in->op == OP_SMULHI, W, gp_use(in->a, S1), gp_use(in->b, S2));
        def_done(in->dst, W);
        break;
    case OP_NEG: case OP_NOT:
        W = def_reg(in->dst, S1);
        A = gp_use(in->a, S1);
        if (in->op == OP_NEG) a_addsub_rr(A_SUB, 8, W, A_ZR, A, A_LSL, 0);
        else a_logic_rr(A_ORN, 8, W, A_ZR, A, A_LSL, 0);
        def_done(in->dst, W);
        break;
    case OP_EXT:
        W = def_reg(in->dst, S1);
        A = gp_use(in->a, S1);
        if (in->size == 8) a_mov_rr(8, W, A);
        else if (in->sign) a_sxt(8, W, A, in->size);
        else if (in->size == 4) a_mov_rr(4, W, A); // writing a w register clears the upper half
        else a_uxt(W, A, in->size);
        def_done(in->dst, W);
        break;
    case OP_SETCC: {
        int cc = int_compare(in);
        W = def_reg(in->dst, S1);
        a_cset(8, W, cc);
        def_done(in->dst, W);
        break;
    }
    case OP_FSETCC: {
        int cc = float_compare(in);
        W = def_reg(in->dst, S1);
        a_cset(8, W, cc);
        def_done(in->dst, W);
        break;
    }
    case OP_FADD: case OP_FSUB: case OP_FMUL: case OP_FDIV: gen_float_binop(in); break;
    case OP_FNEG: case OP_FSQRT:
        W = def_reg(in->dst, V1);
        a_fop1(in->op == OP_FNEG ? A_FNEG : A_FSQRT, in->size, W, fp_use(in->a, V1));
        def_done(in->dst, W);
        break;
    case OP_SI2F: case OP_UI2F:
        W = def_reg(in->dst, V1);
        a_fcvt_int(in->op == OP_SI2F ? A_SCVTF : A_UCVTF, in->size, 8, W, gp_use(in->a, S1));
        def_done(in->dst, W);
        break;
    case OP_F2SI: case OP_F2UI:
        W = def_reg(in->dst, S1);
        A = fp_use(in->a, V1);
        if (in->op == OP_F2SI) f2si(W, A, in->size);
        else f2ui(W, A, in->size);
        def_done(in->dst, W);
        break;
    case OP_F2F:
        W = def_reg(in->dst, V1);
        a_fcvt(in->size, in->size == 8 ? 4 : 8, W, fp_use(in->a, V1));
        def_done(in->dst, W);
        break;
    case OP_LOAD: case OP_LOADV: // (a volatile load is the same single access)
        am = amem(in->m, in->size, S1, S2);
        if (is_fp(in->dst)) {
            W = def_reg(in->dst, V1);
            ldst(A_LD, in->size, true, W, am);
        } else {
            W = def_reg(in->dst, S1);
            ldst(in->sign && in->size < 8 ? A_LDSX : A_LD, in->size, false, W, am);
        }
        def_done(in->dst, W);
        break;
    case OP_STORE: case OP_STOREV:
        am = amem(in->m, in->size, S1, S2);
        if (in->b_imm) {
            int64_t v = in->size == 8 ? in->imm : (int64_t)((uint64_t)in->imm & ((1ull << (8 * in->size)) - 1));
            int r = A_ZR;
            if (v) a_mov_imm(in->size == 8 ? 8 : 4, r = S3, (uint64_t)v);
            ldst(A_ST, in->size, false, r, am);
        } else if (is_fp(in->a)) {
            ldst(A_ST, in->size, true, fp_use(in->a, V1), am);
        } else {
            ldst(A_ST, in->size, false, gp_use(in->a, S3), am);
        }
        break;
    case OP_LEA:
        W = def_reg(in->dst, S1);
        if (in->m.sym >= 0 && in->m.index < 0) {
            addr_of(W, in->m.sym, -1, in->m.disp);
        } else if (lea_clobbers_index(in->m, W)) {
            addr_into(S1, in->m, S2);
            a_mov_rr(8, W, S1);
        } else {
            addr_into(W, in->m, S2);
        }
        def_done(in->dst, W);
        break;
    case OP_FNADDR:
        W = def_reg(in->dst, S1);
        addr_of(W, -1, in->fn, 0);
        def_done(in->dst, W);
        break;
    case OP_CALL: case OP_CALLI: gen_call(in, false); break;
    case OP_SYSCALL: {
        int targets[7];
        bool mac = g_target_os == OS_MACOS;
        // the number: x8 (Linux) or x16 (macOS, after mapping the x86-64 class prefixes)
        targets[0] = mac ? S2 : 8;
        for (int i = 1; i < in->nargs; i++) targets[i] = i - 1;
        load_fixed(in->nargs, in->args, targets, false);
        if (mac) {
            // 0x2000000 | n (BSD) -> n, 0x1000000 | n (Mach trap) -> -n, anything else as it is
            a_ubfx(8, S3, S2, 24, 8);
            a_logic_ri(A_AND, 8, S1, S2, 0xffffff);
            a_addsub_imm(A_SUBS, 8, A_ZR, S3, 1, false);
            a_cneg(8, S1, S1, A_EQ);
            a_svc(0x80);
            int l1 = a_new_label();
            a_bcond(A_HS ^ 1, l1); // carry clear: success
            a_addsub_rr(A_SUB, 8, 0, A_ZR, 0, A_LSL, 0);
            a_bind(l1);
        } else {
            a_svc(0);
        }
        if (live(in->dst)) put_gp(in->dst, 0);
        break;
    }
    case OP_MEMCPY: gen_memcpy(in); break;
    case OP_MEMZERO: gen_memzero(in); break;
    case OP_REPMOVS: case OP_REPSTOS: {
        int targets[3] = {0, 1, 2};
        load_fixed(3, in->args, targets, false);
        byte_loop(in->op == OP_REPMOVS);
        break;
    }
    case OP_SELECT: { // dst = cond ? x : y
        int x = in->args[0], y = in->args[1], cc;
        if (in->a >= 0 && is_fp(in->a)) cc = float_compare(in);
        else cc = int_compare(in);
        // loads do not change the flags
        if (is_fp(in->dst)) {
            W = def_reg(in->dst, V1);
            a_fcsel(8, W, fp_use(x, V1), fp_use(y, V2), cc);
        } else {
            W = def_reg(in->dst, S1);
            a_csel(A_CSEL, 8, W, gp_use(x, S1), gp_use(y, S2), cc);
        }
        def_done(in->dst, W);
        break;
    }
    case OP_SWITCH: {
        int idx = gp_use(in->a, S1);
        if (in->imm) add_imm(S1, idx, -in->imm, S2), idx = S1;
        if (a_addsub_imm_ok(in->nargs)) a_addsub_ri(A_SUBS, 8, A_ZR, idx, in->nargs);
        else a_mov_imm(8, S2, (uint64_t)in->nargs), a_addsub_rr(A_SUBS, 8, A_ZR, idx, S2, A_LSL, 0);
        a_bcond(A_HS, block_label[in->t1]);
        uint8_t *zeros = xalloc((size_t)in->nargs * 8);
        int sym = add_sym(NULL, SEC_RODATA, (int64_t)in->nargs * 8, 8, zeros);
        free(zeros);
        for (int i = 0; i < in->nargs; i++) {
            add_table_ref(sym, i * 8, in->args[i]);
            a_use_label(block_label[in->args[i]]);
        }
        addr_of(S2, sym, -1, 0);
        a_ldst_reg(A_LD, 8, false, S2, S2, idx, A_UXTX, true);
        a_br(S2);
        break;
    }
    case OP_JMP:
        if (in->t1 != next) a_b(block_label[in->t1]);
        break;
    case OP_BR:
        if (in->b_imm && in->imm == 0 && (in->cc == CC_EQ || in->cc == CC_NE)) { // compare with zero and branch
            int a = gp_use(in->a, S1);
            bool nz = in->cc == CC_NE;
            if (in->t1 == next) a_cbz(!nz, 8, a, block_label[in->t2]);
            else {
                a_cbz(nz, 8, a, block_label[in->t1]);
                if (in->t2 != next) a_b(block_label[in->t2]);
            }
            break;
        }
        branch_to(int_compare(in), in->t1, in->t2, next);
        break;
    case OP_FBR: branch_to(float_compare(in), in->t1, in->t2, next); break;
    case OP_RET:
        if (in->b_imm) a_mov_imm(8, 0, (uint64_t)in->imm);
        else if (in->a >= 0 && is_fp(in->a)) fp_get(0, in->a);
        else if (in->a >= 0) gp_get(0, in->a);
        epilogue();
        break;
    default: fatal("internal error: aarch64: no instruction selection for IR op %d", in->op);
    }
}

static bool a64_gen_tail_call(Ins *call) { return gen_call(call, true); }

// ---------------------------------------------------------------- entry stub

// Linux: the kernel starts the program with argc at [sp], argv right after it, sp 16-byte
// aligned. macOS: dyld calls the entry point (LC_MAIN) like a function, with x0 = argc and
// x1 = argv (which points just after argc on the kernel's initial stack).
static void a64_entry_stub(bool want_sp) {
    Module *M = &g_mod;
    bool mac = g_target_os == OS_MACOS;
    if (mac) {
        if (want_sp) a_addsub_imm(A_SUB, 8, S1, 1, 8, false);
    } else {
        a_mov_rr(8, S1, A_SP);
        a_ldst(A_LD, 8, false, 0, A_SP, 0);
        a_addsub_imm(A_ADD, 8, 1, A_SP, 8, false);
    }
    if (want_sp) {
        AM am = amem((Mem){-1, -1, 1, 0, -1, M->entry_sp_sym}, 8, S2, S2);
        ldst(A_ST, 8, false, S1, am);
    }
    reloc(R_CALL26, -1, M->main_fn, 0);
    a_bl_sym(fn_text(M->main_fn));
    if (!M->main_returns_value) a_mov_imm(8, 0, 0);
    if (M->exit_fn >= 0) {
        reloc(R_CALL26, -1, M->exit_fn, 0);
        a_bl_sym(fn_text(M->exit_fn));
    } else if (mac) {
        a_mov_imm(8, S1, 1);
        a_svc(0x80);
    } else {
        a_mov_imm(8, 8, 94); // exit_group
        a_svc(0);
    }
    a_brk(1); // exit does not return; this also tells disassemblers where the stub ends

    // rt_sigfpe: integer division by zero or overflow. Send ourselves SIGFPE, as the x86-64
    // division instruction does, so the program ends the same way (exit status 136 in a shell).
    asm_text("rt_sigfpe:");
    fpe_off = code_pos();
    if (mac) {
        a_mov_imm(8, S1, 20); // getpid
        a_svc(0x80);
        a_mov_imm(8, 1, 8);
        a_mov_imm(8, S1, 37); // kill
        a_svc(0x80);
    } else {
        a_mov_imm(8, 8, 172); // getpid
        a_svc(0);
        a_mov_imm(8, 1, 8);   // SIGFPE
        a_mov_imm(8, 8, 129); // kill
        a_svc(0);
    }
    a_brk(2);
}

// ---------------------------------------------------------------- labels

static void a64_reset_labels(void) {
    a_reset_labels();
    a_set_label_scope(F ? F->id : -1);
}

// ---------------------------------------------------------------- relocations

static void a64_apply_reloc(uint8_t *field, const CodeReloc *r, int64_t field_addr, int64_t target) {
    uint32_t w = (uint32_t)field[0] | (uint32_t)field[1] << 8 | (uint32_t)field[2] << 16 | (uint32_t)field[3] << 24;
    int64_t s = target + r->addend;
    switch (r->kind) {
    case R_CALL26: {
        int64_t d = s - field_addr;
        if (d & 3 || d < -(1LL << 27) || d >= (1LL << 27)) fatal("program too large: call beyond +-128 MiB");
        w |= (uint32_t)(d >> 2) & 0x3ffffff;
        break;
    }
    case R_ADRP: {
        int64_t pages = (s >> 12) - (field_addr >> 12);
        if (pages < -(1LL << 20) || pages >= (1LL << 20)) fatal("program too large: reference beyond +-4 GiB");
        w |= ((uint32_t)pages & 3) << 29 | ((uint32_t)(pages >> 2) & 0x7ffff) << 5;
        break;
    }
    case R_ADD12: w |= (uint32_t)(s & 0xfff) << 10; break;
    default: {
        int size = 1 << (r->kind - R_LDST12);
        if ((s & 0xfff) % size) fatal("internal error: aarch64: misaligned data reference");
        w |= (uint32_t)((s & 0xfff) / size) << 10;
        break;
    }
    }
    for (int i = 0; i < 4; i++) field[i] = (uint8_t)(w >> (8 * i));
}

// ---------------------------------------------------------------- the target

const Target target_aarch64 = {
    .name = "aarch64",
    .nregs = {31, 32},
    .allocatable = {GP_ALLOCATABLE, FP_ALLOCATABLE},
    .callee_saved = {GP_CALLEE_SAVED, FP_CALLEE_SAVED},
    .gp_order = gp_order,
    .ngp_order = (int)(sizeof gp_order / sizeof gp_order[0]),
    .ret_reg = {0, 0},
    .classify_args = a64_classify_args,
    .forms = TF_SELECT | TF_SELECT_FEQ | TF_TEST_CC | TF_SWITCH,
    .vec_ok = a64_vec_ok,
    .clobbers = a64_clobbers,
    .ra_def = a64_ra_def,
    .ra_hints = a64_ra_hints,
    .frame_layout = a64_frame_layout,
    .prologue = a64_prologue,
    .cfi_switch = a64_cfi_switch,
    .gen_ins = gen_ins,
    .gen_tail_call = a64_gen_tail_call,
    .entry_stub = a64_entry_stub,
    .reset_labels = a64_reset_labels,
    .new_label = a_new_label,
    .bind_label = a_bind,
    .align_code = a_align,
    .prune_labels = a_prune_labels,
    .loop_align = 16,
    .loop_align_max_pad = 8,
    .apply_reloc = a64_apply_reloc,
    .elf_machine = 183,                // EM_AARCH64
    .macho_cputype = 0x0100000C,       // CPU_TYPE_ARM64
    .macho_cpusubtype = 0,             // CPU_SUBTYPE_ARM64_ALL
    .macho_dyld = true,                // xnu runs no static arm64 executables (contracts/a64-platform.md)
    .macho_thread_flavor = 6,          // (unused: macho_dyld)
    .macho_thread_count = 68,
    .macho_pc_index = 32,
    .page_size = {16384, 65536},       // Apple silicon: 16 KiB pages; Linux kernels with 64 KiB pages exist
    .dwarf_sp = 31,
    .dwarf_ra = 30,                    // x30, the link register
    .entry_cfa_offset = 0,
    .ra_on_stack = false,
};
