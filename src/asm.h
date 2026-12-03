// Magnesium compiler - inline assembly: what asm.c shares with the two inline assemblers
// (x64asm.c, a64asm.c). Included by those three files only.
#ifndef ASM_H
#define ASM_H

#include "target.h"

enum { AT_END, AT_IDENT, AT_NUM, AT_PUNCT, AT_OP, AT_FLT };

typedef struct {
    int kind;
    int col;        // offset in the line
    char text[48];  // AT_IDENT, lower case
    char orig[48];  // ... as written
    uint64_t num;   // AT_NUM
    double fval;    // AT_FLT (a decimal number with a fraction or exponent)
    bool neg_ok;    // AT_NUM from a constant operand (its value is a full 64-bit pattern)
    int ch;         // AT_PUNCT
    int op;         // AT_OP: the operand (index into AsmBlock.ops)
    char mod;       // AT_OP: register modifier (0 = none)
} AsmTok;

typedef struct {
    const char *name;
    int line;   // the line it is defined on
    int target; // the target's label (emit mode)
} AsmLabel;

#define ASM_MAX_TOKS 64

typedef struct {
    AsmBlock *ab;
    bool emit;        // false: only check (stand-in registers, nothing kept)
    int *opreg;       // the register of each operand
    int *numbered;    // operand index of `{N}`
    int nnumbered;
    const AsmLine *line;
    AsmTok toks[ASM_MAX_TOKS];
    int ntoks, pos;
    AsmLabel *labels;
    int nlabels;
} AsmCtx;

typedef struct {
    const char *comment;                                  // comment marker
    void (*line)(AsmCtx *cx);                             // assemble the instruction at cx->pos
    bool (*reg_name)(const char *name, int *cls, int *reg);
    const char *(*reserved)(int cls, int reg);            // why it cannot be an operand/clobber
    const char *(*reg_str)(int cls, int reg);             // its 64-bit / full name
    int (*standin)(int cls, uint64_t used);               // a register for checking, not in `used` (packed)
} AsmArchOps;

extern const AsmArchOps asm_x64_ops, asm_a64_ops;

NORETURN void asm_error(AsmCtx *cx, int col, const char *fmt, ...) PRINTF(3, 4);
void asm_tokenize(AsmCtx *cx, const char *comment);
AsmTok *asm_peek(AsmCtx *cx);
AsmTok *asm_next(AsmCtx *cx);
bool asm_punct(AsmCtx *cx, int ch);
void asm_expect(AsmCtx *cx, int ch);
const char *asm_found(const AsmTok *t);
int asm_label_ref(AsmCtx *cx, const AsmTok *t); // index into cx->labels, or -1

#endif
