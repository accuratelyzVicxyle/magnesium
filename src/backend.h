// Magnesium compiler - declarations shared by the target-independent parts of the back end
// (back.c, opt.c, regalloc.c). Targets include only target.h.
#ifndef BACKEND_H
#define BACKEND_H

#include "target.h"

#define POPCNT(x) __builtin_popcountll(x)
#define CTZ(x) __builtin_ctzll(x)

// ---- opt.c: CFG analyses, valid after the call that builds them
extern int *pred_off, *pred_list; // predecessors of block b: pred_list[pred_off[b] .. pred_off[b + 1])
int npreds(int b);
void build_preds(void);
void cleanup_cfg(void);

// Natural loops. loops[] is sorted innermost first.
typedef struct {
    int header, pre; // pre: the block outside the loop whose only successor is the header
    int parent, depth;
    int *blocks, nblocks;
} Loop;
extern Loop *loops;
extern int nloops;
bool in_loop(int l, int b);
bool block_dominates(int a, int b); // valid after build_loops()
void build_loops(bool preheaders);

void ins_remove(Block *b, int i);
void ins_insert(Block *b, int i, Ins in);
bool rematerializable(Ins *d);
void dump_ir(const char *when);

// ---- opt.c: the passes
void find_noreturn(void); // whole program: Func.noreturn
void inline_all(void);    // whole program: inlining, callees first, then Func.refs again
void optimize(void);      // per function, up to register allocation
void layout_blocks(void); // per function, after allocation; needs build_loops()

// ---- vectorize.c
bool vectorize(void); // per function, inside optimize(); true: it changed the code

// ---- regalloc.c
void liveness(void);
bool dead_code(void);
bool allocate(bool allow_remat); // true: it rewrote the code (rematerialization), run again
void remove_noop_moves(void);

#endif
