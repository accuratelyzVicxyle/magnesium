// Magnesium compiler - AArch64 (ARM64) instruction encoder interface.
//
// Every a_* function appends one 32-bit instruction (or, for a_mov_imm, a short
// sequence) to the shared code buffer and, when the listing is on, the matching
// line of GNU/LLVM-syntax assembly. The encoder knows nothing about the IR or
// about relocations: an instruction that refers to a symbol is emitted with a
// zero field (its listing names the symbol) and the caller records the
// relocation at the offset a_pos() returned before the call.
#ifndef A64_H
#define A64_H

#include "target.h" // the code buffer and listing services (code.c)

// General registers: 0..30 are x0..x30 (w0..w30 in 32-bit operations).
// Register field 31 means either the zero register or the stack pointer,
// depending on the instruction; the encoder takes A_ZR or A_SP explicitly and
// rejects the one an instruction cannot use.
enum { A_IP0 = 16, A_IP1 = 17, A_PR = 18, A_FP = 29, A_LR = 30, A_ZR = 31, A_SP = 32 };

// Condition codes, numbered as in the encoding (cc ^ 1 is the opposite one).
enum { A_EQ, A_NE, A_HS, A_LO, A_MI, A_PL, A_VS, A_VC, A_HI, A_LS, A_GE, A_LT, A_GT, A_LE, A_AL, A_NV };

enum { A_LSL, A_LSR, A_ASR, A_ROR };                                      // shift types
enum { A_UXTB, A_UXTH, A_UXTW, A_UXTX, A_SXTB, A_SXTH, A_SXTW, A_SXTX }; // extend types

enum { A_ADD, A_ADDS, A_SUB, A_SUBS };                                    // add/sub (op<<1 | S)
enum { A_AND, A_ORR, A_EOR, A_ANDS, A_BIC, A_ORN, A_EON, A_BICS };       // logical (opc | N<<2)
enum { A_MOVN = 0, A_MOVZ = 2, A_MOVK = 3 };                              // move wide (opc)
enum { A_SBFM, A_BFM, A_UBFM };                                           // bitfield (opc)
enum { A_CSEL, A_CSINC, A_CSINV, A_CSNEG };                               // conditional select
enum { A_RBIT, A_REV16, A_REV32, A_REV, A_CLZ, A_CLS };                   // one-source data processing

// Loads and stores: what happens to the register.
enum {
    A_ST,   // store
    A_LD,   // load, zero-extended (w register for sizes 1, 2, 4; x for 8; FP: b/h/s/d/q)
    A_LDSX, // load sign-extended into an x register (sizes 1, 2, 4)
    A_LDSW, // load sign-extended into a w register (sizes 1, 2)
};
enum { A_OFF, A_PRE, A_POST }; // load/store pair addressing

// Scalar floating point. `fsz` is 2 (half: conversions only), 4 (single), 8 (double).
enum { A_FMUL, A_FDIV, A_FADD, A_FSUB, A_FMAX, A_FMIN, A_FMAXNM, A_FMINNM, A_FNMUL };    // two-source opcode
enum { A_FMOV1, A_FABS, A_FNEG, A_FSQRT, A_FRINTN = 8, A_FRINTP, A_FRINTM, A_FRINTZ, A_FRINTA,
       A_FRINTX = 14, A_FRINTI };                                                     // one-source opcode
enum { A_SCVTF, A_UCVTF, A_FCVTZS, A_FCVTZU, A_FCVTNS, A_FCVTNU, A_FCVTPS, A_FCVTPU, A_FCVTMS,
       A_FCVTMU, A_FCVTAS, A_FCVTAU };                                                // int <-> float
enum { A_FMADD, A_FMSUB, A_FNMADD, A_FNMSUB };

// Advanced SIMD (NEON) vector arrangements.
enum { A_8B, A_16B, A_4H, A_8H, A_2S, A_4S, A_1D, A_2D };
// Three-register vector operations (same arrangement for all three).
enum {
    A_VADD, A_VSUB, A_VMUL, A_VMLA, A_VMLS, A_VAND, A_VORR, A_VEOR, A_VBIC, A_VORN, A_VBSL, A_VBIT, A_VBIF,
    A_VCMEQ, A_VCMGT, A_VCMGE, A_VCMHI, A_VCMHS, A_VSMAX, A_VSMIN, A_VUMAX, A_VUMIN, A_VADDP,
    A_VFADD, A_VFSUB, A_VFMUL, A_VFDIV, A_VFMAX, A_VFMIN, A_VFMAXNM, A_VFMINNM, A_VFMLA, A_VFMLS, A_VFADDP,
    A_VFCMEQ, A_VFCMGE, A_VFCMGT, A_VSSHL, A_VUSHL, A_VZIP1, A_VZIP2, A_VUZP1, A_VUZP2, A_VTRN1, A_VTRN2,
    A_VOP3_COUNT
};
// Two-register vector operations.
enum { A_VNEG, A_VABS, A_VNOT, A_VCNT, A_VFNEG, A_VFABS, A_VFSQRT, A_VSCVTF, A_VUCVTF, A_VFCVTZS, A_VFCVTZU,
       A_VREV64, A_VCMEQ0, A_VOP2_COUNT };
// Across-lanes reductions to a scalar.
enum { A_VADDV, A_VSMAXV, A_VSMINV, A_VUMAXV, A_VUMINV, A_VFMAXV, A_VFMINV, A_VFMAXNMV, A_VFMINNMV };

int a_pos(void);
const char *a_xname(int r, int sz); // listing name of a general register ("x3", "wzr", "sp")

// ---- labels (function-local; branch fields are patched when the label is bound)
void a_reset_labels(void);
void a_set_label_scope(int scope);  // labels print as .L<scope>_<n> (scope >= 0) or .L<n>
int a_new_label(void);
void a_bind(int label);              // also writes ".L<n>:" to the listing
void a_use_label(int label);         // keep its listing line (a jump-table entry refers to it)
int a_label_pos(int label);          // code offset, or -1 while unbound
void a_prune_labels(size_t from);    // drop listing lines of labels nothing branches to
void a_align(int boundary, int max); // nop padding

// ---- immediates
bool a_addsub_imm_ok(int64_t imm);                       // imm12, optionally shifted by 12
bool a_bitmask_imm(uint64_t imm, int sz, uint32_t *enc); // logical immediate: enc = N:immr:imms
bool a_ldst_off_ok(int size, int64_t off);               // unsigned scaled imm12 or signed unscaled imm9
bool a_fmov_imm_ok(double v, int *imm8);                 // fmov #imm (8-bit float)
int a_mov_imm_len(int sz, uint64_t imm);                 // instructions a_mov_imm needs

// ---- integer data processing (sz = 4: w registers, 8: x registers)
void a_addsub_imm(int op, int sz, int d, int n, uint32_t imm12, bool lsl12);
void a_addsub_ri(int op, int sz, int d, int n, int64_t imm); // any a_addsub_imm_ok value, negative flips the op
void a_addsub_rr(int op, int sz, int d, int n, int m, int shift, int amount);
void a_addsub_ext(int op, int sz, int d, int n, int m, int ext, int amount);
void a_adc(bool sub, bool setflags, int sz, int d, int n, int m);
void a_logic_ri(int op, int sz, int d, int n, uint64_t imm); // op A_AND..A_ANDS; must be a bitmask immediate
void a_logic_rr(int op, int sz, int d, int n, int m, int shift, int amount);
void a_mov_rr(int sz, int d, int s);                         // also to/from sp
void a_movw(int opc, int sz, int d, uint32_t imm16, int shift);
void a_mov_imm(int sz, int d, uint64_t imm);                 // shortest movz/movn/orr/movk sequence
void a_bitfield(int opc, int sz, int d, int n, int immr, int imms);
void a_lsl_ri(int sz, int d, int n, int sh);
void a_lsr_ri(int sz, int d, int n, int sh);
void a_asr_ri(int sz, int d, int n, int sh);
void a_ror_ri(int sz, int d, int n, int sh);
void a_extr(int sz, int d, int n, int m, int lsb);
void a_sxt(int sz, int d, int n, int from);                  // sxtb/sxth/sxtw: from = 1, 2, 4 bytes
void a_uxt(int d, int n, int from);                          // uxtb/uxth (w registers): from = 1, 2
void a_ubfx(int sz, int d, int n, int lsb, int width);
void a_sbfx(int sz, int d, int n, int lsb, int width);
void a_ubfiz(int sz, int d, int n, int lsb, int width);
void a_sbfiz(int sz, int d, int n, int lsb, int width);
void a_bfi(int sz, int d, int n, int lsb, int width);
void a_bfxil(int sz, int d, int n, int lsb, int width);
void a_shift_rr(int kind, int sz, int d, int n, int m);     // lslv/lsrv/asrv/rorv
void a_div(bool sign, int sz, int d, int n, int m);
void a_madd(bool sub, int sz, int d, int n, int m, int a);  // d = a +/- n*m
void a_mul(int sz, int d, int n, int m);
void a_mneg(int sz, int d, int n, int m);
void a_mull(bool sign, bool sub, int d, int n, int m, int a); // smaddl/umaddl/smsubl/umsubl: x = x +/- w*w
void a_mulh(bool sign, int d, int n, int m);                // smulh/umulh
void a_dp1(int op, int sz, int d, int n);
void a_csel(int op, int sz, int d, int n, int m, int cc);
void a_cset(int sz, int d, int cc);
void a_csetm(int sz, int d, int cc);
void a_cinc(int sz, int d, int n, int cc);
void a_cneg(int sz, int d, int n, int cc);
void a_ccmp_rr(bool cmn, int sz, int n, int m, int nzcv, int cc);
void a_ccmp_ri(bool cmn, int sz, int n, int imm5, int nzcv, int cc);
void a_adr_label(int d, int label);
void a_adr(int d, int32_t rel);                             // pc-relative, +-1 MiB
void a_adrp_sym(int d, const char *sym);                    // page field 0: caller relocates
void a_add_lo12_sym(int d, int n, const char *sym);         // add d, n, #:lo12:sym (field 0)

// ---- loads and stores (size in bytes; fp selects b/h/s/d/q registers)
void a_ldst(int kind, int size, bool fp, int t, int base, int64_t off); // fatal unless a_ldst_off_ok
void a_ldst_idx(int kind, int size, bool fp, int t, int base, int64_t off, bool pre); // pre/post index, imm9
void a_ldst_reg(int kind, int size, bool fp, int t, int base, int index, int ext, bool shift);
void a_ldst_lit(int kind, int size, bool fp, int t, int label);  // ldr (literal); sizes 4, 8 (16 for fp)
void a_ldst_lo12_sym(int kind, int size, bool fp, int t, int base, const char *sym); // [base, #:lo12:sym]
void a_ldp(bool load, int size, bool fp, int t1, int t2, int base, int off, int mode);
void a_ldpsw(int t1, int t2, int base, int off, int mode);

// ---- branches
void a_b(int label);
void a_bl_label(int label);
void a_bcond(int cc, int label);
void a_cbz(bool nz, int sz, int t, int label);
void a_tbz(bool nz, int t, int bit, int label);
void a_b_sym(const char *sym);   // imm26 field 0: caller relocates
void a_bl_sym(const char *sym);  // imm26 field 0: caller relocates
void a_br(int n);
void a_blr(int n);
void a_ret(void);
void a_svc(int imm16);
void a_brk(int imm16);
void a_udf(int imm16);
void a_nop(void);

// ---- scalar floating point
void a_fmov_rr(int fsz, int d, int n);
void a_fmov_to_gp(int fsz, int d, int n);   // w <- s, x <- d (bit copy)
void a_fmov_from_gp(int fsz, int d, int n); // s <- w, d <- x
void a_fmov_imm(int fsz, int d, int imm8);
void a_fmov_zero(int fsz, int d);           // movi d, #0 (clears the whole register)
void a_fop2(int op, int fsz, int d, int n, int m);
void a_fop1(int op, int fsz, int d, int n);
void a_fcvt(int dsz, int ssz, int d, int n);   // between half, single and double
void a_fcmp(int fsz, int n, int m, bool e);    // m < 0: compare with #0.0
void a_fcsel(int fsz, int d, int n, int m, int cc);
void a_fccmp(int fsz, int n, int m, int nzcv, int cc);
void a_fcvt_int(int op, int fsz, int isz, int d, int n); // SCVTF/UCVTF: fp d <- gp n; others gp d <- fp n
void a_fmadd(int op, int fsz, int d, int n, int m, int a);

// ---- Advanced SIMD (NEON)
void a_vop3(int op, int arr, int d, int n, int m);
void a_vop2(int op, int arr, int d, int n);
void a_vreduce(int op, int arr, int d, int n);        // addv/smaxv/...: scalar d <- vector n
void a_vpair(bool fp, int esz, int d, int n);         // addp d, v.2d / faddp s, v.2s / faddp d, v.2d
void a_vmov(int d, int n, bool q);                    // orr v.16b alias
void a_vdup_gp(int arr, int d, int n);                // dup v.T, w/x
void a_vdup_elem(int arr, int d, int n, int idx);     // dup v.T, v.Ts[idx]
void a_vmov_to_gp(int esz, int d, int n, int idx, bool sign); // umov/smov
void a_vins_gp(int esz, int d, int idx, int n);       // mov v.Ts[idx], w/x
void a_vins_elem(int esz, int d, int di, int n, int ni);
void a_vmovi_zero(int d, bool q);                     // movi vd.2d / dd, #0
void a_vshift_imm(int kind, int arr, int d, int n, int sh); // shl / sshr / ushr by an immediate
void a_vld1(bool load, int arr, int t, int nregs, int base, bool post); // ld1/st1 {vt..}, [base] (post: #bytes)
void a_vld1r(int arr, int t, int base);               // ld1r {vt.T}, [base]
void a_vext(bool q, int d, int n, int m, int idx);
void a_vtbl(bool q, int d, int n, int m);
void a_vxtl(bool sign, int arr, int d, int n, bool high); // sxtl/uxtl(2): widen arr (8b/4h/2s or 16b/8h/4s)
void a_vxtn(int arr, int d, int n, bool high);        // xtn/xtn2: narrow to arr

// ---- for the inline assembler (a64asm.c)
void a_raw(uint32_t w, const char *text); // an instruction encoded by the caller, with its listing line
void a_ldur(int kind, int size, bool fp, int t, int base, int64_t off); // always the unscaled form
void a_cinv(int sz, int d, int n, int cc);
const char *a_ccname(int cc);

#endif
