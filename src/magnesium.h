// Magnesium compiler - shared definitions.
//
// Pipeline:  source -> tokens -> AST -> IR (virtual registers) -> register
// allocation -> x86-64 machine code -> Mach-O / ELF executable.
// Nothing else is involved: no assembler, no linker, no C library.
#ifndef MAGNESIUM_H
#define MAGNESIUM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define MG_VERSION "0.2.0"

#define NORETURN __attribute__((noreturn))
#define PRINTF(a, b) __attribute__((format(printf, a, b)))

// ---------------------------------------------------------------- util

typedef struct {
    const char *file;
    int line, col;
} Loc;

NORETURN void fatal(const char *fmt, ...) PRINTF(1, 2);
NORETURN void error_at(Loc loc, const char *fmt, ...) PRINTF(2, 3);
void register_source(const char *file, const char *src);
void *xalloc(size_t n); // zero-initialised, never freed
char *xstrndup(const char *s, size_t n);
char *sfmt(const char *fmt, ...) PRINTF(1, 2);
char *read_file(const char *path); // NULL on failure

typedef struct {
    char *s;
    size_t len, cap;
} StrBuf;
void sb_puts(StrBuf *sb, const char *s);
void sb_printf(StrBuf *sb, const char *fmt, ...) PRINTF(2, 3);

typedef struct {
    const char **keys;
    void **vals;
    int cap, n;
} Map;
void *map_get(Map *m, const char *key);
void map_put(Map *m, const char *key, void *val);

// Append to a growable array whose capacity is implied by its length.
#define PUSH(arr, n, item)                                                   \
    do {                                                                     \
        if (((n) & ((n) + 1)) == 0) {                                        \
            void *np_ = xalloc(sizeof *(arr) * (size_t)((n) + 1) * 2);       \
            if (n) memcpy(np_, (arr), sizeof *(arr) * (size_t)(n));          \
            (arr) = np_;                                                     \
        }                                                                    \
        (arr)[(n)++] = (item);                                               \
    } while (0)

// ---------------------------------------------------------------- lexer

typedef enum {
    T_EOF, T_IDENT, T_INT, T_FLOAT, T_STR, T_CHAR,
    // keywords
    T_FN, T_LET, T_VAR, T_CONST, T_STRUCT, T_ENUM,
    T_IF, T_ELSE, T_WHILE, T_FOR, T_IN, T_LOOP, T_BREAK, T_CONTINUE,
    T_RETURN, T_DEFER, T_AS, T_SIZEOF, T_TRUE, T_FALSE, T_NULL,
    T_UNDEFINED, T_IMPORT, T_MATCH,
    // punctuation
    T_LPAREN, T_RPAREN, T_LBRACE, T_RBRACE, T_LBRACK, T_RBRACK,
    T_COMMA, T_SEMI, T_COLON, T_DOT, T_DOTDOT, T_DOTDOTEQ, T_ARROW,
    T_PLUS, T_MINUS, T_STAR, T_SLASH, T_PERCENT,
    T_AMP, T_PIPE, T_CARET, T_SHL, T_SHR,
    T_TILDE, T_BANG, T_ANDAND, T_OROR,
    T_EQ, T_NE, T_LT, T_LE, T_GT, T_GE,
    T_ASSIGN,
    // compound assignment: same order as T_PLUS..T_SHR
    T_PLUSEQ, T_MINUSEQ, T_STAREQ, T_SLASHEQ, T_PERCENTEQ,
    T_AMPEQ, T_PIPEEQ, T_CARETEQ, T_SHLEQ, T_SHREQ,
} TokKind;

typedef struct {
    TokKind kind;
    Loc loc;
    const char *start; // source slice (for diagnostics)
    int len;
    const char *str; // identifier text / decoded string bytes
    int slen;
    uint64_t ival;
    double fval;
} Token;

Token *lex(const char *file, const char *src);
const char *op_str(int tok);

// ---------------------------------------------------------------- AST

typedef struct Expr Expr;
typedef struct Stmt Stmt;
typedef struct TypeExpr TypeExpr;

typedef enum { TE_NAME, TE_PTR, TE_ARRAY, TE_FN, TE_SLICE } TypeExprKind;

struct TypeExpr {
    TypeExprKind kind;
    Loc loc;
    const char *name;  // TE_NAME
    TypeExpr *elem;    // TE_PTR, TE_ARRAY, TE_SLICE
    Expr *len;         // TE_ARRAY
    TypeExpr **params; // TE_FN
    int nparams;
    TypeExpr *ret;     // TE_FN (NULL = void)
};

typedef enum {
    E_INT, E_FLOAT, E_STR, E_BOOL, E_NULL, E_UNDEF, E_IDENT,
    E_UNARY, E_BINARY, E_CALL, E_INDEX, E_FIELD, E_CAST, E_SIZEOF,
    E_STRUCT_LIT, E_ARRAY_LIT,
    E_SLICE, // a[b..c]; b and c may be NULL
} ExprKind;

struct Expr {
    ExprKind kind;
    Loc loc;
    uint64_t ival;      // E_INT, E_BOOL
    bool is_char;       // E_INT written as 'c'
    double fval;        // E_FLOAT
    const char *str;    // identifier / field name / struct name / string bytes
    int slen;           // E_STR
    int op;             // TokKind for E_UNARY / E_BINARY
    Expr *a, *b;        // operands; callee; base
    Expr *c;            // E_SLICE: the end bound
    int depth;          // height of the tree below this node (leaves are 0)
    Expr **args;        // call args / literal elements
    int nargs;
    const char **names; // E_STRUCT_LIT field names
    TypeExpr *tex;      // E_CAST / E_SIZEOF
};

typedef enum {
    S_LET, S_ASSIGN, S_EXPR, S_IF, S_WHILE, S_FOR, S_LOOP, S_BREAK,
    S_CONTINUE, S_RETURN, S_DEFER, S_BLOCK, S_MATCH, S_ARM,
} StmtKind;

struct Stmt {
    StmtKind kind;
    Loc loc;
    const char *name; // S_LET, S_FOR
    bool mut;         // S_LET: declared with `var`
    TypeExpr *tex;    // S_LET
    Expr *e, *e2;     // init / lhs,rhs / cond / range start,end / value
                      // S_FOR without e2: `for x in collection`
    bool incl;        // S_FOR: `a..=b` (the end is included)
    int op;           // S_ASSIGN: T_ASSIGN or the binary operator token
    Stmt *body, *els;
    Stmt **stmts;     // S_BLOCK statements / S_MATCH arms
    int nstmts;
    Expr **pats;      // S_ARM: the constants it matches (none = `else`)
    int npats;
};

typedef enum { D_FN, D_STRUCT, D_ENUM, D_CONST, D_VAR, D_ALIAS } DeclKind;

typedef struct {
    const char *name;
    TypeExpr *tex;
    Loc loc;
} Param;

typedef struct Decl {
    DeclKind kind;
    Loc loc;
    const char *name;
    Param *params; // fn parameters / struct fields
    int nparams;
    TypeExpr *tex; // fn return type (NULL = void) / const, var type / alias target
    Stmt *body;
    Expr *init;
    const char **members; // enum
    Expr **member_vals;
    int nmembers;
    int evaluating; // cycle guard for constants and type aliases
} Decl;

typedef struct {
    Decl **decls;
    int n;
} Program;

extern const char *g_lib_dir;
extern bool g_unchecked; // --unchecked: no run-time bounds checks (gen.c)
void parse_file(Program *prog, const char *path, const Loc *from);

// ---------------------------------------------------------------- IR
//
// A function is a list of basic blocks holding three-address instructions
// over virtual registers ("vregs"). Vregs are mutable (this is not SSA): a
// scalar local whose address is never taken simply lives in one vreg.
// Integer vregs always hold a 64-bit value that is the sign- or
// zero-extension of the source-level value, so widening casts are free.

enum { CLS_GP, CLS_XMM };

// Memory operand: one of
//   [vreg base + vreg index * scale + disp]
//   [frame slot + vreg index * scale + disp]
//   [data symbol + disp]                      (RIP-relative)
typedef struct {
    int base, index, scale;
    int32_t disp;
    int slot, sym;
} Mem;

typedef enum {
    OP_ENTRY, // args[] <- incoming parameters
    OP_IMM,   // dst = imm
    OP_FIMM,  // dst = fimm                      (size 4/8)
    OP_MOV,   // dst = a
    OP_ADD, OP_SUB, OP_MUL, OP_AND, OP_OR, OP_XOR, // dst = a op (b | imm)
    OP_SHL, OP_SHR, OP_SAR,                        // dst = a shift (b | imm)
    OP_SDIV, OP_UDIV, OP_SREM, OP_UREM,            // dst = a op b    (size 4/8)
    OP_SMULHI, OP_UMULHI,                          // dst = high 64 bits of the 128-bit product a * b
    OP_NEG, OP_NOT,                                // dst = op a
    OP_EXT,   // dst = a truncated to `size` bytes, then sign/zero-extended
    OP_SETCC, // dst = (a cc (b | imm)) ? 1 : 0
    OP_FADD, OP_FSUB, OP_FMUL, OP_FDIV,            // dst = a op (b | fimm)  (size 4/8)
    OP_FNEG, OP_FSQRT,                             // dst = op a
    OP_FSETCC, // dst = (a cc (b | fimm)) ? 1 : 0
    OP_SI2F, OP_UI2F, // dst(xmm, size) = a (signed / unsigned 64-bit)
    OP_F2SI, OP_F2UI, // dst(gp) = a (xmm, size), truncating
    OP_F2F,           // dst(xmm, size) = a (xmm of the other size)
    OP_LOAD,   // dst = [m]                     (size, sign)
    OP_STORE,  // [m] = (a | imm)               (size)
    OP_LEA,    // dst = &[m]
    OP_FNADDR, // dst = address of function `fn`
    OP_CALL,   // dst? = fn(args...)
    OP_CALLI,  // dst? = (*a)(args...)
    OP_SYSCALL, // dst = syscall(args[0], args[1..])
    OP_MEMCPY,  // copy imm bytes from [m2] to [m]
    OP_MEMZERO, // zero imm bytes at [m]
    OP_REPMOVS, // copy args[2] bytes from args[1] to args[0]
    OP_REPSTOS, // fill args[2] bytes at args[0] with byte args[1]
    OP_JMP,     // goto t1
    OP_BR,      // if (a cc (b | imm)) goto t1 else goto t2
    OP_FBR,     // same, floating point         (size 4/8)
    OP_RET,     // return a? (or imm when b_imm)
    // created by the backend only:
    OP_SWITCH,  // goto args[a - imm] when 0 <= a - imm < nargs, else goto t1   (args[] are block ids)
    OP_SELECT,  // dst = (a cc (b | imm)) ? args[0] : args[1]
    OP_RMW,     // [m] = [m] `cc` (a | imm), where `cc` holds OP_ADD/OP_SUB/OP_AND/OP_OR/OP_XOR   (size)
} Op;

// Condition codes. Float comparisons use CC_EQ..CC_GE with IEEE semantics
// (every comparison with NaN is false, except `!=`).
enum {
    CC_EQ, CC_NE, CC_LT, CC_LE, CC_GT, CC_GE, CC_B, CC_BE, CC_A, CC_AE,
    // created by the backend only: (a & b) == 0, (a & b) != 0
    CC_TZ, CC_TNZ,
};

typedef struct {
    uint8_t op, cc, size;
    bool sign, b_imm;
    bool b_mem;    // the second operand is the memory operand `m` (a folded load)
    int dst, a, b; // vregs, -1 = none
    int64_t imm;
    double fimm;
    Mem m, m2;
    int t1, t2; // branch targets (block ids)
    const char *file; // source position, for debug info
    int line;
    int fn;     // callee (function id)
    int *args;
    int nargs;
} Ins;

typedef struct {
    Ins *ins;
    int n;
    int depth; // loop nesting depth
    bool keep; // a loop preheader: never bypassed by jump threading
    bool cold; // only runs on the way to a call that never returns (set by the backend)
    // backend
    bool reachable;
    uint64_t *live_in, *live_out, *gen, *kill;
    int first_pos; // position of the first instruction
    int code_off;  // offset of the block's code, -1 until emitted
} Block;

typedef struct {
    uint8_t cls;
    // register allocation
    int start, end;   // live interval in positions (2 per instruction)
    int reg;          // physical register, or -1 if spilled
    int spill_slot;   // frame slot when spilled
    int hint_reg;     // preferred physical register, or -1
    int hint_vreg;    // prefer the register of this vreg, or -1
    uint32_t forbid;  // physical registers it must not use
    double weight;    // spill cost
} VReg;

typedef struct {
    int64_t size, align;
    int64_t off; // from rsp, assigned by the backend
} Slot;

// A loop as laid out by the front end: its blocks are contiguous in layout
// order (first..last) and are entered only from the preheader block.
typedef struct {
    int pre, first, last; // block ids
} LoopInfo;

typedef struct Func {
    const char *name;
    const char *file; // where it is declared
    int line;
    LoopInfo *loops; // innermost loops come first
    int nloops;
    int id;
    Block *blocks;
    int nblocks;
    int *order; // block layout order
    int norder;
    VReg *vregs;
    int nvregs;
    Slot *slots;
    int nslots;
    int *refs; // functions referenced by this one
    int nrefs;
    bool reachable;
    int inline_state; // 0 = not visited, 1 = being processed, 2 = done
    bool inline_ok;   // non-recursive: calls to it may be replaced by its body
    int inline_size;  // its size in IR instructions when that was decided
    bool inline_leaf; // ... and it makes no calls of its own
    bool noreturn;    // control never comes back from a call to it (exit, panic, failure handlers)
    int code_off, code_len;
    int cfi_first, cfi_count; // its unwind notes in g_cfi
} Func;

// Data symbols: string literals, float constants and global variables.
enum { SEC_RODATA, SEC_DATA, SEC_BSS };

typedef struct {
    const char *name;
    uint8_t sect;
    int64_t size, align;
    uint8_t *bytes; // NULL for SEC_BSS
    bool used;
    int64_t addr;   // virtual address, assigned at link time
} Sym;

// A 64-bit absolute address stored in initialized data.
typedef struct {
    int sym;
    int64_t off;
    int target_sym, target_fn; // exactly one is >= 0
    int64_t addend;
} DataReloc;

typedef struct {
    Func **funcs;
    int nfuncs;
    Sym *syms;
    int nsyms;
    DataReloc *drelocs;
    int ndrelocs;
    int main_fn, exit_fn; // function ids; exit_fn = -1 without the runtime
    bool main_returns_value;
    int entry_sp_sym; // the runtime's `rt_entry_sp: *i64` global (data symbol), or -1
} Module;

extern Module g_mod;

enum { OS_MACOS, OS_LINUX };
extern int g_target_os;

int add_sym(const char *name, int sect, int64_t size, int64_t align, const uint8_t *bytes);

// gen.c: type-check the program and build the IR module.
void gen_module(Program *prog);

// back.c: optimize, allocate registers, emit machine code for every
// reachable function. With `want_asm` it also produces an assembly listing.
void backend_run(bool want_asm);

// x64.c: machine code buffer and fixups, consumed by exe.c
typedef struct {
    int off;    // offset of the 32-bit field in the code
    int sym;    // data symbol, or -1
    int fn;     // function, or -1
    int64_t addend;
} CodeReloc;

extern uint8_t *g_code;
extern int g_code_len;
extern CodeReloc *g_crelocs;
extern int g_ncrelocs;
extern StrBuf g_asm;

// Debug information (-g): which source line each piece of machine code came from.
typedef struct {
    int off;  // code offset where the line starts
    int file; // 1-based index into g_dbg_files
    int line;
} LineRow;

// Unwind information: how to find the caller's frame at every point of the code.
// The CFA ("canonical frame address") is rsp before the call instruction pushed
// the return address; a function starts with CFA = rsp + 8.
enum {
    CFI_CFA_OFFSET, // from `off` on, CFA = rsp + val
    CFI_SAVE,       // register `reg` of the caller is stored at CFA - val
    CFI_RESTORE,    // register `reg` holds the caller's value again
    CFI_REMEMBER,   // push the current rules (before a return sequence in the middle of a function)
    CFI_RECALL,     // pop them again (for the code after that return)
};

typedef struct {
    int off; // code offset from which the note applies
    uint8_t op, reg;
    int32_t val;
} CfiNote;

extern CfiNote *g_cfi;
extern int g_ncfi;

extern LineRow *g_lines;
extern int g_nlines;
extern const char **g_dbg_files;
extern int g_ndbg_files;
extern bool g_debug; // write DWARF sections

typedef struct {
    uint8_t *p;
    int64_t n, cap;
} Buf;

// dwarf.c: build the .debug_abbrev, .debug_info and .debug_line contents.
void dwarf_build(int64_t text_addr, Buf *abbrev, Buf *info, Buf *line);
// dwarf.c: build the .debug_frame contents (unwind tables for every function).
void dwarf_frame_build(int64_t text_addr, Buf *frame);

// exe.c: lay out sections, apply relocations, write the executable.
void write_executable(const char *path);
extern bool g_no_inline;    // keep every call as a call
extern int64_t g_text_addr; // virtual address of the first code byte
extern bool g_strip;         // leave out symbols and section tables
extern const char *g_source_name;

#endif
