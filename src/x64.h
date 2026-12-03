// Magnesium compiler - x86-64 instruction encoder interface (used by the x86-64 target, x86_64.c).
#ifndef X64_H
#define X64_H

#include "magnesium.h"

enum { RAX, RCX, RDX, RBX, RSP, RBP, RSI, RDI, R8, R9, R10, R11, R12, R13, R14, R15 };

// x86 condition codes (the low nibble of Jcc / SETcc opcodes)
enum { XO, XNO, XB, XAE, XE, XNE, XBE, XA, XS, XNS, XP, XNP, XL, XGE, XLE, XG };

// ALU operations, numbered as in the opcode map
enum { ALU_ADD = 0, ALU_OR = 1, ALU_AND = 4, ALU_SUB = 5, ALU_XOR = 6, ALU_CMP = 7 };
enum { SH_SHL = 4, SH_SHR = 5, SH_SAR = 7 };
// scalar SSE operations (second opcode byte)
enum { F_SQRT = 0x51, F_ADD = 0x58, F_MUL = 0x59, F_SUB = 0x5C, F_DIV = 0x5E };

// Machine-level memory operand: [base + index*scale + disp], or RIP-relative
// to a data symbol / function when base < 0.
typedef struct {
    int base, index, scale;
    int32_t disp;
    int sym, fn;
} XMem;

// The listing goes to g_asm when g_listing is set; with g_strict_asm (--strict-asm) it spells
// out jump sizes and prefixes names, so that NASM reassembles it to the same bytes.
void x_comment(const char *fmt, ...) PRINTF(1, 2);

// function-local labels
void x_reset_labels(void);
int x_new_label(void);
void x_bind(int label);
void x_prune_labels(size_t from);

void x_mov_rr(int d, int s);
void x_mov_ri(int d, int64_t imm);
void x_load(int d, XMem m, int size, bool sign);
void x_store(XMem m, int s, int size);
void x_store_imm(XMem m, int32_t imm, int size);
void x_lea(int d, XMem m);
void x_alu_rr(int op, int d, int s);
void x_alu_ri(int op, int d, int32_t imm);
void x_alu_rm(int op, int d, XMem m);
void x_test_rr(int a, int b);
void x_test_mr(XMem m, int r);
void x_imul_rr(int d, int s);
void x_imul_rm(int d, XMem m);
void x_imul_rri(int d, int s, int32_t imm);
void x_neg(int r);
void x_not(int r);
void x_shift_ri(int kind, int r, int n);
void x_shift_cl(int kind, int r);
void x_cqo(void);
void x_cdq(void);
void x_div(int r, bool sign, int size);
void x_mul1(int r, bool sign); // rdx:rax = rax * r
void x_ext(int d, int s, int size, bool sign);
void x_setcc(int xcc, int r);
void x_movzx8(int d, int s);
void x_jmp(int label);
void x_jmp_fn(int fn);
void x_use_label(int label);
void x_jcc(int xcc, int label);
void x_call_fn(int fn);
void x_call_r(int r);
void x_jmp_r(int r);
void x_ret(void);
void x_push(int r);
void x_pop(int r);
void x_syscall(void);
void x_ud2(void);
void x_rep_movsb(void);
void x_rep_stosb(void);

void x_fmov_rr(int d, int s);
void x_fload(int d, XMem m, int size);
void x_fstore(XMem m, int s, int size);
void x_fop_rr(int fop, int d, int s, int size);
void x_fop_rm(int fop, int d, XMem m, int size);
void x_ucomi_rr(int a, int b, int size);
void x_ucomi_rm(int a, XMem m, int size);
void x_cvtsi2f(int d, int s, int size);
void x_cvttf2si(int d, int s, int size);
void x_cvtf2f(int d, int s, int from_size);
void x_xorps(int d, int s);
void x_movq_xr(int x, int r);
void x_movq_rx(int r, int x);
void x_movups_load(int d, XMem m);
void x_movups_store(XMem m, int s);

// SSE2 packed forms: [pfx] 0F opc with a register / memory source (+ imm8); shifts 66 0F opc /ext ib
void x_vrr(int pfx, int opc, int d, int s, const char *name);
void x_vrm(int pfx, int opc, int d, XMem m, const char *name);
void x_vrri(int pfx, int opc, int d, int s, int imm, const char *name);
void x_vrmi(int pfx, int opc, int d, XMem m, int imm, const char *name);
void x_vshift(int opc, int ext, int r, int imm, const char *name);
void x_movd_xr(int x, int r);
void x_movd_rx(int r, int x);

void x_mov_ri_keepflags(int d, int64_t imm);
void x_cmov_rr(int xcc, int d, int s);
void x_cmov_rm(int xcc, int d, XMem m);
void x_test_ri(int r, int32_t imm);                    // only the zero flag is meaningful afterwards
void x_test_mi(XMem m, int32_t imm, int size);
void x_alu_mr(int op, XMem m, int r, int size);        // [m] op= r
void x_alu_mi(int op, XMem m, int32_t imm, int size);  // [m] op= imm
void x_alu_rm_sized(int op, int r, XMem m, int size);  // r op [m], `size` bytes wide
void x_jmp_m(XMem m);
void x_xorps_m(int d, XMem m);
void x_align(int boundary, int max);

// The inline assembler's generic instruction (x64asm.c): see x_generic in x64.c.
typedef struct {
    uint8_t pfx[4];   // legacy prefixes, in order
    int npfx;
    int w;            // REX.W
    bool force_rex;   // byte register spl, bpl, sil or dil
    uint8_t opc[3];   // opcode bytes
    int nopc;
    int opreg;        // register added to the last opcode byte (push r, bswap, ...), or -1
    int reg;          // ModRM.reg: register or /digit; -1 = no ModRM
    int rm;           // ModRM.rm register (when m is NULL), -1 = none
    const XMem *m;    // memory operand (base -1: [index*scale+disp32])
    int64_t imm;
    int imm_size;
} XGeneric;
void x_generic(const XGeneric *g, const char *text);
const char *x_mem_text(XMem m);
const char *x_reg_name(int r, int size); // size 1, 2, 4, 8; 16 = xmm

#endif
