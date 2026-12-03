// Magnesium compiler - back end driver: IR -> machine code for the selected target.
//
// backend_run(): which functions are reachable, which never return, inlining (opt.c),
// then for every function gen_func(): the optimizer (opt.c), register allocation
// (regalloc.c), block layout, tail calls, the frame (shrink-wrapping), and the walk over
// the blocks that hands each instruction to the target's instruction selection.
// Everything machine-specific is behind `T` (target.h): x86_64.c, aarch64.c.
#include "backend.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int g_target_arch = ARCH_X86_64;
const Target *T = &target_x86_64;

void target_select(void) { T = g_target_arch == ARCH_AARCH64 ? &target_aarch64 : &target_x86_64; }

// ---------------------------------------------------------------- shared code-generation state

Func *F;
int *block_label;
// Shrink-wrapping: when the paths from the entry to some `return` need neither
// the callee-saved registers nor the stack frame, the prologue is not emitted
// at the function's start but where control first enters code that does need
// them. in_frame tells the code generator which kind of code it is emitting.
bool in_frame;
bool has_calls;
static bool may_tail_call; // no address of a local can outlive the frame

// Jump-table entries waiting for the code offsets of their target blocks.
typedef struct {
    int sym, off, block;
} TableRef;
static TableRef *table_refs;
static int ntable_refs;

void add_table_ref(int sym, int off, int block) {
    TableRef t = {sym, off, block};
    PUSH(table_refs, ntable_refs, t);
}

static Map fconst_pool;

int fconst_sym(double v, int size) {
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
    return (int)id - 1;
}

// ---------------------------------------------------------------- one function

static bool live(int v) { return v >= 0 && F->vregs[v].end >= 0; }

static bool vreg_needs_frame(int v) {
    VReg *r = &F->vregs[v];
    return r->reg < 0 || (T->callee_saved[r->cls] & RBIT(r->reg));
}

// The packed mask (target.h) of the callee-saved registers.
static uint64_t callee_saved_mask(void) {
    return T->callee_saved[CLS_GP] | (uint64_t)T->callee_saved[CLS_FP] << RMASK_FP_SHIFT;
}

// Does the block use the stack frame or a callee-saved register?
static bool block_needs_frame(Block *b) {
    for (int i = 0; i < b->n; i++) {
        Ins *in = &b->ins[i];
        if (in->op == OP_ASM) { // fixed registers of an asm block that the function must save
            const AsmBlock *ab = &g_mod.asms[in->imm];
            if ((ab->fixed_mask & callee_saved_mask()) || ab->clobbers_lr) return true;
        }
        if ((in->op == OP_CALL || in->op == OP_CALLI) && !in->sign) return true; // (sign: a tail call, see gen_func)
        if (in->m.slot >= 0 || in->m2.slot >= 0) return true;
        int *u, nu = ins_uses(in, &u);
        for (int j = 0; j < nu; j++)
            if (vreg_needs_frame(u[j])) return true;
        if (live(in->dst) && vreg_needs_frame(in->dst)) return true;
        if (in->op == OP_ENTRY)
            for (int j = 0; j < in->nargs; j++)
                if (live(in->args[j]) && vreg_needs_frame(in->args[j])) return true;
    }
    return false;
}

// Inline assembly: every operand whose register the compiler chooses (`reg`, `freg`) gets a vreg
// of its own, copied from the value just before the block and to the result just after it, so
// that the allocator can give it a register like any other short-lived value and keep it apart
// from the block's other registers (regalloc.c, OP_ASM).
static int asm_temp(int cls) {
    VReg r = {0};
    r.cls = (uint8_t)cls;
    r.reg = r.hint_reg = r.hint_vreg = r.spill_slot = -1;
    PUSH(F->vregs, F->nvregs, r);
    return F->nvregs - 1;
}

static void asm_prepare(void) {
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            if (b->ins[i].op != OP_ASM) continue;
            const AsmBlock *ab = &g_mod.asms[b->ins[i].imm];
            int *tmp = xalloc(sizeof(int) * (size_t)(ab->nops + 1));
            int *args = xalloc(sizeof(int) * (size_t)(b->ins[i].nargs + 1)); // (the array may be shared with inlined copies)
            memcpy(args, b->ins[i].args, sizeof(int) * (size_t)b->ins[i].nargs);
            b->ins[i].args = args;
            for (int j = 0; j < ab->nops; j++) {
                const AsmOp *op = &ab->ops[j];
                tmp[j] = -1;
                if (op->fixed != AK_CLASS || op->dir == AD_CONST || op->in_idx < 0) continue;
                Ins mv = mk_ins(OP_MOV);
                mv.dst = tmp[j] = asm_temp(op->cls);
                mv.a = b->ins[i].args[op->in_idx];
                mv.file = b->ins[i].file, mv.line = b->ins[i].line;
                ins_insert(b, i, mv);
                i++;
                b->ins[i].args[op->in_idx] = tmp[j];
            }
            int after = i + 1 + ab->nout;
            for (int j = 0; j < ab->nops; j++) {
                const AsmOp *op = &ab->ops[j];
                if (op->fixed != AK_CLASS || op->dir == AD_CONST || op->out_idx < 0) continue;
                Ins *out = &b->ins[i + 1 + op->out_idx];
                Ins mv = mk_ins(OP_MOV);
                mv.dst = out->dst;
                mv.a = out->dst = tmp[j] >= 0 ? tmp[j] : asm_temp(op->cls);
                mv.file = out->file, mv.line = out->line;
                ins_insert(b, after++, mv);
            }
            i = after - 1;
            free(tmp);
        }
    }
}

static void gen_func(void) {
    optimize();
    if (g_mod.nasms) asm_prepare();
    for (int round = 0;; round++) {
        liveness();
        dead_code();
        if (!allocate(round < 2)) break;
    }
    remove_noop_moves();
    build_loops(false);
    if (!opt_off("layout")) layout_blocks();
    dump_ir("allocated");

    // tail calls: `return f(...)` can leave through a jump when nothing of our frame is still needed
    may_tail_call = !g_debug && !opt_off("tail");
    for (int k = 0; k < F->norder && may_tail_call; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++)
            if (b->ins[i].op == OP_LEA && b->ins[i].m.slot >= 0) may_tail_call = false; // a local's address is around
    }
    has_calls = false;
    for (int k = 0; k < F->norder; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            if (in->op != OP_CALL && in->op != OP_CALLI) continue;
            Ins *ret = i + 1 < b->n ? &b->ins[i + 1] : NULL;
            // the value returned must be the call's result, untouched: the same vreg, or two vregs
            // that both live in the result register
            bool tail = may_tail_call && ret && ret->op == OP_RET && !ret->b_imm;
            if (tail && ret->a >= 0 && ret->a != in->dst) {
                int home = in->dst >= 0 ? F->vregs[in->dst].reg : -1;
                tail = in->dst >= 0 && F->vregs[in->dst].cls == F->vregs[ret->a].cls && home == F->vregs[ret->a].reg &&
                       home == T->ret_reg[F->vregs[in->dst].cls];
            }
            if (tail) {
                int *where = xalloc(sizeof(int) * (size_t)(in->nargs + 1)), saved = stack_arg_bytes;
                classify_args(in->args, in->nargs, where);
                stack_arg_bytes = saved;
                for (int j = 0; j < in->nargs; j++)
                    if (where[j] < 0) tail = false;
                free(where);
            }
            in->sign = tail; // (the field has no other meaning for calls)
            if (!tail) has_calls = true;
        }
    }
    uint64_t asm_fixed = 0; // registers inline assembly destroys: the callee-saved ones among them are saved
    for (int k = 0; k < F->norder && g_mod.nasms; k++) {
        Block *b = &F->blocks[F->order[k]];
        for (int i = 0; i < b->n; i++)
            if (b->ins[i].op == OP_ASM) {
                asm_fixed |= g_mod.asms[b->ins[i].imm].fixed_mask;
                if (g_mod.asms[b->ins[i].imm].clobbers_lr) has_calls = true; // (the link register is saved then)
            }
    }

    // the frame, laid out by the target: the registers it has to save, the stack slots
    uint32_t used_regs[2] = {0, 0};
    for (int v = 0; v < F->nvregs; v++)
        if (F->vregs[v].end >= 0 && F->vregs[v].reg >= 0) used_regs[F->vregs[v].cls] |= RBIT(F->vregs[v].reg);
    used_regs[CLS_GP] |= (uint32_t)asm_fixed & T->callee_saved[CLS_GP];
    used_regs[CLS_FP] |= (uint32_t)(asm_fixed >> RMASK_FP_SHIFT) & T->callee_saved[CLS_FP];
    bool has_frame = T->frame_layout(used_regs);

    // shrink-wrapping: which blocks run with the frame set up?
    bool wrap = false;
    char *framed = xalloc((size_t)F->nblocks + 1);
    build_preds();
    if (has_frame) {
        for (int k = 0; k < F->norder; k++) framed[F->order[k]] = block_needs_frame(&F->blocks[F->order[k]]);
        for (bool changed = true; changed;) { // once set up, the frame stays until the function returns
            changed = false;
            for (int k = 0; k < F->norder; k++) {
                int bid = F->order[k];
                for (int p = pred_off[bid]; p < pred_off[bid + 1] && !framed[bid]; p++)
                    if (framed[pred_list[p]]) framed[bid] = 1, changed = true;
            }
        }
        wrap = !framed[F->order[0]] && !opt_off("wrap");
        bool free_return = false;
        for (int k = 0; k < F->norder && wrap; k++) {
            int bid = F->order[k];
            Block *b = &F->blocks[bid];
            if (!framed[bid]) {
                if (b->ins[b->n - 1].op == OP_RET) free_return = true;
                continue;
            }
            int from_free = 0, from_framed = 0;
            for (int p = pred_off[bid]; p < pred_off[bid + 1]; p++)
                if (framed[pred_list[p]]) from_framed++;
                else from_free++;
            if (from_free && from_framed) {
                // The block would need two versions of its entry. If the frameless ways in are cold
                // blocks that only jump here (the stubs of failed checks sharing one handler), those
                // set up the frame instead.
                for (int p = pred_off[bid]; p < pred_off[bid + 1]; p++) {
                    int q = pred_list[p];
                    Block *qb = &F->blocks[q];
                    if (framed[q]) continue;
                    if (qb->cold && qb->ins[qb->n - 1].op == OP_JMP && q != F->order[0]) framed[q] = 2;
                    else wrap = false;
                }
                if (wrap) k = -1, free_return = false; // start over: the newly framed blocks need the same check
            }
        }
        if (!free_return) wrap = false;
    }
    int *loop_head = xalloc(sizeof(int) * (size_t)(F->nblocks + 1)); // innermost loop (+1) a block is the head of
    for (int l = 0; l < nloops; l++) {
        bool innermost = true;
        for (int o = 0; o < nloops; o++)
            if (loops[o].parent == l) innermost = false;
        if (innermost) loop_head[loops[l].header] = l + 1;
    }

    T->reset_labels();
    block_label = xalloc(sizeof(int) * (size_t)(F->nblocks + 1));
    for (int i = 0; i < F->nblocks; i++) block_label[i] = T->new_label();
    F->code_off = code_pos();
    F->cfi_first = g_ncfi;
    asm_text("\n%s:", asm_fn_name(F->id));
    size_t listing_start = g_asm.len;
    note_line(F->file, F->line);
    in_frame = !wrap;
    if (has_frame && !wrap) T->prologue();
    for (int k = 0; k < F->norder; k++) {
        int bid = F->order[k];
        Block *b = &F->blocks[bid];
        if (k > 0) {
            // the head of an innermost loop starts on a T->loop_align boundary (unless the padding would run on every iteration)
            if (loop_head[bid] && !b->cold && !in_loop(loop_head[bid] - 1, F->order[k - 1]) && T->loop_align && !opt_off("align"))
                T->align_code(T->loop_align, T->loop_align_max_pad);
            T->bind_label(block_label[bid]);
        }
        b->code_off = code_pos() - F->code_off;
        if (wrap) {
            in_frame = framed[bid];
            bool starts_frame = in_frame && npreds(bid) > 0 && !framed[pred_list[pred_off[bid]]];
            if (starts_frame) T->cfi_switch(0), T->prologue();
            else T->cfi_switch(in_frame);
        }
        int next = k + 1 < F->norder ? F->order[k + 1] : -1;
        for (int i = 0; i < b->n; i++) {
            Ins *in = &b->ins[i];
            note_line(in->file, in->line);
            if ((in->op == OP_CALL || in->op == OP_CALLI) && in->sign && T->gen_tail_call(in)) {
                i++; // the `ret` that followed
                continue;
            }
            T->gen_ins(in, next);
        }
    }
    F->code_len = code_pos() - F->code_off;
    F->cfi_count = g_ncfi - F->cfi_first;
    for (int i = 0; i < ntable_refs; i++) { // jump tables hold absolute addresses of blocks
        DataReloc r = {table_refs[i].sym, table_refs[i].off, -1, F->id, F->blocks[table_refs[i].block].code_off};
        PUSH(g_mod.drelocs, g_mod.ndrelocs, r);
    }
    ntable_refs = 0;
    T->prune_labels(listing_start);
    for (int k = 0; k < F->nblocks; k++) free(F->blocks[k].live_in), F->blocks[k].live_in = NULL;
    free(block_label);
    free(framed);
    free(loop_head);
}

// ---------------------------------------------------------------- the whole program

void backend_run(bool want_asm) {
    Module *M = &g_mod;
    target_select();
    g_listing = want_asm;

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
    find_noreturn();
    inline_all();
    ROOT(M->main_fn);
    ROOT(M->exit_fn);
    for (int i = 0; i < M->ndrelocs; i++) ROOT(M->drelocs[i].target_fn);
    while (sp) {
        Func *f = M->funcs[stack[--sp]];
        for (int i = 0; i < f->nrefs; i++) ROOT(f->refs[i]);
    }

    // Does reachable code read the runtime's `rt_entry_sp`? Then the stub stores the initial
    // stack pointer there (std/core finds the environment through it); otherwise it does not.
    bool want_sp = false;
    for (int i = 0; i < M->nfuncs && M->entry_sp_sym >= 0 && !want_sp; i++) {
        Func *f = M->funcs[i];
        if (!f->reachable) continue;
        for (int k = 0; k < f->norder && !want_sp; k++) {
            Block *b = &f->blocks[f->order[k]];
            for (int j = 0; j < b->n; j++)
                if (b->ins[j].m.sym == M->entry_sp_sym || b->ins[j].m2.sym == M->entry_sp_sym) want_sp = true;
        }
    }

    // the entry stub comes first in the code
    asm_text("_start:");
    T->entry_stub(want_sp);

    for (int i = 0; i < M->nfuncs; i++) {
        if (!M->funcs[i]->reachable) continue;
        F = M->funcs[i];
        gen_func();
    }
}
