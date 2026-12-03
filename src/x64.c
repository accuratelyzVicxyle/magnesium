// Magnesium compiler - x86-64 instruction encoder.
//
// Every function appends the machine code of one instruction to g_code (code.c) and,
// when g_listing is set, the matching line of (NASM-syntax) assembly to
// g_asm. Encodings follow the forms an assembler would pick, so the listing
// reassembles to the same bytes.
#include "x64.h"
#include "target.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------- bytes

static void b1(int v) { code_byte(v); }

static void b4(int32_t v) {
    for (int i = 0; i < 4; i++) b1((int)((uint32_t)v >> (8 * i)) & 0xff);
}

static void b8(int64_t v) {
    for (int i = 0; i < 8; i++) b1((int)((uint64_t)v >> (8 * i)) & 0xff);
}

static void patch4(int off, int32_t v) {
    for (int i = 0; i < 4; i++) g_code[off + i] = (uint8_t)((uint32_t)v >> (8 * i));
}

// ---------------------------------------------------------------- listing

static const char *names64[] = {"rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
                                "r8",  "r9",  "r10", "r11", "r12", "r13", "r14", "r15"};
static const char *names32[] = {"eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi",
                                "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d"};
static const char *names16[] = {"ax", "cx", "dx", "bx", "sp", "bp", "si", "di",
                                "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w"};
static const char *names8[] = {"al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil",
                               "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b"};
static const char *ccnames[] = {"o", "no", "b", "ae", "e", "ne", "be", "a", "s", "ns", "p", "np", "l", "ge", "le", "g"};

static const char *rn(int r, int size) {
    return size == 8 ? names64[r] : size == 4 ? names32[r] : size == 2 ? names16[r] : names8[r];
}

static const char *xn(int r) { return sfmt("xmm%d", r); }

static const char *szname(int size) {
    return size == 8 ? "qword" : size == 4 ? "dword" : size == 2 ? "word" : "byte";
}

static XMem norm(XMem m);

static const char *ms(XMem m) {
    StrBuf sb = {0};
    m = norm(m);
    sb_puts(&sb, "[");
    if (m.base < 0) {
        sb_printf(&sb, "rel %s", m.fn >= 0 ? asm_fn_name(m.fn) : asm_sym_name(m.sym));
    } else {
        sb_puts(&sb, names64[m.base]);
        if (m.index >= 0) {
            sb_printf(&sb, "+%s", names64[m.index]);
            if (m.scale > 1) sb_printf(&sb, "*%d", m.scale);
        }
    }
    if (m.disp > 0) sb_printf(&sb, "+%d", m.disp);
    else if (m.disp < 0) sb_printf(&sb, "-%lld", -(long long)m.disp);
    sb_puts(&sb, "]");
    return sb.s;
}

#define L(...)                                   \
    do {                                         \
        if (g_listing) {                         \
            sb_puts(&g_asm, "    ");             \
            sb_printf(&g_asm, __VA_ARGS__);      \
            sb_puts(&g_asm, "\n");               \
        }                                        \
    } while (0)

void x_comment(const char *fmt, ...) {
    if (!g_listing) return;
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    sb_printf(&g_asm, "    ; %s\n", buf);
}

// ---------------------------------------------------------------- operand encoding

static void rex(int w, int reg, int index, int base, bool force) {
    int v = 0x40 | (w ? 8 : 0) | ((reg >> 3) & 1) << 2 | (index >= 0 ? (index >> 3) & 1 : 0) << 1 |
            (base >= 0 ? (base >> 3) & 1 : 0);
    if (v != 0x40 || force) b1(v);
}

static void opcode(int opc) {
    if (opc > 0xffff) b1(opc >> 16);
    if (opc > 0xff) b1((opc >> 8) & 0xff);
    b1(opc & 0xff);
}

// [pfx] [REX] opcode ModRM(reg, rm register)
static void op_rr(int pfx, int w, int opc, int reg, int rm, bool force) {
    if (pfx) b1(pfx);
    rex(w, reg, -1, rm, force);
    opcode(opc);
    b1(0xC0 | (reg & 7) << 3 | (rm & 7));
}

// Normalise a memory operand the way an assembler would.
static XMem norm(XMem m) {
    // [rbp/r13 + index] needs a displacement byte; swapping base and index avoids it
    if (m.base >= 0 && m.index >= 0 && m.scale == 1 && m.disp == 0 && (m.base & 7) == 5 && (m.index & 7) != 5) {
        int t = m.base;
        m.base = m.index;
        m.index = t;
    }
    return m;
}

// [pfx] [REX] opcode ModRM(reg, memory); `tail` = bytes of immediate that follow
static void op_rm(int pfx, int w, int opc, int reg, XMem m, bool force, int tail) {
    m = norm(m);
    if (pfx) b1(pfx);
    rex(w, reg, m.index, m.base, force);
    opcode(opc);
    reg &= 7;
    if (m.base < 0) { // RIP-relative
        b1(0x05 | reg << 3);
        CodeReloc r = {g_code_len, m.sym, m.fn, (int64_t)m.disp - tail, 0};
        PUSH(g_crelocs, g_ncrelocs, r);
        b4(0);
        return;
    }
    int base = m.base & 7;
    int mod = m.disp == 0 && base != 5 ? 0 : m.disp >= -128 && m.disp <= 127 ? 1 : 2;
    if (m.index >= 0 || base == 4) {
        int ss = m.scale == 8 ? 3 : m.scale == 4 ? 2 : m.scale == 2 ? 1 : 0;
        b1(mod << 6 | reg << 3 | 4);
        b1(ss << 6 | (m.index >= 0 ? m.index & 7 : 4) << 3 | base);
    } else {
        b1(mod << 6 | reg << 3 | base);
    }
    if (mod == 1) b1(m.disp & 0xff);
    else if (mod == 2) b4(m.disp);
}

// ---------------------------------------------------------------- labels

typedef struct {
    int pos;   // bound position, or -1
    bool used; // some jump targets it
} Label;

typedef struct {
    int label, off; // rel32 field to patch
} Fix;

static Label *labels;
static int nlabels;
static Fix *fixes;
static int nfixes;

void x_reset_labels(void) {
    nlabels = 0;
    nfixes = 0;
}

int x_new_label(void) {
    Label l = {-1, false};
    PUSH(labels, nlabels, l);
    return nlabels - 1;
}

void x_bind(int label) {
    labels[label].pos = g_code_len;
    int n = 0;
    for (int i = 0; i < nfixes; i++) {
        if (fixes[i].label == label) patch4(fixes[i].off, g_code_len - (fixes[i].off + 4));
        else fixes[n++] = fixes[i];
    }
    nfixes = n;
    if (g_listing) sb_printf(&g_asm, ".L%d:\n", label);
}

// Drop the listing lines of labels nothing jumps to (text from offset `from` on).
void x_prune_labels(size_t from) {
    if (!g_listing || from >= g_asm.len) return;
    char *src = g_asm.s + from, *dst = src;
    while (*src) {
        char *eol = strchr(src, '\n');
        size_t n = eol ? (size_t)(eol - src) + 1 : strlen(src);
        bool drop = false;
        if (src[0] == '.' && src[1] == 'L') {
            int id = atoi(src + 2);
            drop = id >= 0 && id < nlabels && !labels[id].used;
        }
        if (!drop) {
            memmove(dst, src, n);
            dst += n;
        }
        src += n;
    }
    *dst = 0;
    g_asm.len = (size_t)(dst - g_asm.s);
}

static void branch(int short_op, int near_op, const char *name, int label) {
    labels[label].used = true;
    int target = labels[label].pos;
    if (target >= 0 && target - (g_code_len + 2) >= -128) { // backward, in range
        b1(short_op);
        b1((target - (g_code_len + 1)) & 0xff);
        L("%s %s.L%d", name, g_strict_asm ? "short " : "", label);
        return;
    }
    opcode(near_op);
    if (target >= 0) {
        b4(target - (g_code_len + 4));
    } else {
        Fix f = {label, g_code_len};
        PUSH(fixes, nfixes, f);
        b4(0);
    }
    L("%s %s.L%d", name, g_strict_asm ? "near " : "", label);
}

void x_use_label(int label) { labels[label].used = true; } // keep its line in the listing

void x_jmp(int label) { branch(0xEB, 0xE9, "jmp", label); }

// Leave the function for another one (a tail call).
void x_jmp_fn(int fn) {
    b1(0xE9);
    CodeReloc r = {g_code_len, -1, fn, 0, 0};
    PUSH(g_crelocs, g_ncrelocs, r);
    b4(0);
    L("jmp %s%s", g_strict_asm ? "near " : "", asm_fn_name(fn));
}
void x_jcc(int xcc, int label) { branch(0x70 | xcc, 0x0F80 | xcc, sfmt("j%s", ccnames[xcc]), label); }

// ---------------------------------------------------------------- integer instructions

void x_mov_rr(int d, int s) {
    if (d == s) return;
    op_rr(0, 1, 0x89, s, d, false);
    L("mov %s, %s", rn(d, 8), rn(s, 8));
}

void x_mov_ri(int d, int64_t imm) {
    if (imm == 0) {
        op_rr(0, 0, 0x31, d, d, false);
        L("xor %s, %s", rn(d, 4), rn(d, 4));
    } else if (imm > 0 && imm <= 0xffffffffLL) { // 32-bit move zero-extends
        rex(0, 0, -1, d, false);
        b1(0xB8 | (d & 7));
        b4((int32_t)imm);
        L("mov %s, %lld", rn(d, 4), (long long)imm);
    } else if (imm >= INT32_MIN && imm < 0) { // sign-extended imm32
        rex(1, 0, -1, d, false);
        b1(0xC7);
        b1(0xC0 | (d & 7));
        b4((int32_t)imm);
        L("mov %s, %lld", rn(d, 8), (long long)imm);
    } else {
        rex(1, 0, -1, d, false);
        b1(0xB8 | (d & 7));
        b8(imm);
        L("mov %s, 0x%llx", rn(d, 8), (unsigned long long)imm);
    }
}

void x_load(int d, XMem m, int size, bool sign) {
    if (size == 8) {
        op_rm(0, 1, 0x8B, d, m, false, 0);
        L("mov %s, %s", rn(d, 8), ms(m));
    } else if (size == 4 && !sign) {
        op_rm(0, 0, 0x8B, d, m, false, 0);
        L("mov %s, %s", rn(d, 4), ms(m));
    } else if (size == 4) {
        op_rm(0, 1, 0x63, d, m, false, 0);
        L("movsxd %s, dword %s", rn(d, 8), ms(m));
    } else if (!sign) {
        op_rm(0, 0, size == 1 ? 0x0FB6 : 0x0FB7, d, m, false, 0);
        L("movzx %s, %s %s", rn(d, 4), szname(size), ms(m));
    } else {
        op_rm(0, 1, size == 1 ? 0x0FBE : 0x0FBF, d, m, false, 0);
        L("movsx %s, %s %s", rn(d, 8), szname(size), ms(m));
    }
}

void x_store(XMem m, int s, int size) {
    if (size == 1) op_rm(0, 0, 0x88, s, m, s >= 4, 0);
    else op_rm(size == 2 ? 0x66 : 0, size == 8, 0x89, s, m, false, 0);
    L("mov %s, %s", ms(m), rn(s, size));
}

void x_store_imm(XMem m, int32_t imm, int size) {
    if (size == 1) {
        op_rm(0, 0, 0xC6, 0, m, false, 1);
        b1(imm & 0xff);
    } else if (size == 2) {
        op_rm(0x66, 0, 0xC7, 0, m, false, 2);
        b1(imm & 0xff);
        b1((imm >> 8) & 0xff);
    } else {
        op_rm(0, size == 8, 0xC7, 0, m, false, 4);
        b4(imm);
    }
    L("mov %s %s, %d", szname(size), ms(m), imm);
}

void x_lea(int d, XMem m) {
    op_rm(0, 1, 0x8D, d, m, false, 0);
    L("lea %s, %s", rn(d, 8), ms(m));
}

static const char *alu_names[] = {"add", "or", "adc", "sbb", "and", "sub", "xor", "cmp"};

void x_alu_rr(int op, int d, int s) {
    op_rr(0, 1, op << 3 | 1, s, d, false);
    L("%s %s, %s", alu_names[op], rn(d, 8), rn(s, 8));
}

void x_alu_ri(int op, int d, int32_t imm) {
    if (imm >= -128 && imm <= 127) {
        op_rr(0, 1, 0x83, op, d, false);
        b1(imm & 0xff);
    } else if (d == RAX) {
        b1(0x48);
        b1(op << 3 | 5);
        b4(imm);
    } else {
        op_rr(0, 1, 0x81, op, d, false);
        b4(imm);
    }
    L("%s %s, %d", alu_names[op], rn(d, 8), imm);
}

void x_alu_rm(int op, int d, XMem m) {
    op_rm(0, 1, op << 3 | 3, d, m, false, 0);
    L("%s %s, %s", alu_names[op], rn(d, 8), ms(m));
}

void x_test_rr(int a, int b) {
    op_rr(0, 1, 0x85, b, a, false);
    L("test %s, %s", rn(a, 8), rn(b, 8));
}

void x_test_mr(XMem m, int r) {
    op_rm(0, 1, 0x85, r, m, false, 0);
    L("test %s, %s", ms(m), rn(r, 8));
}

void x_imul_rr(int d, int s) {
    op_rr(0, 1, 0x0FAF, d, s, false);
    L("imul %s, %s", rn(d, 8), rn(s, 8));
}

void x_imul_rm(int d, XMem m) {
    op_rm(0, 1, 0x0FAF, d, m, false, 0);
    L("imul %s, %s", rn(d, 8), ms(m));
}

void x_imul_rri(int d, int s, int32_t imm) {
    if (imm >= -128 && imm <= 127) {
        op_rr(0, 1, 0x6B, d, s, false);
        b1(imm & 0xff);
    } else {
        op_rr(0, 1, 0x69, d, s, false);
        b4(imm);
    }
    L("imul %s, %s, %d", rn(d, 8), rn(s, 8), imm);
}

void x_neg(int r) {
    op_rr(0, 1, 0xF7, 3, r, false);
    L("neg %s", rn(r, 8));
}

void x_not(int r) {
    op_rr(0, 1, 0xF7, 2, r, false);
    L("not %s", rn(r, 8));
}

static const char *shift_name(int kind) { return kind == SH_SHL ? "shl" : kind == SH_SHR ? "shr" : "sar"; }

void x_shift_ri(int kind, int r, int n) {
    n &= 63;
    if (n == 1) {
        op_rr(0, 1, 0xD1, kind, r, false);
    } else {
        op_rr(0, 1, 0xC1, kind, r, false);
        b1(n);
    }
    L("%s %s, %d", shift_name(kind), rn(r, 8), n);
}

void x_shift_cl(int kind, int r) {
    op_rr(0, 1, 0xD3, kind, r, false);
    L("%s %s, cl", shift_name(kind), rn(r, 8));
}

void x_cqo(void) {
    b1(0x48);
    b1(0x99);
    L("cqo");
}

void x_cdq(void) {
    b1(0x99);
    L("cdq");
}

void x_div(int r, bool sign, int size) {
    op_rr(0, size == 8, 0xF7, sign ? 7 : 6, r, false);
    L("%s %s", sign ? "idiv" : "div", rn(r, size));
}

void x_mul1(int r, bool sign) {
    op_rr(0, 1, 0xF7, sign ? 5 : 4, r, false);
    L("%s %s", sign ? "imul" : "mul", rn(r, 8));
}

// d = s truncated to `size` bytes and sign/zero-extended to 64 bits
void x_ext(int d, int s, int size, bool sign) {
    if (size == 4 && !sign) {
        op_rr(0, 0, 0x89, s, d, false);
        L("mov %s, %s", rn(d, 4), rn(s, 4));
    } else if (size == 4 && d == RAX && s == RAX) {
        b1(0x48);
        b1(0x98);
        L("cdqe");
    } else if (size == 4) {
        op_rr(0, 1, 0x63, d, s, false);
        L("movsxd %s, %s", rn(d, 8), rn(s, 4));
    } else if (!sign) {
        op_rr(0, 0, size == 1 ? 0x0FB6 : 0x0FB7, d, s, size == 1 && s >= 4);
        L("movzx %s, %s", rn(d, 4), rn(s, size));
    } else {
        op_rr(0, 1, size == 1 ? 0x0FBE : 0x0FBF, d, s, false);
        L("movsx %s, %s", rn(d, 8), rn(s, size));
    }
}

void x_setcc(int xcc, int r) {
    op_rr(0, 0, 0x0F90 | xcc, 0, r, r >= 4);
    L("set%s %s", ccnames[xcc], rn(r, 1));
}

void x_movzx8(int d, int s) { x_ext(d, s, 1, false); }

void x_call_fn(int fn) {
    b1(0xE8);
    CodeReloc r = {g_code_len, -1, fn, 0, 0};
    PUSH(g_crelocs, g_ncrelocs, r);
    b4(0);
    L("call %s", asm_fn_name(fn));
}

void x_jmp_r(int r) {
    op_rr(0, 0, 0xFF, 4, r, false);
    L("jmp %s", rn(r, 8));
}

void x_call_r(int r) {
    op_rr(0, 0, 0xFF, 2, r, false);
    L("call %s", rn(r, 8));
}

void x_ret(void) {
    b1(0xC3);
    L("ret");
}

void x_push(int r) {
    rex(0, 0, -1, r, false);
    b1(0x50 | (r & 7));
    L("push %s", rn(r, 8));
}

void x_pop(int r) {
    rex(0, 0, -1, r, false);
    b1(0x58 | (r & 7));
    L("pop %s", rn(r, 8));
}

void x_syscall(void) {
    b1(0x0F);
    b1(0x05);
    L("syscall");
}

void x_ud2(void) { // guaranteed-invalid instruction: marks code that must never be reached
    b1(0x0F);
    b1(0x0B);
    L("ud2");
}

void x_rep_movsb(void) {
    b1(0xF3);
    b1(0xA4);
    L("rep movsb");
}

void x_rep_stosb(void) {
    b1(0xF3);
    b1(0xAA);
    L("rep stosb");
}

// ---------------------------------------------------------------- SSE2 scalar floating point

static const char *fsuf(int size) { return size == 4 ? "ss" : "sd"; }
static int fpfx(int size) { return size == 4 ? 0xF3 : 0xF2; }

void x_fmov_rr(int d, int s) {
    if (d == s) return;
    op_rr(0, 0, 0x0F28, d, s, false);
    L("movaps %s, %s", xn(d), xn(s));
}

void x_fload(int d, XMem m, int size) {
    op_rm(fpfx(size), 0, 0x0F10, d, m, false, 0);
    L("mov%s %s, %s", fsuf(size), xn(d), ms(m));
}

void x_fstore(XMem m, int s, int size) {
    op_rm(fpfx(size), 0, 0x0F11, s, m, false, 0);
    L("mov%s %s, %s", fsuf(size), ms(m), xn(s));
}

static const char *fop_name(int fop) {
    return fop == F_ADD ? "add" : fop == F_SUB ? "sub" : fop == F_MUL ? "mul" : fop == F_DIV ? "div" : "sqrt";
}

void x_fop_rr(int fop, int d, int s, int size) {
    op_rr(fpfx(size), 0, 0x0F00 | fop, d, s, false);
    L("%s%s %s, %s", fop_name(fop), fsuf(size), xn(d), xn(s));
}

void x_fop_rm(int fop, int d, XMem m, int size) {
    op_rm(fpfx(size), 0, 0x0F00 | fop, d, m, false, 0);
    L("%s%s %s, %s", fop_name(fop), fsuf(size), xn(d), ms(m));
}

void x_ucomi_rr(int a, int b, int size) {
    op_rr(size == 8 ? 0x66 : 0, 0, 0x0F2E, a, b, false);
    L("ucomi%s %s, %s", fsuf(size), xn(a), xn(b));
}

void x_ucomi_rm(int a, XMem m, int size) {
    op_rm(size == 8 ? 0x66 : 0, 0, 0x0F2E, a, m, false, 0);
    L("ucomi%s %s, %s", fsuf(size), xn(a), ms(m));
}

void x_cvtsi2f(int d, int s, int size) {
    op_rr(fpfx(size), 1, 0x0F2A, d, s, false);
    L("cvtsi2%s %s, %s", fsuf(size), xn(d), rn(s, 8));
}

void x_cvttf2si(int d, int s, int size) {
    op_rr(fpfx(size), 1, 0x0F2C, d, s, false);
    L("cvtt%s2si %s, %s", fsuf(size), rn(d, 8), xn(s));
}

void x_cvtf2f(int d, int s, int from_size) {
    op_rr(fpfx(from_size), 0, 0x0F5A, d, s, false);
    L("cvt%s2%s %s, %s", fsuf(from_size), fsuf(from_size == 4 ? 8 : 4), xn(d), xn(s));
}

void x_xorps(int d, int s) {
    op_rr(0, 0, 0x0F57, d, s, false);
    L("xorps %s, %s", xn(d), xn(s));
}

void x_movq_xr(int x, int r) {
    op_rr(0x66, 1, 0x0F6E, x, r, false);
    L("movq %s, %s", xn(x), rn(r, 8));
}

void x_movq_rx(int r, int x) {
    op_rr(0x66, 1, 0x0F7E, x, r, false);
    L("movq %s, %s", rn(r, 8), xn(x));
}

void x_movups_load(int d, XMem m) {
    op_rm(0, 0, 0x0F10, d, m, false, 0);
    L("movups %s, %s", xn(d), ms(m));
}

void x_movups_store(XMem m, int s) {
    op_rm(0, 0, 0x0F11, s, m, false, 0);
    L("movups %s, %s", ms(m), xn(s));
}

// ---------------------------------------------------------------- SSE2 vectors (128-bit, packed)
//
// The two-operand forms  [pfx] 0F opc /r  with a register or a memory source (legacy SSE: a
// memory source must be 16-byte aligned, which spill slots of vectors are), the same with an
// 8-bit immediate (pshufd, shufps), and the shifts by an immediate  66 0F 71/72/73 /ext ib.

void x_vrr(int pfx, int opc, int d, int s, const char *name) {
    op_rr(pfx, 0, opc, d, s, false);
    L("%s %s, %s", name, xn(d), xn(s));
}

void x_vrm(int pfx, int opc, int d, XMem m, const char *name) {
    op_rm(pfx, 0, opc, d, m, false, 0);
    L("%s %s, %s", name, xn(d), ms(m));
}

void x_vrri(int pfx, int opc, int d, int s, int imm, const char *name) {
    op_rr(pfx, 0, opc, d, s, false);
    b1(imm & 0xff);
    L("%s %s, %s, %d", name, xn(d), xn(s), imm & 0xff);
}

void x_vrmi(int pfx, int opc, int d, XMem m, int imm, const char *name) {
    op_rm(pfx, 0, opc, d, m, false, 1);
    b1(imm & 0xff);
    L("%s %s, %s, %d", name, xn(d), ms(m), imm & 0xff);
}

void x_vshift(int opc, int ext, int r, int imm, const char *name) {
    op_rr(0x66, 0, opc, ext, r, false);
    b1(imm & 0xff);
    L("%s %s, %d", name, xn(r), imm & 0xff);
}

void x_movd_xr(int x, int r) {
    op_rr(0x66, 0, 0x0F6E, x, r, false);
    L("movd %s, %s", xn(x), rn(r, 4));
}

void x_movd_rx(int r, int x) {
    op_rr(0x66, 0, 0x0F7E, x, r, false);
    L("movd %s, %s", rn(r, 4), xn(x));
}

// ---------------------------------------------------------------- more integer forms

// d = imm without touching the flags (x_mov_ri may use xor)
void x_mov_ri_keepflags(int d, int64_t imm) {
    if (imm != 0) {
        x_mov_ri(d, imm);
        return;
    }
    rex(0, 0, -1, d, false);
    b1(0xB8 | (d & 7));
    b4(0);
    L("mov %s, 0", rn(d, 4));
}

void x_cmov_rr(int xcc, int d, int s) {
    op_rr(0, 1, 0x0F40 | xcc, d, s, false);
    L("cmov%s %s, %s", ccnames[xcc], rn(d, 8), rn(s, 8));
}

void x_cmov_rm(int xcc, int d, XMem m) {
    op_rm(0, 1, 0x0F40 | xcc, d, m, false, 0);
    L("cmov%s %s, %s", ccnames[xcc], rn(d, 8), ms(m));
}

// Flags of r & imm. Only the zero flag is meaningful: the narrowest encoding is used.
void x_test_ri(int r, int32_t imm) {
    if (imm >= 0 && imm <= 255) {
        if (r == RAX) {
            b1(0xA8);
        } else {
            rex(0, 0, -1, r, r >= 4);
            b1(0xF6);
            b1(0xC0 | (r & 7));
        }
        b1(imm);
        L("test %s, %d", rn(r, 1), imm);
    } else {
        int w = imm < 0;
        if (r == RAX) {
            if (w) b1(0x48);
            b1(0xA9);
        } else {
            rex(w, 0, -1, r, false);
            b1(0xF7);
            b1(0xC0 | (r & 7));
        }
        b4(imm);
        L("test %s, %d", rn(r, w ? 8 : 4), imm);
    }
}

// An immediate as the assembler sees it for an operand of `size` bytes.
static int32_t imm_for(int32_t imm, int size) {
    return size == 1 ? (int32_t)(int8_t)imm : size == 2 ? (int32_t)(int16_t)imm : imm;
}

void x_test_mi(XMem m, int32_t imm, int size) {
    imm = imm_for(imm, size);
    if (size == 1) {
        op_rm(0, 0, 0xF6, 0, m, false, 1);
        b1(imm & 0xff);
    } else if (size == 2) {
        op_rm(0x66, 0, 0xF7, 0, m, false, 2);
        b1(imm & 0xff);
        b1((imm >> 8) & 0xff);
    } else {
        op_rm(0, size == 8, 0xF7, 0, m, false, 4);
        b4(imm);
    }
    L("test %s %s, %d", szname(size), ms(m), imm);
}

// [m] op= r   (also cmp [m], r)
void x_alu_mr(int op, XMem m, int r, int size) {
    if (size == 1) op_rm(0, 0, op << 3, r, m, r >= 4, 0);
    else op_rm(size == 2 ? 0x66 : 0, size == 8, op << 3 | 1, r, m, false, 0);
    L("%s %s, %s", alu_names[op], ms(m), rn(r, size));
}

// [m] op= imm   (also cmp [m], imm)
void x_alu_mi(int op, XMem m, int32_t imm, int size) {
    imm = imm_for(imm, size);
    if (size == 1) {
        op_rm(0, 0, 0x80, op, m, false, 1);
        b1(imm & 0xff);
    } else if (imm >= -128 && imm <= 127) {
        op_rm(size == 2 ? 0x66 : 0, size == 8, 0x83, op, m, false, 1);
        b1(imm & 0xff);
    } else if (size == 2) {
        op_rm(0x66, 0, 0x81, op, m, false, 2);
        b1(imm & 0xff);
        b1((imm >> 8) & 0xff);
    } else {
        op_rm(0, size == 8, 0x81, op, m, false, 4);
        b4(imm);
    }
    L("%s %s %s, %d", alu_names[op], szname(size), ms(m), imm);
}

// r op [m] with operands of `size` bytes (cmp al, [m] ...)
void x_alu_rm_sized(int op, int r, XMem m, int size) {
    if (size == 1) op_rm(0, 0, op << 3 | 2, r, m, r >= 4, 0);
    else op_rm(size == 2 ? 0x66 : 0, size == 8, op << 3 | 3, r, m, false, 0);
    L("%s %s, %s", alu_names[op], rn(r, size), ms(m));
}

void x_jmp_m(XMem m) {
    op_rm(0, 0, 0xFF, 4, m, false, 0);
    L("jmp qword %s", ms(m));
}

void x_xorps_m(int d, XMem m) {
    op_rm(0, 0, 0x0F57, d, m, false, 0);
    L("xorps %s, %s", xn(d), ms(m));
}

// Pad with no-ops up to a multiple of `boundary` bytes (at most `max` bytes of padding).
void x_align(int boundary, int max) {
    static const struct {
        int len;
        uint8_t bytes[9];
        const char *text;
    } nops[] = {
        {9, {0x66, 0x0F, 0x1F, 0x84, 0, 0, 0, 0, 0}, "nop word [dword rax+rax+0]"},
        {8, {0x0F, 0x1F, 0x84, 0, 0, 0, 0, 0}, "nop dword [dword rax+rax+0]"},
        {7, {0x0F, 0x1F, 0x80, 0, 0, 0, 0}, "nop dword [dword rax+0]"},
        {6, {0x66, 0x0F, 0x1F, 0x44, 0, 0}, "nop word [byte rax+rax+0]"},
        {5, {0x0F, 0x1F, 0x44, 0, 0}, "nop dword [byte rax+rax+0]"},
        {4, {0x0F, 0x1F, 0x40, 0}, "nop dword [byte rax+0]"},
        {3, {0x0F, 0x1F, 0x00}, "nop dword [rax]"},
        {2, {0x66, 0x90}, "o16 nop"},
        {1, {0x90}, "nop"},
    };
    int pad = (boundary - g_code_len % boundary) % boundary;
    if (pad > max) return;
    while (pad) {
        for (int i = 0; i < 9; i++) {
            if (nops[i].len > pad) continue;
            for (int j = 0; j < nops[i].len; j++) b1(nops[i].bytes[j]);
            L("%s", nops[i].text);
            pad -= nops[i].len;
            break;
        }
    }
}

// ---------------------------------------------------------------- generic instructions (inline assembly)
//
// The inline assembler (x64asm.c) chooses forms the way NASM does and then emits them here:
// legacy prefixes in the order given, REX (W, R from `reg`, X from the index, B from the r/m
// register, the memory base or the register in the opcode; forced for spl/bpl/sil/dil), the
// opcode bytes, ModRM/SIB/displacement for a register (`rm`) or memory (`m`) operand exactly as
// written (no normalisation: the text is what gets encoded), then `imm_size` immediate bytes.
// `text` is the listing line.

static void mem_operand(int reg, XMem m) {
    reg &= 7;
    if (m.base < 0) { // [index*scale + disp32] (no base)
        int ss = m.scale == 8 ? 3 : m.scale == 4 ? 2 : m.scale == 2 ? 1 : 0;
        b1(reg << 3 | 4);
        b1(ss << 6 | (m.index & 7) << 3 | 5);
        b4(m.disp);
        return;
    }
    int base = m.base & 7;
    int mod = m.disp == 0 && base != 5 ? 0 : m.disp >= -128 && m.disp <= 127 ? 1 : 2;
    if (m.index >= 0 || base == 4) {
        int ss = m.scale == 8 ? 3 : m.scale == 4 ? 2 : m.scale == 2 ? 1 : 0;
        b1(mod << 6 | reg << 3 | 4);
        b1(ss << 6 | (m.index >= 0 ? m.index & 7 : 4) << 3 | base);
    } else {
        b1(mod << 6 | reg << 3 | base);
    }
    if (mod == 1) b1(m.disp & 0xff);
    else if (mod == 2) b4(m.disp);
}

void x_generic(const XGeneric *g, const char *text) {
    for (int i = 0; i < g->npfx; i++) b1(g->pfx[i]);
    int base = g->opreg >= 0 ? g->opreg : g->m ? g->m->base : g->rm;
    int index = g->m ? g->m->index : -1;
    rex(g->w, g->reg >= 0 ? g->reg : 0, index, base, g->force_rex);
    for (int i = 0; i < g->nopc; i++) b1(g->opc[i] | (i == g->nopc - 1 && g->opreg >= 0 ? (g->opreg & 7) : 0));
    if (g->m) mem_operand(g->reg, *g->m);
    else if (g->rm >= 0) b1(0xC0 | (g->reg & 7) << 3 | (g->rm & 7));
    for (int i = 0; i < g->imm_size; i++) b1((int)((uint64_t)g->imm >> (8 * i)) & 0xff);
    L("%s", text);
}

// A memory operand as written (for the inline assembler's listing): `[base+index*scale+disp]`.
const char *x_mem_text(XMem m) {
    StrBuf sb = {0};
    sb_puts(&sb, "[");
    bool any = false;
    if (m.base >= 0) sb_puts(&sb, names64[m.base]), any = true;
    if (m.index >= 0) {
        sb_printf(&sb, "%s%s", any ? "+" : "", names64[m.index]);
        if (m.scale > 1) sb_printf(&sb, "*%d", m.scale);
        any = true;
    }
    if (m.disp > 0 || !any) sb_printf(&sb, "%s%d", any ? "+" : "", m.disp);
    else if (m.disp < 0) sb_printf(&sb, "-%lld", -(long long)m.disp);
    sb_puts(&sb, "]");
    return sb.s;
}

const char *x_reg_name(int r, int size) { return size == 16 ? xn(r) : rn(r, size); }
