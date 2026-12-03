// Magnesium compiler - the x86-64 target: registers, calling convention, register-allocation
// constraints, instruction selection straight into machine code (through the encoder in
// x64.c), frames and unwind notes, the entry stub, relocations. The interface it implements
// is struct Target (target.h); everything target-independent is in back.c, opt.c, regalloc.c.
//
// Register conventions (System V-like, but private to Magnesium):
//   integer args  rdi rsi rdx rcx r8 r9, then the stack; result in rax
//   float args    xmm0-xmm7, then the stack;            result in xmm0
//   callee-saved  rbx rbp r12 r13 r14 r15
//   scratch       r10 r11 xmm14 xmm15 (never hold a vreg)
// Frames are addressed from rsp; rbp is an ordinary register.
//
// IR forms it accepts: all of them (TF_SELECT, TF_TEST_CC, TF_LOAD_OPERAND, TF_RMW,
// TF_SWITCH), except selects on float == and != (those need the parity flag as well).
#include "x64.h"
#include "target.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define XMM14 14
#define XMM15 15
#define INLINE_COPY_MAX 128 // block copies and clears up to this size are unrolled

static const int gp_arg_regs[6] = {RDI, RSI, RDX, RCX, R8, R9};
static const int sys_arg_regs[7] = {RAX, RDI, RSI, RDX, R10, R8, R9};
static const int gp_order[13] = {RAX, RDI, RSI, RDX, RCX, R8, R9, RBX, R12, R13, R14, R15, RBP};

#define BIT(r) (1u << (r))
#define GP_CALLER_SAVED (BIT(RAX) | BIT(RCX) | BIT(RDX) | BIT(RSI) | BIT(RDI) | BIT(R8) | BIT(R9) | BIT(R10) | BIT(R11))
#define GP_CALLEE_SAVED (BIT(RBX) | BIT(RBP) | BIT(R12) | BIT(R13) | BIT(R14) | BIT(R15))
#define GP_ALLOCATABLE ((GP_CALLER_SAVED | GP_CALLEE_SAVED) & ~(BIT(R10) | BIT(R11)))
#define XMM_ALL 0xffffu
#define XMM_ALLOCATABLE 0x3fffu // xmm0-xmm13

// ---------------------------------------------------------------- calling convention

// Assign each argument its register (>= 0) or stack index (-1 - index); returns the stack bytes.
static int x86_classify_args(const int *args, int nargs, int *where) {
    int gi = 0, fi = 0, si = 0;
    for (int i = 0; i < nargs; i++) {
        if (F->vregs[args[i]].cls == CLS_GP) where[i] = gi < 6 ? gp_arg_regs[gi++] : -1 - si++;
        else where[i] = fi < 8 ? fi++ : -1 - si++;
    }
    return si * 8;
}

// ---------------------------------------------------------------- register-allocation constraints

// Which registers does the instruction destroy (for values that live across it)?
static uint64_t x86_clobbers(Ins *in) {
    switch (in->op) {
    case OP_CALL: case OP_CALLI: case OP_SYSCALL: return GP_CALLER_SAVED | (uint64_t)XMM_ALL << RMASK_FP_SHIFT;
    case OP_SDIV: case OP_UDIV: case OP_SREM: case OP_UREM: case OP_SMULHI: case OP_UMULHI: return BIT(RAX) | BIT(RDX);
    case OP_SHL: case OP_SHR: case OP_SAR: return in->b_imm ? 0 : BIT(RCX);
    case OP_MEMCPY: return in->imm > INLINE_COPY_MAX ? BIT(RSI) | BIT(RDI) | BIT(RCX) : 0;
    case OP_MEMZERO: return in->imm > INLINE_COPY_MAX ? BIT(RAX) | BIT(RDI) | BIT(RCX) : 0;
    case OP_REPMOVS: return BIT(RSI) | BIT(RDI) | BIT(RCX);
    case OP_REPSTOS: return BIT(RAX) | BIT(RDI) | BIT(RCX);
    default: return 0;
    }
}

static void x86_ra_def(Ins *in) {
    // a second operand in the destination's register would force a detour through a scratch register
    bool two_addr = in->op == OP_SUB || in->op == OP_FSUB || in->op == OP_FDIV || in->op == OP_SHL ||
                    in->op == OP_SHR || in->op == OP_SAR || in->op == OP_VSUB || in->op == OP_VFSUB || in->op == OP_VFDIV;
    if (two_addr && in->b >= 0 && in->b != in->a && in->b != in->dst) ra_interfere(in->dst, in->b);
    if ((in->op == OP_SHL || in->op == OP_SHR || in->op == OP_SAR) && !in->b_imm) ra_forbid(in->dst, BIT(RCX));
}

// Fixed registers of some instructions, and the two-address forms: the destination would
// like to share the first operand's register.
static void x86_ra_hints(Ins *in, double wt) {
    switch (in->op) {
    case OP_SYSCALL:
        for (int j = 0; j < in->nargs; j++)
            if (sys_arg_regs[j] != R10) ra_hint(in->args[j], sys_arg_regs[j], wt);
        ra_hint(in->dst, RAX, wt);
        break;
    case OP_SDIV: case OP_UDIV: ra_hint(in->dst, RAX, wt); ra_hint(in->a, RAX, wt); break;
    case OP_SREM: case OP_UREM: case OP_SMULHI: case OP_UMULHI: ra_hint(in->dst, RDX, wt); ra_hint(in->a, RAX, wt); break;
    case OP_SHL: case OP_SHR: case OP_SAR:
        if (!in->b_imm) ra_hint(in->b, RCX, wt);
        ra_affinity(in->dst, in->a, wt);
        break;
    case OP_REPMOVS: ra_hint(in->args[0], RDI, wt); ra_hint(in->args[1], RSI, wt); ra_hint(in->args[2], RCX, wt); break;
    case OP_REPSTOS: ra_hint(in->args[0], RDI, wt); ra_hint(in->args[1], RAX, wt); ra_hint(in->args[2], RCX, wt); break;
    case OP_ADD: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR: case OP_FADD: case OP_FMUL:
        ra_affinity(in->dst, in->a, wt);
        if (in->b >= 0) ra_affinity(in->dst, in->b, wt / 2);
        break;
    case OP_SUB: case OP_NEG: case OP_NOT: case OP_FSUB: case OP_FDIV: case OP_FNEG:
    case OP_VSUB: case OP_VFSUB: case OP_VFDIV: case OP_VSHL: case OP_VSHR: case OP_VSAR:
        ra_affinity(in->dst, in->a, wt);
        break;
    case OP_VADD: case OP_VAND: case OP_VOR: case OP_VXOR: case OP_VFADD: case OP_VFMUL:
        ra_affinity(in->dst, in->a, wt);
        ra_affinity(in->dst, in->b, wt / 2);
        break;
    default: break;
    }
}

// ---------------------------------------------------------------- frames and unwind notes

// The frame: the callee-saved registers the function uses are pushed (pushed[], in this
// order), then rsp is lowered by frame_size. The shared flag in_frame (shrink-wrapping,
// back.c) tells which kind of code is being emitted.
static int frame_size, npushed;
static int pushed[6];
static int cfi_state; // the unwind rules in force at the current position: 0 = as at entry, 1 = frame set up

static void cfi(int op, int reg, int val) {
    static const uint8_t dwarf_reg[16] = {0, 2, 1, 3, 7, 6, 4, 5, 8, 9, 10, 11, 12, 13, 14, 15};
    cfi_note(op, dwarf_reg[reg], val);
}

// Describe the full frame (or its absence) without emitting code: needed where the
// layout puts code of one kind right after code of the other.
static void cfi_switch(int state) {
    if (state == cfi_state || (!frame_size && !npushed)) return;
    if (state) {
        for (int i = 0; i < npushed; i++) cfi(CFI_SAVE, pushed[i], 16 + 8 * i);
        cfi(CFI_CFA_OFFSET, 0, 8 + 8 * npushed + frame_size);
    } else {
        cfi(CFI_CFA_OFFSET, 0, 8);
        for (int i = 0; i < npushed; i++) cfi(CFI_RESTORE, pushed[i], 0);
    }
    cfi_state = state;
}

static void prologue(void) {
    int cfa = 8;
    for (int i = 0; i < npushed; i++) {
        x_push(pushed[i]);
        cfa += 8;
        cfi(CFI_CFA_OFFSET, 0, cfa);
        cfi(CFI_SAVE, pushed[i], cfa);
    }
    if (frame_size) {
        x_alu_ri(ALU_SUB, RSP, frame_size);
        cfi(CFI_CFA_OFFSET, 0, cfa + frame_size);
    }
    cfi_state = 1;
}

// Frame layout, from rsp up: [outgoing stack args][slots...][pushed registers][return address].
static bool x86_frame_layout(const uint32_t used_regs[2]) {
    npushed = 0;
    static const int callee_saved[6] = {RBX, RBP, R12, R13, R14, R15};
    for (int i = 0; i < 6; i++)
        if (used_regs[CLS_GP] & BIT(callee_saved[i])) pushed[npushed++] = callee_saved[i];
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
    cfi_state = 0;
    return frame_size || npushed;
}

// ---------------------------------------------------------------- operands

static bool live(int v) { return v >= 0 && F->vregs[v].end >= 0; }
static int reg_of(int v) { return F->vregs[v].reg; }
static bool is_xmm(int v) { return F->vregs[v].cls == CLS_FP; }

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
    if (F->vregs[v].vec) x_movups_load(scratch, spill_mem(v)); // a vector: all 16 bytes
    else x_fload(scratch, spill_mem(v), 8);
    return scratch;
}

// Where to compute vreg v: its register, or `scratch` (then call def_done).
static int def_reg(int v, int scratch) { return reg_of(v) >= 0 ? reg_of(v) : scratch; }

static void def_done(int v, int reg) {
    if (reg_of(v) >= 0) return;
    if (F->vregs[v].vec) x_movups_store(spill_mem(v), reg);
    else if (is_xmm(v)) x_fstore(spill_mem(v), reg, 8);
    else x_store(spill_mem(v), reg, 8);
}

// reg = v
static void gp_get(int reg, int v) {
    if (reg_of(v) >= 0) x_mov_rr(reg, reg_of(v));
    else x_load(reg, spill_mem(v), 8, false);
}

static void xmm_get(int reg, int v) {
    if (reg_of(v) >= 0) x_fmov_rr(reg, reg_of(v));
    else if (F->vregs[v].vec) x_movups_load(reg, spill_mem(v));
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

static XMem fconst(double v, int size) { return sym_mem(fconst_sym(v, size)); }

// A 16-byte constant with only the sign bit of the low float set (xorps needs an aligned operand).
static XMem sign_mask(int size) {
    static int syms[2] = {-1, -1};
    static Module *owner;
    int i = size == 4 ? 0 : 1;
    if (owner != &g_mod || syms[i] < 0 || syms[i] >= g_mod.nsyms) {
        uint8_t bytes[16] = {0};
        bytes[size - 1] = 0x80;
        syms[i] = add_sym(NULL, SEC_RODATA, 16, 16, bytes);
        owner = &g_mod;
    }
    return sym_mem(syms[i]);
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

// Undo the prologue (the `ret` or tail jump follows).
static bool leave_frame(void) {
    if (!in_frame || (!frame_size && !npushed)) return false;
    int cfa = 8 + 8 * npushed + frame_size;
    cfi(CFI_REMEMBER, 0, 0);
    if (frame_size) {
        x_alu_ri(ALU_ADD, RSP, frame_size);
        cfi(CFI_CFA_OFFSET, 0, cfa -= frame_size);
    }
    for (int i = npushed - 1; i >= 0; i--) {
        x_pop(pushed[i]);
        cfi(CFI_CFA_OFFSET, 0, cfa -= 8);
        cfi(CFI_RESTORE, pushed[i], 0);
    }
    return true;
}

static void epilogue(void) {
    bool had_frame = leave_frame();
    x_ret();
    if (had_frame) cfi(CFI_RECALL, 0, 0); // what follows is inside the frame again
}

static int xcc_of(int cc) {
    static const int map[] = {XE, XNE, XL, XLE, XG, XGE, XB, XBE, XA, XAE, XE, XNE};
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

// Set flags for the integer comparison of an instruction (a vs b|imm, or a & b for the test conditions).
static void int_compare(Ins *in) {
    bool test = in->cc == CC_TZ || in->cc == CC_TNZ;
    if (in->a < 0) { // a value in memory against a constant, at the width it is stored
        XMem x = copy_mem(in->m, R11);
        if (test) x_test_mi(x, (int32_t)in->imm, in->size);
        else x_alu_mi(ALU_CMP, x, (int32_t)in->imm, in->size);
        return;
    }
    int a = gp_use(in->a, R10);
    if (test) {
        if (in->b_mem) x_test_mr(copy_mem(in->m, R11), a);
        else if (in->b_imm) x_test_ri(a, (int32_t)in->imm);
        else x_test_rr(a, gp_use(in->b, R11));
    } else if (in->b_mem) {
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

// `tail`: the call's result is returned as it is, so the callee can return to our caller directly.
static bool gen_call(Ins *in, bool tail) {
    int n = in->nargs;
    int *where = xalloc(sizeof(int) * (size_t)(n + 1));
    classify_args(in->args, n, where);
    for (int i = 0; i < n; i++)
        if (where[i] < 0) tail = false; // stack arguments would live in our frame
    for (int i = 0; i < n; i++) { // stack arguments first: they only need scratch registers
        if (where[i] >= 0) continue;
        XMem slot = rsp_mem(8 * (-1 - where[i]));
        if (is_xmm(in->args[i])) x_fstore(slot, xmm_use(in->args[i], XMM15), 8);
        else x_store(slot, gp_use(in->args[i], R11), 8);
    }
    if (in->op == OP_CALLI) gp_get(R10, in->a); // before the argument registers are overwritten
    load_fixed(n, in->args, where, false);
    load_fixed(n, in->args, where, true);
    if (tail) {
        bool had_frame = leave_frame();
        if (in->op == OP_CALLI) x_jmp_r(R10);
        else x_jmp_fn(in->fn);
        if (had_frame) cfi(CFI_RECALL, 0, 0);
        free(where);
        return true;
    }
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
    return false;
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
        XMem m = rsp_mem((in_frame ? frame_size + 8 * npushed : 0) + 8 + 8 * (-1 - where[i]));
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

// ---------------------------------------------------------------- vectors (SSE2 only)

// A vector operand: its register, or its spill slot (16-byte aligned: see x86_frame_layout,
// so legacy SSE instructions may read it directly).
typedef struct {
    int reg;
    XMem m;
} VSrc;

static VSrc vsrc(int v) {
    VSrc s = {reg_of(v), {0}};
    if (s.reg < 0) s.m = spill_mem(v);
    return s;
}

static void vop(int pfx, int opc, int d, VSrc s, const char *name) {
    if (s.reg >= 0) x_vrr(pfx, opc, d, s.reg, name);
    else x_vrm(pfx, opc, d, s.m, name);
}

static void vop_i(int pfx, int opc, int d, VSrc s, int imm, const char *name) {
    if (s.reg >= 0) x_vrri(pfx, opc, d, s.reg, imm, name);
    else x_vrmi(pfx, opc, d, s.m, imm, name);
}

static void vmov(int d, VSrc s) {
    if (s.reg >= 0) x_fmov_rr(d, s.reg);
    else x_movups_load(d, s.m);
}

static void vdef(int v, int reg) { // the result computed in reg goes to v
    if (reg_of(v) >= 0) x_fmov_rr(reg_of(v), reg);
    else x_movups_store(spill_mem(v), reg);
}

typedef struct {
    int pfx, opc;
    const char *name;
} VForm;

// The single SSE2 instruction for an operation on lanes of `size` bytes, if there is one.
static bool vform(int op, int size, bool sign, VForm *f) {
    static const char *const add[] = {"paddb", "paddw", "paddd", "paddq"}, *const sub[] = {"psubb", "psubw", "psubd", "psubq"};
    static const int addop[] = {0x0FFC, 0x0FFD, 0x0FFE, 0x0FD4}, subop[] = {0x0FF8, 0x0FF9, 0x0FFA, 0x0FFB};
    int l = size == 1 ? 0 : size == 2 ? 1 : size == 4 ? 2 : 3;
    bool d = size == 8;
    f->pfx = 0x66;
    switch (op) {
    case OP_VADD: f->opc = addop[l], f->name = add[l]; return true;
    case OP_VSUB: f->opc = subop[l], f->name = sub[l]; return true;
    case OP_VMUL: f->opc = 0x0FD5, f->name = "pmullw"; return size == 2;
    case OP_VAND: f->opc = 0x0FDB, f->name = "pand"; return true;
    case OP_VOR: f->opc = 0x0FEB, f->name = "por"; return true;
    case OP_VXOR: f->opc = 0x0FEF, f->name = "pxor"; return true;
    case OP_VMIN:
        if (size == 1 && !sign) return f->opc = 0x0FDA, f->name = "pminub", true;
        if (size == 2 && sign) return f->opc = 0x0FEA, f->name = "pminsw", true;
        return false;
    case OP_VMAX:
        if (size == 1 && !sign) return f->opc = 0x0FDE, f->name = "pmaxub", true;
        if (size == 2 && sign) return f->opc = 0x0FEE, f->name = "pmaxsw", true;
        return false;
    case OP_VFADD: f->pfx = d ? 0x66 : 0, f->opc = 0x0F58, f->name = d ? "addpd" : "addps"; return true;
    case OP_VFSUB: f->pfx = d ? 0x66 : 0, f->opc = 0x0F5C, f->name = d ? "subpd" : "subps"; return true;
    case OP_VFMUL: f->pfx = d ? 0x66 : 0, f->opc = 0x0F59, f->name = d ? "mulpd" : "mulps"; return true;
    case OP_VFDIV: f->pfx = d ? 0x66 : 0, f->opc = 0x0F5E, f->name = d ? "divpd" : "divps"; return true;
    case OP_VFSQRT: f->pfx = d ? 0x66 : 0, f->opc = 0x0F51, f->name = d ? "sqrtpd" : "sqrtps"; return true;
    default: return false;
    }
}

static bool x86_vec_ok(const Ins *in) {
    int s = in->size;
    VForm f;
    if (s != 1 && s != 2 && s != 4 && s != 8) return false;
    switch (in->op) {
    case OP_VLOAD: case OP_VSTORE: case OP_VSPLAT: return true;
    case OP_VMUL: return s == 2 || s == 4; // 32-bit: two pmuludq
    case OP_VSHL: case OP_VSHR: return s >= 2;
    case OP_VSAR: return s == 2 || s == 4;
    case OP_VMIN: case OP_VMAX: return vform(in->op, s, in->sign, &f) || (in->sign && (s == 1 || s == 4)); // pcmpgt + blend
    case OP_VFADD: case OP_VFSUB: case OP_VFMUL: case OP_VFDIV: case OP_VFSQRT: return s == 4 || s == 8;
    case OP_VREDUCE:
        if (in->cc == OP_ADD || in->cc == OP_AND || in->cc == OP_OR || in->cc == OP_XOR) return true;
        return (in->cc == OP_VMIN || in->cc == OP_VMAX) && vform(in->cc, s, in->sign, &f);
    default: return vform(in->op, s, in->sign, &f);
    }
}

static void gen_vec(Ins *in) {
    int D = in->dst >= 0 ? reg_of(in->dst) : -1, W = D >= 0 ? D : XMM15, size = in->size;
    VForm f;
    switch (in->op) {
    case OP_VLOAD: {
        XMem m = xmem(in->m, R10, R11);
        x_movups_load(W, m);
        if (W != D) vdef(in->dst, W);
        return;
    }
    case OP_VSTORE: {
        XMem m = xmem(in->m, R10, R11);
        x_movups_store(m, xmm_use(in->a, XMM15));
        return;
    }
    case OP_VSPLAT:
        if (!is_xmm(in->a)) {
            int r = gp_use(in->a, R10);
            if (size == 8) {
                x_movq_xr(W, r);
                x_vrr(0x66, 0x0F6C, W, W, "punpcklqdq");
            } else {
                x_movd_xr(W, r);
                if (size == 1) x_vrr(0x66, 0x0F60, W, W, "punpcklbw");
                if (size <= 2) x_vrri(0xF2, 0x0F70, W, W, 0, "pshuflw");
                x_vrri(0x66, 0x0F70, W, W, 0, "pshufd");
            }
        } else {
            xmm_get(W, in->a);
            if (size == 4) x_vrri(0, 0x0FC6, W, W, 0, "shufps");
            else x_vrr(0, 0x0F16, W, W, "movlhps");
        }
        if (W != D) vdef(in->dst, W);
        return;
    case OP_VSHL: case OP_VSHR: case OP_VSAR: {
        static const char *const names[3][4] = {{"psllw", "pslld", "psllq"}, {"psrlw", "psrld", "psrlq"}, {"psraw", "psrad", "?"}};
        int k = in->op == OP_VSHL ? 0 : in->op == OP_VSHR ? 1 : 2, l = size == 2 ? 0 : size == 4 ? 1 : 2;
        vmov(W, vsrc(in->a));
        x_vshift(0x0F71 + l, k == 0 ? 6 : k == 1 ? 2 : 4, W, (int)in->imm, names[k][l]);
        if (W != D) vdef(in->dst, W);
        return;
    }
    case OP_VMUL:
        if (size == 4) { // lanes 0 and 2, then 1 and 3, with the 32x32->64 multiply; keep the low halves
            VSrc a = vsrc(in->a), b = vsrc(in->b);
            vop_i(0x66, 0x0F70, XMM14, a, 0xF5, "pshufd");
            vop_i(0x66, 0x0F70, XMM15, b, 0xF5, "pshufd");
            x_vrr(0x66, 0x0FF4, XMM14, XMM15, "pmuludq");
            vmov(XMM15, a);
            vop(0x66, 0x0FF4, XMM15, b, "pmuludq");
            x_vrri(0x66, 0x0F70, XMM15, XMM15, 0x08, "pshufd");
            x_vrri(0x66, 0x0F70, XMM14, XMM14, 0x08, "pshufd");
            x_vrr(0x66, 0x0F62, XMM15, XMM14, "punpckldq");
            vdef(in->dst, XMM15);
            return;
        }
        break;
    case OP_VMIN: case OP_VMAX:
        if (!vform(in->op, size, in->sign, &f)) { // signed bytes / dwords: compare, then blend
            VSrc a = vsrc(in->a), b = vsrc(in->b);
            vmov(XMM14, a);
            vop(0x66, size == 1 ? 0x0F64 : 0x0F66, XMM14, b, size == 1 ? "pcmpgtb" : "pcmpgtd"); // a > b
            x_fmov_rr(XMM15, XMM14);
            vop(0x66, 0x0FDF, XMM15, in->op == OP_VMIN ? a : b, "pandn");
            vop(0x66, 0x0FDB, XMM14, in->op == OP_VMIN ? b : a, "pand");
            x_vrr(0x66, 0x0FEB, XMM14, XMM15, "por");
            vdef(in->dst, XMM14);
            return;
        }
        break;
    case OP_VFSQRT:
        vform(in->op, size, false, &f);
        vop(f.pfx, f.opc, W, vsrc(in->a), f.name);
        if (W != D) vdef(in->dst, W);
        return;
    case OP_VREDUCE: {
        int op = in->cc == OP_ADD ? OP_VADD : in->cc == OP_AND ? OP_VAND : in->cc == OP_OR ? OP_VOR : in->cc == OP_XOR ? OP_VXOR : in->cc;
        vform(op, size, in->sign, &f);
        xmm_get(XMM15, in->a);
        x_vrri(0x66, 0x0F70, XMM14, XMM15, 0x4E, "pshufd"); // the high half onto the low half
        x_vrr(f.pfx, f.opc, XMM15, XMM14, f.name);
        if (size <= 4) {
            x_vrri(0x66, 0x0F70, XMM14, XMM15, 0xB1, "pshufd");
            x_vrr(f.pfx, f.opc, XMM15, XMM14, f.name);
        }
        if (size <= 2) {
            x_fmov_rr(XMM14, XMM15);
            x_vshift(0x0F72, 2, XMM14, 16, "psrld");
            x_vrr(f.pfx, f.opc, XMM15, XMM14, f.name);
        }
        if (size == 1) {
            x_fmov_rr(XMM14, XMM15);
            x_vshift(0x0F71, 2, XMM14, 8, "psrlw");
            x_vrr(f.pfx, f.opc, XMM15, XMM14, f.name);
        }
        int G = def_reg(in->dst, R10);
        if (size == 8) {
            x_movq_rx(G, XMM15);
        } else {
            x_movd_rx(G, XMM15);
            if (size < 4 || in->sign) x_ext(G, G, size, in->sign);
        }
        def_done(in->dst, G);
        return;
    }
    default: break;
    }
    // the two-operand instructions: dst = a op b
    vform(in->op, size, in->sign, &f);
    int a = in->a, b = in->b;
    bool commutative = in->op != OP_VSUB && in->op != OP_VFSUB && in->op != OP_VFDIV;
    if (reg_of(b) >= 0 && reg_of(b) == W && reg_of(a) != W) {
        if (commutative) a = in->b, b = in->a;
        else W = XMM15;
    }
    vmov(W, vsrc(a));
    vop(f.pfx, f.opc, W, vsrc(b), f.name);
    if (W != D) vdef(in->dst, W);
}

// ---------------------------------------------------------------- inline assembly

// dst[i] <- src[i] at once, for the moves around an asm block. `tmp` is a free register of the
// class for cycles, or -1: then a cycle is broken by exchanging (xchg, or three xorps).
static void asm_pmove(int n, int *dst, int *src, bool xmm, int tmp) {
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
            if (xmm) x_fmov_rr(dst[i], src[i]);
            else x_mov_rr(dst[i], src[i]);
            done[i] = progress = true;
        }
        if (!pending) break;
        if (progress) continue;
        int i = 0;
        while (done[i]) i++;
        if (tmp >= 0) { // park the source in tmp
            if (xmm) x_fmov_rr(tmp, src[i]);
            else x_mov_rr(tmp, src[i]);
            int old = src[i];
            for (int j = 0; j < n; j++)
                if (!done[j] && src[j] == old) src[j] = tmp;
            continue;
        }
        // swap dst[i] and src[i]: dst[i] gets its value; whoever wanted dst[i]'s old value finds it in src[i]
        int a = dst[i], b = src[i];
        if (xmm) {
            x_vrr(0, 0x0F57, a, b, "xorps"), x_vrr(0, 0x0F57, b, a, "xorps"), x_vrr(0, 0x0F57, a, b, "xorps");
        } else {
            XGeneric g = {.w = 1, .opc = {0x87}, .nopc = 1, .opreg = -1, .reg = a, .rm = b}; // (as NASM encodes the text)
            x_generic(&g, sfmt("xchg %s, %s", x_reg_name(a, 8), x_reg_name(b, 8)));
        }
        done[i] = true;
        for (int j = 0; j < n; j++)
            if (!done[j] && src[j] == a) src[j] = b;
    }
    free(done);
}

// OP_ASM and the OP_ASMOUTs after it: inputs into place, the block, outputs into place.
static void gen_asm(Ins *in) {
    const AsmBlock *ab = &g_mod.asms[in->imm];
    Ins *outs = in + 1;
    int n = ab->nops;
    int *opreg = xalloc(sizeof(int) * (size_t)(n + 1));
    bool *scratch_used = xalloc((size_t)n + 1);
    uint64_t busy = ab->fixed_mask; // packed: GP bits 0-15, xmm bits 32-47
    for (int j = 0; j < n; j++) {
        const AsmOp *op = &ab->ops[j];
        opreg[j] = op->dir == AD_CONST ? -1 : op->fixed;
        if (op->dir == AD_CONST || op->fixed != AK_CLASS) continue;
        int v = op->in_idx >= 0 ? in->args[op->in_idx] : outs[op->out_idx].dst;
        opreg[j] = reg_of(v);
        if (opreg[j] >= 0) busy |= (uint64_t)1 << (opreg[j] + (op->cls == CLS_FP ? 32 : 0));
    }
    // spilled register operands (rare: they are expensive to spill) work in scratch registers
    for (int j = 0; j < n; j++) {
        const AsmOp *op = &ab->ops[j];
        if (op->dir == AD_CONST || op->fixed != AK_CLASS || opreg[j] >= 0) continue;
        int cand[2] = {op->cls == CLS_FP ? XMM14 : R10, op->cls == CLS_FP ? XMM15 : R11};
        int sh = op->cls == CLS_FP ? 32 : 0;
        for (int c = 0; c < 2 && opreg[j] < 0; c++)
            if (!(busy >> (cand[c] + sh) & 1)) opreg[j] = cand[c];
        if (opreg[j] < 0) fatal("inline assembly in `%s` needs more registers than are free", F->name);
        busy |= (uint64_t)1 << (opreg[j] + sh);
        scratch_used[j] = true;
    }
    // fixed inputs: from registers in parallel, then the spilled ones
    for (int xmm = 0; xmm < 2; xmm++) {
        int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
        for (int j = 0; j < n; j++) {
            const AsmOp *op = &ab->ops[j];
            if (op->in_idx < 0 || op->fixed == AK_CLASS || (op->cls == CLS_FP) != (bool)xmm) continue;
            int v = in->args[op->in_idx];
            if (reg_of(v) >= 0) dst[m] = op->fixed, src[m++] = reg_of(v);
        }
        int tmp = -1, c0 = xmm ? XMM14 : R10, c1 = xmm ? XMM15 : R11, sh = xmm ? 32 : 0;
        if (!(busy >> (c0 + sh) & 1)) tmp = c0;
        else if (!(busy >> (c1 + sh) & 1)) tmp = c1;
        asm_pmove(m, dst, src, xmm, tmp);
        for (int j = 0; j < n; j++) {
            const AsmOp *op = &ab->ops[j];
            if (op->in_idx < 0 || op->fixed == AK_CLASS || (op->cls == CLS_FP) != (bool)xmm) continue;
            int v = in->args[op->in_idx];
            if (reg_of(v) >= 0) continue;
            if (xmm) x_fload(op->fixed, spill_mem(v), 8);
            else x_load(op->fixed, spill_mem(v), 8, false);
        }
        free(dst), free(src);
    }
    for (int j = 0; j < n; j++) // spilled register inputs
        if (scratch_used[j] && ab->ops[j].in_idx >= 0) {
            int v = in->args[ab->ops[j].in_idx];
            if (ab->ops[j].cls == CLS_FP) x_fload(opreg[j], spill_mem(v), 8);
            else x_load(opreg[j], spill_mem(v), 8, false);
        }
    asm_emit(ab, opreg);
    for (int j = 0; j < n; j++) // spilled register outputs
        if (scratch_used[j] && ab->ops[j].out_idx >= 0 && live(outs[ab->ops[j].out_idx].dst)) def_done(outs[ab->ops[j].out_idx].dst, opreg[j]);
    // fixed outputs: the spilled ones first (their sources may be targets of the moves), then in parallel
    for (int j = 0; j < n; j++) {
        const AsmOp *op = &ab->ops[j];
        if (op->out_idx < 0 || op->fixed == AK_CLASS) continue;
        int d = outs[op->out_idx].dst;
        if (live(d) && reg_of(d) < 0) def_done(d, op->fixed);
    }
    for (int xmm = 0; xmm < 2; xmm++) {
        int *dst = xalloc(sizeof(int) * (size_t)(n + 1)), *src = xalloc(sizeof(int) * (size_t)(n + 1)), m = 0;
        for (int j = 0; j < n; j++) {
            const AsmOp *op = &ab->ops[j];
            if (op->out_idx < 0 || op->fixed == AK_CLASS || (op->cls == CLS_FP) != (bool)xmm) continue;
            int d = outs[op->out_idx].dst;
            if (live(d) && reg_of(d) >= 0) dst[m] = reg_of(d), src[m++] = op->fixed;
        }
        int sh = xmm ? 32 : 0, tmp = -1, c0 = xmm ? XMM14 : R10, c1 = xmm ? XMM15 : R11;
        if (!(ab->fixed_mask >> (c0 + sh) & 1)) tmp = c0;
        else if (!(ab->fixed_mask >> (c1 + sh) & 1)) tmp = c1;
        asm_pmove(m, dst, src, xmm, tmp);
        free(dst), free(src);
    }
    free(opreg);
    free(scratch_used);
}

static void gen_ins(Ins *in, int next) {
    int D = in->dst >= 0 ? reg_of(in->dst) : -1, W, A, l1, l2;
    XMem m;
    switch (in->op) {
    case OP_ENTRY: gen_entry(in); break;
    case OP_ASM: gen_asm(in); break;
    case OP_ASMOUT: break; // done by the OP_ASM before it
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
        // a and b are the same value held in dst's register (D >= 0: with everything spilled,
        // D, B and reg_of(a) are all -1 and must not be mistaken for that case)
        if (D >= 0 && D == B && reg_of(in->a) == D) W = D == RCX ? R10 : D;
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
        x_xorps_m(W, sign_mask(in->size)); // flip the sign bit
        def_done(in->dst, W);
        break;
    case OP_FSQRT:
        W = def_reg(in->dst, XMM15);
        if (in->b_mem) x_fop_rm(F_SQRT, W, copy_mem(in->m, R11), in->size);
        else if (reg_of(in->a) >= 0) x_fop_rr(F_SQRT, W, reg_of(in->a), in->size);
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
    case OP_LOAD: case OP_LOADV: // (a volatile load is the same single access)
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
    case OP_STORE: case OP_STOREV:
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
    case OP_CALL: case OP_CALLI: gen_call(in, false); break;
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
    case OP_SELECT: { // dst = cond ? x : y
        int x = in->args[0], y = in->args[1], xcc;
        if (in->a >= 0 && is_xmm(in->a)) xcc = float_compare(in);
        else int_compare(in), xcc = xcc_of(in->cc);
        // from here on the flags must survive: only mov, load and cmov
        W = D >= 0 ? D : R10;
        if (reg_of(x) >= 0 && W == reg_of(x) && x != y) { // dst already holds x: replace it when the condition fails
            if (reg_of(y) >= 0) x_cmov_rr(xcc ^ 1, W, reg_of(y));
            else x_cmov_rm(xcc ^ 1, W, spill_mem(y));
        } else {
            gp_get(W, y);
            if (reg_of(x) >= 0) x_cmov_rr(xcc, W, reg_of(x));
            else x_cmov_rm(xcc, W, spill_mem(x));
        }
        if (D < 0) def_done(in->dst, W);
        break;
    }
    case OP_RMW: {
        static const int alu[] = {[OP_ADD] = ALU_ADD, [OP_SUB] = ALU_SUB, [OP_AND] = ALU_AND, [OP_OR] = ALU_OR, [OP_XOR] = ALU_XOR};
        m = copy_mem(in->m, R11);
        if (in->b_imm) x_alu_mi(alu[in->cc], m, (int32_t)in->imm, in->size);
        else x_alu_mr(alu[in->cc], m, gp_use(in->a, R10), in->size);
        break;
    }
    case OP_VLOAD: case OP_VSTORE: case OP_VSPLAT: case OP_VADD: case OP_VSUB: case OP_VMUL: case OP_VAND: case OP_VOR:
    case OP_VXOR: case OP_VSHL: case OP_VSHR: case OP_VSAR: case OP_VMIN: case OP_VMAX: case OP_VFADD: case OP_VFSUB:
    case OP_VFMUL: case OP_VFDIV: case OP_VFSQRT: case OP_VREDUCE:
        gen_vec(in);
        break;
    case OP_SWITCH: {
        int idx = reg_of(in->a);
        if (in->imm != 0 || idx < 0) {
            if (idx >= 0) x_lea(R10, (XMem){idx, -1, 1, (int32_t)-in->imm, -1, -1});
            else {
                gp_get(R10, in->a);
                if (in->imm) x_alu_ri(ALU_SUB, R10, (int32_t)in->imm);
            }
            idx = R10;
        }
        x_alu_ri(ALU_CMP, idx, in->nargs);
        x_jcc(XAE, block_label[in->t1]);
        uint8_t *zeros = xalloc((size_t)in->nargs * 8);
        int sym = add_sym(NULL, SEC_RODATA, (int64_t)in->nargs * 8, 8, zeros);
        free(zeros);
        for (int i = 0; i < in->nargs; i++) {
            add_table_ref(sym, i * 8, in->args[i]);
            x_use_label(block_label[in->args[i]]);
        }
        x_lea(R11, sym_mem(sym));
        x_jmp_m((XMem){R11, idx, 8, 0, -1, -1});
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

static bool x86_gen_tail_call(Ins *call) { return gen_call(call, true); }

// ---------------------------------------------------------------- entry stub

// The kernel jumps here with argc at [rsp] and argv right after it.
static void x86_entry_stub(bool want_sp) {
    Module *M = &g_mod;
    if (want_sp) x_store(sym_mem(M->entry_sp_sym), RSP, 8);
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
}

// ---------------------------------------------------------------- relocations

// Every code reference is a 32-bit displacement relative to the end of its field.
static void x86_apply_reloc(uint8_t *field, const CodeReloc *r, int64_t field_addr, int64_t target) {
    int64_t v = target + r->addend - (field_addr + 4);
    if (v < INT32_MIN || v > INT32_MAX) fatal("program too large: reference out of range");
    for (int i = 0; i < 4; i++) field[i] = (uint8_t)((uint64_t)v >> (8 * i));
}

// ---------------------------------------------------------------- the target

const Target target_x86_64 = {
    .name = "x86_64",
    .nregs = {16, 16},
    .allocatable = {GP_ALLOCATABLE, XMM_ALLOCATABLE},
    .callee_saved = {GP_CALLEE_SAVED, 0},
    .gp_order = gp_order,
    .ngp_order = 13,
    .ret_reg = {RAX, 0},
    .classify_args = x86_classify_args,
    .forms = TF_SELECT | TF_TEST_CC | TF_LOAD_OPERAND | TF_RMW | TF_SWITCH,
    .vec_ok = x86_vec_ok,
    .clobbers = x86_clobbers,
    .ra_def = x86_ra_def,
    .ra_hints = x86_ra_hints,
    .frame_layout = x86_frame_layout,
    .prologue = prologue,
    .cfi_switch = cfi_switch,
    .gen_ins = gen_ins,
    .gen_tail_call = x86_gen_tail_call,
    .entry_stub = x86_entry_stub,
    .reset_labels = x_reset_labels,
    .new_label = x_new_label,
    .bind_label = x_bind,
    .align_code = x_align,
    .prune_labels = x_prune_labels,
    .loop_align = 16,
    .loop_align_max_pad = 10,
    .apply_reloc = x86_apply_reloc,
    .elf_machine = 62,                 // EM_X86_64
    .macho_cputype = 0x01000007,       // CPU_TYPE_X86_64
    .macho_cpusubtype = 3,             // CPU_SUBTYPE_X86_64_ALL
    .macho_thread_flavor = 4,          // x86_THREAD_STATE64
    .macho_thread_count = 42,          // 21 64-bit registers
    .macho_pc_index = 16,              // rip
    .page_size = {4096, 4096},
    .dwarf_sp = 7,                     // rsp
    .dwarf_ra = 16,                    // the return-address column
    .entry_cfa_offset = 8,             // the call pushed the return address
    .ra_on_stack = true,
};
