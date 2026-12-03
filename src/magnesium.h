// Magnesium compiler - shared definitions.
//
// Pipeline:  source -> tokens -> AST -> IR (virtual registers) -> register
// allocation -> machine code (x86-64; AArch64 in progress) -> Mach-O / ELF executable.
// Nothing else is involved: no assembler, no linker, no C library.
#ifndef MAGNESIUM_H
#define MAGNESIUM_H

#include <setjmp.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define MG_VERSION "0.4.0"

#define NORETURN __attribute__((noreturn))
#define PRINTF(a, b) __attribute__((format(printf, a, b)))

// ---------------------------------------------------------------- util

typedef struct {
    const char *file;
    int line, col;
} Loc;

NORETURN void fatal(const char *fmt, ...) PRINTF(1, 2);
NORETURN void error_at(Loc loc, const char *fmt, ...) PRINTF(2, 3);
// Several errors per compile: error_at prints and continues at the innermost recovery
// point *g_recover (a setjmp; NULL = exit). error_report prints and returns (the lexer);
// error_silent abandons the current construct without a message (it follows from an
// error already reported); error_help adds a "help:" line to the next error.
extern jmp_buf *g_recover;
extern int g_nerrors;
extern int g_max_errors;    // stop after this many (0 = no limit)
extern bool g_err_same_line; // drop a second error on the same line (syntax errors)
void error_report(Loc loc, const char *fmt, ...) PRINTF(2, 3);
NORETURN void error_silent(void);
void error_help(const char *fmt, ...) PRINTF(1, 2);
// Extra "note:" lines printed after every error while it is set (gen.c: the chain of
// generic instantiations that led to the code being checked). Returns NULL for none.
extern const char *(*g_error_notes)(void);
void errors_finish(void); // exit(1) with a summary if any error was reported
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
    T_UNDEFINED, T_IMPORT, T_MATCH, T_TRY, T_ERRDEFER,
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

typedef enum { TE_NAME, TE_PTR, TE_ARRAY, TE_FN, TE_SLICE, TE_TUPLE, TE_CLOSURE,
               TE_DYN, // `*dyn Trait`: a trait object (name/mod: the trait)
} TypeExprKind;

struct TypeExpr {
    TypeExprKind kind;
    Loc loc;
    const char *name;  // TE_NAME
    const char *mod;   // TE_NAME: `mod.Name`, the import alias (NULL = unqualified)
    TypeExpr **targs;  // TE_NAME: type arguments, `Name[A, B]`
    int ntargs;
    TypeExpr *elem;    // TE_PTR, TE_ARRAY, TE_SLICE
    Expr *len;         // TE_ARRAY
    TypeExpr **params; // TE_FN, TE_CLOSURE; TE_TUPLE: the element types
    int nparams;
    TypeExpr *ret;     // TE_FN, TE_CLOSURE (NULL = void)
};

typedef enum {
    E_INT, E_FLOAT, E_STR, E_BOOL, E_NULL, E_UNDEF, E_IDENT,
    E_UNARY, E_BINARY, E_CALL, E_INDEX, E_FIELD, E_CAST, E_SIZEOF,
    E_STRUCT_LIT, E_ARRAY_LIT,
    E_SLICE, // a[b..c]; b and c may be NULL
    E_TRY,   // try a / try a else b
    E_TYPE,  // a type written among the type arguments `f[[]u8]` (tex); only inside E_INDEX
    E_IS,    // a is b: a value tested against the pattern b (a bool)
    E_PATFIELDS, // a pattern `V { f, g: p }` (only in patterns): a = `V` / `E.V`, names, args = sub-patterns
    E_TUPLE,     // (a, b, ...): args = the elements (2 or more); also a tuple pattern
    E_CLOSURE,   // |x, y| body, fn(x: T) R { ... }, a local `fn name(...)`: see ClosureLit (clos)
} ExprKind;

// Patterns (`match` arms, `x is P`) are expressions: `_` is E_IDENT "_", a name is a binding
// (or a constant), `E.V` an E_FIELD, `E.V(p, q)` an E_CALL whose arguments are patterns and
// `E.V { f: p }` an E_PATFIELDS. gen.c reads them according to the type being matched.

struct Expr {
    ExprKind kind;
    Loc loc;
    uint64_t ival;      // E_INT, E_BOOL
    bool is_char;       // E_INT written as 'c'
    double fval;        // E_FLOAT
    const char *str;    // identifier / field name / struct name / string bytes
    int slen;           // E_STR
    const char *raw;    // E_STR: the literal as written (for positions inside it)
    int op;             // TokKind for E_UNARY / E_BINARY
    Expr *a, *b;        // operands; callee; base
    Expr *c;            // E_SLICE: the end bound
    int depth;          // height of the tree below this node (leaves are 0)
    Expr **args;        // call args / literal elements / E_INDEX: all items of `a[x, y]` (2 or more)
    int nargs;
    const char **names; // E_STRUCT_LIT field names
    TypeExpr *tex;      // E_CAST / E_SIZEOF / E_TYPE; E_STRUCT_LIT: `mod.Name {` or `Name[A] {` (else NULL)
    struct ClosureLit *clos; // E_CLOSURE (its expression body, if any, is `a`)
};

typedef enum {
    S_LET, S_ASSIGN, S_EXPR, S_IF, S_WHILE, S_FOR, S_LOOP, S_BREAK,
    S_CONTINUE, S_RETURN, S_DEFER, S_BLOCK, S_MATCH, S_ARM,
    S_ASM, // inline assembly (asmst)
} StmtKind;

// ---- inline assembly as written (low, docs/language.md "Inline assembly")
enum { AD_IN, AD_OUT, AD_INOUT, AD_CONST, AD_CLOBBER, AD_NOMEM };

typedef struct {
    int dir;            // AD_*
    const char *name;   // `name =` (NULL: the expression's name when it is a plain identifier)
    const char *where;  // AD_IN/OUT/INOUT: "reg", "freg" or a register name
    Loc where_loc;
    Expr *e;            // the value / place / constant
    Loc loc;
    const char **clobbers; // AD_CLOBBER: register names, "memory", "flags"
    Loc *clob_locs;
    int nclobbers;
} AsmOpnd;

typedef struct AsmStmt {
    const char *arch_name; // "x86_64" or "aarch64"
    Loc arch_loc;
    AsmOpnd *ops;
    int nops;
    Expr **strs; // the template: string literals (E_STR), one or more lines each
    int nstrs;
} AsmStmt;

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
    Expr **pats;      // S_ARM: its patterns (none = `else`); its guard `if cond` is in `e`
                      // S_LET, S_FOR without a name: pats[0] is the tuple pattern `(a, (b, _))`
    int npats;
    bool on_error;    // S_DEFER: `errdefer` (runs only when a failing `try` leaves the scope)
    struct AsmStmt *asmst; // S_ASM
    Expr *align_e;    // S_LET: `align(N) var ...` (NULL = natural alignment)
    // ---- trait: S_IF `if T: A + B { ... }` (a compile-time test; T in tex)
    struct TraitRef *bounds;
    int nbounds;
};

typedef enum { D_FN, D_STRUCT, D_ENUM, D_CONST, D_VAR, D_ALIAS,
               D_TRAIT, D_IMPL, // trait: `trait Name { ... }`, `impl Trait for Type { ... }`
} DeclKind;

// A trait named in a bound, an impl or `*dyn`: `Ord`, `m.Shape`.
typedef struct TraitRef {
    const char *name;
    const char *mod; // `m.Name`: the import alias (NULL = unqualified)
    Loc loc;
} TraitRef;

// The bounds of one type parameter: `T: Eq + Hash`.
typedef struct {
    TraitRef *refs;
    int n;
} Bounds;

typedef struct {
    const char *name;
    TypeExpr *tex;
    Loc loc;
    Expr *align_e; // struct field: `align(N) name: T` (NULL = natural alignment)
} Param;

typedef struct Unit Unit;

// A function literal (E_CLOSURE): `|x, y: T| expr`, `|x| { ... }`, `fn(x: T) R { ... }`, and the
// local function statement `fn name(x: T) R { ... }` (an S_LET of `name` whose value is this).
typedef struct ClosureLit {
    Param *params;    // a parameter's tex is NULL when it comes from the expected type (`|x|`)
    int nparams;
    TypeExpr *ret;    // `fn` forms: the written result type (NULL = void); `|...|`: NULL
    bool short_form;  // `|...|`: the result type is the expected one, or inferred from the body
    Stmt *body;       // the block, or NULL when the body is the expression `a` of the E_CLOSURE
    const char *name; // a local function's name (it may call itself), else NULL
} ClosureLit;

// A variant of an enum with payloads (a sum type).
enum { VF_UNIT, VF_TUPLE, VF_STRUCT }; // `V`, `V(A, B)`, `V { a: A }`
typedef struct {
    const char *name;
    Loc loc;
    int form;
    Param *fields; // VF_TUPLE: named "0", "1", ...
    int nfields;
} VariantDecl;

typedef struct Decl {
    DeclKind kind;
    Loc loc;
    const char *name;
    Unit *unit;            // the file it is declared in
    bool priv;             // `priv`: visible only in its own file
    const char **tparams;  // generic: type parameter names (a method: the struct's, then its own)
    int ntparams;
    int nrecv_tparams;     // a method `fn S[T].m`: how many of tparams belong to the struct
    bool recv_generic;     // a method declared as `fn S[...].m` (of a generic struct)
    const char *key;       // gen.c: the key it is registered under
    void *insts;           // gen.c: its instances (a generic)
    Param *params; // fn parameters / struct fields
    int nparams;
    TypeExpr *tex; // fn return type (NULL = void) / const, var type / alias target
    Stmt *body;
    Expr *init;
    const char **members; // enum
    Expr **member_vals;
    int nmembers;
    bool sum;              // an enum with payloads or type parameters: a sum type (variants[], one per member)
    VariantDecl *variants;
    int evaluating; // cycle guard for constants and type aliases
    bool is_union;  // D_STRUCT declared with `union`: every field at offset 0
    bool packed;    // D_STRUCT: `packed struct` / `packed union` (no padding, alignment 1)
    Expr *align_e;  // D_STRUCT, D_VAR: `align(N)` in front (NULL = natural alignment)
    Loc align_loc;
    // ---- trait
    Bounds *tbounds;        // per type parameter (parallel to tparams; NULL: no bounds at all)
    struct Decl *owner;     // a function inside `trait { }` or `impl { }`: that declaration
    struct Decl **items;    // D_TRAIT: its functions (D_FN, body NULL when required); D_IMPL: its functions
    int nitems;
    TraitRef trait_ref;     // D_IMPL: the trait (its target type is `tex`; generic: name + tparams)
} Decl;

// A source file. Files imported with a plain `import` (and the main file and std/core) are
// "open": their public names form the program-wide namespace. `import "x" as m;` adds an alias.
struct Unit {
    const char *file; // the path as given (the `file` of every Loc in it)
    int id;
    bool open;
    bool scoped;      // has names outside the shared namespace (private ones, or it is not open)
    Map aliases;      // alias -> Unit *
    Map alias_locs;   // alias -> Loc * (where it was declared)
    Map exports;      // gen.c: public name -> Decl * (a generic struct or alias as "Name[]")
    Map privs;        // gen.c: private name -> Decl *
};

typedef struct {
    Decl **decls;
    int n;
    Unit **units;
    int nunits;
} Program;

extern const char *g_lib_dir;
extern bool g_unchecked; // --unchecked: no run-time bounds checks (gen.c)
void parse_file(Program *prog, const char *path, const Loc *from);
TypeExpr *expr_to_type(Expr *e); // the type an expression such as `*Vec[i64]` spells, or NULL
// `magnesium check --stdin` / `--stdin-for PATH`: the text of the file named g_stdin_name
// (which need not exist), found by name or by real path wherever it is read
extern const char *g_stdin_name;
extern char *g_stdin_text;

// ---------------------------------------------------------------- IR
//
// A function is a list of basic blocks holding three-address instructions
// over virtual registers ("vregs"). Vregs are mutable (this is not SSA): a
// scalar local whose address is never taken simply lives in one vreg.
// Integer vregs always hold a 64-bit value that is the sign- or
// zero-extension of the source-level value, so widening casts are free.

// Register classes: integers and pointers, floating point (CLS_XMM is the older name of CLS_FP).
enum { CLS_GP, CLS_FP, CLS_XMM = CLS_FP };

// Memory operand: one of
//   [vreg base + vreg index * scale + disp]
//   [frame slot + vreg index * scale + disp]
//   [data symbol + disp]                      (pc-relative)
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
    // 128-bit vectors (created by the vectorizer, vectorize.c; only for targets with T->vec_ok).
    // Operands are vregs with VReg.vec; `size` is the lane size in bytes (1, 2, 4, 8; floats 4, 8).
    OP_VLOAD,   // dst = the 16 bytes at [m] (any alignment)
    OP_VSTORE,  // [m] = a, 16 bytes (any alignment)
    OP_VSPLAT,  // dst = a in every lane (a: GP -> its low `size` bytes; FP scalar -> the float)
    OP_VADD, OP_VSUB, OP_VMUL,       // integer lanes, wrapping
    OP_VAND, OP_VOR, OP_VXOR,        // bitwise
    OP_VSHL, OP_VSHR, OP_VSAR,       // lanes shifted by imm (b_imm), 0 <= imm < 8 * size
    OP_VMIN, OP_VMAX,                // integer lanes; `sign`: signed comparison
    OP_VFADD, OP_VFSUB, OP_VFMUL, OP_VFDIV, OP_VFSQRT, // float lanes (size 4/8), IEEE as the scalar ops
    OP_VREDUCE, // dst(GP) = the lanes of a combined with `cc` (OP_ADD/AND/OR/XOR/VMIN/VMAX), then
                // sign- (`sign`) or zero-extended from `size` bytes
    // inline assembly and volatile accesses (docs/internals.md, "Inline assembly")
    OP_ASM,     // the asm block g_mod.asms[imm]; args[] = its input operands (in AsmBlock order);
                // followed directly by one OP_ASMOUT per output. Never pure, never moved or removed.
    OP_ASMOUT,  // dst = output number imm of the OP_ASM just before (emits no code itself)
    OP_LOADV,   // volatile OP_LOAD: dst = [m] (size, sign); one access, never removed or merged
    OP_STOREV,  // volatile OP_STORE: [m] = (a | imm) (size)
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
    uint64_t forbid;  // physical registers it must not use (unused; the allocator keeps its own)
    double weight;    // spill cost
    bool vec;         // a 128-bit vector (CLS_FP; spilled to a 16-byte slot)
} VReg;

typedef struct {
    int64_t size, align;
    int64_t off; // from the stack pointer, assigned by the backend (T->frame_layout)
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
    bool local;       // private to its module (`priv`): a local symbol in the executable, whose name
                      // may be shared with other local symbols (set by the front end; default false)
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
    bool local;     // private to its module: a local symbol (as Func.local; set by the front end)
} Sym;

// A 64-bit absolute address stored in initialized data.
typedef struct {
    int sym;
    int64_t off;
    int target_sym, target_fn; // exactly one is >= 0
    int64_t addend;
} DataReloc;

// An inline assembly block after checking (gen.c, asm.c); immutable afterwards. Registers are
// numbered as the target numbers them (x64.h, a64.h), per class.
enum { AK_CLASS = -1 }; // AsmOp.fixed of an operand whose register the compiler chooses

typedef struct {
    uint8_t dir;      // AD_IN, AD_OUT, AD_INOUT, AD_CONST
    uint8_t cls;      // CLS_GP or CLS_FP
    int fixed;        // the register it is bound to, or AK_CLASS
    uint8_t size;     // the value's size in bytes (the default register width)
    bool sign;        // its type is a signed integer (outputs are re-extended)
    bool is_bool;
    const char *name; // how the template refers to it (may be NULL: only `{N}`)
    int64_t cval;     // AD_CONST: the value
    int in_idx;       // index of its vreg in OP_ASM's args (AD_IN, AD_INOUT), else -1
    int out_idx;      // its OP_ASMOUT number (AD_OUT, AD_INOUT), else -1
    Loc loc;
} AsmOp;

typedef struct {
    const char *text; // one line of the template (decoded), without the newline
    int len;
    Loc loc;          // the string literal
    const char *raw;  // the literal as written (for the column of a position in `text`)
    int off;          // where `text` starts in the decoded string
} AsmLine;

typedef struct {
    int arch;          // ARCH_X86_64 / ARCH_AARCH64
    AsmOp *ops;
    int nops;
    AsmLine *lines;
    int nlines;
    int nin, nout;     // operands in OP_ASM's args / OP_ASMOUTs
    bool nomem;        // promises not to access memory
    bool clobbers_lr;  // AArch64: x30 is destroyed (the function saves it)
    uint64_t fixed_mask; // packed mask (target.h): every fixed operand register and clobber
} AsmBlock;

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
    AsmBlock *asms;   // inline assembly blocks (OP_ASM's imm)
    int nasms;
} Module;

extern Module g_mod;

enum { OS_MACOS, OS_LINUX };
extern int g_target_os;
enum { ARCH_X86_64, ARCH_AARCH64 };
extern int g_target_arch; // --arch (back.c; the back end's Target T follows it)

int add_sym(const char *name, int sect, int64_t size, int64_t align, const uint8_t *bytes);

// asm.c (with x64asm.c, a64asm.c): inline assembly, for gen.c
bool asm_register(int arch, const char *name, int *cls, int *reg); // a register name of `arch`
const char *asm_reg_reserved(int arch, int cls, int reg);           // why it cannot be used, or NULL
const char *asm_reg_str(int arch, int cls, int reg);                // its name (64-bit / full width)
void asm_check(AsmBlock *ab); // the template, assembled with stand-in registers: errors at their columns
Loc asm_loc(const AsmLine *ln, int col);

// gen.c: type-check the program and build the IR module.
void gen_module(Program *prog);

// back.c: optimize, allocate registers, emit machine code for every
// reachable function, for the target selected by g_target_arch. With
// `want_asm` it also produces an assembly listing.
void backend_run(bool want_asm);

// code.c: machine code buffer and fixups, consumed by exe.c
typedef struct {
    int off;    // offset of the field in the code
    int sym;    // data symbol, or -1
    int fn;     // function, or -1
    int64_t addend;
    uint8_t kind; // what kind of field (meaning private to the target; x86-64: always 0, pc-relative 32-bit)
} CodeReloc;

extern uint8_t *g_code;
extern int g_code_len;
extern CodeReloc *g_crelocs;
extern int g_ncrelocs;
extern StrBuf g_asm;
extern bool g_strict_asm; // --strict-asm: a listing that NASM reassembles into the same bytes (x86-64)

// Debug information (-g): which source line each piece of machine code came from.
typedef struct {
    int off;  // code offset where the line starts
    int file; // 1-based index into g_dbg_files
    int line;
} LineRow;

// Unwind information: how to find the caller's frame at every point of the code.
// The CFA ("canonical frame address") is the stack pointer at the call (on x86-64: rsp
// before the call instruction pushed the return address; a function starts with
// CFA = rsp + 8). Register numbers in the notes are DWARF register numbers.
enum {
    CFI_CFA_OFFSET, // from `off` on, CFA = stack pointer + val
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
extern bool g_no_vectorize; // --no-vectorize: no SIMD loops (vectorize.c)
extern int64_t g_text_addr; // virtual address of the first code byte
extern bool g_strip;         // leave out symbols and section tables
extern const char *g_source_name;

#endif
