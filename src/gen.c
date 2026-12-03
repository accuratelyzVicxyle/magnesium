// Magnesium compiler - type checking and IR generation (one pass over the AST).
//
// Conventions:
//  * Scalars (ints, floats, bools, pointers) live in virtual registers. A
//    scalar local stays in one vreg for its whole life unless its address is
//    taken somewhere in the function, in which case it gets a stack slot.
//  * Aggregates (structs, arrays) always live in memory; an aggregate value
//    is described by a memory operand. They are passed to functions as a
//    pointer to a private copy and returned through a hidden pointer.
//  * Constants fold while the IR is built, and conditions compile straight
//    to compare-and-branch instructions.
#include "magnesium.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

Module g_mod;
int g_target_os;
// Defined (and set by --arch) in the back end; this weak copy only keeps a front end
// without that support linkable, and gives way to the real one.
__attribute__((weak)) int g_target_arch;

// ---------------------------------------------------------------- types

typedef enum { TY_VOID, TY_BOOL, TY_INT, TY_FLOAT, TY_PTR, TY_ARRAY, TY_STRUCT, TY_FN, TY_SLICE, TY_TUPLE, TY_CLOSURE } TypeKind;

typedef struct Type Type;

typedef struct {
    const char *name;
    Type *ty;
    int64_t offset;
} Field;

// A variant of a sum type (an enum with payloads): its payload fields, with offsets from the
// start of the whole value (see sum_layout).
typedef struct {
    const char *name;
    int form; // VF_UNIT, VF_TUPLE, VF_STRUCT
    Field *fields;
    int nfields;
} Variant;

// The type arguments of a generic instance: parameter names and the types they stand for
// (NULL while a call's arguments are still being matched).
typedef struct TEnv {
    const char **names;
    Type **types;
    int n;
} TEnv;

// An instance of a generic, and where it was asked for: errors in its code are followed by
// notes that walk this chain back to ordinary code.
typedef struct Inst {
    const char *name;
    Loc at;
    struct Inst *parent;
    int depth;
    const char *def_check; // trait: a generic checked at its definition (the bounds, for the note)
} Inst;

struct Type {
    TypeKind kind;
    int bits;  // TY_INT, TY_FLOAT
    bool sign; // TY_INT
    Type *elem;  // TY_PTR, TY_ARRAY, TY_SLICE
    int64_t len; // TY_ARRAY
    // TY_STRUCT
    const char *name;
    const char *key; // unique: the key it is registered under (instances: `Vec[]@3[i64]`-style)
    TEnv *env;       // an instance of a generic struct: its type arguments (decl is the generic)
    Inst *inst;
    Decl *decl;
    Field *fields;
    int nfields;
    bool fields_done, fields_busy, laid_out, computing;
    bool broken; // its declaration has an error: uses of it are not reported again
    // a sum type (an enum with payloads) is a TY_STRUCT with `sum` set: no fields, but variants;
    // its value is a tag (tag_size bytes at offset 0, the variant's index) and a payload
    bool sum;
    Variant *variants;
    int nvariants;
    int tag_size;
    Loc loc; // where an array type was written (for diagnostics)
    int64_t size, align;
    // TY_FN, TY_CLOSURE (a TY_CLOSURE's `elem` is the TY_FN of the same signature);
    // TY_TUPLE: its elements are `fields` ("0", "1", ...), laid out like a struct's
    Type *ret;
    Type **params;
    int nparams;
    Type *ptr_cache, *slice_cache;
    // ---- trait: two kinds of TY_STRUCT without a declaration
    struct Trait *dyn;       // `*dyn Trait`: two words, the data pointer and the vtable's address
    bool param;              // an opaque type parameter (definition checks of generics with bounds)
    struct Trait **pbounds;  // param: the traits it implements
    int npbounds;
};

typedef struct {
    const char *name;
    Type *ty;
    Decl *d;
    int id;
    TEnv *env;  // an instance of a generic: its type arguments (d is the generic)
    Inst *inst;
} Fn;

typedef struct Var {
    const char *name;
    Type *ty;
    bool in_reg;
    int reg; // home vreg when in_reg
    Mem m;   // home memory otherwise
    bool mut;
    // A local slice whose address is never taken keeps a copy of its two
    // words in vregs, so indexing it does not reload them from memory.
    bool sl_cached;
    int sl_ptr, sl_len;
    bool poisoned; // its `let` failed: statements that use it are skipped silently
    struct Var *next;
    bool captured; // a closure's copy of a variable of an enclosing function (read-only)
} Var;

typedef struct DeferRec {
    Stmt *s;
    Var *vars_at;
    struct DeferRec *next;
    bool on_error; // errdefer
} DeferRec;

typedef struct Scope {
    Var *vars;
    DeferRec *defers;
    struct Scope *parent;
} Scope;

typedef struct Loop {
    int brk, cont; // block ids
    Scope *scope;
    bool brk_used;
    struct Loop *parent;
} Loop;

typedef enum { VK_VOID, VK_IMM, VK_FIMM, VK_REG, VK_MEM } ValKind;

typedef struct {
    Type *ty;
    ValKind k;
    int64_t imm; // VK_IMM (canonical: sign/zero-extended to 64 bits)
    double fimm; // VK_FIMM
    int reg;     // VK_REG
    Mem m;       // VK_MEM: where the aggregate lives
    bool is_var; // VK_REG: the vreg is a variable's home, not a fresh temporary
    bool lvalue; // VK_MEM: refers to an existing object (copy before giving away)
    bool mut;    // VK_MEM: that object is assignable
    bool parts;  // VK_MEM slice: its pointer and length are also in these vregs
    int part_ptr, part_len;
} Val;

typedef struct {
    Type *ty;
    bool is_reg;
    int reg;
    Mem m;
    bool mut;
    bool slice_part; // the `len` or `ptr` of a slice (never assignable)
} Place;

#define NOMEM ((Mem){-1, -1, 1, 0, -1, -1})

static Map types, fns, globals, consts, enum_vals, aliases, enum_decls;
static Map generics; // generic structs and aliases, under "Name[]" (scoped like other names)
static Map gfns;     // generic functions
static Map gmethods; // methods of generic structs ("Vec[].push") and methods with their own type parameters
static Fn **fn_list;
static int nfn_list;
static Type **all_structs;
static int nall_structs;
static TEnv *tenv;     // the type arguments in force (inside a generic instance)
static Inst *cur_inst; // the instance whose code is being checked
#define MAX_INST_DEPTH 64

// ---- trait: what the hooks in the code below call (the code is in the section "traits")
typedef struct Trait Trait;
static TEnv *env_with_self(TEnv *env, Type *self);
static void check_impl_sig(Decl *g, Type *ft, Type *recv);
static bool def_checking; // a definition check is running: nothing is registered, no vtable is made
static Fn *def_instance(Decl *g, Type **ta, Type *recv);
static void trait_no_field(Type *st, const char *name, Loc loc);
static Type *dyn_type_of(TypeExpr *te);
static void check_bounds(Decl *g, Type **ta, Loc at);
static Fn *trait_find_method(Type *st, const char *name, Loc loc);
static bool op_overloaded(Type *t);
static Val gen_op_trait(int op, Val l, Val r, Loc loc);
static Val gen_neg_trait(Val v, Loc loc);
static Val coerce_dyn(Val v, Type *to, Loc loc, const char *what);
static void trait_print(Val a, Loc loc);
static void trait_check_spec(bool has_spec, Type *t, Loc at, Loc arg_loc);
static void trait_fmt_value(int out, Val a, Loc loc);
static bool trait_builtin(Expr *e, const char *name, Val *out);
static void gen_static_if(Stmt *s);
static void declare_impl_fn(Decl *d);
static void declare_impl_generic_fn(Decl *d);
static bool trait_decl_key(Decl *d);
static void trait_steps(int step);
static bool trait_method_recv(Val bv, Type *st, Expr *c, Fn **direct, Type **fty, int *callee, Val *self);
static Fn *trait_static_fn(Type *t, const char *name, Loc loc);
static void trait_no_method(Type *st, const char *name, Loc loc);

// ---------------------------------------------------------------- modules
//
// Names of open files' public declarations are stored under their plain names; private
// names and those of files imported only with `as` under "name@N" (N: the file's unit id).
// A name written in file F is looked up as F's scoped name first, then as a shared one.

static Program *g_prog;
static Map units_by_file;

static Unit *unit_of(Loc loc) {
    static const char *last_file;
    static Unit *last;
    if (!loc.file) return NULL;
    if (loc.file == last_file) return last;
    last_file = loc.file;
    last = map_get(&units_by_file, loc.file);
    return last;
}

static const char *scoped_key(const char *name, Unit *u) { return sfmt("%s@%d", name, u->id); }

static void *lookup(Map *m, const char *name, Loc loc) {
    Unit *u = unit_of(loc);
    if (u && u->scoped) {
        void *r = map_get(m, scoped_key(name, u));
        if (r) return r;
    }
    return map_get(m, name);
}

// The key a declaration is registered under (`base` is its name, or `Name[]` for a generic type).
static const char *decl_key_of(Decl *d, const char *base) {
    if (d->unit && (d->priv || !d->unit->open)) return scoped_key(base, d->unit);
    return base;
}

static Var *local_var(const char *name);
// clos (tuples and closures, see "clos: tuples and closures" below)
struct ClosCtx;
static struct ClosCtx *clos_cur; // the closure whose body is being compiled, if any
static Type *ty_infer;           // fn_ret of a closure whose result type is that of its first `return`
static Var *clos_capture(const char *name);

// Is `e` the name of a module imported with `import "..." as name;` in its file?
static Unit *alias_unit(Expr *e) {
    if (e->kind != E_IDENT) return NULL;
    Unit *u = unit_of(e->loc);
    if (!u || !u->aliases.n) return NULL;
    Unit *t = map_get(&u->aliases, e->str);
    if (!t || local_var(e->str)) return NULL;
    return t;
}

static Unit *alias_named(const char *alias, Loc loc) {
    Unit *u = unit_of(loc);
    return u && u->aliases.n ? map_get(&u->aliases, alias) : NULL;
}

static Type *ty_void, *ty_bool, *ty_i8, *ty_i16, *ty_i32, *ty_i64;
static Type *ty_u8, *ty_u16, *ty_u32, *ty_u64, *ty_f32, *ty_f64;

// per-function state
static Func *F;
static int cur;
static bool terminated;
static Scope *scope;
static Loop *loop;
static Type *fn_ret;
static int sret_reg;
static int loop_depth, defer_depth;
static Map addr_taken;
static Map addr_direct; // locals whose own storage is exposed: `&x`, `&x.f` (but not `&x[i]`)
static Loc cur_loc; // source position of the statement being compiled

// ---------------------------------------------------------------- error recovery
//
// After an error the checker goes on with the next statement, declaration or function
// (see error_at). To keep one mistake from producing a cascade of follow-up errors, a
// name whose declaration failed is "poisoned": anything that uses it is abandoned
// silently (error_silent), as is anything that uses a struct whose layout failed.

static Map poisoned;       // global names whose declaration failed
static Map undef_reported; // per function: names already reported as undefined
static bool fn_failed;     // the function being compiled had an error
static bool in_body;       // compiling a function body (not a global initializer)

static void reset_after_error(void);
enum { SUG_VALUE, SUG_FN, SUG_TYPE };
NORETURN static void unknown_name(Loc loc, const char *name, int what, const char *msg);

// Run `body`; if it reports an error, run `on_error` and go on.
#define GUARDED(body, on_error)                                                                                \
    do {                                                                                                       \
        jmp_buf jb_, *saved_rec_ = g_recover;                                                                  \
        TEnv *saved_env_ = tenv;                                                                               \
        Inst *saved_inst_ = cur_inst;                                                                          \
        g_recover = &jb_;                                                                                      \
        if (setjmp(jb_) == 0) {                                                                                \
            body;                                                                                              \
        } else {                                                                                               \
            g_recover = saved_rec_;                                                                            \
            tenv = saved_env_;                                                                                 \
            cur_inst = saved_inst_;                                                                            \
            reset_after_error();                                                                               \
            on_error;                                                                                          \
        }                                                                                                      \
        g_recover = saved_rec_;                                                                                \
    } while (0)

static Type *new_type(TypeKind k) {
    Type *t = xalloc(sizeof *t);
    t->kind = k;
    return t;
}

static Type *prim(const char *name, TypeKind k, int bits, bool sign) {
    Type *t = new_type(k);
    t->bits = bits;
    t->sign = sign;
    t->name = t->key = name; // trait: methods of built-in types are registered as `i64.m`
    map_put(&types, name, t);
    return t;
}

static Type *ptr_to(Type *t) {
    if (!t->ptr_cache) {
        t->ptr_cache = new_type(TY_PTR);
        t->ptr_cache->elem = t;
    }
    return t->ptr_cache;
}

static Type *array_of(Type *t, int64_t n) {
    Type *a = new_type(TY_ARRAY);
    a->elem = t;
    a->len = n;
    return a;
}

// []T: a pointer and a length, two words that are copied around like a small struct.
static Type *slice_of(Type *t) {
    if (!t->slice_cache) {
        t->slice_cache = new_type(TY_SLICE);
        t->slice_cache->elem = t;
    }
    return t->slice_cache;
}

static bool is_agg(Type *t) {
    return t->kind == TY_STRUCT || t->kind == TY_ARRAY || t->kind == TY_SLICE || t->kind == TY_TUPLE || t->kind == TY_CLOSURE;
}
static bool is_byte(Type *t) { return t->kind == TY_INT && t->bits == 8; }
static bool is_ptrlike(Type *t) { return t->kind == TY_PTR || t->kind == TY_FN; }
static int cls_of(Type *t) { return t->kind == TY_FLOAT ? CLS_XMM : CLS_GP; }
static bool tsign(Type *t) { return t->kind == TY_INT && t->sign; }

static bool type_eq(Type *a, Type *b) {
    if (a == b) return true;
    if (a->kind != b->kind) return false;
    switch (a->kind) {
    case TY_INT: return a->bits == b->bits && a->sign == b->sign;
    case TY_FLOAT: return a->bits == b->bits;
    case TY_PTR:
    case TY_SLICE: return type_eq(a->elem, b->elem);
    case TY_ARRAY: return a->len == b->len && type_eq(a->elem, b->elem);
    case TY_TUPLE:
        if (a->nfields != b->nfields) return false;
        for (int i = 0; i < a->nfields; i++)
            if (!type_eq(a->fields[i].ty, b->fields[i].ty)) return false;
        return true;
    case TY_FN:
    case TY_CLOSURE:
        if (a->nparams != b->nparams || !type_eq(a->ret, b->ret)) return false;
        for (int i = 0; i < a->nparams; i++)
            if (!type_eq(a->params[i], b->params[i])) return false;
        return true;
    case TY_STRUCT: return false;
    default: return true;
    }
}

static void type_str_sb(StrBuf *sb, Type *t) {
    switch (t->kind) {
    case TY_VOID: sb_puts(sb, "void"); break;
    case TY_BOOL: sb_puts(sb, "bool"); break;
    case TY_INT: sb_printf(sb, "%c%d", t->sign ? 'i' : 'u', t->bits); break;
    case TY_FLOAT: sb_printf(sb, "f%d", t->bits); break;
    case TY_PTR:
        sb_puts(sb, "*");
        type_str_sb(sb, t->elem);
        break;
    case TY_ARRAY:
        sb_printf(sb, "[%lld]", (long long)t->len);
        type_str_sb(sb, t->elem);
        break;
    case TY_STRUCT: sb_puts(sb, t->name); break;
    case TY_SLICE:
        sb_puts(sb, "[]");
        type_str_sb(sb, t->elem);
        break;
    case TY_FN:
    case TY_CLOSURE:
        sb_puts(sb, t->kind == TY_FN ? "fn(" : "|");
        for (int i = 0; i < t->nparams; i++) {
            if (i) sb_puts(sb, ", ");
            type_str_sb(sb, t->params[i]);
        }
        sb_puts(sb, t->kind == TY_FN ? ")" : "|");
        if (t->ret->kind != TY_VOID) {
            sb_puts(sb, " ");
            type_str_sb(sb, t->ret);
        }
        break;
    case TY_TUPLE:
        sb_puts(sb, "(");
        for (int i = 0; i < t->nfields; i++) {
            if (i) sb_puts(sb, ", ");
            type_str_sb(sb, t->fields[i].ty);
        }
        sb_puts(sb, ")");
        break;
    }
}

static const char *type_str(Type *t) {
    StrBuf sb = {0};
    type_str_sb(&sb, t);
    return sb.s;
}

// Like type_str, but different struct types always give different strings (two files may
// each have a private `Node`): the key of a list of type arguments.
static void type_key_sb(StrBuf *sb, Type *t) {
    switch (t->kind) {
    case TY_STRUCT: sb_puts(sb, t->key); break;
    case TY_PTR: sb_puts(sb, "*"); type_key_sb(sb, t->elem); break;
    case TY_SLICE: sb_puts(sb, "[]"); type_key_sb(sb, t->elem); break;
    case TY_ARRAY: sb_printf(sb, "[%lld]", (long long)t->len); type_key_sb(sb, t->elem); break;
    case TY_FN:
    case TY_CLOSURE:
        sb_puts(sb, t->kind == TY_FN ? "fn(" : "|");
        for (int i = 0; i < t->nparams; i++) {
            if (i) sb_puts(sb, ",");
            type_key_sb(sb, t->params[i]);
        }
        sb_puts(sb, t->kind == TY_FN ? ")" : "|");
        type_key_sb(sb, t->ret);
        break;
    case TY_TUPLE: sb_puts(sb, t->key); break;
    default: type_str_sb(sb, t);
    }
}

static const char *targs_key(Type **ts, int n) {
    StrBuf sb = {0};
    sb_puts(&sb, "[");
    for (int i = 0; i < n; i++) {
        if (i) sb_puts(&sb, ",");
        type_key_sb(&sb, ts[i]);
    }
    sb_puts(&sb, "]");
    return sb.s;
}

// `[i64, *u8]` for messages and type names; `compact` leaves out the spaces (symbol names).
static const char *targs_str(Type **ts, int n, bool compact) {
    StrBuf sb = {0};
    sb_puts(&sb, "[");
    for (int i = 0; i < n; i++) {
        if (i) sb_puts(&sb, compact ? "," : ", ");
        const char *a = type_str(ts[i]);
        if (compact) {
            for (const char *p = a; *p; p++)
                if (*p != ' ') sb_printf(&sb, "%c", *p);
        } else {
            sb_puts(&sb, a);
        }
    }
    sb_puts(&sb, "]");
    return sb.s;
}

typedef struct CV CV;
static Type *resolve(TypeExpr *te);
static Decl *qual_decl(const char *alias, const char *name, bool generic, Loc loc);
static int64_t *enum_member(Expr *e);
static Decl *const_named(Expr *e);
static Type *resolve_alias(Decl *d);
static bool const_eval(Expr *e, CV *out);
static double int_to_fconst(Type *t, int64_t v, bool is_unsigned);

static void sum_variants(Type *t);

static void ensure_fields(Type *t) {
    if (t->broken) error_silent();
    if (t->fields_done) {
        if (t->fields_busy) // e.g. struct S { a: [sizeof(S)]u8 }
            error_at(t->decl->loc, "the layout of struct `%s` depends on its own size", t->name);
        return;
    }
    t->fields_done = t->fields_busy = true;
    Decl *d = t->decl;
    if (t->sum) {
        sum_variants(t);
        t->fields_busy = false;
        return;
    }
    t->nfields = d->nparams;
    t->fields = xalloc(sizeof(Field) * (size_t)d->nparams);
    TEnv *saved_env = tenv;
    Inst *saved_inst = cur_inst;
    tenv = t->env; // the field types of an instance see its type arguments (and nothing else)
    if (t->env) cur_inst = t->inst;
    for (int i = 0; i < d->nparams; i++) {
        for (int j = 0; j < i; j++)
            if (strcmp(d->params[j].name, d->params[i].name) == 0)
                error_at(d->params[i].loc, "duplicate field `%s` in struct `%s`", d->params[i].name, t->name);
        t->fields[i].name = d->params[i].name;
        t->fields[i].ty = resolve(d->params[i].tex);
        if (t->fields[i].ty->kind == TY_VOID)
            error_at(d->params[i].loc, "field `%s` cannot have type `void`", d->params[i].name);
    }
    tenv = saved_env;
    cur_inst = saved_inst;
    t->fields_busy = false;
}

// The variants of sum type `t`, with their payload types resolved (in t's type arguments).
static void sum_variants(Type *t) {
    Decl *d = t->decl;
    t->nvariants = d->nmembers;
    t->variants = xalloc(sizeof(Variant) * (size_t)(d->nmembers + 1));
    TEnv *saved_env = tenv;
    Inst *saved_inst = cur_inst;
    tenv = t->env;
    if (t->env) cur_inst = t->inst;
    for (int i = 0; i < d->nmembers; i++) {
        VariantDecl *vd = &d->variants[i];
        Variant *v = &t->variants[i];
        for (int j = 0; j < i; j++)
            if (strcmp(d->variants[j].name, vd->name) == 0)
                error_at(vd->loc, "duplicate variant `%s` in enum `%s`", vd->name, d->name);
        if (d->member_vals[i])
            error_at(d->member_vals[i]->loc, "a variant of an enum with payloads cannot have a value (`= ...`)");
        if (vd->form != VF_UNIT && !vd->nfields)
            error_at(vd->loc, "variant `%s` has an empty payload; write `%s` for a variant without one", vd->name, vd->name);
        v->name = vd->name;
        v->form = vd->form;
        v->nfields = vd->nfields;
        v->fields = xalloc(sizeof(Field) * (size_t)(vd->nfields + 1));
        for (int k = 0; k < vd->nfields; k++) {
            for (int j = 0; j < k; j++)
                if (strcmp(vd->fields[j].name, vd->fields[k].name) == 0)
                    error_at(vd->fields[k].loc, "duplicate field `%s` in variant `%s.%s`", vd->fields[k].name, d->name,
                             vd->name);
            v->fields[k].name = vd->fields[k].name;
            v->fields[k].ty = resolve(vd->fields[k].tex);
            if (v->fields[k].ty->kind == TY_VOID)
                error_at(vd->fields[k].loc, "a payload cannot have type `void`");
        }
    }
    tenv = saved_env;
    cur_inst = saved_inst;
}

#define MAX_OBJECT 0x7fffffffLL // displacements are 32-bit, so no object may be larger
static int64_t type_size(Type *t);
static void sum_layout(Type *t);
// A closure value: the code pointer, then CLOSURE_ENV_BYTES for the values it captured (see
// "clos: tuples and closures" below), 64 bytes in all, a cache line. 56 bytes hold seven words:
// enough for the few small values (numbers, pointers, slices, small structs) that closures
// capture in practice; bigger state is captured through a pointer. Not enough for another
// closure (64 bytes): a closure that calls other closures captures pointers to them. The size
// is part of the layout and calling convention of every closure type.
#define CLOSURE_ENV_BYTES 56
#define CLOSURE_BYTES (8 + CLOSURE_ENV_BYTES)
static void tuple_layout(Type *t);
static int64_t align_value(Expr *e);

static int64_t type_align(Type *t) {
    switch (t->kind) {
    case TY_ARRAY: return type_align(t->elem);
    case TY_SLICE:
    case TY_CLOSURE: return 8;
    case TY_TUPLE:
    case TY_STRUCT:
        type_size(t);
        return t->align;
    default: return type_size(t);
    }
}

static int64_t type_size(Type *t) {
    switch (t->kind) {
    case TY_VOID: return 1;
    case TY_BOOL: return 1;
    case TY_INT:
    case TY_FLOAT: return t->bits / 8;
    case TY_PTR:
    case TY_FN: return 8;
    case TY_SLICE: return 16; // { ptr, len }
    case TY_CLOSURE: return CLOSURE_BYTES; // { code, captured values }
    case TY_TUPLE:
        if (!t->laid_out) tuple_layout(t);
        return t->size;
    case TY_ARRAY: {
        int64_t es = type_size(t->elem);
        if (es && t->len > MAX_OBJECT / es) {
            if (t->loc.file) error_at(t->loc, "array type is too large: objects are limited to 2 GiB");
            fatal("array type is too large: objects are limited to 2 GiB");
        }
        return t->len * es;
    }
    case TY_STRUCT:
        if (t->broken) error_silent();
        if (!t->laid_out) {
            ensure_fields(t);
            if (t->computing)
                error_at(t->decl->loc, "%s `%s` contains itself by value (use a pointer)", t->sum ? "enum" : "struct",
                         t->name);
            t->computing = true;
            if (t->sum) {
                sum_layout(t);
                t->computing = false;
                t->laid_out = true;
                return t->size;
            }
            // C's layout; a union puts every field at 0, `packed` drops the padding, `align(N)` raises
            // the alignment of a field or of the whole struct (docs/language.md, "Unions, packed structs")
            Decl *sd = t->decl;
            bool packed = sd && sd->packed, uni = sd && sd->is_union;
            int64_t off = 0, al = 1;
            for (int i = 0; i < t->nfields; i++) {
                int64_t a = packed ? 1 : type_align(t->fields[i].ty);
                Expr *fa = sd && i < sd->nparams ? sd->params[i].align_e : NULL;
                if (fa) {
                    int64_t req = align_value(fa);
                    if (!packed && req < a)
                        error_at(fa->loc, "`align(%lld)` would lower the alignment of field `%s` below its natural %lld (a `packed` struct can do that)",
                                 (long long)req, t->fields[i].name, (long long)a);
                    a = req;
                }
                if (!uni) off = (off + a - 1) / a * a;
                t->fields[i].offset = uni ? 0 : off;
                int64_t fs = type_size(t->fields[i].ty);
                if (!uni) off += fs;
                else if (fs > off) off = fs;
                if (a > al) al = a;
            }
            if (sd && sd->align_e) {
                int64_t req = align_value(sd->align_e);
                if (!packed && req < al)
                    error_at(sd->align_e->loc, "`align(%lld)` is less than the natural alignment of `%s` (%lld)", (long long)req,
                             t->name, (long long)al);
                if (req > al) al = req;
            }
            if (off > MAX_OBJECT) error_at(t->decl->loc, "%s `%s` is too large: objects are limited to 2 GiB", uni ? "union" : "struct", t->name);
            t->size = (off + al - 1) / al * al;
            t->align = al;
            t->computing = false;
            t->laid_out = true;
        }
        return t->size;
    }
    return 0;
}

// The layout of a sum type: the tag (u8, or u16/u32 for very many variants) at offset 0; the
// payload area after it, aligned for the most aligned payload field; each variant's payload
// laid out there like a C struct of its fields. The C equivalent is
// `struct { uint8_t tag; union { struct { ... } V1; ... } payload; }`.
static void sum_layout(Type *t) {
    int n = t->nvariants;
    t->tag_size = n <= 256 ? 1 : n <= 65536 ? 2 : 4;
    int64_t al = 1;
    for (int i = 0; i < n; i++)
        for (int k = 0; k < t->variants[i].nfields; k++) {
            int64_t a = type_align(t->variants[i].fields[k].ty);
            if (a > al) al = a;
        }
    int64_t start = (t->tag_size + al - 1) / al * al, most = 0;
    for (int i = 0; i < n; i++) {
        Variant *v = &t->variants[i];
        int64_t off = 0, val = 1;
        for (int k = 0; k < v->nfields; k++) {
            int64_t a = type_align(v->fields[k].ty);
            off = (off + a - 1) / a * a;
            v->fields[k].offset = start + off;
            off += type_size(v->fields[k].ty);
            if (off > MAX_OBJECT) error_at(t->decl->loc, "enum `%s` is too large: objects are limited to 2 GiB", t->name);
            if (a > val) val = a;
        }
        off = (off + val - 1) / val * val;
        if (off > most) most = off;
    }
    if (al < t->tag_size) al = t->tag_size;
    if (start + most > MAX_OBJECT) error_at(t->decl->loc, "enum `%s` is too large: objects are limited to 2 GiB", t->name);
    t->size = (start + most + al - 1) / al * al;
    t->align = al;
}

// The index of the variant `name` of sum type `t`, or -1.
static int variant_index(Type *t, const char *name) {
    ensure_fields(t);
    for (int i = 0; i < t->nvariants; i++)
        if (strcmp(t->variants[i].name, name) == 0) return i;
    return -1;
}

static int find_field(Type *st, const char *name) {
    ensure_fields(st);
    type_size(st);
    for (int i = 0; i < st->nfields; i++)
        if (strcmp(st->fields[i].name, name) == 0) return i;
    return -1;
}

// ---------------------------------------------------------------- constants

struct CV {
    int kind; // 0 int, 1 float, 2 bool
    int64_t i;
    double f;
};

static bool layout_builtin(Expr *e, int64_t *out);

// The N of `align(N)`: a compile-time power of two from 1 to 4096.
static int64_t align_value(Expr *e) {
    CV cv;
    if (!const_eval(e, &cv) || cv.kind != 0) error_at(e->loc, "`align(...)` needs a compile-time integer");
    if (cv.i < 1 || cv.i > 4096 || (cv.i & (cv.i - 1)))
        error_at(e->loc, "an alignment must be a power of two from 1 to 4096, not %lld", (long long)cv.i);
    return cv.i;
}

static void check_fits(Loc loc, Type *t, uint64_t mag, bool neg) {
    bool ok;
    if (neg && mag == 0) neg = false;
    if (t->sign) {
        uint64_t lim = (uint64_t)1 << (t->bits - 1);
        ok = neg ? mag <= lim : mag <= lim - 1;
    } else {
        ok = !neg && (t->bits == 64 || mag <= ((uint64_t)1 << t->bits) - 1);
    }
    if (!ok)
        error_at(loc, "integer literal `%s%llu` does not fit in type `%s`", neg ? "-" : "",
                 (unsigned long long)mag, type_str(t));
}

// Bring a value into the canonical 64-bit form of integer type `t`.
static int64_t wrap_int(Type *t, int64_t v) {
    if (t->kind != TY_INT || t->bits >= 64) return v;
    int sh = 64 - t->bits;
    if (t->sign) return (int64_t)((uint64_t)v << sh) >> sh;
    return (int64_t)(((uint64_t)v << sh) >> sh);
}

static bool builtin_const(const char *name, bool *out) {
    if (strcmp(name, "OS_MACOS") == 0) return *out = g_target_os == OS_MACOS, true;
    if (strcmp(name, "OS_LINUX") == 0) return *out = g_target_os == OS_LINUX, true;
    if (strcmp(name, "ARCH_X86_64") == 0) return *out = g_target_arch == ARCH_X86_64, true;
    if (strcmp(name, "ARCH_AARCH64") == 0) return *out = g_target_arch == ARCH_AARCH64, true;
    return false;
}

// Compile-time evaluation of scalar constant expressions (array lengths,
// enum values, global initializers).
static bool const_eval(Expr *e, CV *out) {
    CV a, b;
    bool bc;
    switch (e->kind) {
    case E_INT: *out = (CV){0, (int64_t)e->ival, 0}; return true;
    case E_FLOAT: *out = (CV){1, 0, e->fval}; return true;
    case E_BOOL: *out = (CV){2, (int64_t)e->ival, 0}; return true;
    case E_SIZEOF: {
        Type *t = resolve(e->tex);
        if (t->kind == TY_VOID) error_at(e->loc, "`void` has no size");
        *out = (CV){0, type_size(t), 0};
        return true;
    }
    case E_CALL: { // alignof(T), offsetof(T, f)
        int64_t v;
        if (!layout_builtin(e, &v)) return false;
        *out = (CV){0, v, 0};
        return true;
    }
    case E_IDENT:
    case E_FIELD: {
        Decl *c = const_named(e);
        if (!c) {
            if (e->kind == E_FIELD) {
                int64_t *v = enum_member(e);
                if (!v) return false;
                *out = (CV){0, *v, 0};
                return true;
            }
            if (!builtin_const(e->str, &bc)) return false;
            *out = (CV){2, bc, 0};
            return true;
        }
        if (c->evaluating) error_at(c->loc, "constant `%s` is defined in terms of itself", c->name);
        c->evaluating++;
        TEnv *saved_env = tenv; // a constant is the same everywhere, also inside a generic
        tenv = NULL;
        bool ok = const_eval(c->init, out);
        tenv = saved_env;
        c->evaluating--;
        if (ok && c->tex) {
            Type *t = resolve(c->tex);
            if (t->kind == TY_FLOAT && out->kind == 0) *out = (CV){1, 0, (double)out->i};
            else if (t->kind == TY_INT && out->kind == 0) out->i = wrap_int(t, out->i);
        }
        return ok;
    }
    case E_CAST: {
        if (!const_eval(e->a, &a)) return false;
        Type *t = resolve(e->tex);
        if (t->kind == TY_INT) {
            int64_t v = a.kind == 1 ? (int64_t)a.f : a.i;
            *out = (CV){0, wrap_int(t, v), 0};
        } else if (t->kind == TY_FLOAT) {
            double f = a.kind == 1 ? a.f : int_to_fconst(t, a.i, false);
            *out = (CV){1, 0, t->bits == 32 ? (double)(float)f : f};
        } else if (t->kind == TY_BOOL && a.kind != 1) {
            *out = (CV){2, a.i != 0, 0};
        } else {
            return false;
        }
        return true;
    }
    case E_UNARY:
        if (!const_eval(e->a, &a)) return false;
        if (e->op == T_MINUS && a.kind == 0) *out = (CV){0, (int64_t)(0 - (uint64_t)a.i), 0};
        else if (e->op == T_MINUS && a.kind == 1) *out = (CV){1, 0, -a.f};
        else if (e->op == T_TILDE && a.kind == 0) *out = (CV){0, ~a.i, 0};
        else if (e->op == T_BANG && a.kind == 2) *out = (CV){2, !a.i, 0};
        else return false;
        return true;
    case E_BINARY: {
        if (!const_eval(e->a, &a) || !const_eval(e->b, &b)) return false;
        int op = e->op;
        if (a.kind == 2 && b.kind == 2) {
            int64_t r;
            switch (op) {
            case T_ANDAND: case T_AMP: r = a.i & b.i; break;
            case T_OROR: case T_PIPE: r = a.i | b.i; break;
            case T_CARET: case T_NE: r = a.i ^ b.i; break;
            case T_EQ: r = a.i == b.i; break;
            default: return false;
            }
            *out = (CV){2, r, 0};
            return true;
        }
        if (a.kind == 2 || b.kind == 2) return false;
        if (a.kind == 1 || b.kind == 1) {
            double x = a.kind == 1 ? a.f : (double)a.i, y = b.kind == 1 ? b.f : (double)b.i;
            switch (op) {
            case T_PLUS: *out = (CV){1, 0, x + y}; break;
            case T_MINUS: *out = (CV){1, 0, x - y}; break;
            case T_STAR: *out = (CV){1, 0, x * y}; break;
            case T_SLASH: *out = (CV){1, 0, x / y}; break;
            case T_EQ: *out = (CV){2, x == y, 0}; break;
            case T_NE: *out = (CV){2, x != y, 0}; break;
            case T_LT: *out = (CV){2, x < y, 0}; break;
            case T_LE: *out = (CV){2, x <= y, 0}; break;
            case T_GT: *out = (CV){2, x > y, 0}; break;
            case T_GE: *out = (CV){2, x >= y, 0}; break;
            default: return false;
            }
            return true;
        }
        int64_t x = a.i, y = b.i;
        uint64_t ux = (uint64_t)x, uy = (uint64_t)y;
        switch (op) {
        case T_PLUS: *out = (CV){0, (int64_t)(ux + uy), 0}; break;
        case T_MINUS: *out = (CV){0, (int64_t)(ux - uy), 0}; break;
        case T_STAR: *out = (CV){0, (int64_t)(ux * uy), 0}; break;
        case T_SLASH:
        case T_PERCENT:
            if (y == 0) error_at(e->loc, "division by zero in constant expression");
            if (y == -1) *out = (CV){0, op == T_SLASH ? (int64_t)(0 - ux) : 0, 0};
            else *out = (CV){0, op == T_SLASH ? x / y : x % y, 0};
            break;
        case T_AMP: *out = (CV){0, x & y, 0}; break;
        case T_PIPE: *out = (CV){0, x | y, 0}; break;
        case T_CARET: *out = (CV){0, x ^ y, 0}; break;
        case T_SHL: *out = (CV){0, y < 0 || y > 63 ? 0 : (int64_t)(ux << y), 0}; break;
        case T_SHR: *out = (CV){0, y < 0 || y > 63 ? (x < 0 ? -1 : 0) : x >> y, 0}; break;
        case T_EQ: *out = (CV){2, x == y, 0}; break;
        case T_NE: *out = (CV){2, x != y, 0}; break;
        case T_LT: *out = (CV){2, x < y, 0}; break;
        case T_LE: *out = (CV){2, x <= y, 0}; break;
        case T_GT: *out = (CV){2, x > y, 0}; break;
        case T_GE: *out = (CV){2, x >= y, 0}; break;
        default: return false;
        }
        return true;
    }
    default: return false;
    }
}

static int64_t const_int(Expr *e, const char *what) {
    CV cv;
    if (!const_eval(e, &cv) || cv.kind != 0)
        error_at(e->loc, "%s must be a compile-time integer constant", what);
    return cv.i;
}

// Is `e` usable as the body of a `const`? (No calls, no variables.)
static bool is_const_expr(Expr *e) {
    bool bc;
    int64_t lv;
    switch (e->kind) {
    case E_INT: case E_FLOAT: case E_STR: case E_BOOL: case E_NULL: case E_SIZEOF: return true;
    case E_CALL: return layout_builtin(e, &lv);
    case E_IDENT:
        return lookup(&consts, e->str, e->loc) || lookup(&fns, e->str, e->loc) || builtin_const(e->str, &bc);
    case E_FIELD: {
        if (enum_member(e) || const_named(e)) return true;
        Unit *u = alias_unit(e->a);
        Decl *d = u ? map_get(&u->exports, e->str) : NULL;
        return d && d->kind == D_FN && !d->ntparams;
    }
    case E_UNARY: return e->op != T_AMP && e->op != T_STAR && is_const_expr(e->a);
    case E_CAST: return is_const_expr(e->a);
    case E_BINARY: return is_const_expr(e->a) && is_const_expr(e->b);
    case E_STRUCT_LIT:
    case E_ARRAY_LIT:
    case E_TUPLE:
        for (int i = 0; i < e->nargs; i++)
            if (!is_const_expr(e->args[i])) return false;
        return true;
    default: return false;
    }
}

// `type Name = T;` Aliases are resolved on first use, so they can refer to
// each other and to structs in any order.
static Type *resolve_alias(Decl *d) {
    Type *t = map_get(&types, d->key);
    if (t) return t;
    if (d->evaluating) error_at(d->loc, "type alias `%s` is defined in terms of itself", d->name);
    d->evaluating++;
    TEnv *saved_env = tenv; // an alias means the same everywhere, also inside a generic
    tenv = NULL;
    t = resolve(d->tex);
    tenv = saved_env;
    d->evaluating--;
    map_put(&types, d->key, t);
    // an alias of an enum also names its members: `type C = Color;` gives `C.Red`
    Decl *en = NULL;
    if (d->tex->kind == TE_NAME && !d->tex->ntargs) {
        if (d->tex->mod) {
            Decl *q = qual_decl(d->tex->mod, d->tex->name, false, d->tex->loc);
            if (q->kind == D_ENUM) en = q;
            else if (q->kind == D_ALIAS) en = map_get(&enum_decls, q->key);
        } else {
            en = lookup(&enum_decls, d->tex->name, d->tex->loc);
        }
    }
    if (en) map_put(&enum_decls, d->key, en);
    return t;
}

static Inst *new_inst(const char *name, Loc at) {
    Inst *in = xalloc(sizeof *in);
    in->name = name;
    in->at = at;
    in->parent = cur_inst;
    in->depth = cur_inst ? cur_inst->depth + 1 : 1;
    if (in->depth > MAX_INST_DEPTH)
        error_at(at, "generic instantiation is nested more than %d levels deep (`%s`); does a generic instantiate itself with ever larger types?",
                 MAX_INST_DEPTH, name);
    return in;
}

static TEnv *make_env(Decl *g, Type **ta) {
    TEnv *env = xalloc(sizeof *env);
    env->names = g->tparams;
    env->types = ta;
    env->n = g->ntparams;
    return env;
}

// Generic struct `g` with type arguments `ta`: one type per distinct list of arguments.
static Type *instantiate_struct(Decl *g, Type **ta, Loc at) {
    if (g->tbounds) check_bounds(g, ta, at); // trait
    if (!g->insts) g->insts = xalloc(sizeof(Map));
    const char *k = targs_key(ta, g->ntparams);
    Type *t = map_get(g->insts, k);
    if (t) {
        if (t->broken) error_silent();
        return t;
    }
    t = new_type(TY_STRUCT);
    t->name = sfmt("%s%s", g->name, targs_str(ta, g->ntparams, false));
    t->inst = new_inst(t->name, at);
    t->key = sfmt("%s%s", g->key, k);
    t->decl = g;
    t->sum = g->kind == D_ENUM;
    t->env = make_env(g, ta);
    map_put(g->insts, k, t);
    PUSH(all_structs, nall_structs, t);
    return t;
}

// The generic struct or alias that `te` (with type arguments) names.
static Decl *generic_type_decl(TypeExpr *te) {
    Decl *g;
    if (te->mod) {
        g = qual_decl(te->mod, te->name, true, te->loc);
    } else {
        g = lookup(&generics, sfmt("%s[]", te->name), te->loc);
        if (!g) {
            if (lookup(&types, te->name, te->loc) || lookup(&aliases, te->name, te->loc))
                error_at(te->loc, "type `%s` is not generic: it takes no type arguments", te->name);
            unknown_name(te->loc, te->name, SUG_TYPE, sfmt("unknown type `%s`", te->name));
        }
    }
    if (map_get(&poisoned, g->key)) error_silent();
    if (g->ntparams != te->ntargs)
        error_at(te->loc, "`%s` takes %d type argument%s, found %d", te->name, g->ntparams, g->ntparams == 1 ? "" : "s",
                 te->ntargs);
    return g;
}

static Type *resolve_generic(Decl *g, Type **ta, Loc at) {
    if (g->kind == D_STRUCT || g->kind == D_ENUM) return instantiate_struct(g, ta, at);
    if (g->evaluating) error_at(g->loc, "type alias `%s` is defined in terms of itself", g->name); // a generic alias
    if (g->tbounds) check_bounds(g, ta, at); // trait
    g->evaluating++;
    TEnv *saved_env = tenv;
    tenv = make_env(g, ta);
    Type *t = resolve(g->tex);
    tenv = saved_env;
    g->evaluating--;
    return t;
}

static Type *resolve_clos_type(TypeExpr *te);

static Type *resolve(TypeExpr *te) {
    switch (te->kind) {
    case TE_NAME: {
        if (te->ntargs) { // Name[A, B]
            Decl *g = generic_type_decl(te);
            Type **ta = xalloc(sizeof(Type *) * (size_t)te->ntargs);
            for (int i = 0; i < te->ntargs; i++) ta[i] = resolve(te->targs[i]);
            return resolve_generic(g, ta, te->loc);
        }
        if (tenv && !te->mod)
            for (int i = 0; i < tenv->n; i++)
                if (strcmp(tenv->names[i], te->name) == 0) {
                    if (!tenv->types[i]) error_at(te->loc, "internal error: type parameter `%s` is not known yet", te->name);
                    return tenv->types[i];
                }
        if (te->mod) { // mod.Name
            Decl *d = qual_decl(te->mod, te->name, false, te->loc);
            if (map_get(&poisoned, d->key)) error_silent();
            if (d->kind == D_ALIAS) return resolve_alias(d);
            Type *t = d->kind == D_STRUCT || d->kind == D_ENUM ? map_get(&types, d->key) : NULL;
            if (!t) error_at(te->loc, "`%s.%s` is not a type", te->mod, te->name);
            return t;
        }
        Type *t = lookup(&types, te->name, te->loc);
        if (!t) {
            Decl *al = lookup(&aliases, te->name, te->loc);
            if (al) {
                if (map_get(&poisoned, al->key)) error_silent();
                return resolve_alias(al);
            }
            if (lookup(&generics, sfmt("%s[]", te->name), te->loc))
                error_at(te->loc, "generic type `%s` needs type arguments: `%s[...]`", te->name, te->name);
            unknown_name(te->loc, te->name, SUG_TYPE, sfmt("unknown type `%s`", te->name));
        }
        return t;
    }
    case TE_PTR: return ptr_to(resolve(te->elem));
    case TE_SLICE: {
        Type *el = resolve(te->elem);
        if (el->kind == TY_VOID) error_at(te->loc, "slice element type cannot be `void`");
        return slice_of(el);
    }
    case TE_ARRAY: {
        int64_t n = const_int(te->len, "array length");
        if (n < 0) error_at(te->loc, "array length cannot be negative");
        Type *el = resolve(te->elem);
        if (el->kind == TY_VOID) error_at(te->loc, "array element type cannot be `void`");
        if (n > MAX_OBJECT) error_at(te->loc, "array type is too large: objects are limited to 2 GiB");
        Type *arr = array_of(el, n);
        arr->loc = te->loc;
        return arr;
    }
    case TE_FN: {
        Type *t = new_type(TY_FN);
        t->nparams = te->nparams;
        t->params = xalloc(sizeof(Type *) * (size_t)te->nparams);
        for (int i = 0; i < te->nparams; i++) {
            t->params[i] = resolve(te->params[i]);
            if (t->params[i]->kind == TY_VOID) error_at(te->params[i]->loc, "parameter cannot have type `void`");
        }
        t->ret = te->ret ? resolve(te->ret) : ty_void;
        return t;
    }
    case TE_TUPLE:
    case TE_CLOSURE: return resolve_clos_type(te);
    case TE_DYN: return dyn_type_of(te); // trait: `*dyn Trait`
    }
    return NULL;
}

// ---------------------------------------------------------------- IR building

int add_sym(const char *name, int sect, int64_t size, int64_t align, const uint8_t *bytes) {
    Sym s = {name, (uint8_t)sect, size, align, NULL, false, 0, false};
    if (bytes) {
        s.bytes = xalloc((size_t)size);
        memcpy(s.bytes, bytes, (size_t)size);
    }
    PUSH(g_mod.syms, g_mod.nsyms, s);
    return g_mod.nsyms - 1;
}

// The read-only symbol holding a string literal; identical literals share one copy.
static int str_sym(const char *str, int len) {
    static Map pool;
    if (def_checking) return add_sym(NULL, SEC_RODATA, len + 1, 1, (const uint8_t *)str); // trait: IR that is dropped
    StrBuf key = {0};
    sb_printf(&key, "%d:", len);
    for (int i = 0; i < len; i++) sb_printf(&key, "%02x", (unsigned char)str[i]);
    intptr_t id = (intptr_t)map_get(&pool, key.s);
    if (!id) {
        id = add_sym(NULL, SEC_RODATA, len + 1, 1, (const uint8_t *)str) + 1;
        map_put(&pool, key.s, (void *)id);
    }
    return (int)id - 1;
}

static int new_vreg(int cls) {
    VReg v = {0};
    v.cls = (uint8_t)cls;
    v.reg = v.hint_reg = v.hint_vreg = v.spill_slot = -1;
    PUSH(F->vregs, F->nvregs, v);
    return F->nvregs - 1;
}

static int new_slot(int64_t size, int64_t align) {
    if (align > 16) // (frames keep the stack pointer 16-byte aligned, no more)
        error_at(cur_loc, "a value aligned to %lld bytes cannot be on the stack, which is aligned to 16; make it a global "
                          "or allocate it", (long long)align);
    Slot s = {size ? size : 1, align < 1 ? 1 : align, 0};
    PUSH(F->slots, F->nslots, s);
    return F->nslots - 1;
}

static int new_block(void) {
    Block b = {0};
    b.depth = loop_depth;
    b.code_off = -1;
    PUSH(F->blocks, F->nblocks, b);
    return F->nblocks - 1;
}

static void start_block(int b);

// Bounds checks that are known to have passed on the straight-line path
// leading to the current instruction: (index vreg, length) pairs. A repeated
// `a[i]` is then checked once. Entries die when one of their vregs is
// redefined and when control flow merges (start_block).
typedef struct {
    int idx;         // vreg
    int len_reg;     // vreg, or -1 when the length is the constant len_imm
    int64_t len_imm;
} Checked;
static Checked checked[8];
static int nchecked;
static bool keep_checked; // start_block: the new block continues a passed check

// What a loop guarantees about a variable inside its body: 0 <= i < hi, where
// hi is a constant or the length vreg of a slice variable that the body does
// not assign. Indexing with i then needs no check when the length is at
// least hi. `for i in a..b` gives this for the whole body; `while i < b`
// gives it until the body changes i (see while_fact).
typedef struct RangeFact {
    int reg;
    bool hi_is_imm;
    int64_t hi_imm;
    int hi_reg;
    struct RangeFact *next;
} RangeFact;
static RangeFact *range_facts;

static void forget_checks(int reg) {
    int n = 0;
    for (int i = 0; i < nchecked; i++)
        if (checked[i].idx != reg && checked[i].len_reg != reg) checked[n++] = checked[i];
    nchecked = n;
}

// vreg `reg` is about to change: what was known about its value is gone.
static void redefined(int reg) {
    if (nchecked) forget_checks(reg);
    for (RangeFact *f = range_facts; f; f = f->next)
        if (f->reg == reg) f->reg = -1;
}

static Ins *emit(Ins i) {
    if (terminated) start_block(new_block()); // unreachable code still gets type-checked
    if (i.dst >= 0) redefined(i.dst);
    Block *b = &F->blocks[cur];
    i.file = cur_loc.file;
    i.line = cur_loc.line;
    PUSH(b->ins, b->n, i);
    return &b->ins[b->n - 1];
}

#define INS(...) \
    emit((Ins){.dst = -1, .a = -1, .b = -1, .m = NOMEM, .m2 = NOMEM, .fn = -1, .t1 = -1, .t2 = -1, __VA_ARGS__})

static void jump(int b) {
    if (terminated) return;
    INS(.op = OP_JMP, .t1 = b);
    terminated = true;
}

static void start_block(int b) {
    jump(b);
    PUSH(F->order, F->norder, b);
    cur = b;
    terminated = false;
    if (!keep_checked) nchecked = 0;
}

// Can control reach the end of the block being built?
static bool cur_reachable(void) {
    bool *seen = xalloc((size_t)F->nblocks);
    int *stack = xalloc(sizeof(int) * (size_t)F->nblocks * 2 + 8);
    int sp = 0;
    stack[sp++] = F->order[0];
    seen[F->order[0]] = true;
    while (sp) {
        Block *b = &F->blocks[stack[--sp]];
        if (!b->n) continue;
        Ins *last = &b->ins[b->n - 1];
        int ts[2] = {-1, -1};
        if (last->op == OP_JMP) ts[0] = last->t1;
        else if (last->op == OP_BR || last->op == OP_FBR) ts[0] = last->t1, ts[1] = last->t2;
        for (int i = 0; i < 2; i++)
            if (ts[i] >= 0 && !seen[ts[i]]) seen[ts[i]] = true, stack[sp++] = ts[i];
    }
    return seen[cur];
}

static Val v_void(void) { return (Val){.ty = ty_void, .k = VK_VOID}; }
static Val v_imm(Type *t, int64_t v) { return (Val){.ty = t, .k = VK_IMM, .imm = wrap_int(t, v)}; }
// An integer constant as a float constant of type `t`, rounded once (not via f64 for f32).
static double int_to_fconst(Type *t, int64_t v, bool is_unsigned) {
    if (t->bits == 32) return is_unsigned ? (double)(float)(uint64_t)v : (double)(float)v;
    return is_unsigned ? (double)(uint64_t)v : (double)v;
}

static Val v_fimm(Type *t, double d) { return (Val){.ty = t, .k = VK_FIMM, .fimm = t->bits == 32 ? (double)(float)d : d}; }
static Val v_reg(Type *t, int r) { return (Val){.ty = t, .k = VK_REG, .reg = r}; }
static Val v_mem(Type *t, Mem m, bool lvalue, bool mut) {
    return (Val){.ty = t, .k = VK_MEM, .m = m, .lvalue = lvalue, .mut = mut};
}

static bool fits32(int64_t v) { return v >= INT32_MIN && v <= INT32_MAX; }

// Materialize a scalar value in a vreg.
static int val_reg(Val v) {
    int r;
    switch (v.k) {
    case VK_REG: return v.reg;
    case VK_IMM:
        r = new_vreg(CLS_GP);
        INS(.op = OP_IMM, .dst = r, .imm = v.imm);
        return r;
    case VK_FIMM:
        r = new_vreg(CLS_XMM);
        INS(.op = OP_FIMM, .dst = r, .fimm = v.fimm, .size = (uint8_t)(v.ty->bits / 8));
        return r;
    default: fatal("internal error: value has no register form");
    }
}

static bool last_def_is(int reg) {
    Block *b = &F->blocks[cur];
    return !terminated && b->n > 0 && b->ins[b->n - 1].dst == reg && b->ins[b->n - 1].op != OP_ENTRY;
}

// vreg `dst` = v. A temporary that was just computed is redirected into
// `dst` instead of being copied.
static void assign_reg(int dst, Val v) {
    if (v.k == VK_IMM) INS(.op = OP_IMM, .dst = dst, .imm = v.imm);
    else if (v.k == VK_FIMM) INS(.op = OP_FIMM, .dst = dst, .fimm = v.fimm, .size = (uint8_t)(v.ty->bits / 8));
    else if (!v.is_var && last_def_is(v.reg)) {
        F->blocks[cur].ins[F->blocks[cur].n - 1].dst = dst;
        redefined(dst);
    } else if (v.reg != dst) INS(.op = OP_MOV, .dst = dst, .a = v.reg);
}

// A value that stays valid even if the variable it came from changes.
static Val stable(Val v) {
    if (v.k != VK_REG || !v.is_var) return v;
    int r = new_vreg(F->vregs[v.reg].cls);
    INS(.op = OP_MOV, .dst = r, .a = v.reg);
    return v_reg(v.ty, r);
}

static int mem_addr(Mem m) {
    if (m.base >= 0 && m.index < 0 && m.disp == 0) return m.base;
    int r = new_vreg(CLS_GP);
    INS(.op = OP_LEA, .dst = r, .m = m);
    return r;
}

static void emit_memcpy(Mem dst, Mem src, Type *t) {
    int64_t n = type_size(t);
    if (n == 0 || memcmp(&dst, &src, sizeof dst) == 0) return;
    if (n > 8) {
        INS(.op = OP_MEMCPY, .m = dst, .m2 = src, .imm = n);
        return;
    }
    for (int64_t off = 0; off < n;) { // tiny objects: plain loads and stores
        int c = n - off >= 8 ? 8 : n - off >= 4 ? 4 : n - off >= 2 ? 2 : 1;
        int r = new_vreg(CLS_GP);
        Mem s = src, d = dst;
        s.disp += (int32_t)off, d.disp += (int32_t)off;
        INS(.op = OP_LOAD, .dst = r, .m = s, .size = (uint8_t)c);
        INS(.op = OP_STORE, .m = d, .a = r, .size = (uint8_t)c);
        off += c;
    }
}

static void emit_memzero(Mem dst, Type *t) {
    int64_t n = type_size(t);
    if (n > 8) {
        INS(.op = OP_MEMZERO, .m = dst, .imm = n);
        return;
    }
    for (int64_t off = 0; off < n;) {
        int c = n - off >= 8 ? 8 : n - off >= 4 ? 4 : n - off >= 2 ? 2 : 1;
        Mem d = dst;
        d.disp += (int32_t)off;
        INS(.op = OP_STORE, .m = d, .b_imm = true, .imm = 0, .size = (uint8_t)c);
        off += c;
    }
}

static Val place_val(Place p, Loc loc) {
    if (p.is_reg) {
        Val v = v_reg(p.ty, p.reg);
        v.is_var = true;
        return v;
    }
    if (is_agg(p.ty)) return v_mem(p.ty, p.m, true, p.mut);
    if (p.ty->kind == TY_VOID) error_at(loc, "cannot load a value of type `void`");
    int r = new_vreg(cls_of(p.ty));
    INS(.op = OP_LOAD, .dst = r, .m = p.m, .size = (uint8_t)type_size(p.ty), .sign = tsign(p.ty));
    return v_reg(p.ty, r);
}

static void store(Place p, Val v) {
    if (p.is_reg) {
        assign_reg(p.reg, v);
        return;
    }
    if (is_agg(p.ty)) {
        emit_memcpy(p.m, v.m, p.ty);
        return;
    }
    int size = (int)type_size(p.ty);
    if (v.k == VK_IMM && fits32(v.imm)) {
        INS(.op = OP_STORE, .m = p.m, .b_imm = true, .imm = v.imm, .size = (uint8_t)size);
        return;
    }
    if (v.k == VK_FIMM) { // store the bit pattern with an integer move when it fits
        int64_t bits;
        if (size == 4) {
            float f = (float)v.fimm;
            int32_t b32;
            memcpy(&b32, &f, 4);
            bits = b32;
        } else {
            memcpy(&bits, &v.fimm, 8);
        }
        if (fits32(bits)) {
            INS(.op = OP_STORE, .m = p.m, .b_imm = true, .imm = bits, .size = (uint8_t)size);
            return;
        }
    }
    INS(.op = OP_STORE, .m = p.m, .a = val_reg(v), .size = (uint8_t)size);
}

static Var *local_var(const char *name) {
    for (Scope *s = scope; s; s = s->parent)
        for (Var *v = s->vars; v; v = v->next)
            if (strcmp(v->name, name) == 0) {
                if (v->poisoned) error_silent();
                return v;
            }
    return clos_cur ? clos_capture(name) : NULL; // a variable of an enclosing function: captured
}

// Was the declaration that `name` (written at `loc`) refers to abandoned after an error?
static bool poisoned_name(const char *name, Loc loc) {
    if (!poisoned.n) return false;
    Unit *u = unit_of(loc);
    if (u && u->scoped && map_get(&poisoned, scoped_key(name, u))) return true;
    return map_get(&poisoned, name) != NULL;
}

// A local variable, or a global variable as seen from `loc`.
static Var *find_var(const char *name, Loc loc) {
    Var *v = local_var(name);
    if (v) return v;
    if (poisoned_name(name, loc)) error_silent();
    return lookup(&globals, name, loc);
}

// ---------------------------------------------------------------- "did you mean ...?"

// Optimal string alignment distance (insertions, deletions, substitutions and
// swaps of neighbours), ignoring case; NULL-safe, gives up beyond 64 bytes.
static int edit_distance(const char *a, const char *b) {
    int n = (int)strlen(a), m = (int)strlen(b);
    if (n > 64 || m > 64) return 99;
    int d[65][65];
    for (int i = 0; i <= n; i++) d[i][0] = i;
    for (int j = 0; j <= m; j++) d[0][j] = j;
    for (int i = 1; i <= n; i++)
        for (int j = 1; j <= m; j++) {
            int ca = a[i - 1] | 0x20, cb = b[j - 1] | 0x20; // ASCII letters compare without case
            int cost = ca != cb, v = d[i - 1][j - 1] + cost;
            if (d[i - 1][j] + 1 < v) v = d[i - 1][j] + 1;
            if (d[i][j - 1] + 1 < v) v = d[i][j - 1] + 1;
            if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] && d[i - 2][j - 2] + 1 < v)
                v = d[i - 2][j - 2] + 1;
            d[i][j] = v;
        }
    return d[n][m];
}

typedef struct {
    const char *name; // the misspelled name
    const char *best;
    int dist;
} Suggest;

static Unit *sg_unit; // the file the misspelled name is in: its scoped names are candidates

// Consider `cand` (only the part after `prefix`, which it must start with).
static void suggest_try(Suggest *sg, const char *cand, const char *prefix) {
    if (!cand) return;
    if (prefix) {
        size_t pl = strlen(prefix);
        if (strncmp(cand, prefix, pl) != 0) return;
        cand += pl;
    }
    const char *at = strchr(cand, '@');
    if (at) { // a scoped key `name@N` (or `Type@N.method`): a candidate only in file N
        if (!sg_unit || atoi(at + 1) != sg_unit->id) return;
        const char *rest = at + 1;
        while (*rest >= '0' && *rest <= '9') rest++;
        cand = sfmt("%.*s%s", (int)(at - cand), cand, rest);
    }
    size_t cl = strlen(cand);
    if (cl > 2 && strcmp(cand + cl - 2, "[]") == 0) cand = xstrndup(cand, cl - 2); // a generic: `Vec[]`
    if (strchr(cand, '.') || strcmp(cand, sg->name) == 0) return;
    if (strncmp(cand, "rt_", 3) == 0 && strncmp(sg->name, "rt_", 3) != 0) return; // runtime internals
    int len = (int)strlen(sg->name), lim = len / 3 < 3 ? len / 3 : 3;
    int d = edit_distance(sg->name, cand);
    if (d <= lim && d < sg->dist) sg->best = cand, sg->dist = d;
}

static void suggest_map(Suggest *sg, Map *m, const char *prefix) {
    for (int i = 0; i < m->cap; i++)
        if (m->keys[i]) suggest_try(sg, m->keys[i], prefix);
}

static const char *const builtin_fns[] = {"print", "println", "printf", "printfln", "eprintf", "eprintfln",
                                          "format", "syscall", "sqrt", "mem_copy", "mem_fill", "assert",
                                          "alignof", "offsetof", "volatile_load", "volatile_store"};
static const char *const builtin_consts[] = {"OS_MACOS", "OS_LINUX", "ARCH_X86_64", "ARCH_AARCH64"};

static void suggest_help(Suggest *sg) {
    if (sg->best) error_help("did you mean `%s`?", sg->best);
}

// Report that `name` (used as a value, a function or a type) does not exist, with a
// suggestion. Silent when the name's own declaration failed, and for the second use
// of the same undefined name in a function.
NORETURN static void unknown_name(Loc loc, const char *name, int what, const char *msg) {
    if (poisoned_name(name, loc)) error_silent();
    const char *key = what == SUG_TYPE ? sfmt("type %s", name) : name;
    if (map_get(&undef_reported, key)) error_silent();
    map_put(&undef_reported, key, (void *)1);
    Suggest sg = {name, NULL, 99};
    sg_unit = unit_of(loc);
    if (what == SUG_TYPE) {
        suggest_map(&sg, &types, NULL);
        suggest_map(&sg, &aliases, NULL);
        suggest_map(&sg, &generics, NULL);
        if (tenv)
            for (int i = 0; i < tenv->n; i++) suggest_try(&sg, tenv->names[i], NULL);
    } else {
        for (Scope *sc = scope; sc; sc = sc->parent) // locals first: the nearest wins a tie
            for (Var *v = sc->vars; v; v = v->next) suggest_try(&sg, v->name, NULL);
        suggest_map(&sg, &fns, NULL);
        suggest_map(&sg, &gfns, NULL);
        for (size_t i = 0; i < sizeof builtin_fns / sizeof *builtin_fns; i++) suggest_try(&sg, builtin_fns[i], NULL);
        if (what == SUG_VALUE) {
            suggest_map(&sg, &globals, NULL);
            suggest_map(&sg, &consts, NULL);
            for (size_t i = 0; i < sizeof builtin_consts / sizeof *builtin_consts; i++)
                suggest_try(&sg, builtin_consts[i], NULL);
        }
    }
    suggest_help(&sg);
    error_at(loc, "%s", msg);
}

// `member` is not a field or method of struct `st` (or a member of the type registered as
// `tkey`: an enum's members, a struct's functions).
NORETURN static void unknown_member(Loc loc, Type *st, const char *tkey, const char *member, const char *msg) {
    if (tkey && map_get(&poisoned, tkey)) error_silent();
    if (st && st->kind == TY_STRUCT && map_get(&poisoned, sfmt("%s.%s", st->key, member))) error_silent();
    Suggest sg = {member, NULL, 99};
    sg_unit = NULL;
    if (st && st->kind == TY_STRUCT) {
        for (int i = 0; i < st->nfields; i++) suggest_try(&sg, st->fields[i].name, NULL);
        for (int i = 0; i < st->nvariants; i++) suggest_try(&sg, st->variants[i].name, NULL);
        suggest_map(&sg, &fns, sfmt("%s.", st->key));
        if (st->env) suggest_map(&sg, &gmethods, sfmt("%s.", st->decl->key));
    }
    if (tkey) {
        suggest_map(&sg, &enum_vals, sfmt("%s.", tkey));
        suggest_map(&sg, &fns, sfmt("%s.", tkey));
    }
    suggest_help(&sg);
    error_at(loc, "%s", msg);
}

// The public declaration `name` of the module imported as `alias` (in the file of `loc`);
// with `generic`, the generic struct or alias of that name. An error if there is none.
static Decl *qual_decl(const char *alias, const char *name, bool generic, Loc loc) {
    Unit *u = alias_named(alias, loc);
    if (!u) error_at(loc, "unknown module `%s` (import it with `import \"...\" as %s;`)", alias, alias);
    const char *k = generic ? sfmt("%s[]", name) : name;
    Decl *d = map_get(&u->exports, k);
    if (d) return d;
    Decl *p = map_get(&u->privs, k);
    if (p) error_at(loc, "`%s` is private to `%s`", name, u->file);
    if (generic && map_get(&u->exports, name)) error_at(loc, "type `%s.%s` is not generic: it takes no type arguments", alias, name);
    if (!generic && map_get(&u->exports, k = sfmt("%s[]", name)))
        error_at(loc, "generic type `%s.%s` needs type arguments: `%s.%s[...]`", alias, name, alias, name);
    Suggest sg = {name, NULL, 99};
    sg_unit = NULL;
    suggest_map(&sg, &u->exports, NULL);
    suggest_help(&sg);
    error_at(loc, "module `%s` (`%s`) has no `%s`", alias, u->file, name);
}

// A private declaration may only be used in its own file.
static void check_access(Decl *d, const char *what, Loc loc) {
    if (d && d->priv && d->unit != unit_of(loc)) error_at(loc, "%s is private to `%s`", what, d->unit->file);
}

// `NAME` or `mod.NAME` naming a constant (local variables do not hide it here).
static Decl *const_named(Expr *e) {
    if (e->kind == E_IDENT) return lookup(&consts, e->str, e->loc);
    if (e->kind != E_FIELD) return NULL;
    Unit *u = alias_unit(e->a);
    if (!u) return NULL;
    Decl *d = qual_decl(e->a->str, e->str, false, e->loc);
    return d->kind == D_CONST ? map_get(&consts, d->key) : NULL;
}

// The enum that `e` names (`Color` or `mod.Color`, also through aliases), or NULL.
static Decl *enum_named(Expr *e) {
    if (e->kind == E_IDENT) return lookup(&enum_decls, e->str, e->loc);
    if (e->kind != E_FIELD || !alias_unit(e->a)) return NULL;
    Unit *u = alias_unit(e->a);
    if (!map_get(&u->exports, e->str) && map_get(&u->exports, sfmt("%s[]", e->str))) return NULL; // m.Option
    Decl *d = qual_decl(e->a->str, e->str, false, e->loc);
    return d->kind == D_ENUM || d->kind == D_ALIAS ? map_get(&enum_decls, d->key) : NULL;
}

// `Enum.Member` or `mod.Enum.Member`: the member's value, or NULL.
static int64_t *enum_member(Expr *e) {
    if (e->kind != E_FIELD) return NULL;
    Decl *en = enum_named(e->a);
    return en ? map_get(&enum_vals, sfmt("%s.%s", en->key, e->str)) : NULL;
}

static Var *declare_var(const char *name, Type *ty, bool mut) {
    Var *v = xalloc(sizeof *v);
    v->name = name;
    v->ty = ty;
    v->mut = mut;
    v->m = NOMEM;
    v->next = scope->vars;
    scope->vars = v;
    return v;
}

// The two words of a slice variable, kept in vregs (see Var.sl_cached).
static void reload_slice(Var *v) {
    if (!v->sl_cached) return;
    Mem lm = v->m;
    lm.disp += 8;
    INS(.op = OP_LOAD, .dst = v->sl_ptr, .m = v->m, .size = 8);
    INS(.op = OP_LOAD, .dst = v->sl_len, .m = lm, .size = 8);
}

// Call after the memory of slice variable `v` was written with `val` (or with
// something unknown when `val` is NULL).
static void slice_written(Var *v, Val *val) {
    if (v->ty->kind != TY_SLICE) return;
    if (!v->sl_cached) {
        if (map_get(&addr_direct, v->name)) return; // can change behind our back
        v->sl_cached = true;
        v->sl_ptr = new_vreg(CLS_GP);
        v->sl_len = new_vreg(CLS_GP);
    }
    if (val && val->parts) {
        INS(.op = OP_MOV, .dst = v->sl_ptr, .a = val->part_ptr);
        INS(.op = OP_MOV, .dst = v->sl_len, .a = val->part_len);
    } else {
        reload_slice(v);
    }
}

// The local slice variable named by `e`, if its words are available in vregs.
static Var *slice_var(Expr *e) {
    if (e->kind != E_IDENT) return NULL;
    for (Scope *s = scope; s; s = s->parent)
        for (Var *v = s->vars; v; v = v->next)
            if (strcmp(v->name, e->str) == 0) return v->sl_cached ? v : NULL;
    return NULL;
}

// Does a local called `name` of type `ty` need to live in memory?
static bool needs_memory(const char *name, Type *ty) { return is_agg(ty) || map_get(&addr_taken, name); }

static void push_scope(void) {
    Scope *s = xalloc(sizeof *s);
    s->parent = scope;
    scope = s;
}

static void add_ref(int fn) {
    for (int i = 0; i < F->nrefs; i++)
        if (F->refs[i] == fn) return;
    PUSH(F->refs, F->nrefs, fn);
}

// ---------------------------------------------------------------- expressions

static Val gen_expr(Expr *e, Type *hint);
static Val gen_try(Expr *e, Type *hint);
static Place gen_place(Expr *e);
static bool gen_field(Expr *e, Place *p, Val *v);
static Val gen_slice(Expr *e);
static Expr *addr_of_index; // the `a[i]` whose address is being taken by the enclosing `&`
static void gen_stmt(Stmt *s);
static void gen_branch(Expr *e, int bt, int bf);
static void gen_block(Stmt *b);
static bool gen_variant(Expr *e, Type *hint, Val *out);
static void gen_is_branch(Expr *e, int bt, int bf);
static bool const_variant(Expr *e, Type *t, int sym, uint8_t *buf, int64_t off);
static void const_init(Expr *e, Type *t, int sym, uint8_t *buf, int64_t off);
static void put_le(uint8_t *p, uint64_t v, int n);
static bool sum_prefix(Expr *p, Type **t, Decl **g);
NORETURN static void no_variant(Type *t, const char *name, Loc loc);
static bool is_bind_ok; // an `is` here may bind names (the condition of `if` or `while`, through `&&`)
// clos
static Val gen_tuple(Expr *e, Type *hint);
static Val gen_closure(Expr *e, Type *hint);
static Place tuple_elem_place(Expr *e, Type *st, Mem m, bool mut);
static bool is_digits(const char *s);
static bool clos_coerce(Val v, Type *to, Val *out);
static void clos_null_cmp(int tok, Val *l, Val *r, Loc loc);
static Val tuple_compare(int op, Val l, Val r, Loc loc);
static void tuple_cmp_branch(int op, Val l, Val r, int bt, int bf, Loc loc);
static bool clos_special_call(Expr *e, Val *out);
static Val call_closure(Expr *e, Expr *c, Val cv);
static Type *clos_partial_hint(TypeExpr *te, TEnv *env);
static void clos_check_self_value(Expr *e);
static void clos_check_addr(Expr *x);
static void clos_check_assign(Expr *t);
static void clos_check_try(Expr *e);
static void clos_return_infer(Stmt *s);
static void gen_let_tuple(Stmt *s);
static void poison_tuple_pat(Expr *p, bool mut);
static void bind_for_tuple(Stmt *s, Var *xv);
static void gen_assign_tuple(Stmt *s);
static bool clos_const_init(Expr *e, Type *t, int sym, uint8_t *buf, int64_t off);
static Fn *const_fn(Expr *e);
static void scan_nonneg(Stmt *s);
static void scan_stmt(Stmt *s);
static Map nonneg;
static bool is_clos_fn(int id);

static bool ptr_compatible(Type *from, Type *to) {
    if (from->kind != TY_PTR || to->kind != TY_PTR) return false;
    if (from->elem->kind == TY_VOID || to->elem->kind == TY_VOID) return true;
    return from->elem->kind == TY_ARRAY && type_eq(from->elem->elem, to->elem); // *[N]T -> *T
}

// Build a slice value { ptr, len } in a fresh temporary.
static Val make_slice(Type *st, Val ptr, Val len) {
    Mem tmp = NOMEM, lm;
    tmp.slot = new_slot(16, 8);
    lm = tmp;
    lm.disp += 8;
    ptr.ty = ptr_to(st->elem);
    len.ty = ty_i64;
    int pr = val_reg(ptr), lr = val_reg(len);
    INS(.op = OP_STORE, .m = tmp, .a = pr, .size = 8);
    if (len.k == VK_IMM && fits32(len.imm)) INS(.op = OP_STORE, .m = lm, .b_imm = true, .imm = len.imm, .size = 8);
    else INS(.op = OP_STORE, .m = lm, .a = lr, .size = 8);
    Val v = v_mem(st, tmp, false, false);
    v.parts = true;
    v.part_ptr = pr;
    v.part_len = lr;
    return v;
}

static Val coerce(Val v, Type *to, Loc loc, const char *what) {
    if (type_eq(v.ty, to)) return v;
    if (to->kind == TY_CLOSURE && clos_coerce(v, to, &v)) return v; // `fn` -> closure
    if (to->dyn) return coerce_dyn(v, to, loc, what); // trait: *T -> *dyn Trait
    if (ptr_compatible(v.ty, to)) {
        v.ty = to;
        return v;
    }
    Type *from = v.ty;
    if (to->kind == TY_SLICE && from->kind == TY_PTR && from->elem->kind == TY_ARRAY && type_eq(from->elem->elem, to->elem))
        return make_slice(to, v, v_imm(ty_i64, from->elem->len)); // *[N]T -> []T
    const char *note = "";
    if (to->kind == TY_SLICE && from->kind == TY_ARRAY && type_eq(from->elem, to->elem))
        note = " (take a slice of the array with `a[..]` or `&a`)";
    else if (to->kind == TY_SLICE && from->kind == TY_PTR && type_eq(from->elem, to->elem))
        note = " (a pointer has no length; slice it with `p[lo..hi]`)";
    else if (to->kind == TY_PTR && from->kind == TY_SLICE && type_eq(from->elem, to->elem))
        note = " (use `.ptr` to get the pointer of a slice)";
    else if (to->kind == TY_ARRAY && from->kind == TY_SLICE)
        note = " (a slice does not convert to an array)";
    else if (to->kind == TY_FN && from->kind == TY_CLOSURE)
        note = " (a closure does not convert to a plain `fn`: it may carry captured values)";
    error_at(loc, "type mismatch in %s: expected `%s`, found `%s`%s", what, type_str(to), type_str(from), note);
}

// ---------------------------------------------------------------- run-time checks
//
// A failed bounds check or `assert` leaves the normal flow through a small
// "stub" block that records what went wrong and jumps to a per-function
// "tail" block, which calls the runtime (std/core: rt_index_fail and friends)
// and never returns. Stubs and tails contain no instruction that clobbers
// registers on the normal path, and wherever it costs nothing they are laid
// out away from the hot code so a passing check is one compare and one
// branch that is not taken.
//
// Without the runtime (--no-std) there is nothing to call: the stub records a
// fixed message and the tail writes it to stderr and exits with status 1,
// using raw system calls.

bool g_unchecked;

enum { FAIL_INDEX, FAIL_SLICE, FAIL_ASSERT, NFAIL };
static bool have_rt;         // the runtime's failure handlers exist
static Fn *fail_fns[NFAIL];
static Var *fail_vars[4];    // rt_fail_a, rt_fail_b, rt_fail_c, rt_fail_line
static int raw_fail_sym = -1; // --no-std: { message pointer, length }
static int fail_tail[NFAIL]; // per function: the tail block of each kind, or -1
static const char *fail_file;
static int *cold_fn, ncold_fn;     // stubs to place at the end of the function
static int *cold_loop, ncold_loop; // stubs to place next to the innermost loop

static const char *base_name(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

// A length that still sits in memory is described by a VK_MEM value of type i64.
static Val len_val(Val len) {
    if (len.k != VK_MEM) return len;
    int r = new_vreg(CLS_GP);
    INS(.op = OP_LOAD, .dst = r, .m = len.m, .size = 8);
    return v_reg(ty_i64, r);
}

static void store_i64(Mem m, Val v) {
    v = len_val(v);
    if (v.k == VK_IMM && fits32(v.imm)) INS(.op = OP_STORE, .m = m, .b_imm = true, .imm = v.imm, .size = 8);
    else INS(.op = OP_STORE, .m = m, .a = val_reg(v), .size = 8);
}

// Fill the failure stub `stub` and queue or place it. With `at_end` it goes to
// the end of the function, with `near_loop` next to the innermost loop,
// otherwise right here.

// The line number a failed run-time check reports. MAGNESIUM_FIXED_LINES=1 makes it 0, so two
// builds of sources that differ only in layout (see tests/check_mgfmt.sh) are byte-identical.
static int fail_line(Loc loc) { return getenv("MAGNESIUM_FIXED_LINES") ? 0 : loc.line; }

static void fail_stub(int stub, int kind, Val *vals, int nvals, Loc loc, bool at_end, bool near_loop) {
    int k = have_rt ? kind : 0;
    if (fail_tail[k] < 0) {
        fail_tail[k] = new_block();
        F->blocks[fail_tail[k]].depth = 0;
        fail_file = loc.file;
    }
    F->blocks[stub].depth = 0;
    int saved_cur = cur;
    bool saved_term = terminated;
    if (at_end) PUSH(cold_fn, ncold_fn, stub);
    else if (near_loop) PUSH(cold_loop, ncold_loop, stub);
    else PUSH(F->order, F->norder, stub);
    cur = stub;
    terminated = false;
    if (have_rt) {
        for (int i = 0; i < nvals; i++) store_i64(fail_vars[i]->m, vals[i]);
        store_i64(fail_vars[3]->m, v_imm(ty_i64, fail_line(loc)));
    } else {
        static const char *const what[NFAIL] = {"index out of range", "slice bounds out of range", "assertion failed"};
        const char *msg = sfmt("panic: %s at %s:%d\n", what[kind], base_name(loc.file), fail_line(loc));
        if (raw_fail_sym < 0) raw_fail_sym = add_sym("__panic_message", SEC_BSS, 16, 8, NULL);
        Mem sm = NOMEM, gm = NOMEM;
        sm.sym = str_sym(msg, (int)strlen(msg));
        gm.sym = raw_fail_sym;
        INS(.op = OP_STORE, .m = gm, .a = mem_addr(sm), .size = 8);
        gm.disp = 8;
        store_i64(gm, v_imm(ty_i64, (int64_t)strlen(msg)));
    }
    INS(.op = OP_JMP, .t1 = fail_tail[k]);
    cur = saved_cur;
    terminated = saved_term;
}

// The tails, emitted once the function body is complete.
static void gen_fail_tails(void) {
    for (int i = 0; i < ncold_fn; i++) PUSH(F->order, F->norder, cold_fn[i]);
    ncold_fn = 0;
    for (int k = 0; k < NFAIL; k++) {
        if (fail_tail[k] < 0) continue;
        PUSH(F->order, F->norder, fail_tail[k]);
        cur = fail_tail[k];
        terminated = false;
        if (have_rt) {
            const char *file = base_name(fail_file);
            Mem sm = NOMEM;
            sm.sym = str_sym(file, (int)strlen(file));
            int *args = xalloc(sizeof(int));
            args[0] = mem_addr(sm);
            add_ref(fail_fns[k]->id);
            INS(.op = OP_CALL, .fn = fail_fns[k]->id, .args = args, .nargs = 1);
        } else { // write(2, message, length); exit(1)
            // system call numbers: write and exit (on macOS the same for both architectures:
            // the AArch64 back end turns the class prefix 0x2000000 into its own convention)
            bool mac = g_target_os == OS_MACOS, a64 = g_target_arch == ARCH_AARCH64;
            int64_t sys_write = mac ? 0x2000004 : a64 ? 64 : 1;
            int64_t sys_exit = mac ? 0x2000001 : a64 ? 94 : 231;
            Mem gm = NOMEM;
            gm.sym = raw_fail_sym;
            int *wa = xalloc(sizeof(int) * 4), *ea = xalloc(sizeof(int) * 2);
            wa[0] = val_reg(v_imm(ty_i64, sys_write));
            wa[1] = val_reg(v_imm(ty_i64, 2));
            wa[2] = new_vreg(CLS_GP);
            INS(.op = OP_LOAD, .dst = wa[2], .m = gm, .size = 8);
            gm.disp = 8;
            wa[3] = new_vreg(CLS_GP);
            INS(.op = OP_LOAD, .dst = wa[3], .m = gm, .size = 8);
            INS(.op = OP_SYSCALL, .dst = new_vreg(CLS_GP), .args = wa, .nargs = 4);
            ea[0] = val_reg(v_imm(ty_i64, sys_exit));
            ea[1] = val_reg(v_imm(ty_i64, 1));
            INS(.op = OP_SYSCALL, .dst = new_vreg(CLS_GP), .args = ea, .nargs = 2);
        }
        INS(.op = OP_JMP, .t1 = fail_tail[k]); // not reached: the handler does not return
        terminated = true;
        fail_tail[k] = -1;
    }
}

// Place the stubs queued since `mark` at position `at` of the block layout
// (-1: at the end). They sit just outside the loop that contains the checks.
static void place_loop_stubs(int mark, int at) {
    int n = ncold_loop - mark;
    if (n <= 0) return;
    int old = F->norder;
    if (at < 0 || at > old) at = old;
    for (int i = 0; i < n; i++) PUSH(F->order, F->norder, 0);
    memmove(&F->order[at + n], &F->order[at], sizeof(int) * (size_t)(old - at));
    memcpy(&F->order[at], &cold_loop[mark], sizeof(int) * (size_t)n);
    ncold_loop = mark;
}

static int flip_cc(int cc);

// Carry on only if `a cc b`; otherwise fail with `kind`, reporting `vals`.
// `a` and `b` are integers (b may still be in memory); not both constant.
static void guard(Val a, int cc, Val b, int kind, Val *vals, int nvals, Loc loc) {
    b = len_val(b);
    if (a.k == VK_IMM) {
        Val t = a;
        a = b;
        b = t;
        cc = flip_cc(cc);
    }
    int ok = new_block(), stub = new_block();
    if (b.k == VK_IMM && fits32(b.imm))
        INS(.op = OP_BR, .cc = (uint8_t)cc, .a = val_reg(a), .b_imm = true, .imm = b.imm, .t1 = ok, .t2 = stub);
    else INS(.op = OP_BR, .cc = (uint8_t)cc, .a = val_reg(a), .b = val_reg(b), .t1 = ok, .t2 = stub);
    terminated = true;
    // Where does the stub go? Whatever it reads stays alive (holds a register,
    // or gets spilled) all the way to it. Constants can be reported from the
    // end of the function at no cost. Inside a loop the stub goes just outside
    // the loop, so that the check itself falls through when it passes.
    // Elsewhere it stays right here and a passing check jumps over it.
    bool consts = true;
    for (int i = 0; i < nvals; i++)
        if (vals[i].k != VK_IMM) consts = false;
    if (!have_rt) consts = true; // the fixed message needs no values
    keep_checked = true;
    fail_stub(stub, kind, vals, nvals, loc, consts, loop_depth > 0);
    start_block(ok);
    keep_checked = false;
}

static const char *int_str(Val v) {
    return v.ty->kind == TY_INT && !v.ty->sign ? sfmt("%llu", (unsigned long long)v.imm) : sfmt("%lld", (long long)v.imm);
}

// `idx` must be below `len` (an i64: constant, vreg, or in memory when VK_MEM).
// With `end_ok` it may also equal `len`: `&a[len]` is the address just past
// the last element, a valid end pointer that is never read through `a`.
static void index_check(Val idx, Val len, Loc loc, bool end_ok) {
    if (idx.k == VK_IMM && (idx.imm < 0 || (len.k == VK_IMM && idx.imm >= len.imm + (end_ok ? 1 : 0)))) {
        if (len.k == VK_IMM)
            error_at(loc, "index %s is out of range for an array of length %lld", int_str(idx), (long long)len.imm);
        error_at(loc, "index %s is out of range: an index cannot be negative", int_str(idx));
    }
    if (g_unchecked || (idx.k == VK_IMM && len.k == VK_IMM)) return;
    if (idx.k == VK_REG)
        for (RangeFact *f = range_facts; f; f = f->next)
            if (f->reg == idx.reg && (len.k == VK_IMM ? f->hi_is_imm && f->hi_imm <= len.imm
                                                      : len.k == VK_REG && !f->hi_is_imm && f->hi_reg == len.reg))
                return; // the loop bounds already guarantee it
    bool cacheable = idx.k == VK_REG && len.k != VK_MEM;
    if (cacheable)
        for (int i = 0; i < nchecked; i++)
            if (checked[i].idx == idx.reg &&
                (len.k == VK_IMM ? checked[i].len_reg < 0 && checked[i].len_imm == len.imm : checked[i].len_reg == len.reg))
                return; // already checked on this path
    Val vals[2] = {idx, len};
    guard(idx, end_ok ? CC_BE : CC_B, len, FAIL_INDEX, vals, 2, loc); // unsigned: a negative index is a huge one
    if (cacheable && !end_ok) {
        if (nchecked == 8) memmove(checked, checked + 1, sizeof(Checked) * (size_t)--nchecked);
        checked[nchecked++] = (Checked){idx.reg, len.k == VK_IMM ? -1 : len.reg, len.k == VK_IMM ? len.imm : 0};
    }
}

// Re-establish the canonical form after an operation that can overflow a narrow integer.
static Val normalize(Val v) {
    if (v.k != VK_REG || v.ty->kind != TY_INT || v.ty->bits == 64) return v;
    int d = new_vreg(CLS_GP);
    INS(.op = OP_EXT, .dst = d, .a = v.reg, .size = (uint8_t)(v.ty->bits / 8), .sign = v.ty->sign);
    return v_reg(v.ty, d);
}

static Val gen_cast(Val v, Type *to, Loc loc) {
    Type *from = v.ty;
    if (type_eq(from, to)) {
        v.ty = to;
        return v;
    }
    TypeKind fk = from->kind, tk = to->kind;
    bool fint = fk == TY_INT || fk == TY_BOOL || is_ptrlike(from);
    int d;
    if (fint && (tk == TY_INT || is_ptrlike(to))) {
        if (fk == TY_BOOL && is_ptrlike(to)) goto bad;
        if (v.k == VK_IMM) return v_imm(to, v.imm);
        Val r = v;
        r.ty = to;
        // already canonical for the target when the source range fits into it
        bool fits = tk != TY_INT || to->bits == 64 || fk == TY_BOOL ||
                    (fk == TY_INT && from->bits <= to->bits && (from->sign == to->sign || !from->sign) &&
                     !(from->bits == to->bits));
        return fits ? r : normalize(r);
    }
    if (fk == TY_INT && tk == TY_BOOL) {
        if (v.k == VK_IMM) return v_imm(to, v.imm != 0);
        d = new_vreg(CLS_GP);
        INS(.op = OP_SETCC, .cc = CC_NE, .dst = d, .a = v.reg, .b_imm = true, .imm = 0);
        return v_reg(to, d);
    }
    if ((fk == TY_INT || fk == TY_BOOL) && tk == TY_FLOAT) {
        bool u64 = fk == TY_INT && !from->sign && from->bits == 64;
        if (v.k == VK_IMM) return v_fimm(to, int_to_fconst(to, v.imm, u64));
        d = new_vreg(CLS_XMM);
        INS(.op = u64 ? OP_UI2F : OP_SI2F, .dst = d, .a = v.reg, .size = (uint8_t)(to->bits / 8));
        return v_reg(to, d);
    }
    if (fk == TY_FLOAT && tk == TY_INT) {
        bool u64 = !to->sign && to->bits == 64;
        if (v.k == VK_FIMM) {
            double f = v.fimm;
            // Same result as the machine code: cvttsd2si yields INT64_MIN for NaN and out-of-range
            // values, and the u64 path converts f - 2^63 and flips the top bit when f >= 2^63.
            const double two63 = 9223372036854775808.0;
            bool nan = f != f;
            int64_t r;
            if (u64 && !nan && f >= two63) r = (f - two63 >= two63 ? INT64_MIN : (int64_t)(f - two63)) ^ INT64_MIN;
            else r = nan || f >= two63 || f < -two63 ? INT64_MIN : (int64_t)f;
            return v_imm(to, r);
        }
        d = new_vreg(CLS_GP);
        INS(.op = u64 ? OP_F2UI : OP_F2SI, .dst = d, .a = v.reg, .size = (uint8_t)(from->bits / 8));
        return normalize(v_reg(to, d));
    }
    if (fk == TY_FLOAT && tk == TY_FLOAT) {
        if (v.k == VK_FIMM) return v_fimm(to, v.fimm);
        d = new_vreg(CLS_XMM);
        INS(.op = OP_F2F, .dst = d, .a = v.reg, .size = (uint8_t)(to->bits / 8));
        return v_reg(to, d);
    }
bad:
    error_at(loc, "cannot cast `%s` to `%s`", type_str(from), type_str(to));
}

static bool binop_is_arith(int op) { return op >= T_PLUS && op <= T_SHR; }

// Literals (and untyped constants built from them) adopt the type of their context.
static bool is_literalish(Expr *e, int depth) {
    if (depth > 16) return false;
    switch (e->kind) {
    case E_INT: case E_FLOAT: case E_SIZEOF: return true;
    case E_UNARY: return (e->op == T_MINUS || e->op == T_TILDE) && is_literalish(e->a, depth);
    case E_BINARY:
        return binop_is_arith(e->op) && is_literalish(e->a, depth) && is_literalish(e->b, depth);
    case E_IDENT: {
        if (find_var(e->str, e->loc)) return false;
        Decl *c = lookup(&consts, e->str, e->loc);
        return c && !c->tex && is_literalish(c->init, depth + 1);
    }
    case E_FIELD: {
        Decl *c = alias_unit(e->a) ? const_named(e) : NULL;
        return c && !c->tex && is_literalish(c->init, depth + 1);
    }
    default: return false;
    }
}

static Val int_literal(Loc loc, Type *hint, uint64_t mag, bool neg, bool is_char) {
    if (hint && hint->kind == TY_FLOAT) {
        double d = int_to_fconst(hint, (int64_t)mag, true);
        return v_fimm(hint, neg ? -d : d);
    }
    Type *t = hint && hint->kind == TY_INT ? hint : is_char ? ty_u8 : ty_i64;
    check_fits(loc, t, mag, neg);
    return v_imm(t, neg ? (int64_t)(0 - mag) : (int64_t)mag);
}

static int log2_exact(int64_t v) { // k if v == 2^k (k >= 0), else -1
    if (v <= 0 || (v & (v - 1))) return -1;
    int k = 0;
    while (((int64_t)1 << k) != v) k++;
    return k;
}

static int64_t fold_int(int tok, Type *ty, int64_t x, int64_t y, Loc loc) {
    uint64_t ux = (uint64_t)x, uy = (uint64_t)y;
    bool sg = tsign(ty);
    switch (tok) {
    case T_PLUS: return (int64_t)(ux + uy);
    case T_MINUS: return (int64_t)(ux - uy);
    case T_STAR: return (int64_t)(ux * uy);
    case T_SLASH:
    case T_PERCENT:
        if (y == 0) error_at(loc, "division by zero");
        if (!sg) return (int64_t)(tok == T_SLASH ? ux / uy : ux % uy);
        if (y == -1) return tok == T_SLASH ? (int64_t)(0 - ux) : 0;
        return tok == T_SLASH ? x / y : x % y;
    case T_AMP: return x & y;
    case T_PIPE: return x | y;
    case T_CARET: return x ^ y;
    case T_SHL: return uy > 63 ? 0 : (int64_t)(ux << uy);
    case T_SHR:
        if (sg) return x >> (uy > 63 ? 63 : uy);
        return uy > 63 ? 0 : (int64_t)(ux >> uy);
    default: return 0;
    }
}

static Val int3(int op, Type *ty, int a, int b) {
    int d = new_vreg(CLS_GP);
    INS(.op = (uint8_t)op, .dst = d, .a = a, .b = b);
    return v_reg(ty, d);
}

static Val int3i(int op, Type *ty, int a, int64_t imm) {
    int d = new_vreg(CLS_GP);
    INS(.op = (uint8_t)op, .dst = d, .a = a, .b_imm = true, .imm = imm);
    return v_reg(ty, d);
}

// Division by a constant without a divide instruction: multiply by a
// precomputed "magic" reciprocal and keep the high half of the product
// (Granlund & Montgomery, "Division by Invariant Integers using Multiplication").
// Works on the canonical 64-bit form, so it is exact for every integer width.
static Val const_divide(Type *ty, int a, int64_t c) {
    typedef unsigned __int128 u128;
    if (!tsign(ty)) {
        uint64_t d = (uint64_t)c;
        if (d >> 63) { // quotient is 0 or 1
            int dr = val_reg(v_imm(ty, c)), q = new_vreg(CLS_GP);
            INS(.op = OP_SETCC, .cc = CC_AE, .dst = q, .a = a, .b = dr);
            return v_reg(ty, q);
        }
        int s = 0;
        u128 m = 0;
        for (;; s++) { // smallest shift whose rounded-up reciprocal is accurate enough
            u128 two = (u128)1 << (64 + s);
            m = two / d + 1;
            if (m * d - two <= ((u128)1 << s)) break;
        }
        Val hi = int3(OP_UMULHI, ty, a, val_reg(v_imm(ty_i64, (int64_t)(uint64_t)m)));
        if (!(m >> 64)) return s ? int3i(OP_SHR, ty, hi.reg, s) : hi;
        // the reciprocal needs 65 bits: q = (((n - hi) >> 1) + hi) >> (s - 1)
        Val t = int3i(OP_SHR, ty, int3(OP_SUB, ty, a, hi.reg).reg, 1);
        t = int3(OP_ADD, ty, t.reg, hi.reg);
        return s > 1 ? int3i(OP_SHR, ty, t.reg, s - 1) : t;
    }
    uint64_t d = (uint64_t)c; // c >= 3 here
    int s = 0;
    u128 m = 0;
    for (;; s++) { // |n| < 2^63, so the reciprocal may be one bit less precise than above
        u128 two = (u128)1 << (64 + s);
        m = two / d + 1;
        if (m * d - two <= ((u128)1 << (s + 1))) break;
    }
    int64_t magic = (int64_t)(uint64_t)m;
    Val q = int3(OP_SMULHI, ty, a, val_reg(v_imm(ty_i64, magic)));
    if (magic < 0) q = int3(OP_ADD, ty, q.reg, a);
    if (s) q = int3i(OP_SAR, ty, q.reg, s);
    return int3(OP_ADD, ty, q.reg, int3i(OP_SHR, ty, a, 63).reg); // round toward zero
}

// Integer arithmetic on two values of the same type `ty`.
static Val int_arith(int tok, Type *ty, Val l, Val r, Loc loc) {
    if (l.k == VK_IMM && r.k == VK_IMM) return v_imm(ty, fold_int(tok, ty, l.imm, r.imm, loc));
    bool commutative = tok == T_PLUS || tok == T_STAR || tok == T_AMP || tok == T_PIPE || tok == T_CARET;
    if (commutative && l.k == VK_IMM) {
        Val t = l;
        l = r;
        r = t;
    }
    bool sg = tsign(ty), narrow = ty->kind == TY_INT && ty->bits < 64;
    int op = 0;
    if (r.k == VK_IMM) {
        int64_t c = r.imm;
        int k = log2_exact(c);
        switch (tok) {
        case T_PLUS: case T_MINUS: case T_PIPE: case T_CARET: case T_SHL: case T_SHR:
            if (c == 0) return l;
            break;
        case T_STAR:
            if (c == 0) return v_imm(ty, 0);
            if (c == 1) return l;
            if (k > 0) return normalize(int3i(OP_SHL, ty, val_reg(l), k)); // x * 2^k
            break;
        case T_SLASH:
            if (c == 0) error_at(loc, "division by zero");
            if (c == 1) return l;
            if (k > 0 && !sg) return int3i(OP_SHR, ty, val_reg(l), k);
            if (k > 0 && k < 31) { // signed: round toward zero by biasing negative values
                int a = val_reg(l);
                Val bias = int3i(OP_SHR, ty, int3i(OP_SAR, ty, a, 63).reg, 64 - k);
                return int3i(OP_SAR, ty, int3(OP_ADD, ty, a, bias.reg).reg, k);
            }
            break;
        case T_PERCENT:
            if (c == 0) error_at(loc, "division by zero");
            if (c == 1) return v_imm(ty, 0);
            if (k > 0 && k < 31 && !sg) return int3i(OP_AND, ty, val_reg(l), c - 1);
            if (k > 0 && k < 31) {
                int a = val_reg(l);
                Val bias = int3i(OP_SHR, ty, int3i(OP_SAR, ty, a, 63).reg, 64 - k);
                Val rounded = int3i(OP_AND, ty, int3(OP_ADD, ty, a, bias.reg).reg, -c);
                return int3(OP_SUB, ty, a, rounded.reg);
            }
            break;
        default: break;
        }
    }
    if ((tok == T_SLASH || tok == T_PERCENT) && r.k == VK_IMM && (sg ? r.imm >= 3 : (uint64_t)r.imm >= 3)) {
        int a = val_reg(l);
        Val q = const_divide(ty, a, r.imm);
        if (tok == T_SLASH) return q;
        Val qd = fits32(r.imm) ? int3i(OP_MUL, ty, q.reg, r.imm) : int3(OP_MUL, ty, q.reg, val_reg(r));
        return int3(OP_SUB, ty, a, qd.reg); // n % d == n - (n / d) * d
    }
    if (tok == T_MINUS && r.k == VK_IMM && fits32(-r.imm)) { // x - c == x + (-c)
        tok = T_PLUS;
        r.imm = -r.imm;
    }
    switch (tok) {
    case T_PLUS: op = OP_ADD; break;
    case T_MINUS: op = OP_SUB; break;
    case T_STAR: op = OP_MUL; break;
    case T_AMP: op = OP_AND; break;
    case T_PIPE: op = OP_OR; break;
    case T_CARET: op = OP_XOR; break;
    case T_SHL: op = OP_SHL; break;
    case T_SHR: op = sg ? OP_SAR : OP_SHR; break;
    case T_SLASH: op = sg ? OP_SDIV : OP_UDIV; break;
    case T_PERCENT: op = sg ? OP_SREM : OP_UREM; break;
    }
    int d = new_vreg(CLS_GP);
    if (op >= OP_SDIV && op <= OP_UREM) {
        INS(.op = (uint8_t)op, .dst = d, .a = val_reg(l), .b = val_reg(r),
            .size = (uint8_t)(ty->kind == TY_INT && ty->bits <= 32 ? 4 : 8));
        return sg && narrow ? normalize(v_reg(ty, d)) : v_reg(ty, d);
    }
    if (r.k == VK_IMM && fits32(r.imm)) INS(.op = (uint8_t)op, .dst = d, .a = val_reg(l), .b_imm = true, .imm = r.imm);
    else INS(.op = (uint8_t)op, .dst = d, .a = val_reg(l), .b = val_reg(r));
    bool overflows = op == OP_ADD || op == OP_SUB || op == OP_MUL || op == OP_SHL;
    return overflows ? normalize(v_reg(ty, d)) : v_reg(ty, d);
}

static double fold_float(int tok, double x, double y) {
    switch (tok) {
    case T_PLUS: return x + y;
    case T_MINUS: return x - y;
    case T_STAR: return x * y;
    default: return x / y;
    }
}

static int flip_cc(int cc) {
    switch (cc) {
    case CC_LT: return CC_GT;
    case CC_LE: return CC_GE;
    case CC_GT: return CC_LT;
    case CC_GE: return CC_LE;
    case CC_B: return CC_A;
    case CC_BE: return CC_AE;
    case CC_A: return CC_B;
    case CC_AE: return CC_BE;
    default: return cc;
    }
}

static bool eval_cc(int cc, int64_t x, int64_t y) {
    uint64_t ux = (uint64_t)x, uy = (uint64_t)y;
    switch (cc) {
    case CC_EQ: return x == y;
    case CC_NE: return x != y;
    case CC_LT: return x < y;
    case CC_LE: return x <= y;
    case CC_GT: return x > y;
    case CC_GE: return x >= y;
    case CC_B: return ux < uy;
    case CC_BE: return ux <= uy;
    case CC_A: return ux > uy;
    default: return ux >= uy;
    }
}

static bool eval_fcc(int cc, double x, double y) {
    switch (cc) {
    case CC_EQ: return x == y;
    case CC_NE: return x != y;
    case CC_LT: return x < y;
    case CC_LE: return x <= y;
    case CC_GT: return x > y;
    default: return x >= y;
    }
}

// Type-check a comparison and reduce it to (cc, l, r). Returns true for floats.
static bool prep_cmp(int tok, Val *l, Val *r, int *cc, Loc loc) {
    if (l->ty->kind == TY_CLOSURE || r->ty->kind == TY_CLOSURE) clos_null_cmp(tok, l, r, loc); // f == null
    if (is_agg(l->ty) || is_agg(r->ty) || l->ty->kind == TY_VOID || r->ty->kind == TY_VOID)
        error_at(loc, "operator `%s` cannot be applied to `%s` and `%s`", op_str(tok), type_str(l->ty), type_str(r->ty));
    if (is_ptrlike(l->ty) && ptr_compatible(r->ty, l->ty)) *r = coerce(*r, l->ty, loc, "comparison");
    if (!type_eq(l->ty, r->ty))
        error_at(loc, "mismatched types for `%s`: `%s` and `%s` (use `as` to convert)", op_str(tok),
                 type_str(l->ty), type_str(r->ty));
    Type *ty = l->ty;
    if (ty->kind == TY_BOOL && tok != T_EQ && tok != T_NE)
        error_at(loc, "`bool` values can only be compared with `==` and `!=`");
    bool sg = tsign(ty) || ty->kind == TY_FLOAT;
    switch (tok) {
    case T_EQ: *cc = CC_EQ; break;
    case T_NE: *cc = CC_NE; break;
    case T_LT: *cc = sg ? CC_LT : CC_B; break;
    case T_LE: *cc = sg ? CC_LE : CC_BE; break;
    case T_GT: *cc = sg ? CC_GT : CC_A; break;
    default: *cc = sg ? CC_GE : CC_AE; break;
    }
    if (ty->kind == TY_FLOAT) return true;
    if (l->k == VK_IMM && r->k != VK_IMM) { // keep the constant on the right
        Val t = *l;
        *l = *r;
        *r = t;
        *cc = flip_cc(*cc);
    }
    return false;
}

static Val gen_binop(int op, Val l, Val r, Loc loc) {
    bool is_cmp = op >= T_EQ && op <= T_GE;
    if (op_overloaded(l.ty) || op_overloaded(r.ty)) return gen_op_trait(op, l, r, loc); // trait: Eq, Ord, Add, ...

    if (is_cmp) {
        if (l.ty->kind == TY_TUPLE || r.ty->kind == TY_TUPLE) return tuple_compare(op, l, r, loc); // elementwise
        int cc;
        bool is_float = prep_cmp(op, &l, &r, &cc, loc);
        int d;
        if (is_float) {
            if (l.k == VK_FIMM && r.k == VK_FIMM) return v_imm(ty_bool, eval_fcc(cc, l.fimm, r.fimm));
            d = new_vreg(CLS_GP);
            if (r.k == VK_FIMM)
                INS(.op = OP_FSETCC, .cc = (uint8_t)cc, .dst = d, .a = val_reg(l), .b_imm = true, .fimm = r.fimm,
                    .size = (uint8_t)(l.ty->bits / 8));
            else
                INS(.op = OP_FSETCC, .cc = (uint8_t)cc, .dst = d, .a = val_reg(l), .b = val_reg(r),
                    .size = (uint8_t)(l.ty->bits / 8));
            return v_reg(ty_bool, d);
        }
        if (l.k == VK_IMM && r.k == VK_IMM) return v_imm(ty_bool, eval_cc(cc, l.imm, r.imm));
        d = new_vreg(CLS_GP);
        if (r.k == VK_IMM && fits32(r.imm))
            INS(.op = OP_SETCC, .cc = (uint8_t)cc, .dst = d, .a = val_reg(l), .b_imm = true, .imm = r.imm);
        else INS(.op = OP_SETCC, .cc = (uint8_t)cc, .dst = d, .a = val_reg(l), .b = val_reg(r));
        return v_reg(ty_bool, d);
    }

    if (is_agg(l.ty) || is_agg(r.ty) || l.ty->kind == TY_VOID || r.ty->kind == TY_VOID)
        error_at(loc, "operator `%s` cannot be applied to `%s` and `%s`", op_str(op), type_str(l.ty), type_str(r.ty));

    // pointer arithmetic
    if (l.ty->kind == TY_PTR && (op == T_PLUS || op == T_MINUS)) {
        int64_t esz = type_size(l.ty->elem);
        if (r.ty->kind == TY_INT) {
            if (r.k == VK_IMM) {
                Val off = v_imm(ty_i64, op == T_MINUS ? -(r.imm * esz) : r.imm * esz);
                Val res = int_arith(T_PLUS, ty_u64, l, off, loc);
                res.ty = l.ty;
                return res;
            }
            int idx = val_reg(r), d = new_vreg(CLS_GP);
            if (op == T_MINUS) idx = int3i(OP_MUL, ty_i64, idx, -esz).reg, esz = 1;
            if (esz == 1 || esz == 2 || esz == 4 || esz == 8) {
                Mem m = NOMEM;
                m.base = val_reg(l), m.index = idx, m.scale = (int)esz;
                INS(.op = OP_LEA, .dst = d, .m = m);
            } else {
                INS(.op = OP_ADD, .dst = d, .a = val_reg(l), .b = int3i(OP_MUL, ty_i64, idx, esz).reg);
            }
            return v_reg(l.ty, d);
        }
        if (op == T_MINUS && type_eq(l.ty, r.ty)) {
            l.ty = r.ty = ty_i64;
            Val diff = int_arith(T_MINUS, ty_i64, l, r, loc);
            return esz > 1 ? int_arith(T_SLASH, ty_i64, diff, v_imm(ty_i64, esz), loc) : diff;
        }
        error_at(loc, "invalid pointer arithmetic: `%s` %s `%s`", type_str(l.ty), op_str(op), type_str(r.ty));
    }

    if (op == T_SHL || op == T_SHR) {
        if (l.ty->kind != TY_INT || r.ty->kind != TY_INT)
            error_at(loc, "shift requires integer operands, found `%s` and `%s`", type_str(l.ty), type_str(r.ty));
        r.ty = l.ty; // any integer works as a shift count
        if (r.k == VK_IMM && (r.imm < 0 || r.imm >= l.ty->bits))
            error_at(loc, "shift count %lld is out of range for `%s`", (long long)r.imm, type_str(l.ty));
        return int_arith(op, l.ty, l, r, loc);
    }

    if (!type_eq(l.ty, r.ty))
        error_at(loc, "mismatched types for `%s`: `%s` and `%s` (use `as` to convert)", op_str(op),
                 type_str(l.ty), type_str(r.ty));
    Type *ty = l.ty;

    if (ty->kind == TY_FLOAT) {
        int fop = op == T_PLUS ? OP_FADD : op == T_MINUS ? OP_FSUB : op == T_STAR ? OP_FMUL : op == T_SLASH ? OP_FDIV : -1;
        if (fop < 0) error_at(loc, "operator `%s` cannot be applied to type `%s`", op_str(op), type_str(ty));
        if (l.k == VK_FIMM && r.k == VK_FIMM) return v_fimm(ty, fold_float(op, l.fimm, r.fimm));
        if (l.k == VK_FIMM && (fop == OP_FADD || fop == OP_FMUL)) {
            Val t = l;
            l = r;
            r = t;
        }
        int d = new_vreg(CLS_XMM);
        if (r.k == VK_FIMM)
            INS(.op = (uint8_t)fop, .dst = d, .a = val_reg(l), .b_imm = true, .fimm = r.fimm, .size = (uint8_t)(ty->bits / 8));
        else INS(.op = (uint8_t)fop, .dst = d, .a = val_reg(l), .b = val_reg(r), .size = (uint8_t)(ty->bits / 8));
        return v_reg(ty, d);
    }
    if (ty->kind == TY_INT) return int_arith(op, ty, l, r, loc);
    if (ty->kind == TY_BOOL && (op == T_AMP || op == T_PIPE || op == T_CARET)) return int_arith(op, ty, l, r, loc);
    error_at(loc, "operator `%s` cannot be applied to type `%s`", op_str(op), type_str(ty));
}

static void binary_operands(Expr *e, Type *hint, Val *l, Val *r) {
    int op = e->op;
    bool is_cmp = op >= T_EQ && op <= T_GE;
    Type *h = is_cmp ? NULL : hint;
    if (op != T_SHL && op != T_SHR && is_literalish(e->a, 0) && !is_literalish(e->b, 0)) {
        *r = gen_expr(e->b, h);
        *l = gen_expr(e->a, r->ty->kind == TY_PTR ? ty_i64 : r->ty);
    } else {
        *l = gen_expr(e->a, h);
        *r = gen_expr(e->b, l->ty->kind == TY_PTR && !is_cmp ? ty_i64 : l->ty);
    }
}

static void gen_branch_inner(Expr *e, int bt, int bf);

// Compile a condition as control flow: jump to `bt` when true, `bf` when false.
static void gen_branch(Expr *e, int bt, int bf) {
    if (e->kind == E_IS) {
        gen_is_branch(e, bt, bf);
        return;
    }
    if (!is_bind_ok || (e->kind == E_BINARY && e->op == T_ANDAND)) {
        gen_branch_inner(e, bt, bf);
        return;
    }
    is_bind_ok = false; // `x is P` binds names only through `&&`
    gen_branch_inner(e, bt, bf);
    is_bind_ok = true;
}

static void gen_branch_inner(Expr *e, int bt, int bf) {
    if (e->kind == E_UNARY && e->op == T_BANG) {
        gen_branch(e->a, bf, bt);
        return;
    }
    if (e->kind == E_BINARY && (e->op == T_ANDAND || e->op == T_OROR)) {
        int mid = new_block();
        if (e->op == T_ANDAND) gen_branch(e->a, mid, bf);
        else gen_branch(e->a, bt, mid);
        start_block(mid);
        gen_branch(e->b, bt, bf);
        return;
    }
    if (e->kind == E_BINARY && e->op >= T_EQ && e->op <= T_GE) {
        Val l, r;
        int cc;
        binary_operands(e, NULL, &l, &r);
        if (op_overloaded(l.ty) || op_overloaded(r.ty)) { // trait: Eq, Ord
            Val c = gen_op_trait(e->op, l, r, e->loc);
            if (c.k == VK_IMM) jump(c.imm ? bt : bf);
            else INS(.op = OP_BR, .cc = CC_NE, .a = val_reg(c), .b_imm = true, .imm = 0, .t1 = bt, .t2 = bf);
            terminated = true;
            return;
        }
        if (l.ty->kind == TY_TUPLE || r.ty->kind == TY_TUPLE) { // elementwise
            tuple_cmp_branch(e->op, l, r, bt, bf, e->loc);
            return;
        }
        if (prep_cmp(e->op, &l, &r, &cc, e->loc)) {
            if (l.k == VK_FIMM && r.k == VK_FIMM) {
                jump(eval_fcc(cc, l.fimm, r.fimm) ? bt : bf);
            } else if (r.k == VK_FIMM) {
                INS(.op = OP_FBR, .cc = (uint8_t)cc, .a = val_reg(l), .b_imm = true, .fimm = r.fimm,
                    .size = (uint8_t)(l.ty->bits / 8), .t1 = bt, .t2 = bf);
            } else {
                INS(.op = OP_FBR, .cc = (uint8_t)cc, .a = val_reg(l), .b = val_reg(r), .size = (uint8_t)(l.ty->bits / 8),
                    .t1 = bt, .t2 = bf);
            }
        } else if (l.k == VK_IMM && r.k == VK_IMM) {
            jump(eval_cc(cc, l.imm, r.imm) ? bt : bf);
        } else if (r.k == VK_IMM && fits32(r.imm)) {
            INS(.op = OP_BR, .cc = (uint8_t)cc, .a = val_reg(l), .b_imm = true, .imm = r.imm, .t1 = bt, .t2 = bf);
        } else {
            INS(.op = OP_BR, .cc = (uint8_t)cc, .a = val_reg(l), .b = val_reg(r), .t1 = bt, .t2 = bf);
        }
        terminated = true;
        return;
    }
    Val c = gen_expr(e, ty_bool);
    if (c.ty->kind != TY_BOOL) error_at(e->loc, "condition must be `bool`, found `%s`", type_str(c.ty));
    if (c.k == VK_IMM) jump(c.imm ? bt : bf);
    else INS(.op = OP_BR, .cc = CC_NE, .a = c.reg, .b_imm = true, .imm = 0, .t1 = bt, .t2 = bf);
    terminated = true;
}

static Val gen_binary(Expr *e, Type *hint) {
    if (e->op == T_ANDAND || e->op == T_OROR) {
        int t = new_vreg(CLS_GP), bt = new_block(), bf = new_block(), bend = new_block();
        gen_branch(e, bt, bf);
        start_block(bt);
        INS(.op = OP_IMM, .dst = t, .imm = 1);
        jump(bend);
        start_block(bf);
        INS(.op = OP_IMM, .dst = t, .imm = 0);
        start_block(bend);
        Val v = v_reg(ty_bool, t);
        v.is_var = true; // written in two places: never retarget or adopt it
        return v;
    }
    Val l, r;
    binary_operands(e, hint, &l, &r);
    return gen_binop(e->op, l, r, e->loc);
}

// Pass an aggregate to a callee: a pointer to memory the callee may scribble on.
static int agg_arg(Val a) {
    if (!a.lvalue) return mem_addr(a.m);
    Mem tmp = NOMEM;
    tmp.slot = new_slot(type_size(a.ty), type_align(a.ty));
    emit_memcpy(tmp, a.m, a.ty);
    return mem_addr(tmp);
}

// ---------------------------------------------------------------- generics

static Type *fn_signature(Decl *d);
static void add_func(Fn *f, const char *symbol, Decl *d, Type *recv);

static Type *resolve_in(TypeExpr *te, TEnv *env) {
    TEnv *saved = tenv;
    tenv = env;
    Type *t = resolve(te);
    tenv = saved;
    return t;
}

static char *no_spaces(const char *s) {
    char *r = xalloc(strlen(s) + 1), *q = r;
    for (; *s; s++)
        if (*s != ' ') *q++ = *s;
    return r;
}

// The (non-generic) struct a method with type parameters of its own belongs to.
static Type *method_struct(Decl *g) {
    const char *dot = strchr(g->name, '.');
    if (!dot || g->recv_generic) return NULL;
    Type *t = lookup(&types, xstrndup(g->name, (size_t)(dot - g->name)), g->loc);
    return t && t->kind == TY_STRUCT ? t : NULL;
}

static Fn failed_inst; // marks an instance whose signature had an error

// Generic function (or method) `g` with all its type arguments `ta`; `recv` is the struct
// instance for a method of a generic struct. One function per distinct list of arguments.
static Fn *instantiate_fn(Decl *g, Type **ta, Type *recv, Loc at) {
    if (g->tbounds) check_bounds(g, ta, at); // trait
    if (def_checking) return def_instance(g, ta, recv); // trait: only the signature during a definition check
    if (!g->insts) g->insts = xalloc(sizeof(Map));
    const char *k = targs_key(ta, g->ntparams);
    Fn *f = map_get(g->insts, k);
    if (f == &failed_inst) error_silent();
    if (f) return f;
    int nown = g->ntparams - g->nrecv_tparams;
    const char *own = nown ? targs_str(ta + g->nrecv_tparams, nown, false) : "";
    const char *dot = strchr(g->name, '.');
    const char *name = recv ? sfmt("%s%s%s", recv->name, dot, own) : sfmt("%s%s", g->name, own);
    Inst *in = new_inst(name, at);
    map_put(g->insts, k, &failed_inst);
    TEnv *saved = tenv;
    Inst *saved_inst = cur_inst;
    tenv = make_env(g, ta);
    if (g->owner) tenv = env_with_self(tenv, recv); // trait: `Self` in a method of an impl of a generic type
    cur_inst = in;
    Type *ft = fn_signature(g);
    if (g->owner) check_impl_sig(g, ft, recv); // trait: as the trait declares it
    f = xalloc(sizeof *f);
    *f = (Fn){name, ft, g, nfn_list, tenv, in};
    tenv = saved;
    cur_inst = saved_inst;
    map_put(g->insts, k, f);
    add_func(f, no_spaces(name), g, recv ? recv : method_struct(g));
    return f;
}

// The method `name` of struct type `st`, a method of a generic struct being instantiated
// for `st`'s type arguments; NULL if there is none. A method with type parameters of its
// own is not instantiated here: it comes back in *tmpl.
static Fn *find_method(Type *st, const char *name, Loc loc, Decl **tmpl) {
    *tmpl = NULL;
    Fn *f = map_get(&fns, sfmt("%s.%s", st->key, name));
    if (f) {
        check_access(f->d, sfmt("method `%s.%s`", st->name, name), loc);
        return f;
    }
    Decl *g = st->dyn || st->param ? NULL : map_get(&gmethods, sfmt("%s.%s", st->env ? st->decl->key : st->key, name));
    if (!g) return trait_find_method(st, name, loc); // trait: defaults and derived methods of impls
    check_access(g, sfmt("method `%s.%s`", st->name, name), loc);
    if (map_get(&poisoned, g->key)) error_silent();
    if (g->ntparams > g->nrecv_tparams) {
        *tmpl = g;
        return NULL;
    }
    return instantiate_fn(g, st->env->types, st, loc);
}

// Does `te` mention a type parameter of `env` that has no type yet?
static bool mentions_unbound(TypeExpr *te, TEnv *env) {
    if (!te) return false;
    switch (te->kind) {
    case TE_NAME:
        if (!te->mod && !te->ntargs)
            for (int i = 0; i < env->n; i++)
                if (strcmp(env->names[i], te->name) == 0) return !env->types[i];
        for (int i = 0; i < te->ntargs; i++)
            if (mentions_unbound(te->targs[i], env)) return true;
        return false;
    case TE_PTR:
    case TE_SLICE:
    case TE_ARRAY: return mentions_unbound(te->elem, env);
    case TE_FN:
    case TE_CLOSURE:
    case TE_TUPLE:
        for (int i = 0; i < te->nparams; i++)
            if (mentions_unbound(te->params[i], env)) return true;
        return mentions_unbound(te->ret, env);
    case TE_DYN: return false; // trait
    }
    return false;
}

// Match parameter type `te` against the argument type `t`, giving the parameters of `env`
// that are still open the types they correspond to. A mismatch is left for the call to report.
static void unify(TypeExpr *te, Type *t, TEnv *env) {
    switch (te->kind) {
    case TE_NAME:
        if (!te->mod && !te->ntargs) {
            for (int i = 0; i < env->n; i++)
                if (strcmp(env->names[i], te->name) == 0) {
                    if (!env->types[i]) env->types[i] = t;
                    return;
                }
            return;
        }
        if (te->ntargs) {
            Unit *u = te->mod ? alias_named(te->mod, te->loc) : NULL;
            Decl *g = te->mod ? (u ? map_get(&u->exports, sfmt("%s[]", te->name)) : NULL)
                              : lookup(&generics, sfmt("%s[]", te->name), te->loc);
            if (!g || g->ntparams != te->ntargs) return;
            if (g->kind == D_ALIAS && !g->evaluating) { // a generic alias: match what it stands for
                Type **sub = xalloc(sizeof(Type *) * (size_t)g->ntparams);
                TEnv senv = {g->tparams, sub, g->ntparams};
                g->evaluating++;
                unify(g->tex, t, &senv);
                g->evaluating--;
                for (int i = 0; i < te->ntargs; i++)
                    if (sub[i]) unify(te->targs[i], sub[i], env);
            } else if (t->kind == TY_STRUCT && t->env && g == t->decl) {
                for (int i = 0; i < te->ntargs; i++) unify(te->targs[i], t->env->types[i], env);
            }
        }
        return;
    case TE_PTR:
        if (t->kind == TY_PTR) unify(te->elem, t->elem, env);
        return;
    case TE_SLICE:
        if (t->kind == TY_SLICE) unify(te->elem, t->elem, env);
        else if (t->kind == TY_PTR && t->elem->kind == TY_ARRAY) unify(te->elem, t->elem->elem, env); // &array
        return;
    case TE_ARRAY:
        if (t->kind == TY_ARRAY) unify(te->elem, t->elem, env);
        return;
    case TE_FN:
    case TE_CLOSURE: // (a closure parameter also takes a plain function)
        if ((t->kind != TY_FN && !(te->kind == TE_CLOSURE && t->kind == TY_CLOSURE)) || t->nparams != te->nparams) return;
        for (int i = 0; i < te->nparams; i++) unify(te->params[i], t->params[i], env);
        if (te->ret) unify(te->ret, t->ret, env);
        return;
    case TE_TUPLE:
        if (t->kind != TY_TUPLE || t->nfields != te->nparams) return;
        for (int i = 0; i < te->nparams; i++) unify(te->params[i], t->fields[i].ty, env);
        return;
    case TE_DYN: return; // trait
    }
}

static bool is_literalish(Expr *e, int depth);

// A call of generic `g` whose type arguments ta[] (the first ones may be fixed already: a
// method's struct arguments) are inferred from the arguments, left to right. Arguments are
// evaluated in order, except that literals (and `null`), which have no side effects, wait
// until another argument has fixed the type they should take. Their registers are stored in
// regs[], ready to be passed.
static Fn *infer_call(Expr *e, Decl *g, Type **ta, Type *recv, int has_self, int *regs) {
    TEnv env = {g->tparams, ta, g->ntparams};
    int n = e->nargs;
    if (n + has_self != g->nparams)
        error_at(e->loc, "wrong number of arguments: expected %d, found %d", g->nparams - has_self, n);
    Val *vals = xalloc(sizeof(Val) * (size_t)(n + 1));
    bool *done = xalloc((size_t)n + 1), *evaluated = xalloc((size_t)n + 1);
    for (int pass = 0; pass < 3; pass++) // (pass 2: closure literals that waited for the literals)
        for (int i = 0; i < n; i++) {
            if (evaluated[i]) continue;
            Expr *ax = e->args[i];
            TypeExpr *pte = g->params[i + has_self].tex;
            bool open = mentions_unbound(pte, &env);
            if (pass == 0 && open && (ax->kind == E_NULL || is_literalish(ax, 0))) continue;
            Type *pt = open ? NULL : resolve_in(pte, &env);
            // clos: a closure literal gets its parameter types as soon as they are known
            if (open && ax->kind == E_CLOSURE && !(pt = clos_partial_hint(pte, &env)) && pass < 2) continue;
            vals[i] = gen_expr(ax, pt);
            evaluated[i] = true;
            if (open) {
                if (vals[i].ty->kind == TY_VOID) error_at(ax->loc, "cannot bind a `void` value");
                unify(pte, vals[i].ty, &env);
                if (mentions_unbound(pte, &env)) continue;
                pt = resolve_in(pte, &env);
            }
            vals[i] = coerce(vals[i], pt, ax->loc, "argument");
            regs[i] = is_agg(pt) ? agg_arg(vals[i]) : val_reg(vals[i]);
            done[i] = true;
        }
    for (int k = 0; k < g->ntparams; k++)
        if (!ta[k]) {
            const char *base = recv ? sfmt("%s%s", recv->name, strchr(g->name, '.')) : g->name;
            if (!recv && g->recv_generic) base = sfmt("%s", g->name);
            error_at(e->loc, "cannot infer the type parameter `%s` of `%s` from the arguments%s", g->tparams[k], base,
                     recv ? "" : sfmt("; give the type arguments: `%s[...](...)`", g->name));
        }
    if (!recv && g->recv_generic) { // `Pair.new(1, 2)`: the struct's type arguments came from the arguments too
        const char *dot = strrchr(g->key, '.');
        Decl *sd = map_get(&generics, xstrndup(g->key, (size_t)(dot - g->key)));
        recv = instantiate_struct(sd, ta, e->loc);
    }
    Fn *f = instantiate_fn(g, ta, recv, e->loc);
    for (int i = 0; i < n; i++)
        if (!done[i]) {
            Type *pt = f->ty->params[i + has_self];
            vals[i] = coerce(vals[i], pt, e->args[i]->loc, "argument");
            regs[i] = is_agg(pt) ? agg_arg(vals[i]) : val_reg(vals[i]);
        }
    return f;
}

// The generic function named by `e` (`f` or `mod.f`, not hidden by a variable), or NULL.
static Decl *generic_fn_named(Expr *e) {
    if (e->kind == E_IDENT) return find_var(e->str, e->loc) ? NULL : lookup(&gfns, e->str, e->loc);
    if (e->kind != E_FIELD || !alias_unit(e->a)) return NULL;
    Decl *d = qual_decl(e->a->str, e->str, false, e->loc);
    return d->kind == D_FN && d->ntparams ? map_get(&gfns, d->key) : NULL;
}

// The generic struct or alias named by `e` (`Vec` or `mod.Vec`, about to get type arguments).
static bool names_generic_type(Expr *e) {
    if (e->kind == E_IDENT) return !local_var(e->str) && lookup(&generics, sfmt("%s[]", e->str), e->loc);
    if (e->kind != E_FIELD || !alias_unit(e->a)) return false;
    return map_get(&alias_unit(e->a)->exports, sfmt("%s[]", e->str)) != NULL;
}

// `Pair.new` where `Pair` is a generic struct named without type arguments: the method
// template, whose struct arguments are then inferred like its own (NULL if there is none).
static Decl *generic_struct_method(Expr *c) {
    Decl *sd;
    if (c->a->kind == E_IDENT) sd = lookup(&generics, sfmt("%s[]", c->a->str), c->a->loc);
    else sd = map_get(&alias_unit(c->a->a)->exports, sfmt("%s[]", c->a->str));
    if (!sd || (sd->kind != D_STRUCT && sd->kind != D_ENUM)) return NULL;
    Decl *g = map_get(&gmethods, sfmt("%s.%s", sd->key, c->str));
    if (!g) {
        Suggest sg = {c->str, NULL, 99};
        sg_unit = NULL;
        suggest_map(&sg, &gmethods, sfmt("%s.", sd->key));
        if (sd->kind == D_ENUM)
            for (int i = 0; i < sd->nmembers; i++) suggest_try(&sg, sd->members[i], NULL);
        suggest_help(&sg);
        error_at(c->loc, "generic %s `%s` has no %s `%s`", sd->kind == D_ENUM ? "enum" : "struct", sd->name,
                 sd->kind == D_ENUM ? "variant or function" : "function", c->str);
    }
    check_access(g, sfmt("method `%s.%s`", sd->name, c->str), c->loc);
    if (map_get(&poisoned, g->key)) error_silent();
    return g;
}

// `f[A, B]`: the instance of generic function `g`.
static Fn *explicit_instance(Expr *e, Decl *g) {
    int n = e->nargs ? e->nargs : 1;
    if (n != g->ntparams)
        error_at(e->loc, "`%s` takes %d type argument%s, found %d", g->name, g->ntparams, g->ntparams == 1 ? "" : "s", n);
    Type **ta = xalloc(sizeof(Type *) * (size_t)n);
    for (int i = 0; i < n; i++) {
        Expr *ax = e->nargs ? e->args[i] : e->b;
        TypeExpr *te = expr_to_type(ax);
        if (!te) error_at(ax->loc, "type argument %d of `%s` is not a type", i + 1, g->name);
        ta[i] = resolve(te);
    }
    return instantiate_fn(g, ta, NULL, e->loc);
}

// The type that expression `e` names, when it names one (`Point`, `T`, `Vec[i64]`,
// `mod.Point`, `mod.Vec[i64]`) and no variable hides it; NULL otherwise.
static Type *type_named_by(Expr *e) {
    switch (e->kind) {
    case E_IDENT:
        if (find_var(e->str, e->loc)) return NULL;
        if (tenv)
            for (int i = 0; i < tenv->n; i++)
                if (strcmp(tenv->names[i], e->str) == 0) return tenv->types[i];
        return lookup(&types, e->str, e->loc);
    case E_INDEX:
        if (!e->b || !names_generic_type(e->a)) return NULL;
        {
            TypeExpr *te = expr_to_type(e);
            if (!te) error_at(e->loc, "the type arguments of `%s` must be types", e->a->str);
            return resolve(te);
        }
    case E_FIELD: {
        Unit *u = alias_unit(e->a);
        if (!u) return NULL;
        Decl *d = map_get(&u->exports, e->str);
        if (!d || (d->kind != D_STRUCT && d->kind != D_ENUM && d->kind != D_ALIAS)) return NULL;
        return resolve(expr_to_type(e));
    }
    default: return NULL;
    }
}

// The key under which the functions and members of the type `e` names are registered:
// a struct's key, or an enum's (also through an alias).
static const char *type_key_of(Type *t, Expr *e) {
    if (t->kind == TY_STRUCT) return t->key;
    Decl *en = enum_named(e);
    return en ? en->key : e->kind == E_IDENT ? e->str : NULL;
}

// A missing piece of the runtime is reported once, not at every use.
static NORETURN void runtime_missing(Loc loc, const char *what, const char *name) {
    static Map reported;
    if (map_get(&reported, name)) error_silent();
    map_put(&reported, name, (void *)1);
    error_at(loc, "the runtime %s `%s` is missing (is the standard library loaded?)", what, name);
}

static Fn *need_fn(const char *name, Loc loc) {
    Fn *f = map_get(&fns, name);
    if (!f) runtime_missing(loc, "function", name);
    return f;
}

static void call_void1(const char *name, int arg, Loc loc) {
    Fn *f = need_fn(name, loc);
    int *args = xalloc(sizeof(int));
    args[0] = arg;
    add_ref(f->id);
    INS(.op = OP_CALL, .fn = f->id, .args = args, .nargs = 1);
}

// print and println: one value, by its type.
static void print_val(Val a, Loc loc) {
    Type *t = a.ty;
    bool bytes = t->kind == TY_PTR && t->elem->kind == TY_INT && t->elem->bits == 8;
    bool byte_array = t->kind == TY_PTR && t->elem->kind == TY_ARRAY && t->elem->elem->kind == TY_INT &&
                      t->elem->elem->bits == 8; // &buf, where buf is a [N]u8 holding a C string
    if (bytes || byte_array) call_void1("print_str", val_reg(a), loc);
    else if (t->kind == TY_INT) call_void1(t->sign ? "print_int" : "print_uint", val_reg(a), loc);
    else if (t->kind == TY_BOOL) call_void1("print_bool", val_reg(a), loc);
    else if (t->kind == TY_FLOAT) call_void1("print_float", val_reg(gen_cast(a, ty_f64, loc)), loc);
    else if (is_ptrlike(t)) call_void1("print_hex", val_reg(a), loc);
    else if (t->kind == TY_SLICE && is_byte(t->elem)) { // the bytes of a []u8
        Fn *f = need_fn("print_bytes", loc);
        int *args = xalloc(sizeof(int) * 2);
        Mem lm = a.m;
        lm.disp += 8;
        args[0] = new_vreg(CLS_GP), args[1] = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = args[0], .m = a.m, .size = 8);
        INS(.op = OP_LOAD, .dst = args[1], .m = lm, .size = 8);
        add_ref(f->id);
        INS(.op = OP_CALL, .fn = f->id, .args = args, .nargs = 2);
    } else if (t->kind == TY_SLICE) {
        error_at(loc, "cannot print a value of type `%s` (only `[]u8` prints as text; print the elements in a loop)",
                 type_str(t));
    } else if (t->kind == TY_STRUCT) {
        trait_print(a, loc); // trait: Display (or the error)
    } else error_at(loc, "cannot print a value of type `%s`", type_str(t));
}

enum { FMT_PRINTF, FMT_PRINTFLN, FMT_EPRINTF, FMT_EPRINTFLN, FMT_FORMAT };
static Val gen_format(Expr *e, const char *name, int kind);

// Compiler-provided functions. Returns false if `name` is not one of them.
static bool gen_builtin(Expr *e, const char *name, Val *out) {
    *out = v_void();
    int64_t lv;
    if (layout_builtin(e, &lv)) { // alignof, offsetof
        *out = v_imm(ty_i64, lv);
        return true;
    }
    if (strcmp(name, "volatile_load") == 0 || strcmp(name, "volatile_store") == 0) {
        bool load = name[9] == 'l';
        if (e->nargs != (load ? 1 : 2))
            error_at(e->loc, load ? "`volatile_load` takes one argument, the pointer" : "`volatile_store` takes two arguments, the pointer and the value");
        Val p = gen_expr(e->args[0], NULL);
        if (p.ty->kind != TY_PTR) error_at(e->args[0]->loc, "`%s` needs a pointer, found `%s`", name, type_str(p.ty));
        Type *t = p.ty->elem;
        if (t->kind != TY_INT && t->kind != TY_BOOL && t->kind != TY_FLOAT && !is_ptrlike(t))
            error_at(e->args[0]->loc, "volatile accesses are for integers, bools, floats and pointers, not `%s`", type_str(t));
        Mem m = NOMEM;
        m.base = val_reg(p);
        if (load) {
            int r = new_vreg(cls_of(t));
            INS(.op = OP_LOADV, .dst = r, .m = m, .size = (uint8_t)type_size(t), .sign = tsign(t));
            *out = v_reg(t, r);
        } else {
            Val v = coerce(gen_expr(e->args[1], t), t, e->args[1]->loc, "volatile_store");
            if (v.k == VK_IMM && fits32(v.imm)) INS(.op = OP_STOREV, .m = m, .b_imm = true, .imm = v.imm, .size = (uint8_t)type_size(t));
            else INS(.op = OP_STOREV, .m = m, .a = val_reg(v), .size = (uint8_t)type_size(t));
        }
        return true;
    }
    if (strcmp(name, "syscall") == 0) {
        if (e->nargs < 1 || e->nargs > 7) error_at(e->loc, "`syscall` takes a number and up to 6 arguments");
        int *args = xalloc(sizeof(int) * (size_t)e->nargs);
        for (int i = 0; i < e->nargs; i++) {
            Val a = gen_expr(e->args[i], ty_i64);
            if (a.ty->kind != TY_INT && a.ty->kind != TY_BOOL && !is_ptrlike(a.ty))
                error_at(e->args[i]->loc, "`syscall` arguments must be integers or pointers, found `%s`", type_str(a.ty));
            args[i] = val_reg(a);
        }
        int d = new_vreg(CLS_GP);
        INS(.op = OP_SYSCALL, .dst = d, .args = args, .nargs = e->nargs);
        *out = v_reg(ty_i64, d);
        return true;
    }
    if (strcmp(name, "sqrt") == 0) {
        if (e->nargs != 1) error_at(e->loc, "`sqrt` takes one argument");
        Val a = gen_expr(e->args[0], ty_f64);
        if (a.ty->kind != TY_FLOAT) error_at(e->args[0]->loc, "`sqrt` needs a float, found `%s`", type_str(a.ty));
        int d = new_vreg(CLS_XMM);
        INS(.op = OP_FSQRT, .dst = d, .a = val_reg(a), .size = (uint8_t)(a.ty->bits / 8));
        *out = v_reg(a.ty, d);
        return true;
    }
    if (strcmp(name, "mem_copy") == 0 || strcmp(name, "mem_fill") == 0) {
        bool copy = name[4] == 'c';
        if (e->nargs != 3) error_at(e->loc, "`%s` takes three arguments", name);
        int *args = xalloc(sizeof(int) * 3);
        for (int i = 0; i < 3; i++) {
            bool want_ptr = i == 0 || (i == 1 && copy);
            Val a = gen_expr(e->args[i], want_ptr ? NULL : i == 1 ? ty_u8 : ty_i64);
            if (want_ptr ? a.ty->kind != TY_PTR : a.ty->kind != TY_INT)
                error_at(e->args[i]->loc, "argument %d of `%s` must be %s, found `%s`", i + 1, name,
                         want_ptr ? "a pointer" : "an integer", type_str(a.ty));
            args[i] = val_reg(a);
        }
        INS(.op = copy ? OP_REPMOVS : OP_REPSTOS, .args = args, .nargs = 3);
        return true;
    }
    if (strcmp(name, "print") == 0 || strcmp(name, "println") == 0) {
        for (int i = 0; i < e->nargs; i++) print_val(gen_expr(e->args[i], NULL), e->args[i]->loc);
        if (name[5]) call_void1("print_char", val_reg(v_imm(ty_u8, '\n')), e->loc);
        return true;
    }
    static const char *const fmt_names[] = {"printf", "printfln", "eprintf", "eprintfln", "format"};
    for (int k = 0; k < 5; k++)
        if (strcmp(name, fmt_names[k]) == 0) {
            *out = gen_format(e, name, k);
            return true;
        }
    if (strcmp(name, "assert") == 0) { // always checked, also with --unchecked
        if (e->nargs != 1) error_at(e->loc, "`assert` takes one argument, the condition");
        int ok = new_block(), stub = new_block();
        gen_branch(e->args[0], ok, stub);
        fail_stub(stub, FAIL_ASSERT, NULL, 0, e->loc, true, false);
        start_block(ok);
        return true;
    }
    if (name[0] == '#') return trait_builtin(e, name, out); // trait: used by methods the compiler writes
    return false;
}

static Val gen_call(Expr *e) {
    Expr *c = e->a;
    Type *fty = NULL;
    Fn *direct = NULL;
    int callee = -1;
    Val self = {0};
    int has_self = 0;
    Decl *tmpl = NULL;     // a generic whose type arguments come from the arguments
    Type **targs = NULL;   // ... those fixed already (a method's struct arguments)
    Type *recv = NULL;     // ... the struct instance of a method
    Type *self_st = NULL;  // a generic method called as v.m(...): the struct, and where v is
    Mem self_m = NOMEM;
    Type *nt;
    Decl *g;
    Val sr;
    if (clos_special_call(e, &sr)) return sr; // a local function calling itself; `t.0(x)`

    if (c->kind == E_IDENT && !find_var(c->str, c->loc) && !lookup(&consts, c->str, c->loc)) {
        direct = lookup(&fns, c->str, c->loc);
        Val bv;
        if (!direct && (tmpl = lookup(&gfns, c->str, c->loc))) {
            if (map_get(&poisoned, tmpl->key)) error_silent();
        } else {
            if (!direct && gen_builtin(e, c->str, &bv)) return bv;
            if (!direct) unknown_name(c->loc, c->str, SUG_FN, sfmt("undefined function `%s`", c->str));
        }
    } else if (c->kind == E_INDEX && (g = generic_fn_named(c->a))) { // f[A, B](...)
        direct = explicit_instance(c, g);
    } else if (c->kind == E_FIELD && alias_unit(c->a) && !type_named_by(c)) { // mod.f(...)
        Decl *d = qual_decl(c->a->str, c->str, false, c->loc);
        if (map_get(&poisoned, d->key)) error_silent();
        if (d->kind == D_FN && d->ntparams) tmpl = map_get(&gfns, d->key);
        else if (d->kind == D_FN) direct = map_get(&fns, d->key);
        else {
            Val cv = gen_expr(c, NULL); // a variable or constant holding a function
            if (cv.ty->kind == TY_CLOSURE) return call_closure(e, c, cv);
            if (cv.ty->kind != TY_FN) error_at(c->loc, "cannot call a value of type `%s`", type_str(cv.ty));
            fty = cv.ty;
            callee = val_reg(stable(cv));
        }
    } else if (c->kind == E_FIELD && (nt = type_named_by(c->a))) { // Type.function(...)
        direct = nt->kind == TY_STRUCT ? find_method(nt, c->str, c->loc, &tmpl) : NULL;
        if (!direct && !tmpl) {
            const char *tk = type_key_of(nt, c->a);
            direct = tk && nt->kind != TY_STRUCT ? map_get(&fns, sfmt("%s.%s", tk, c->str)) : NULL;
            if (!direct) direct = trait_static_fn(nt, c->str, c->loc); // trait: built-in types' trait functions
            if (!direct) {
                const char *written = c->a->kind == E_IDENT ? c->a->str : type_str(nt);
                unknown_member(c->loc, nt, tk, c->str, sfmt("type `%s` has no function `%s`", written, c->str));
            }
        }
        if (tmpl) {
            recv = nt->env ? nt : NULL;
            targs = xalloc(sizeof(Type *) * (size_t)tmpl->ntparams);
            for (int i = 0; i < tmpl->nrecv_tparams; i++) targs[i] = nt->env->types[i];
        }
    } else if (c->kind == E_FIELD && names_generic_type(c->a) && (tmpl = generic_struct_method(c))) { // Pair.new(...)
        targs = xalloc(sizeof(Type *) * (size_t)tmpl->ntparams);
    } else if (c->kind == E_FIELD) {
        Val bv = gen_expr(c->a, NULL);
        Type *st = bv.ty->kind == TY_PTR ? bv.ty->elem : bv.ty;
        if (trait_method_recv(bv, st, c, &direct, &fty, &callee, &self)) { // trait: built-in types, `*dyn`
            has_self = 1;
            goto args;
        }
        if (st->kind != TY_STRUCT) error_at(c->loc, "type `%s` has no method `%s`", type_str(bv.ty), c->str);
        Mem sm = NOMEM;
        if (bv.ty->kind == TY_PTR) sm.base = val_reg(bv);
        else sm = bv.m;
        int fi = find_field(st, c->str);
        if (fi >= 0) { // function pointer stored in a field
            sm.disp += (int32_t)st->fields[fi].offset;
            Val fv = place_val((Place){.ty = st->fields[fi].ty, .m = sm, .mut = true}, c->loc);
            if (fv.ty->kind == TY_CLOSURE) return call_closure(e, c, fv);
            if (fv.ty->kind != TY_FN) error_at(c->loc, "field `%s` is not a function", c->str);
            fty = fv.ty;
            callee = fv.reg;
        } else {
            direct = find_method(st, c->str, c->loc, &tmpl);
            if (!direct && !tmpl) trait_no_method(st, c->str, c->loc); // trait: a function of a trait it does not implement
            if (!direct && !tmpl)
                unknown_member(c->loc, st, NULL, c->str,
                               st->sum ? sfmt("enum `%s` has no method `%s`", st->name, c->str)
                                       : sfmt("struct `%s` has no field or method `%s`", st->name, c->str));
            if (tmpl) { // v.m(...) with type parameters of m's own: the receiver is checked below
                recv = st->env ? st : NULL;
                targs = xalloc(sizeof(Type *) * (size_t)tmpl->ntparams);
                for (int i = 0; i < tmpl->nrecv_tparams; i++) targs[i] = st->env->types[i];
                self_st = st;
                self_m = sm;
            } else {
                Type *p0 = direct->ty->nparams ? direct->ty->params[0] : NULL;
                if (p0 && p0->kind == TY_PTR && p0->elem == st) self = v_reg(p0, mem_addr(sm));
                else if (p0 == st) self = v_mem(st, sm, true, false);
                else error_at(c->loc, "`%s.%s` cannot be called as a method: its first parameter is not `%s` or `*%s`",
                              st->name, c->str, st->name, st->name);
            }
            has_self = 1;
        }
    } else {
        Val cv = gen_expr(c, NULL);
        if (cv.ty->kind == TY_CLOSURE) return call_closure(e, c, cv);
        if (cv.ty->kind != TY_FN) error_at(c->loc, "cannot call a value of type `%s`", type_str(cv.ty));
        fty = cv.ty;
        callee = val_reg(stable(cv));
    }

args:; // trait
    int *pre = NULL; // a generic call: the arguments, evaluated while inferring
    if (tmpl) {
        if (!targs) targs = xalloc(sizeof(Type *) * (size_t)tmpl->ntparams);
        pre = xalloc(sizeof(int) * (size_t)(e->nargs + 1));
        if (self_st && !tmpl->nparams)
            error_at(c->loc, "`%s` cannot be called as a method: it has no parameters", c->str);
        direct = infer_call(e, tmpl, targs, recv, has_self, pre);
        if (self_st) {
            Type *p0 = direct->ty->params[0];
            if (p0->kind == TY_PTR && p0->elem == self_st) self = v_reg(p0, mem_addr(self_m));
            else if (p0 == self_st) self = v_mem(self_st, self_m, true, false);
            else error_at(c->loc, "`%s` cannot be called as a method: its first parameter is not `%s` or `*%s`",
                          direct->name, self_st->name, self_st->name);
        }
    }
    if (direct) fty = direct->ty;

    int nargs = e->nargs + has_self;
    if (nargs != fty->nparams)
        error_at(e->loc, "wrong number of arguments: expected %d, found %d", fty->nparams - has_self, e->nargs);

    int *args = xalloc(sizeof(int) * (size_t)(nargs + 1));
    int n = 0;
    Mem ret_mem = NOMEM;
    if (is_agg(fty->ret)) {
        ret_mem.slot = new_slot(type_size(fty->ret), type_align(fty->ret));
        n++; // filled in after the arguments are evaluated
    }
    for (int i = 0; i < nargs; i++) {
        Type *pt = fty->params[i];
        Val a;
        Loc aloc = e->loc;
        if (has_self && i == 0) {
            a = self;
        } else if (pre) {
            args[n++] = pre[i - has_self];
            continue;
        } else {
            Expr *ax = e->args[i - has_self];
            aloc = ax->loc;
            a = gen_expr(ax, pt);
        }
        a = coerce(a, pt, aloc, "argument");
        args[n++] = is_agg(pt) ? agg_arg(a) : val_reg(a);
    }
    if (is_agg(fty->ret)) args[0] = mem_addr(ret_mem);

    int d = is_agg(fty->ret) || fty->ret->kind == TY_VOID ? -1 : new_vreg(cls_of(fty->ret));
    if (direct) {
        add_ref(direct->id);
        INS(.op = OP_CALL, .dst = d, .fn = direct->id, .args = args, .nargs = n);
    } else {
        INS(.op = OP_CALLI, .dst = d, .a = callee, .args = args, .nargs = n);
    }
    if (is_agg(fty->ret)) return v_mem(fty->ret, ret_mem, false, false);
    return d < 0 ? v_void() : v_reg(fty->ret, d);
}

static Val fn_value(Fn *f) {
    int d = new_vreg(CLS_GP);
    add_ref(f->id);
    INS(.op = OP_FNADDR, .dst = d, .fn = f->id);
    return v_reg(f->ty, d);
}

// ---------------------------------------------------------------- formatted output
//
// printf, printfln, eprintf, eprintfln and format take a format string that is a
// literal, so it is taken apart here, checked against the arguments, and turned into
// calls of the runtime (std/fmt: FmtOut, rt_fmt_*). Without a spec, printf prints a
// value with exactly the calls println uses.

typedef struct {
    bool ph;          // a placeholder (otherwise literal text)
    char *text;       // literal text
    int len;
    int off;          // byte offset in the decoded string (for error positions)
    bool has_spec;    // `{:...}`
    char type, fill;  // 0 = default
    int align;        // 0 default, 1 <, 2 >, 3 ^
    bool plus, alt, zero;
    int width, prec;  // prec -1 = none
} FmtPiece;

// Where byte `off` of string literal `s` is in the source.
static Loc str_loc(Expr *s, int off) {
    Loc l = s->loc;
    if (!s->raw || s->raw[0] != '"') return l;
    const char *p = s->raw + 1;
    for (int i = 0; i < off && *p && *p != '"' && *p != '\n'; i++) {
        if (*p == '\\') p += p[1] == 'x' ? 4 : 2;
        else p++;
    }
    l.col += (int)(p - s->raw);
    return l;
}

static bool fmt_type_char(int c) { return c == 'd' || c == 'x' || c == 'X' || c == 'b' || c == 'o' || c == 'c'; }

// The format string argument: a string literal, or a constant whose value is one.
static Expr *format_string(Expr *e, const char *fn) {
    for (int guard = 0; e->kind == E_IDENT && guard < 64; guard++) {
        if (find_var(e->str, e->loc)) break;
        Decl *c = lookup(&consts, e->str, e->loc);
        if (!c) break;
        e = c->init;
    }
    if (e->kind != E_STR)
        error_at(e->loc, "the format string of `%s` must be a string literal (it is checked when the program is compiled)", fn);
    return e;
}

static int parse_format(Expr *s, FmtPiece **out) {
    FmtPiece *ps = NULL;
    int n = 0;
    const char *str = s->str;
    int len = s->slen, i = 0;
    StrBuf lit = {0};
    int lit_off = 0;
    sb_puts(&lit, "");
#define FLUSH_LIT()                                                                                       \
    do {                                                                                                  \
        if (lit.len) {                                                                                    \
            FmtPiece lp = {.text = xstrndup(lit.s, lit.len), .len = (int)lit.len, .off = lit_off, .prec = -1}; \
            PUSH(ps, n, lp);                                                                              \
            lit.len = 0;                                                                                  \
            lit.s[0] = 0;                                                                                 \
        }                                                                                                 \
    } while (0)
    while (i < len) {
        char c = str[i];
        if (c == '}' && i + 1 < len && str[i + 1] == '}') {
            if (!lit.len) lit_off = i;
            sb_puts(&lit, "}");
            i += 2;
            continue;
        }
        if (c == '}') error_at(str_loc(s, i), "unmatched `}` in the format string (write `}}` for a literal `}`)");
        if (c == '{' && i + 1 < len && str[i + 1] == '{') {
            if (!lit.len) lit_off = i;
            sb_puts(&lit, "{");
            i += 2;
            continue;
        }
        if (c != '{') {
            if (!lit.len) lit_off = i;
            if (c == 0) { // an embedded NUL byte (`\0`)
                sb_puts(&lit, " ");
                lit.s[lit.len - 1] = 0;
            } else {
                char tmp[2] = {c, 0};
                sb_puts(&lit, tmp);
            }
            i++;
            continue;
        }
        FLUSH_LIT();
        FmtPiece p = {.ph = true, .off = i, .prec = -1};
        int j = i + 1;
        if (j >= len) error_at(str_loc(s, i), "the format string has an unclosed `{` (write `{{` for a literal `{`)");
        if (str[j] == ':') {
            p.has_spec = true;
            j++;
            // [[fill]align]
            if (j + 1 < len && (str[j + 1] == '<' || str[j + 1] == '>' || str[j + 1] == '^') && str[j] != '{' &&
                str[j] != '}') {
                if ((unsigned char)str[j] >= 0x80 || (unsigned char)str[j] < 0x20)
                    error_at(str_loc(s, j), "the fill character must be a printable ASCII character");
                p.fill = str[j];
                p.align = str[j + 1] == '<' ? 1 : str[j + 1] == '>' ? 2 : 3;
                j += 2;
            } else if (j < len && (str[j] == '<' || str[j] == '>' || str[j] == '^')) {
                p.align = str[j] == '<' ? 1 : str[j] == '>' ? 2 : 3;
                j++;
            }
            if (j < len && str[j] == '+') p.plus = true, j++;
            if (j < len && str[j] == '#') p.alt = true, j++;
            if (j < len && str[j] == '0') p.zero = true, j++;
            int wstart = j;
            while (j < len && str[j] >= '0' && str[j] <= '9') {
                p.width = p.width * 10 + (str[j] - '0');
                if (p.width > 1000) error_at(str_loc(s, wstart), "the width is too large (at most 1000)");
                j++;
            }
            if (j < len && str[j] == '.') {
                j++;
                int pstart = j;
                if (j >= len || str[j] < '0' || str[j] > '9')
                    error_at(str_loc(s, j < len ? j : pstart - 1), "the precision after `.` is missing (a number, as in `{:.2}`)");
                p.prec = 0;
                while (j < len && str[j] >= '0' && str[j] <= '9') {
                    p.prec = p.prec * 10 + (str[j] - '0');
                    if (p.prec > 1000) error_at(str_loc(s, pstart), "the precision is too large (at most 1000)");
                    j++;
                }
            }
            if (j < len && fmt_type_char(str[j])) p.type = str[j++];
            if (p.zero && p.align) error_at(str_loc(s, i), "the `0` flag cannot be combined with an alignment");
            if (j >= len) error_at(str_loc(s, i), "the format string has an unclosed `{` (write `{{` for a literal `{`)");
            if (str[j] != '}') {
                char ch = str[j];
                if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z'))
                    error_at(str_loc(s, j), "unknown format type `%c` (expected d, x, X, b, o or c)", ch);
                if (ch == '*')
                    error_at(str_loc(s, j), "a width or precision taken from an argument (`*`) is not supported");
                error_at(str_loc(s, j), "unexpected `%c` in the format spec (the order is [[fill]align][+][#][0][width][.precision][type])",
                         (unsigned char)ch >= 0x20 && (unsigned char)ch < 0x7f ? ch : '?');
            }
        } else if (str[j] != '}') {
            char ch = str[j];
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_')
                error_at(str_loc(s, i), "named and numbered placeholders are not supported: write `{}` and pass the value as an argument");
            error_at(str_loc(s, i), "invalid placeholder: expected `}` or `:` after `{` (write `{{` for a literal `{`)");
        }
        PUSH(ps, n, p);
        i = j + 1;
    }
    FLUSH_LIT();
#undef FLUSH_LIT
    *out = ps;
    return n;
}

// Is there a C-style conversion (`%d`, `%s`, ...) in the text? Then the programmer probably
// expected printf to work like C's.
static bool has_c_conversion(Expr *s) {
    for (int i = 0; i + 1 < s->slen; i++) {
        char c = s->str[i + 1];
        if (s->str[i] == '%' && ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')))
            return true;
    }
    return false;
}

enum { FA_INT, FA_BOOL, FA_FLOAT, FA_CSTR, FA_BYTES, FA_PTR, FA_BAD };

static int fmt_class(Type *t) {
    if (t->kind == TY_INT) return FA_INT;
    if (t->kind == TY_BOOL) return FA_BOOL;
    if (t->kind == TY_FLOAT) return FA_FLOAT;
    if (t->kind == TY_PTR && ((t->elem->kind == TY_INT && t->elem->bits == 8) ||
                              (t->elem->kind == TY_ARRAY && t->elem->elem->kind == TY_INT && t->elem->elem->bits == 8)))
        return FA_CSTR;
    if (t->kind == TY_SLICE && is_byte(t->elem)) return FA_BYTES;
    if (is_ptrlike(t)) return FA_PTR;
    return FA_BAD;
}

// Does the spec of placeholder `p` suit a value of type `t`?
static void check_spec(FmtPiece *p, Type *t, Expr *s, Loc arg_loc) {
    int k = fmt_class(t);
    Loc at = str_loc(s, p->off);
    if (t->kind == TY_STRUCT) { // trait: Display (or the error)
        trait_check_spec(p->has_spec, t, at, arg_loc);
        return;
    }
    if (k == FA_BAD) {
        if (t->kind == TY_SLICE)
            error_at(arg_loc, "cannot format a value of type `%s` (only `[]u8` formats as text; format the elements in a loop)",
                     type_str(t));
        if (t->kind == TY_STRUCT && t->sum)
            error_at(arg_loc, "cannot format a value of type `%s` (an enum with payloads: `match` on it and format the payload)",
                     type_str(t));
        error_at(arg_loc, "cannot format a value of type `%s`", type_str(t));
    }
    bool text = k == FA_CSTR || k == FA_BYTES || k == FA_BOOL;
    if (p->type == 'c' && k != FA_INT) error_at(at, "the format type `c` needs an integer, found `%s`", type_str(t));
    if (p->type && k != FA_INT && !(k == FA_PTR && (p->type == 'x' || p->type == 'X')))
        error_at(at, "the format type `%c` needs an integer%s, found `%s`", p->type,
                 p->type == 'x' || p->type == 'X' ? " or a pointer" : "", type_str(t));
    if (p->prec >= 0 && k != FA_FLOAT && k != FA_CSTR && k != FA_BYTES)
        error_at(at, "a precision applies to floats and text, not to `%s`", type_str(t));
    if (p->plus && k != FA_INT && k != FA_FLOAT) error_at(at, "`+` applies to numbers, not to `%s`", type_str(t));
    if (p->alt && !(p->type == 'x' || p->type == 'X' || p->type == 'b' || p->type == 'o'))
        error_at(at, "`#` needs the format type `x`, `X`, `b` or `o`");
    if (p->zero && text) error_at(at, "`0` padding applies to numbers, not to `%s`", type_str(t));
}

static int64_t pack_spec(FmtPiece *p, int k) {
    int64_t ty = p->type;
    if (!ty && k == FA_PTR) ty = 'p';
    return ty | (int64_t)(unsigned char)p->fill << 8 | (int64_t)p->align << 16 | (int64_t)p->plus << 18 |
           (int64_t)p->alt << 19 | (int64_t)p->zero << 20 | (int64_t)p->width << 24 | (int64_t)(p->prec + 1) << 40;
}

// Call the runtime function `name` with `n` argument vregs; returns the result vreg (or -1).
static int call_rt(const char *name, Loc loc, bool want, int n, ...) {
    Fn *f = need_fn(name, loc);
    int *args = xalloc(sizeof(int) * (size_t)(n ? n : 1));
    va_list ap;
    va_start(ap, n);
    for (int i = 0; i < n; i++) args[i] = va_arg(ap, int);
    va_end(ap);
    add_ref(f->id);
    int d = want ? new_vreg(CLS_GP) : -1;
    INS(.op = OP_CALL, .dst = d, .fn = f->id, .args = args, .nargs = n);
    return d;
}

// The runtime's FmtOut type and the offset of one of its fields.
static Type *fmtout_type(Loc loc) {
    Type *t = map_get(&types, "FmtOut");
    if (!t || t->kind != TY_STRUCT) runtime_missing(loc, "type", "FmtOut");
    return t;
}

static Mem fmtout_field(Type *ft, Mem m, const char *field, Loc loc) {
    int fi = find_field(ft, field);
    if (fi < 0) error_at(loc, "the runtime type `FmtOut` has no field `%s`", field);
    m.disp += (int32_t)ft->fields[fi].offset;
    return m;
}

// A new FmtOut on the stack that sends its text to runtime function `sink`.
static int new_fmtout(const char *sink, Loc loc, Mem *slot_out) {
    Type *ft = fmtout_type(loc);
    Mem m = NOMEM;
    m.slot = new_slot(type_size(ft), type_align(ft));
    emit_memzero(m, ft);
    Fn *f = need_fn(sink, loc);
    INS(.op = OP_STORE, .m = fmtout_field(ft, m, "write", loc), .a = fn_value(f).reg, .size = 8);
    *slot_out = m;
    return mem_addr(m);
}

// One value through the runtime: rt_fmt_int and friends.
static void fmt_value(int out, Val a, FmtPiece *p, Loc loc) {
    if (a.ty->kind == TY_STRUCT) { // trait: Display
        trait_fmt_value(out, a, loc);
        return;
    }
    int k = fmt_class(a.ty);
    int64_t spec = pack_spec(p, k);
    int sp = val_reg(v_imm(ty_i64, spec));
    switch (k) {
    case FA_INT:
        if (a.ty->sign && (p->type == 0 || p->type == 'd')) {
            call_rt("rt_fmt_int", loc, false, 3, out, val_reg(a), sp);
        } else {
            if (a.ty->sign) { // hex, binary, octal, char: the bits of the value at its own width
                Type *ut = a.ty->bits == 8 ? ty_u8 : a.ty->bits == 16 ? ty_u16 : a.ty->bits == 32 ? ty_u32 : ty_u64;
                a = gen_cast(a, ut, loc);
            }
            call_rt("rt_fmt_uint", loc, false, 3, out, val_reg(a), sp);
        }
        break;
    case FA_BOOL: call_rt("rt_fmt_bool", loc, false, 3, out, val_reg(a), sp); break;
    case FA_FLOAT: call_rt("rt_fmt_float", loc, false, 3, out, val_reg(gen_cast(a, ty_f64, loc)), sp); break;
    case FA_CSTR: call_rt("rt_fmt_str", loc, false, 4, out, val_reg(a), val_reg(v_imm(ty_i64, -1)), sp); break;
    case FA_BYTES: {
        Mem lm = a.m;
        lm.disp += 8;
        int pr = new_vreg(CLS_GP), lr = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = pr, .m = a.m, .size = 8);
        INS(.op = OP_LOAD, .dst = lr, .m = lm, .size = 8);
        call_rt("rt_fmt_str", loc, false, 4, out, pr, lr, sp);
        break;
    }
    default: call_rt("rt_fmt_uint", loc, false, 3, out, val_reg(a), sp); break;
    }
}

// printf("...", args) and friends; `kind` says which.
static Val gen_format(Expr *e, const char *name, int kind) {
    int first = kind == FMT_FORMAT ? 1 : 0; // index of the format string
    if (e->nargs <= first)
        error_at(e->loc, kind == FMT_FORMAT ? "`format` takes a destination, a format string and its arguments"
                                            : "`%s` takes a format string and its arguments",
                 name);
    // the destination of `format`, evaluated first (left to right)
    Val dest = v_void();
    int dk = 0; // 1 buffer, 2 StrBuf, 3 FmtOut
    if (kind == FMT_FORMAT) {
        dest = gen_expr(e->args[0], NULL);
        Type *t = dest.ty;
        if (t->kind == TY_SLICE && is_byte(t->elem)) dk = 1;
        else if (t->kind == TY_PTR && t->elem->kind == TY_ARRAY && is_byte(t->elem->elem)) {
            dest = coerce(dest, slice_of(t->elem->elem), e->args[0]->loc, "format destination");
            dk = 1;
        } else if (t->kind == TY_PTR && t->elem->kind == TY_STRUCT && strcmp(t->elem->name, "StrBuf") == 0) dk = 2;
        else if (t->kind == TY_PTR && t->elem->kind == TY_STRUCT && strcmp(t->elem->name, "FmtOut") == 0) dk = 3;
        else
            error_at(e->args[0]->loc,
                     "`format` writes into a `[]u8`, a `*[N]u8`, a `*StrBuf` or a `*FmtOut`, not into a `%s`", type_str(t));
        if (dk != 1) dest = v_reg(dest.ty, val_reg(stable(dest)));
    }
    Expr *fs = format_string(e->args[first], name);
    FmtPiece *ps;
    int np = parse_format(fs, &ps), nph = 0;
    for (int i = 0; i < np; i++) nph += ps[i].ph;
    int nargs = e->nargs - first - 1;
    if (nargs != nph) {
        if (has_c_conversion(fs))
            error_help("Magnesium's format strings use `{}` placeholders, not C's `%%d`: write `{}`, `{:x}`, `{:.2}`, ...");
        const char *counts = sfmt("the format string has %d placeholder%s for %d argument%s", nph, nph == 1 ? "" : "s",
                                  nargs, nargs == 1 ? "" : "s");
        if (nargs < nph) {
            int k = 0;
            for (int i = 0; i < np; i++)
                if (ps[i].ph && k++ == nargs) error_at(str_loc(fs, ps[i].off), "this placeholder has no argument: %s", counts);
        }
        error_at(e->args[first + 1 + nph]->loc, "this argument has no placeholder: %s", counts);
    }
    // the destination: a FmtOut, or none for printf's plain pieces
    bool std_out = kind == FMT_PRINTF || kind == FMT_PRINTFLN;
    bool any_spec = false;
    for (int i = 0; i < np; i++) any_spec |= ps[i].ph && ps[i].has_spec;
    int out = -1;
    Mem om = NOMEM;
    Type *ft = NULL;
    Val before = v_void();
    if (!std_out || any_spec) ft = fmtout_type(e->loc);
    if (std_out) {
        if (any_spec) out = new_fmtout("rt_fmt_to_stdout", e->loc, &om);
    } else if (kind == FMT_EPRINTF || kind == FMT_EPRINTFLN) {
        call_rt("flush", e->loc, false, 0);
        out = new_fmtout("rt_fmt_to_stderr", e->loc, &om);
        Mem bm = NOMEM;
        bm.slot = new_slot(256, 8);
        INS(.op = OP_STORE, .m = fmtout_field(ft, om, "buf", e->loc), .a = mem_addr(bm), .size = 8);
        INS(.op = OP_STORE, .m = fmtout_field(ft, om, "cap", e->loc), .b_imm = true, .imm = 256, .size = 8);
    } else if (dk == 1) {
        out = new_fmtout("rt_fmt_to_buf", e->loc, &om);
        Mem lm = dest.m;
        lm.disp += 8;
        int pr = new_vreg(CLS_GP), lr = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = pr, .m = dest.m, .size = 8);
        INS(.op = OP_LOAD, .dst = lr, .m = lm, .size = 8);
        INS(.op = OP_STORE, .m = fmtout_field(ft, om, "buf", e->loc), .a = pr, .size = 8);
        INS(.op = OP_STORE, .m = fmtout_field(ft, om, "cap", e->loc), .a = lr, .size = 8);
    } else if (dk == 2) {
        Fn *sink = map_get(&fns, "str_fmt_to_strbuf");
        if (!sink) error_at(e->args[0]->loc, "`format` into a `StrBuf` needs `import \"std/str\";`");
        out = new_fmtout("str_fmt_to_strbuf", e->loc, &om);
        INS(.op = OP_STORE, .m = fmtout_field(ft, om, "ctx", e->loc), .a = dest.reg, .size = 8);
    } else { // a FmtOut of the program's own
        out = dest.reg;
        om = NOMEM;
        om.base = out;
        int r = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = r, .m = fmtout_field(ft, om, "len", e->loc), .size = 8);
        before = v_reg(ty_i64, r);
    }
    // the pieces, in order; each argument is evaluated when its turn comes
    int ai = first + 1;
    for (int i = 0; i < np; i++) {
        FmtPiece *p = &ps[i];
        if (!p->ph) {
            Mem sm = NOMEM;
            sm.sym = str_sym(p->text, p->len);
            int sp = mem_addr(sm), ln = val_reg(v_imm(ty_i64, p->len));
            if (out < 0) call_rt("print_bytes", e->loc, false, 2, sp, ln);
            else call_rt("rt_fmt_bytes", e->loc, false, 3, out, sp, ln);
            continue;
        }
        Expr *ax = e->args[ai++];
        Val a = gen_expr(ax, NULL);
        check_spec(p, a.ty, fs, ax->loc);
        if (std_out && !p->has_spec) print_val(a, ax->loc);
        else fmt_value(out, a, p, ax->loc);
    }
    if (kind == FMT_PRINTFLN) call_void1("print_char", val_reg(v_imm(ty_u8, '\n')), e->loc);
    if (kind == FMT_EPRINTFLN) {
        Mem sm = NOMEM;
        sm.sym = str_sym("\n", 1);
        call_rt("rt_fmt_bytes", e->loc, false, 3, out, mem_addr(sm), val_reg(v_imm(ty_i64, 1)));
    }
    if (kind == FMT_EPRINTF || kind == FMT_EPRINTFLN) call_rt("rt_fmt_end_stderr", e->loc, false, 1, out);
    if (kind != FMT_FORMAT) return v_void();
    if (dk == 1) return v_reg(ty_i64, call_rt("rt_fmt_end_buf", e->loc, true, 1, out));
    int r = new_vreg(CLS_GP);
    INS(.op = OP_LOAD, .dst = r, .m = fmtout_field(ft, om, "len", e->loc), .size = 8);
    if (dk == 2) return v_reg(ty_i64, r);
    return int3(OP_SUB, ty_i64, r, val_reg(before));
}


// The value of constant `c` where a `hint` is expected (an untyped number adapts to it).
static Val const_value(Decl *c, Type *hint) {
    if (c->evaluating) error_at(c->loc, "constant `%s` is defined in terms of itself", c->name);
    c->evaluating++;
    Scope *saved = scope; // constants only see global names
    scope = NULL;
    TEnv *saved_env = tenv;
    tenv = NULL;
    Val cv;
    if (c->tex) {
        Type *ct = resolve(c->tex);
        cv = coerce(gen_expr(c->init, ct), ct, c->init->loc, "constant");
    } else {
        cv = gen_expr(c->init, hint);
    }
    scope = saved;
    tenv = saved_env;
    c->evaluating--;
    cv.lvalue = false;
    return cv;
}

// `mod.name` naming a global variable of another file, or NULL.
static Var *qual_var(Expr *e) {
    if (e->kind != E_FIELD || !alias_unit(e->a)) return NULL;
    Decl *d = qual_decl(e->a->str, e->str, false, e->loc);
    if (map_get(&poisoned, d->key)) error_silent();
    return d->kind == D_VAR ? map_get(&globals, d->key) : NULL;
}

// The struct type of the literal `e`: `Name { }`, `mod.Name { }`, `Name[A] { }`, or a generic
// `Name { }` whose type arguments come from the expected type `hint`.
static Type *struct_lit_type(Expr *e, Type *hint) {
    Type *st = NULL;
    Decl *g = NULL;
    if (e->tex && (e->tex->ntargs || !e->tex->mod)) {
        st = resolve(e->tex);
    } else if (e->tex) { // mod.Name
        Unit *u = alias_named(e->tex->mod, e->tex->loc);
        g = u && !map_get(&u->exports, e->tex->name) ? map_get(&u->exports, sfmt("%s[]", e->tex->name)) : NULL;
        if (!g) st = resolve(e->tex);
    } else {
        if (tenv)
            for (int i = 0; i < tenv->n; i++)
                if (strcmp(tenv->names[i], e->str) == 0) st = tenv->types[i];
        if (!st) st = lookup(&types, e->str, e->loc);
        if (!st) {
            g = lookup(&generics, sfmt("%s[]", e->str), e->loc);
            if (!g) unknown_name(e->loc, e->str, SUG_TYPE, sfmt("unknown type `%s`", e->str));
        }
    }
    if (g) {
        if (map_get(&poisoned, g->key)) error_silent();
        if (!(hint && hint->kind == TY_STRUCT && hint->env && hint->decl == g))
            error_at(e->loc, "generic struct `%s` needs type arguments: `%s[...] { ... }`", e->str, e->str);
        st = hint;
    }
    if (st->kind != TY_STRUCT || st->dyn || st->param) error_at(e->loc, "`%s` is not a struct type", e->str); // trait
    if (st->sum)
        error_at(e->loc, "`%s` is an enum with payloads, not a struct: construct a variant, `%s.Variant(...)` or `%s.Variant { ... }`",
                 type_str(st), e->str, e->str);
    return st;
}

static Val gen_expr(Expr *e, Type *hint) {
    switch (e->kind) {
    case E_INT: return int_literal(e->loc, hint, e->ival, false, e->is_char);
    case E_FLOAT: return v_fimm(hint && hint->kind == TY_FLOAT ? hint : ty_f64, e->fval);
    case E_BOOL: return v_imm(ty_bool, (int64_t)e->ival);
    case E_NULL: return v_imm(hint && is_ptrlike(hint) ? hint : ptr_to(ty_void), 0);
    case E_STR: {
        Mem m = NOMEM;
        m.sym = str_sym(e->str, e->slen);
        Val p = v_reg(ptr_to(ty_u8), mem_addr(m));
        // where a []u8 is wanted, the literal is one (without its terminating NUL)
        if (hint && hint->kind == TY_SLICE && type_eq(hint->elem, ty_u8)) return make_slice(hint, p, v_imm(ty_i64, e->slen));
        return p;
    }
    case E_UNDEF: error_at(e->loc, "`undefined` is only allowed as a variable initializer");
    case E_SIZEOF: {
        Type *ty = resolve(e->tex);
        if (ty->kind == TY_VOID) error_at(e->loc, "`void` has no size");
        return int_literal(e->loc, hint, (uint64_t)type_size(ty), false, false);
    }
    case E_IDENT: {
        if (clos_cur) clos_check_self_value(e);
        Var *v = find_var(e->str, e->loc);
        if (v) {
            Val r = place_val((Place){.ty = v->ty, .is_reg = v->in_reg, .reg = v->reg, .m = v->m, .mut = v->mut}, e->loc);
            if (v->sl_cached) r.parts = true, r.part_ptr = v->sl_ptr, r.part_len = v->sl_len;
            return r;
        }
        Decl *c = lookup(&consts, e->str, e->loc);
        if (c) return const_value(c, hint);
        Fn *f = lookup(&fns, e->str, e->loc);
        if (f) return fn_value(f);
        bool bc;
        if (builtin_const(e->str, &bc)) return v_imm(ty_bool, bc);
        if (lookup(&types, e->str, e->loc) || (tenv && type_named_by(e))) error_at(e->loc, "`%s` is a type, not a value", e->str);
        if (lookup(&gfns, e->str, e->loc))
            error_at(e->loc, "generic function `%s` needs type arguments here: `%s[...]`", e->str, e->str);
        if (alias_unit(e)) error_at(e->loc, "`%s` is a module, not a value", e->str);
        unknown_name(e->loc, e->str, SUG_VALUE, sfmt("undefined name `%s`", e->str));
    }
    case E_UNARY:
        switch (e->op) {
        case T_MINUS: {
            if (e->a->kind == E_INT) return int_literal(e->loc, hint, e->a->ival, true, false);
            Val v = gen_expr(e->a, hint);
            if (op_overloaded(v.ty)) return gen_neg_trait(v, e->loc); // trait: Neg
            if (v.ty->kind == TY_INT) {
                if (v.k == VK_IMM) return v_imm(v.ty, (int64_t)(0 - (uint64_t)v.imm));
                int d = new_vreg(CLS_GP);
                INS(.op = OP_NEG, .dst = d, .a = v.reg);
                return normalize(v_reg(v.ty, d));
            }
            if (v.ty->kind == TY_FLOAT) {
                if (v.k == VK_FIMM) return v_fimm(v.ty, -v.fimm);
                int d = new_vreg(CLS_XMM);
                INS(.op = OP_FNEG, .dst = d, .a = v.reg, .size = (uint8_t)(v.ty->bits / 8));
                return v_reg(v.ty, d);
            }
            error_at(e->loc, "cannot negate a value of type `%s`", type_str(v.ty));
        }
        case T_BANG: {
            Val v = gen_expr(e->a, ty_bool);
            if (v.ty->kind != TY_BOOL)
                error_at(e->loc, "`!` requires `bool`, found `%s` (use `~` for bitwise not)", type_str(v.ty));
            if (v.k == VK_IMM) return v_imm(ty_bool, !v.imm);
            return int3i(OP_XOR, ty_bool, v.reg, 1);
        }
        case T_TILDE: {
            Val v = gen_expr(e->a, hint);
            if (v.ty->kind != TY_INT) error_at(e->loc, "`~` requires an integer, found `%s`", type_str(v.ty));
            if (v.k == VK_IMM) return v_imm(v.ty, ~v.imm);
            int d = new_vreg(CLS_GP);
            INS(.op = OP_NOT, .dst = d, .a = v.reg);
            return v.ty->sign ? v_reg(v.ty, d) : normalize(v_reg(v.ty, d));
        }
        case T_AMP: {
            if (e->a->kind == E_IDENT && !find_var(e->a->str, e->a->loc)) {
                Fn *f = lookup(&fns, e->a->str, e->a->loc);
                if (f) return fn_value(f);
            }
            if ((e->a->kind == E_FIELD && alias_unit(e->a->a)) || (e->a->kind == E_INDEX && generic_fn_named(e->a->a))) {
                Val fv = gen_expr(e->a, NULL); // &mod.f, &f[T]: a function's address
                if (fv.ty->kind == TY_FN && (e->a->kind == E_INDEX || !qual_var(e->a))) return fv;
            }
            if (clos_cur) clos_check_addr(e->a); // not the address of a closure's copy
            if (e->a->kind == E_INDEX) addr_of_index = e->a; // `&a[i]` may point one past the end
            Place p = gen_place(e->a);
            if (p.is_reg) fatal("internal error: address of a register variable");
            return v_reg(ptr_to(p.ty), mem_addr(p.m));
        }
        default: return place_val(gen_place(e), e->loc); // T_STAR
        }
    case E_BINARY: return gen_binary(e, hint);
    case E_TRY: return gen_try(e, hint);
    case E_CALL: {
        Val vv;
        if (e->a->kind == E_FIELD && gen_variant(e, hint, &vv)) return vv; // E.V(...)
        return gen_call(e);
    }
    case E_IS: { // a plain bool (it binds no names here)
        int t = new_vreg(CLS_GP), bt = new_block(), bf = new_block(), bend = new_block();
        bool saved = is_bind_ok;
        is_bind_ok = false;
        gen_is_branch(e, bt, bf);
        is_bind_ok = saved;
        start_block(bt);
        INS(.op = OP_IMM, .dst = t, .imm = 1);
        jump(bend);
        start_block(bf);
        INS(.op = OP_IMM, .dst = t, .imm = 0);
        start_block(bend);
        Val v = v_reg(ty_bool, t);
        v.is_var = true;
        return v;
    }
    case E_PATFIELDS: error_at(e->loc, "a field pattern `V { ... }` can only match a value of an enum with payloads");
    case E_FIELD: {
        if (alias_unit(e->a)) { // mod.name
            Decl *d = qual_decl(e->a->str, e->str, false, e->loc);
            if (map_get(&poisoned, d->key)) error_silent();
            switch (d->kind) {
            case D_CONST: return const_value(map_get(&consts, d->key), hint);
            case D_VAR: return place_val(gen_place(e), e->loc);
            case D_FN:
                if (d->ntparams)
                    error_at(e->loc, "generic function `%s.%s` needs type arguments here: `%s.%s[...]`", e->a->str, e->str,
                             e->a->str, e->str);
                return fn_value(map_get(&fns, d->key));
            default: error_at(e->loc, "`%s.%s` is a type, not a value", e->a->str, e->str);
            }
        }
        Type *nt = NULL;
        if ((e->a->kind == E_IDENT && !find_var(e->a->str, e->a->loc)) || e->a->kind == E_INDEX ||
            (e->a->kind == E_FIELD && alias_unit(e->a->a))) {
            int64_t *ev = enum_member(e);
            if (ev) return v_imm(ty_i32, *ev);
            Val vv;
            if (gen_variant(e, hint, &vv)) return vv; // E.V
            nt = type_named_by(e->a);
        }
        if (nt) {
            Decl *tmpl;
            Fn *f = nt->kind == TY_STRUCT ? find_method(nt, e->str, e->loc, &tmpl)
                                          : trait_static_fn(nt, e->str, e->loc); // Type.function as a value (trait: `i64.less`)
            if (f) return fn_value(f);
            if (nt->kind == TY_STRUCT && tmpl)
                error_at(e->loc, "generic method `%s.%s` cannot be used as a value", nt->name, e->str);
            const char *written = e->a->kind == E_IDENT ? e->a->str : type_str(nt);
            unknown_member(e->loc, nt, type_key_of(nt, e->a), e->str, sfmt("`%s` has no member `%s`", written, e->str));
        }
        {
            Place fp;
            Val fv;
            return gen_field(e, &fp, &fv) ? place_val(fp, e->loc) : fv;
        }
    }
    case E_INDEX: {
        Decl *g = generic_fn_named(e->a);
        if (g) return fn_value(explicit_instance(e, g)); // f[A]: a function value
        if (names_generic_type(e->a)) error_at(e->loc, "`%s` is a type, not a value", type_str(type_named_by(e)));
        return place_val(gen_place(e), e->loc);
    }
    case E_TYPE: error_at(e->loc, "a type is not a value");
    case E_SLICE: return gen_slice(e);
    case E_CAST: {
        Type *to = resolve(e->tex);
        if (e->a->kind == E_INT && to->kind == TY_INT) return v_imm(to, (int64_t)e->a->ival); // literal: just wrap
        Val v = gen_expr(e->a, to->kind == TY_SLICE ? to : NULL);
        if (to->kind == TY_SLICE && v.ty->kind == TY_PTR && v.ty->elem->kind == TY_ARRAY)
            return coerce(v, to, e->loc, "cast"); // *[N]T as []T
        if (is_agg(v.ty) || is_agg(to) || to->kind == TY_VOID || v.ty->kind == TY_VOID) {
            if (type_eq(v.ty, to)) return v;
            error_at(e->loc, "cannot cast `%s` to `%s`", type_str(v.ty), type_str(to));
        }
        return gen_cast(v, to, e->loc);
    }
    case E_STRUCT_LIT: {
        Val vv;
        if (gen_variant(e, hint, &vv)) return vv; // E.V { ... }
        if (e->a || (e->tex && e->tex->mod && !alias_named(e->tex->mod, e->tex->loc))) {
            Type *pt = NULL;
            Decl *pg = NULL;
            Expr *p = e->a;
            if (!p) {
                p = xalloc(sizeof *p);
                p->kind = E_IDENT, p->loc = e->tex->loc, p->str = e->tex->mod;
            }
            if (sum_prefix(p, &pt, &pg)) {
                if (pt) no_variant(pt, e->a ? e->str : e->tex->name, e->loc);
                error_at(e->loc, "enum `%s` has no variant `%s`", pg->name, e->a ? e->str : e->tex->name);
            }
            if (e->a) error_at(e->loc, "expected a struct type or an enum variant before `{`");
        }
        Type *st = struct_lit_type(e, hint);
        Mem tmp = NOMEM;
        tmp.slot = new_slot(type_size(st), type_align(st));
        bool uni = st->decl && st->decl->is_union;
        if (uni && e->nargs > 1) error_at(e->args[1]->loc, "a union literal sets at most one field");
        if (e->nargs < st->nfields || uni) emit_memzero(tmp, st); // (a union: the bytes its field leaves are zero)
        for (int i = 0; i < e->nargs; i++) {
            int fi = find_field(st, e->names[i]);
            if (fi < 0)
                unknown_member(e->args[i]->loc, st, NULL, e->names[i],
                               sfmt("%s `%s` has no field `%s`", uni ? "union" : "struct", st->name, e->names[i]));
            for (int j = 0; j < i; j++)
                if (strcmp(e->names[j], e->names[i]) == 0)
                    error_at(e->args[i]->loc, "field `%s` initialized twice", e->names[i]);
            Type *ft = st->fields[fi].ty;
            Val v = coerce(gen_expr(e->args[i], ft), ft, e->args[i]->loc, "field initializer");
            Mem fm = tmp;
            fm.disp += (int32_t)st->fields[fi].offset;
            store((Place){.ty = ft, .m = fm, .mut = true}, v);
        }
        return v_mem(st, tmp, false, false);
    }
    case E_ARRAY_LIT: {
        if (e->nargs == 0) error_at(e->loc, "empty array literal");
        Type *el = hint && hint->kind == TY_ARRAY ? hint->elem : NULL;
        Val first = gen_expr(e->args[0], el);
        if (!el) el = first.ty;
        if (el->kind == TY_VOID) error_at(e->loc, "array elements cannot be `void`");
        Type *at = array_of(el, e->nargs);
        Mem tmp = NOMEM;
        tmp.slot = new_slot(type_size(at), type_align(at));
        for (int i = 0; i < e->nargs; i++) {
            Val v = coerce(i ? gen_expr(e->args[i], el) : first, el, e->args[i]->loc, "array element");
            Mem em = tmp;
            em.disp += (int32_t)(i * type_size(el));
            store((Place){.ty = el, .m = em, .mut = true}, v);
        }
        return v_mem(at, tmp, false, false);
    }
    case E_TUPLE: return gen_tuple(e, hint);
    case E_CLOSURE: return gen_closure(e, hint);
    }
    error_at(e->loc, "internal error: unhandled expression");
}

// m = address of element `idx` (each `esz` bytes) of the object at m
static void mem_index(Mem *m, Val idx, int64_t esz) {
    if (idx.k == VK_IMM && fits32(idx.imm * esz + m->disp)) {
        m->disp += (int32_t)(idx.imm * esz);
        return;
    }
    int ir = val_reg(idx);
    if (m->sym >= 0 || m->index >= 0) { // no room for an index register: compute the base first
        int b = mem_addr(*m);
        *m = NOMEM;
        m->base = b;
    }
    if (esz == 1 || esz == 2 || esz == 4 || esz == 8) {
        m->index = ir;
        m->scale = (int)esz;
    } else {
        m->index = int3i(OP_MUL, ty_i64, ir, esz).reg;
        m->scale = 1;
    }
}

// `base.name`. Most fields are places (returns true, *p); the length of a
// fixed array and the words of a slice held in vregs are plain values (*v).
static bool gen_field(Expr *e, Place *p, Val *v) {
    Var *sv = slice_var(e->a);
    bool is_len = strcmp(e->str, "len") == 0;
    if (sv && (is_len || strcmp(e->str, "ptr") == 0)) {
        *v = is_len ? v_reg(ty_i64, sv->sl_len) : v_reg(ptr_to(sv->ty->elem), sv->sl_ptr);
        v->is_var = true;
        return false;
    }
    Val b = gen_expr(e->a, NULL);
    Type *st = b.ty->kind == TY_PTR ? b.ty->elem : b.ty;
    Mem m = NOMEM;
    bool mut = true;
    if (b.ty->kind == TY_PTR) m.base = val_reg(b);
    else if (is_agg(b.ty)) m = b.m, mut = b.lvalue && b.mut;
    if (st->kind == TY_ARRAY && is_len) {
        *v = v_imm(ty_i64, st->len);
        return false;
    }
    if (st->kind == TY_SLICE) { // read-only: a slice changes only as a whole
        if (is_len) m.disp += 8;
        else if (strcmp(e->str, "ptr") != 0)
            error_at(e->loc, "a slice has no field `%s` (only `len` and `ptr`)", e->str);
        *p = (Place){.ty = is_len ? ty_i64 : ptr_to(st->elem), .m = m, .mut = false, .slice_part = true};
        return true;
    }
    if (st->kind == TY_TUPLE || is_digits(e->str)) { // t.0
        *p = tuple_elem_place(e, st, m, mut);
        return true;
    }
    if (st->kind != TY_STRUCT) error_at(e->loc, "type `%s` has no field `%s`", type_str(b.ty), e->str);
    if (st->param || st->dyn) trait_no_field(st, e->str, e->loc); // trait
    if (st->sum)
        error_at(e->loc, "`%s` is an enum with payloads: it has no field `%s` (reach its payload with `match` or `is`)",
                 type_str(st), e->str);
    int fi = find_field(st, e->str);
    if (fi < 0)
        unknown_member(e->loc, st, NULL, e->str,
                       sfmt("%s `%s` has no field `%s`", st->decl && st->decl->is_union ? "union" : "struct", st->name, e->str));
    m.disp += (int32_t)st->fields[fi].offset;
    *p = (Place){.ty = st->fields[fi].ty, .m = m, .mut = mut};
    return true;
}

static int64_t slice_const(Val v, const char *what, Loc loc) { // a constant bound, checked to be sane
    if (v.imm < 0) error_at(loc, "slice %s %lld is negative", what, (long long)v.imm);
    return v.imm;
}

// base[lo..hi]: a slice of an array, of another slice, or of the memory behind a pointer.
static Val gen_slice(Expr *e) {
    Type *elem;
    Mem bm = NOMEM, slice_m = NOMEM;
    bool from_mem = false, raw = false;
    Val len = {0};
    Var *sv = slice_var(e->a);
    if (sv) {
        elem = sv->ty->elem;
        bm.base = sv->sl_ptr;
        len = v_reg(ty_i64, sv->sl_len);
        len.is_var = true;
    } else {
        Val b = gen_expr(e->a, NULL);
        Type *bt = b.ty;
        if (bt->kind == TY_ARRAY) {
            elem = bt->elem;
            bm = b.m;
            len = v_imm(ty_i64, bt->len);
        } else if (bt->kind == TY_SLICE) {
            elem = bt->elem;
            slice_m = b.m;
            from_mem = true;
        } else if (bt->kind == TY_PTR && bt->elem->kind == TY_ARRAY) {
            elem = bt->elem->elem;
            bm.base = val_reg(b);
            len = v_imm(ty_i64, bt->elem->len);
        } else if (bt->kind == TY_PTR) {
            if (bt->elem->kind == TY_VOID) error_at(e->loc, "cannot slice `*void`; cast it first");
            if (!e->c) error_at(e->loc, "a pointer has no length: give the slice an end, `p[lo..hi]`");
            elem = bt->elem;
            bm.base = val_reg(b);
            raw = true;
        } else {
            error_at(e->loc, "cannot slice a value of type `%s`", type_str(bt));
        }
    }
    Val lo = e->b ? gen_expr(e->b, ty_i64) : v_imm(ty_i64, 0);
    if (lo.ty->kind != TY_INT) error_at(e->b->loc, "slice bounds must be integers, found `%s`", type_str(lo.ty));
    Val hi = {0};
    if (e->c) {
        hi = gen_expr(e->c, ty_i64);
        if (hi.ty->kind != TY_INT) error_at(e->c->loc, "slice bounds must be integers, found `%s`", type_str(hi.ty));
    }
    if (from_mem) {
        Mem lm = slice_m;
        lm.disp += 8;
        bm.base = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = bm.base, .m = slice_m, .size = 8);
        int lr = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = lr, .m = lm, .size = 8);
        len = v_reg(ty_i64, lr);
    }
    if (!e->c) hi = len;
    if (lo.k == VK_IMM && !raw) slice_const(lo, "start", e->b ? e->b->loc : e->loc);
    if (hi.k == VK_IMM && e->c && !raw) slice_const(hi, "end", e->c->loc);
    Val vals[3] = {lo, hi, raw ? v_imm(ty_i64, -1) : len};
    // lo <= hi <= len; two unsigned comparisons also rule out negative values
    if (!raw && e->c) {
        if (hi.k == VK_IMM && len.k == VK_IMM) {
            if (hi.imm > len.imm)
                error_at(e->c->loc, "slice end %lld is out of range for an array of length %lld", (long long)hi.imm,
                         (long long)len.imm);
        } else if (!g_unchecked) {
            guard(hi, CC_BE, len, FAIL_SLICE, vals, 3, e->loc);
        }
    }
    if (lo.k == VK_IMM && hi.k == VK_IMM) {
        if (lo.imm > hi.imm)
            error_at(e->loc, "slice start %lld is past its end %lld", (long long)lo.imm, (long long)hi.imm);
    } else if (!(lo.k == VK_IMM && lo.imm == 0 && !raw) && !g_unchecked) {
        // a raw pointer may be sliced at any offsets, as long as they are in order
        guard(lo, raw ? CC_LE : CC_BE, hi, FAIL_SLICE, vals, 3, e->loc);
    }
    lo.ty = hi.ty = ty_i64;
    Val n = int_arith(T_MINUS, ty_i64, hi, lo, e->loc);
    mem_index(&bm, lo, type_size(elem));
    int pr = new_vreg(CLS_GP);
    INS(.op = OP_LEA, .dst = pr, .m = bm);
    return make_slice(slice_of(elem), v_reg(ptr_to(elem), pr), n);
}

static Place gen_place(Expr *e) {
    switch (e->kind) {
    case E_IDENT: {
        Var *v = find_var(e->str, e->loc);
        if (v) return (Place){.ty = v->ty, .is_reg = v->in_reg, .reg = v->reg, .m = v->m, .mut = v->mut};
        if (lookup(&consts, e->str, e->loc) && !is_agg(gen_expr(e, NULL).ty))
            error_at(e->loc, "constant `%s` has no address and cannot be assigned", e->str);
        break;
    }
    case E_UNARY:
        if (e->op == T_STAR) {
            Val p = gen_expr(e->a, NULL);
            if (p.ty->kind != TY_PTR) error_at(e->loc, "cannot dereference a value of type `%s`", type_str(p.ty));
            if (p.ty->elem->kind == TY_VOID) error_at(e->loc, "cannot dereference `*void`; cast it first");
            Mem m = NOMEM;
            m.base = val_reg(p);
            return (Place){.ty = p.ty->elem, .m = m, .mut = true};
        }
        break;
    case E_INDEX: {
        Type *elem;
        Mem m = NOMEM, slice_m = NOMEM;
        bool mut = true, from_mem = false, end_ok = e == addr_of_index;
        addr_of_index = NULL;
        Val len = {0}; // the length to check against; none (ty == NULL) for raw pointers
        Var *sv = slice_var(e->a);
        if (sv) {
            elem = sv->ty->elem;
            m.base = sv->sl_ptr;
            len = v_reg(ty_i64, sv->sl_len);
            len.is_var = true;
        } else {
            Val b = gen_expr(e->a, NULL);
            Type *bt = b.ty;
            if (bt->kind == TY_ARRAY) {
                m = b.m;
                elem = bt->elem;
                mut = b.lvalue && b.mut; // temporaries are not assignable
                len = v_imm(ty_i64, bt->len);
            } else if (bt->kind == TY_SLICE) {
                elem = bt->elem;
                slice_m = b.m; // its words are loaded after the index is known
                from_mem = true;
            } else if (bt->kind == TY_PTR && bt->elem->kind == TY_ARRAY) {
                m.base = val_reg(b);
                elem = bt->elem->elem;
                len = v_imm(ty_i64, bt->elem->len);
            } else if (bt->kind == TY_PTR) {
                if (bt->elem->kind == TY_VOID) error_at(e->loc, "cannot index `*void`; cast it first");
                m.base = val_reg(b);
                elem = bt->elem;
            } else {
                error_at(e->loc, "cannot index a value of type `%s`", type_str(bt));
            }
        }
        Val iv = gen_expr(e->b, ty_i64);
        if (iv.ty->kind != TY_INT) error_at(e->b->loc, "expected an integer index, found `%s`", type_str(iv.ty));
        if (from_mem) {
            Mem lm = slice_m;
            lm.disp += 8;
            len = (Val){.ty = ty_i64, .k = VK_MEM, .m = lm};
        }
        if (len.ty) index_check(iv, len, e->loc, end_ok);
        if (from_mem) {
            m.base = new_vreg(CLS_GP);
            INS(.op = OP_LOAD, .dst = m.base, .m = slice_m, .size = 8);
        }
        mem_index(&m, iv, type_size(elem));
        return (Place){.ty = elem, .m = m, .mut = mut};
    }
    case E_FIELD: {
        if (alias_unit(e->a)) { // mod.name
            Var *g = qual_var(e);
            if (g) return (Place){.ty = g->ty, .m = g->m, .mut = true};
            if (const_named(e) && !is_agg(gen_expr(e, NULL).ty))
                error_at(e->loc, "constant `%s.%s` has no address and cannot be assigned", e->a->str, e->str);
            break;
        }
        Place fp;
        Val fv;
        if (gen_field(e, &fp, &fv)) return fp;
        if (slice_var(e->a)) error_at(e->loc, "the `len` and `ptr` of a slice are read-only; assign a new slice instead");
        error_at(e->loc, "the `len` of an array is a constant: it has no address and cannot be assigned");
    }
    default: break;
    }
    Val v = gen_expr(e, NULL);
    if (is_agg(v.ty)) return (Place){.ty = v.ty, .m = v.m, .mut = v.lvalue && v.mut};
    error_at(e->loc, "expression is not addressable");
}

// ---------------------------------------------------------------- statements

// The deferred statements of the scopes from `from` out to (not including) `until`,
// innermost and latest first; errdefers only when a failing `try` leaves them.
static void run_defers_ex(Scope *from, Scope *until, bool failing) {
    for (Scope *s = from; s != until; s = s->parent) {
        for (DeferRec *d = s->defers; d; d = d->next) {
            if (d->on_error && !failing) continue;
            Scope *saved_scope = scope;
            Var *saved_vars = s->vars;
            Loop *saved_loop = loop;
            scope = s;
            s->vars = d->vars_at; // names resolve as they did at the `defer`
            loop = NULL;
            defer_depth++;
            gen_stmt(d->s);
            defer_depth--;
            s->vars = saved_vars;
            scope = saved_scope;
            loop = saved_loop;
        }
    }
}

static void run_defers(Scope *from, Scope *until) { run_defers_ex(from, until, false); }

static bool any_defers(void) {
    for (Scope *s = scope; s; s = s->parent)
        if (s->defers) return true;
    return false;
}

// Return `v` (already of the function's return type) after running the deferred
// statements; `failing`: a failing `try` returns, so errdefers run too.
static void gen_return(Val v, bool failing) {
    if (is_agg(fn_ret)) {
        Mem out = NOMEM;
        out.base = sret_reg;
        emit_memcpy(out, v.m, fn_ret);
        run_defers_ex(scope, NULL, failing);
        INS(.op = OP_RET);
    } else {
        if (any_defers()) v = stable(v); // the value is fixed before deferred code runs
        run_defers_ex(scope, NULL, failing);
        if (v.k == VK_IMM) INS(.op = OP_RET, .b_imm = true, .imm = v.imm);
        else INS(.op = OP_RET, .a = val_reg(v));
    }
    terminated = true;
}

// ---------------------------------------------------------------- sum types
//
// An enum with payloads is a TY_STRUCT with `sum` set (so it is an aggregate: it lives in
// memory, is passed as a pointer to a private copy and returned through the hidden result
// pointer, and has methods like a struct). Its value is a tag, the index of the variant, at
// offset 0 and the variant's payload after it (see sum_layout).

static bool is_sum(Type *t) { return t->kind == TY_STRUCT && t->sum; }

// Where the text of `e` starts (`Shape.Circle(r)`: at `Shape`), for messages about patterns
// and variants.
static Loc start_loc(Expr *e) {
    while ((e->kind == E_CALL || e->kind == E_FIELD || e->kind == E_INDEX || e->kind == E_PATFIELDS ||
            (e->kind == E_STRUCT_LIT && e->a)) && e->a)
        e = e->a;
    if (e->kind == E_STRUCT_LIT && e->tex) return e->tex->loc;
    return e->loc;
}

// The generic enum named by `e` without type arguments (`Option`, `m.Option`), or NULL.
static Decl *generic_enum_named(Expr *e) {
    Decl *g = NULL;
    if (e->kind == E_IDENT) {
        if (find_var(e->str, e->loc)) return NULL;
        g = lookup(&generics, sfmt("%s[]", e->str), e->loc);
    } else if (e->kind == E_FIELD && alias_unit(e->a)) {
        g = map_get(&alias_unit(e->a)->exports, sfmt("%s[]", e->str));
    }
    if (!g || g->kind != D_ENUM) return NULL;
    if (map_get(&poisoned, g->key)) error_silent();
    return g;
}

// What the expression `p` in front of `.Variant` names: a sum type (*t), or a generic enum
// written without its type arguments (*g). False if it names neither.
static bool sum_prefix(Expr *p, Type **t, Decl **g) {
    *t = NULL;
    *g = NULL;
    if (p->kind != E_IDENT && p->kind != E_INDEX && !(p->kind == E_FIELD && alias_unit(p->a))) return false;
    Type *nt = NULL;
    if (p->kind == E_FIELD) {
        Decl *d = map_get(&alias_unit(p->a)->exports, p->str);
        if (d && (d->kind == D_ENUM || d->kind == D_ALIAS)) nt = type_named_by(p);
    } else {
        nt = type_named_by(p);
    }
    if (nt) {
        if (!is_sum(nt)) return false;
        *t = nt;
        return true;
    }
    if (p->kind == E_INDEX) return false;
    *g = generic_enum_named(p);
    return *g != NULL;
}

static int decl_variant(Decl *d, const char *name) {
    for (int i = 0; i < d->nmembers; i++)
        if (strcmp(d->members[i], name) == 0) return i;
    return -1;
}

// `E.V`, `E.V(...)`, `E.V { ... }`: the sum type and the variant that `e` constructs; false if
// `e` is not that. For a generic enum written without type arguments, *t is the expected type
// `hint` when that is an instance of it, and NULL otherwise (*g is the generic enum).
static bool variant_target(Expr *e, Type *hint, Type **t, Decl **g, int *vi) {
    Expr *p;
    const char *v;
    switch (e->kind) {
    case E_FIELD: p = e->a, v = e->str; break;
    case E_CALL:
        if (e->a->kind != E_FIELD) return false;
        p = e->a->a, v = e->a->str;
        break;
    case E_STRUCT_LIT:
        if (e->a) {
            p = e->a, v = e->str;
            break;
        }
        if (!e->tex || !e->tex->mod || e->tex->ntargs || alias_named(e->tex->mod, e->tex->loc)) return false;
        p = xalloc(sizeof *p); // `Shape.Rect { ... }`, read by the parser like `mod.Name { ... }`
        p->kind = E_IDENT;
        p->loc = e->tex->loc;
        p->str = e->tex->mod;
        v = e->tex->name;
        break;
    default: return false;
    }
    if (!sum_prefix(p, t, g)) return false;
    if (*t) {
        *vi = variant_index(*t, v);
        return *vi >= 0;
    }
    *vi = decl_variant(*g, v);
    if (*vi < 0) return false;
    if (hint && hint->kind == TY_STRUCT && hint->env && hint->decl == *g) *t = hint;
    return true;
}

// The values written for variant `vd` of enum `d` in `e`, checked against its form: how
// many there are, and which payload field each one is for (*fi).
static int variant_args(Expr *e, Decl *d, VariantDecl *vd, int **fi) {
    const char *en = d->name, *vn = vd->name;
    if (e->kind == E_FIELD && vd->form != VF_UNIT)
        error_at(start_loc(e), "variant `%s.%s` needs its payload: `%s.%s%s`", en, vn, en, vn,
                 vd->form == VF_TUPLE ? "(...)" : " { ... }");
    if (e->kind == E_CALL && vd->form == VF_UNIT)
        error_at(start_loc(e), "variant `%s.%s` has no payload: write `%s.%s` without parentheses", en, vn, en, vn);
    if (e->kind == E_CALL && vd->form == VF_STRUCT)
        error_at(start_loc(e), "variant `%s.%s` has named fields: write `%s.%s { ... }`", en, vn, en, vn);
    if (e->kind == E_STRUCT_LIT && vd->form != VF_STRUCT)
        error_at(start_loc(e), vd->form == VF_UNIT ? "variant `%s.%s` has no payload: write `%s.%s`"
                                             : "variant `%s.%s` has no named fields: write `%s.%s(...)`",
                 en, vn, en, vn);
    int n = e->kind == E_FIELD ? 0 : e->nargs;
    if (e->kind == E_CALL && n != vd->nfields)
        error_at(start_loc(e), "variant `%s.%s` takes %d value%s, found %d", en, vn, vd->nfields, vd->nfields == 1 ? "" : "s", n);
    *fi = xalloc(sizeof(int) * (size_t)(n + 1));
    for (int k = 0; k < n; k++) {
        if (e->kind == E_CALL) {
            (*fi)[k] = k;
            continue;
        }
        (*fi)[k] = -1;
        for (int j = 0; j < vd->nfields; j++)
            if (strcmp(vd->fields[j].name, e->names[k]) == 0) (*fi)[k] = j;
        if ((*fi)[k] < 0) {
            Suggest sg = {e->names[k], NULL, 99};
            sg_unit = NULL;
            for (int j = 0; j < vd->nfields; j++) suggest_try(&sg, vd->fields[j].name, NULL);
            suggest_help(&sg);
            error_at(e->args[k]->loc, "variant `%s.%s` has no field `%s`", en, vn, e->names[k]);
        }
        for (int j = 0; j < k; j++)
            if ((*fi)[j] == (*fi)[k]) error_at(e->args[k]->loc, "field `%s` initialized twice", e->names[k]);
    }
    return n;
}

// Construct a variant: `E.V`, `E.V(a, b)`, `E.V { f: a }`. False if `e` is none.
static bool gen_variant(Expr *e, Type *hint, Val *out) {
    Type *t;
    Decl *g;
    int vi;
    if (!variant_target(e, hint, &t, &g, &vi)) return false;
    Decl *d = t ? t->decl : g;
    VariantDecl *vd = &d->variants[vi];
    int *fi;
    int n = variant_args(e, d, vd, &fi);
    Val *vals = xalloc(sizeof(Val) * (size_t)(n + 1));
    bool *done = xalloc((size_t)n + 1);
    if (!t) { // the type arguments come from the payload, as in a call of a generic function
        Type **ta = xalloc(sizeof(Type *) * (size_t)g->ntparams);
        TEnv env = {g->tparams, ta, g->ntparams};
        for (int pass = 0; pass < 2; pass++)
            for (int k = 0; k < n; k++) {
                if (done[k]) continue;
                Expr *ax = e->args[k];
                TypeExpr *te = vd->fields[fi[k]].tex;
                bool open = mentions_unbound(te, &env);
                if (pass == 0 && open && (ax->kind == E_NULL || is_literalish(ax, 0))) continue;
                vals[k] = gen_expr(ax, open ? NULL : resolve_in(te, &env));
                if (vals[k].k == VK_MEM && vals[k].lvalue) { // fix the value now: later arguments may change it
                    Mem tmp = NOMEM;
                    tmp.slot = new_slot(type_size(vals[k].ty), type_align(vals[k].ty));
                    emit_memcpy(tmp, vals[k].m, vals[k].ty);
                    vals[k] = v_mem(vals[k].ty, tmp, false, false);
                }
                done[k] = true;
                if (open) {
                    if (vals[k].ty->kind == TY_VOID) error_at(ax->loc, "cannot bind a `void` value");
                    unify(te, vals[k].ty, &env);
                }
            }
        for (int i = 0; i < g->ntparams; i++)
            if (!ta[i])
                error_at(start_loc(e), "cannot infer the type parameter `%s` of `%s` for `%s.%s`; write `%s[...].%s` or give the expected type (`let x: %s[...] = ...`)",
                         g->tparams[i], g->name, g->name, vd->name, g->name, vd->name, g->name);
        t = instantiate_struct(g, ta, e->loc);
    }
    type_size(t);
    Variant *var = &t->variants[vi];
    Mem tmp = NOMEM;
    tmp.slot = new_slot(type_size(t), type_align(t));
    if (vd->form == VF_STRUCT && n < var->nfields) emit_memzero(tmp, t); // fields not given are zero
    for (int k = 0; k < n; k++) {
        Field *f = &var->fields[fi[k]];
        Val v = done[k] ? vals[k] : gen_expr(e->args[k], f->ty);
        v = coerce(v, f->ty, e->args[k]->loc, "payload");
        Mem fm = tmp;
        fm.disp += (int32_t)f->offset;
        store((Place){.ty = f->ty, .m = fm, .mut = true}, v);
    }
    INS(.op = OP_STORE, .m = tmp, .b_imm = true, .imm = vi, .size = (uint8_t)t->tag_size);
    *out = v_mem(t, tmp, false, false);
    return true;
}

// A value of sum type `t`: variant `vi` with the one payload value `payload` (or none).
static Val make_variant(Type *t, int vi, Val *payload, Loc loc) {
    type_size(t);
    Mem tmp = NOMEM;
    tmp.slot = new_slot(type_size(t), type_align(t));
    if (payload) {
        Field *f = &t->variants[vi].fields[0];
        Mem fm = tmp;
        fm.disp += (int32_t)f->offset;
        store((Place){.ty = f->ty, .m = fm, .mut = true}, coerce(*payload, f->ty, loc, "payload"));
    }
    INS(.op = OP_STORE, .m = tmp, .b_imm = true, .imm = vi, .size = (uint8_t)t->tag_size);
    return v_mem(t, tmp, false, false);
}

// A variant with constant payload values in a global initializer.
static bool const_variant(Expr *e, Type *t, int sym, uint8_t *buf, int64_t off) {
    Type *vt;
    Decl *g;
    int vi;
    if (!variant_target(e, t, &vt, &g, &vi) || vt != t) return false;
    VariantDecl *vd = &t->decl->variants[vi];
    int *fi;
    int n = variant_args(e, t->decl, vd, &fi);
    type_size(t);
    put_le(buf + off, (uint64_t)vi, t->tag_size);
    for (int k = 0; k < n; k++) {
        Field *f = &t->variants[vi].fields[fi[k]];
        const_init(e->args[k], f->ty, sym, buf, off + f->offset);
    }
    return true;
}

// Option-like: two variants `Some(T)` and `None`. Result-like: `Ok(T)` and `Err(E)`. *good is
// the index of Some/Ok, *bad of None/Err.
enum { SK_NONE, SK_OPTION, SK_RESULT };
static int sum_kind(Type *t, int *good, int *bad) {
    if (!is_sum(t)) return SK_NONE;
    type_size(t);
    if (t->nvariants != 2) return SK_NONE;
    for (int i = 0; i < 2; i++) {
        Variant *x = &t->variants[i], *y = &t->variants[1 - i];
        if (x->form != VF_TUPLE || x->nfields != 1) continue;
        *good = i, *bad = 1 - i;
        if (strcmp(x->name, "Some") == 0 && strcmp(y->name, "None") == 0 && y->form == VF_UNIT) return SK_OPTION;
        if (strcmp(x->name, "Ok") == 0 && strcmp(y->name, "Err") == 0 && y->form == VF_TUPLE && y->nfields == 1)
            return SK_RESULT;
    }
    return SK_NONE;
}

// The address of an aggregate value as a memory operand that stays valid while code runs
// (its base is not a variable's vreg that could be assigned).
static Mem stable_mem(Mem m) {
    if (m.base < 0 && m.index < 0) return m;
    int r = new_vreg(CLS_GP);
    INS(.op = OP_LEA, .dst = r, .m = m);
    Mem s = NOMEM;
    s.base = r;
    return s;
}

// ---- patterns

enum { CP_WILD, CP_BIND, CP_VARIANT, CP_CONST, CP_TUPLE };
typedef struct CPat CPat;
struct CPat {
    int kind;
    Loc loc;
    const char *name; // CP_BIND
    Type *ty;         // the type of the value matched here
    int64_t vi;       // CP_VARIANT: the variant; CP_CONST: the value (an integer or bool); CP_TUPLE: 0
    CPat **subs;      // CP_VARIANT: one per payload field (CP_WILD for those not named); CP_TUPLE: one per element
    int nsubs;
};

typedef struct {
    const char *name;
    Type *ty; // its type: the field's, or a pointer to it
    Loc loc;
    Var *var;
} PatBind;

typedef struct {
    bool by_ptr; // the matched value is behind a pointer: bindings are pointers into it
    PatBind *binds;
    int nbinds;
} PatCtx;

static CPat *new_cpat(int kind, Type *t, Loc loc) {
    CPat *c = xalloc(sizeof *c);
    c->kind = kind;
    c->ty = t;
    c->loc = loc;
    return c;
}

static bool is_wild_expr(Expr *p) { return p->kind == E_IDENT && strcmp(p->str, "_") == 0; }

NORETURN static void no_variant(Type *t, const char *name, Loc loc) {
    Suggest sg = {name, NULL, 99};
    sg_unit = NULL;
    for (int i = 0; i < t->nvariants; i++) suggest_try(&sg, t->variants[i].name, NULL);
    suggest_help(&sg);
    error_at(loc, "enum `%s` has no variant `%s`", t->decl->name, name);
}

// The variant of `t` that the head of a pattern names: `V` alone or `E.V`.
static int pat_variant(Expr *h, Type *t) {
    if (h->kind == E_FIELD) {
        Type *pt;
        Decl *pg;
        if (!sum_prefix(h->a, &pt, &pg)) {
            int64_t *ev = enum_member(h);
            if (ev) error_at(start_loc(h), "`%s` is a member of a plain enum; it cannot match a value of type `%s`",
                             h->str, type_str(t));
            error_at(h->a->loc, "expected a pattern of `%s`: `%s.Variant`, `%s.Variant(...)`, `%s.Variant { ... }` or `_`",
                     type_str(t), t->decl->name, t->decl->name, t->decl->name);
        }
        if (pt ? pt != t : !(t->env && t->decl == pg))
            error_at(start_loc(h), "this pattern is of type `%s`, but the matched value has type `%s`", pt ? type_str(pt) : pg->name,
                     type_str(t));
    } else if (h->kind != E_IDENT) {
        error_at(start_loc(h), "expected a pattern of `%s`: `%s.Variant`, `%s.Variant(...)`, `%s.Variant { ... }` or `_`",
                 type_str(t), t->decl->name, t->decl->name, t->decl->name);
    }
    int vi = variant_index(t, h->str);
    if (vi < 0) no_variant(t, h->str, start_loc(h));
    return vi;
}

static void pat_bind(PatCtx *pc, const char *name, Type *t, Loc loc) {
    for (int i = 0; i < pc->nbinds; i++)
        if (strcmp(pc->binds[i].name, name) == 0) error_at(loc, "`%s` is bound twice in this pattern", name);
    PatBind b = {name, pc->by_ptr ? ptr_to(t) : t, loc, NULL};
    PUSH(pc->binds, pc->nbinds, b);
}

// Check pattern `p` against a value of type `t` (`top`: the whole value of a `match` or `is`).
static CPat *resolve_tuple_pat(Expr *p, Type *t, bool top, PatCtx *pc);

static CPat *resolve_pat(Expr *p, Type *t, bool top, PatCtx *pc) {
    if (is_wild_expr(p)) return new_cpat(CP_WILD, t, p->loc);
    if (t->kind == TY_TUPLE || p->kind == E_TUPLE) return resolve_tuple_pat(p, t, top, pc); // clos
    if (!is_sum(t)) {
        if (p->kind == E_IDENT && !top) { // a name is a new binding (also where a constant has that name)
            CPat *c = new_cpat(CP_BIND, t, p->loc);
            c->name = p->str;
            pat_bind(pc, p->str, t, p->loc);
            return c;
        }
        if (t->kind != TY_INT && t->kind != TY_BOOL)
            error_at(start_loc(p), "only a name or `_` can match a value of type `%s` here (to test its value, add a guard: `if ...`)",
                     type_str(t));
        Val cv = coerce(gen_expr(p, t), t, p->loc, "pattern"); // a constant: 'a', -1, Color.Red, true
        if (cv.k != VK_IMM)
            error_at(start_loc(p), "a pattern must be a name, `_`, a variant or a compile-time constant (to match a named constant, use a guard: `if x == NAME`)");
        CPat *c = new_cpat(CP_CONST, t, p->loc);
        c->vi = cv.imm;
        return c;
    }
    type_size(t);
    if (p->kind == E_IDENT && !top && variant_index(t, p->str) < 0) { // a name: a binding
        CPat *c = new_cpat(CP_BIND, t, p->loc);
        c->name = p->str;
        pat_bind(pc, p->str, t, p->loc);
        return c;
    }
    Expr *h = p->kind == E_CALL || p->kind == E_PATFIELDS ? p->a : p;
    if (p->kind != E_IDENT && p->kind != E_FIELD && p->kind != E_CALL && p->kind != E_PATFIELDS)
        error_at(start_loc(p), "expected a pattern of `%s`: `%s.Variant`, `%s.Variant(...)`, `%s.Variant { ... }` or `_`",
                 type_str(t), t->decl->name, t->decl->name, t->decl->name);
    int vi = pat_variant(h, t);
    Variant *v = &t->variants[vi];
    const char *en = t->decl->name;
    CPat *c = new_cpat(CP_VARIANT, t, p->loc);
    c->vi = vi;
    c->nsubs = v->nfields;
    c->subs = xalloc(sizeof(CPat *) * (size_t)(v->nfields + 1));
    for (int k = 0; k < v->nfields; k++) c->subs[k] = new_cpat(CP_WILD, v->fields[k].ty, p->loc);
    if (p->kind == E_CALL) {
        if (v->form == VF_UNIT) error_at(start_loc(p), "variant `%s.%s` has no payload: match it as `%s.%s`", en, v->name, en, v->name);
        if (v->form == VF_STRUCT)
            error_at(start_loc(p), "variant `%s.%s` has named fields: match them as `%s.%s { %s, ... }`", en, v->name, en, v->name,
                     v->fields[0].name);
        if (p->nargs != v->nfields)
            error_at(start_loc(p), "variant `%s.%s` has %d payload value%s, the pattern has %d", en, v->name, v->nfields,
                     v->nfields == 1 ? "" : "s", p->nargs);
        for (int k = 0; k < p->nargs; k++) c->subs[k] = resolve_pat(p->args[k], v->fields[k].ty, false, pc);
    } else if (p->kind == E_PATFIELDS) {
        if (v->form != VF_STRUCT)
            error_at(start_loc(p), v->form == VF_UNIT ? "variant `%s.%s` has no payload: match it as `%s.%s`"
                                                : "variant `%s.%s` has no named fields: match it as `%s.%s(...)`",
                     en, v->name, en, v->name);
        bool *seen = xalloc((size_t)v->nfields + 1);
        for (int k = 0; k < p->nargs; k++) {
            int fi = -1;
            for (int j = 0; j < v->nfields; j++)
                if (strcmp(v->fields[j].name, p->names[k]) == 0) fi = j;
            if (fi < 0) {
                Suggest sg = {p->names[k], NULL, 99};
                sg_unit = NULL;
                for (int j = 0; j < v->nfields; j++) suggest_try(&sg, v->fields[j].name, NULL);
                suggest_help(&sg);
                error_at(p->args[k]->loc, "variant `%s.%s` has no field `%s`", en, v->name, p->names[k]);
            }
            if (seen[fi]) error_at(p->args[k]->loc, "field `%s` appears twice in this pattern", p->names[k]);
            seen[fi] = true;
            c->subs[fi] = resolve_pat(p->args[k], v->fields[fi].ty, false, pc);
        }
    }
    return c;
}

// Jump to `fail` unless the value at `m` matches `c`. `tag`: a vreg holding the value's tag
// already, or -1.
static void gen_pat_test(CPat *c, Mem m, int tag, int fail) {
    if (c->kind == CP_TUPLE) { // each element in turn
        for (int k = 0; k < c->nsubs; k++) {
            Mem fm = m;
            fm.disp += (int32_t)c->ty->fields[k].offset;
            gen_pat_test(c->subs[k], fm, -1, fail);
        }
        return;
    }
    if (c->kind == CP_CONST) {
        int r = new_vreg(CLS_GP), ok = new_block();
        INS(.op = OP_LOAD, .dst = r, .m = m, .size = (uint8_t)type_size(c->ty), .sign = tsign(c->ty));
        if (fits32(c->vi)) INS(.op = OP_BR, .cc = CC_EQ, .a = r, .b_imm = true, .imm = c->vi, .t1 = ok, .t2 = fail);
        else INS(.op = OP_BR, .cc = CC_EQ, .a = r, .b = val_reg(v_imm(c->ty, c->vi)), .t1 = ok, .t2 = fail);
        terminated = true;
        start_block(ok);
        return;
    }
    if (c->kind != CP_VARIANT) return;
    Type *t = c->ty;
    if (t->nvariants > 1) {
        if (tag < 0) {
            tag = new_vreg(CLS_GP);
            INS(.op = OP_LOAD, .dst = tag, .m = m, .size = (uint8_t)t->tag_size);
        }
        int ok = new_block();
        INS(.op = OP_BR, .cc = CC_EQ, .a = tag, .b_imm = true, .imm = c->vi, .t1 = ok, .t2 = fail);
        terminated = true;
        start_block(ok);
    }
    for (int k = 0; k < c->nsubs; k++) {
        Mem fm = m;
        fm.disp += (int32_t)t->variants[c->vi].fields[k].offset;
        gen_pat_test(c->subs[k], fm, -1, fail);
    }
}

// Give the names that `c` binds their values (the value at `m` has matched `c`).
static void gen_pat_bind(CPat *c, Mem m, PatCtx *pc) {
    if (c->kind == CP_VARIANT || c->kind == CP_TUPLE) {
        for (int k = 0; k < c->nsubs; k++) {
            Mem fm = m;
            fm.disp += (int32_t)(c->kind == CP_TUPLE ? c->ty->fields[k].offset : c->ty->variants[c->vi].fields[k].offset);
            gen_pat_bind(c->subs[k], fm, pc);
        }
        return;
    }
    if (c->kind != CP_BIND) return;
    Var *v = NULL;
    for (int i = 0; i < pc->nbinds; i++)
        if (strcmp(pc->binds[i].name, c->name) == 0) v = pc->binds[i].var;
    Place p = {.ty = v->ty, .is_reg = v->in_reg, .reg = v->reg, .m = v->m, .mut = true};
    Val val;
    if (pc->by_ptr) {
        val = v_reg(v->ty, mem_addr(m));
        val.is_var = true; // may be the matched pointer itself: copy it, never retarget its definition
    } else {
        val = place_val((Place){.ty = c->ty, .m = m}, c->loc);
    }
    store(p, val);
    slice_written(v, NULL);
}

// Create the variables for the names a pattern binds (in the current scope).
static void declare_binds(PatCtx *pc) {
    for (int i = 0; i < pc->nbinds; i++) {
        PatBind *b = &pc->binds[i];
        Var *v = declare_var(b->name, b->ty, false);
        if (needs_memory(b->name, b->ty)) {
            v->m.slot = new_slot(type_size(b->ty), type_align(b->ty));
        } else {
            v->in_reg = true;
            v->reg = new_vreg(cls_of(b->ty));
        }
        b->var = v;
    }
}

// ---- exhaustiveness
//
// The usual pattern-matrix algorithm: rows of patterns, one column per value still to be
// examined. pat_missing finds a value that no row matches (a "witness"), pat_useful whether a
// new row matches a value that the others do not.

typedef struct {
    CPat ***rows;
    int n;
} PatRows;

static CPat *cpat_wild_of(Type *t) { return new_cpat(CP_WILD, t, (Loc){0}); }

// Patterns that test something (variants and constants) are "constructors": a variant of a
// sum type with its payload as sub-patterns, or a value of an integer or bool without any.
static bool is_ctor(CPat *c) { return c->kind == CP_VARIANT || c->kind == CP_CONST || c->kind == CP_TUPLE; }
static int ctor_arity(Type *t, int64_t key) { return is_sum(t) ? t->variants[key].nfields : t->kind == TY_TUPLE ? t->nfields : 0; }
// The type of field k of constructor `key` of t (a variant's payload field, a tuple's element).
static Type *ctor_field_ty(Type *t, int64_t key, int k) {
    return t->kind == TY_TUPLE ? t->fields[k].ty : t->variants[key].fields[k].ty;
}

// The rows of `in` whose first pattern can match constructor `key` of type t (a variant's
// index, or a constant's value), with that pattern replaced by its sub-patterns.
static PatRows pat_specialize(PatRows in, int ncols, Type *t, int64_t key) {
    PatRows out = {0};
    int a = ctor_arity(t, key);
    for (int r = 0; r < in.n; r++) {
        CPat *c = in.rows[r][0];
        if (is_ctor(c) && c->vi != key) continue;
        CPat **row = xalloc(sizeof(CPat *) * (size_t)(a + ncols));
        for (int k = 0; k < a; k++) row[k] = c->kind == CP_VARIANT || c->kind == CP_TUPLE ? c->subs[k] : cpat_wild_of(ctor_field_ty(t, key, k));
        for (int k = 1; k < ncols; k++) row[a + k - 1] = in.rows[r][k];
        PUSH(out.rows, out.n, row);
    }
    return out;
}

// The rows of `in` whose first pattern matches anything, without it.
static PatRows pat_default(PatRows in) {
    PatRows out = {0};
    for (int r = 0; r < in.n; r++)
        if (!is_ctor(in.rows[r][0])) {
            CPat **row = in.rows[r] + 1;
            PUSH(out.rows, out.n, row);
        }
    return out;
}

static Type **field_types(Type *t, int64_t key, Type **rest, int nrest) {
    int a = ctor_arity(t, key);
    Type **ts = xalloc(sizeof(Type *) * (size_t)(a + nrest + 1));
    for (int k = 0; k < a; k++) ts[k] = ctor_field_ty(t, key, k);
    for (int k = 0; k < nrest; k++) ts[a + k] = rest[k];
    return ts;
}

// How many constructors type t has when they can all be listed (variants; false and true),
// else 0 (integers: a match must then have a wildcard for the rest).
static int ctor_count(Type *t) { return is_sum(t) ? t->nvariants : t->kind == TY_BOOL ? 2 : t->kind == TY_TUPLE ? 1 : 0; }

static bool ctor_used(PatRows rows, int64_t key) {
    for (int r = 0; r < rows.n; r++)
        if (is_ctor(rows.rows[r][0]) && rows.rows[r][0]->vi == key) return true;
    return false;
}

// Do the constructors in the first column of `rows` cover all of t's?
static bool pat_complete(PatRows rows, Type *t) {
    int n = ctor_count(t);
    for (int k = 0; k < n; k++)
        if (!ctor_used(rows, k)) return false;
    return n > 0;
}

static CPat *ctor_pat(Type *t, int64_t key, CPat **subs) {
    CPat *c = new_cpat(is_sum(t) ? CP_VARIANT : t->kind == TY_TUPLE ? CP_TUPLE : CP_CONST, t, (Loc){0});
    c->vi = key;
    c->nsubs = ctor_arity(t, key);
    c->subs = subs;
    if (!subs) {
        c->subs = xalloc(sizeof(CPat *) * (size_t)(c->nsubs + 1));
        for (int k = 0; k < c->nsubs; k++) c->subs[k] = cpat_wild_of(ctor_field_ty(t, key, k));
    }
    return c;
}

// Is there a value (one per column, types ts[]) that no row matches? Then wit[] gets one.
static bool pat_missing(PatRows rows, Type **ts, int n, CPat **wit) {
    if (n == 0) return rows.n == 0;
    Type *t = ts[0];
    if (pat_complete(rows, t)) {
        for (int key = 0; key < ctor_count(t); key++) {
            int a = ctor_arity(t, key);
            CPat **w = xalloc(sizeof(CPat *) * (size_t)(a + n));
            if (pat_missing(pat_specialize(rows, n, t, key), field_types(t, key, ts + 1, n - 1), a + n - 1, w)) {
                wit[0] = ctor_pat(t, key, w);
                for (int k = 1; k < n; k++) wit[k] = w[a + k - 1];
                return true;
            }
        }
        return false;
    }
    if (!pat_missing(pat_default(rows), ts + 1, n - 1, wit + 1)) return false;
    wit[0] = cpat_wild_of(t);
    bool any = false;
    for (int r = 0; r < rows.n && !any; r++) any = is_ctor(rows.rows[r][0]);
    for (int key = 0; any && key < ctor_count(t); key++) // name a constructor that no row mentions
        if (!ctor_used(rows, key)) {
            wit[0] = ctor_pat(t, key, NULL);
            break;
        }
    return true;
}

// Does row q match some value that none of `rows` matches?
static bool pat_useful(PatRows rows, CPat **q, Type **ts, int n) {
    if (n == 0) return rows.n == 0;
    Type *t = ts[0];
    if (is_ctor(q[0]) || pat_complete(rows, t)) {
        int64_t lo = is_ctor(q[0]) ? q[0]->vi : 0, hi = is_ctor(q[0]) ? q[0]->vi + 1 : ctor_count(t);
        for (int64_t key = lo; key < hi; key++) {
            PatRows one = {&q, 1};
            PatRows qs = pat_specialize(one, n, t, key);
            if (pat_useful(pat_specialize(rows, n, t, key), qs.rows[0], field_types(t, key, ts + 1, n - 1),
                           ctor_arity(t, key) + n - 1))
                return true;
        }
        return false;
    }
    return pat_useful(pat_default(rows), q + 1, ts + 1, n - 1);
}

// `Option.Some(Shape.Empty)`, `Shape.Rect { w: _ }`-style text of a witness.
static void cpat_str(StrBuf *sb, CPat *c) {
    if (c->kind == CP_TUPLE) {
        sb_puts(sb, "(");
        for (int k = 0; k < c->nsubs; k++) {
            if (k) sb_puts(sb, ", ");
            cpat_str(sb, c->subs[k]);
        }
        sb_puts(sb, ")");
        return;
    }
    if (c->kind == CP_CONST) {
        if (c->ty->kind == TY_BOOL) sb_puts(sb, c->vi ? "true" : "false");
        else sb_puts(sb, int_str(v_imm(c->ty, c->vi)));
        return;
    }
    if (c->kind != CP_VARIANT) {
        sb_puts(sb, "_");
        return;
    }
    Variant *v = &c->ty->variants[c->vi];
    sb_printf(sb, "%s.%s", c->ty->decl->name, v->name);
    bool any = false;
    for (int k = 0; k < c->nsubs; k++) any = any || is_ctor(c->subs[k]);
    if (!any) return;
    sb_puts(sb, v->form == VF_TUPLE ? "(" : " { ");
    bool first = true;
    for (int k = 0; k < c->nsubs; k++) {
        if (v->form == VF_STRUCT && !is_ctor(c->subs[k])) continue;
        if (!first) sb_puts(sb, ", ");
        first = false;
        if (v->form == VF_STRUCT) sb_printf(sb, "%s: ", v->fields[k].name);
        cpat_str(sb, c->subs[k]);
    }
    sb_puts(sb, v->form == VF_TUPLE ? ")" : " }");
}

// The variants (with an example of what is missing inside them) that the unguarded `rows`
// (one column, of sum type t) do not cover: "`A`", "`A` and `B`", "`A`, `B` and `C`"; NULL if none.
static const char *tuple_missing_text(PatRows rows, Type *t);

static const char *pat_missing_text(PatRows rows, Type *t) {
    if (t->kind == TY_TUPLE) return tuple_missing_text(rows, t); // clos
    const char **parts = NULL;
    int np = 0;
    for (int vi = 0; vi < t->nvariants; vi++) {
        int a = t->variants[vi].nfields;
        CPat **w = xalloc(sizeof(CPat *) * (size_t)(a + 1));
        if (!pat_missing(pat_specialize(rows, 1, t, vi), field_types(t, vi, NULL, 0), a, w)) continue;
        CPat c = {CP_VARIANT, {0}, NULL, t, vi, w, a};
        StrBuf sb = {0};
        sb_puts(&sb, "`");
        cpat_str(&sb, &c);
        sb_puts(&sb, "`");
        PUSH(parts, np, sb.s);
    }
    if (!np) return NULL;
    StrBuf sb = {0};
    for (int i = 0; i < np; i++) {
        if (i) sb_puts(&sb, i == np - 1 ? " and " : ", ");
        sb_puts(&sb, parts[i]);
    }
    return sb.s;
}

// ---- match, is

// The matched value: its type (the sum type itself, also when it is behind a pointer) and
// where it is.
static Type *match_subject(Val v, Mem *m, bool *by_ptr) {
    Type *t = v.ty;
    *by_ptr = t->kind == TY_PTR;
    if (*by_ptr) {
        t = t->elem;
        *m = NOMEM;
        m->base = val_reg(stable(v));
    } else {
        *m = stable_mem(v.m);
    }
    type_size(t);
    return t;
}

// Check that the alternatives of one arm bind the same names with the same types.
static void same_binds(PatCtx *first, PatCtx *other, Expr *at) {
    for (int i = 0; i < other->nbinds; i++) {
        PatBind *b = &other->binds[i];
        int j = 0;
        while (j < first->nbinds && strcmp(first->binds[j].name, b->name) != 0) j++;
        if (j == first->nbinds)
            error_at(b->loc, "`%s` is not bound by the first pattern of this arm: the patterns of an arm must bind the same names",
                     b->name);
        if (!type_eq(first->binds[j].ty, b->ty))
            error_at(b->loc, "`%s` has type `%s` here but `%s` in the first pattern of this arm", b->name, type_str(b->ty),
                     type_str(first->binds[j].ty));
    }
    if (other->nbinds < first->nbinds) {
        for (int j = 0; j < first->nbinds; j++) {
            int i = 0;
            while (i < other->nbinds && strcmp(other->binds[i].name, first->binds[j].name) != 0) i++;
            if (i == other->nbinds)
                error_at(at->loc, "this pattern does not bind `%s`: the patterns of an arm must bind the same names",
                         first->binds[j].name);
        }
    }
}

// Is this arm `else` or `_` (it matches everything)?
static bool arm_is_else(Stmt *arm) {
    if (arm->npats == 0) return true;
    return arm->npats == 1 && is_wild_expr(arm->pats[0]) && !lookup(&consts, "_", arm->pats[0]->loc);
}

static void gen_match_sum(Stmt *s, Val sv) {
    Mem m;
    bool by_ptr;
    Type *t = match_subject(sv, &m, &by_ptr);
    int narms = s->nstmts;
    CPat ***pats = xalloc(sizeof(CPat **) * (size_t)(narms + 1));
    PatCtx *ctx = xalloc(sizeof(PatCtx) * (size_t)(narms + 1));
    PatRows done = {0}; // the patterns of the unguarded arms so far
    Type *ts[1] = {t};
    for (int i = 0; i < narms; i++) {
        Stmt *arm = s->stmts[i];
        ctx[i].by_ptr = by_ptr;
        if (arm_is_else(arm)) {
            if (i != narms - 1 && !arm->e)
                error_at(arm->loc, "the `%s` arm must come last", arm->npats ? "_" : "else");
            pats[i] = xalloc(sizeof(CPat *));
            pats[i][0] = cpat_wild_of(t);
            continue;
        }
        pats[i] = xalloc(sizeof(CPat *) * (size_t)arm->npats);
        for (int j = 0; j < arm->npats; j++) {
            Expr *pe = arm->pats[j];
            if (is_wild_expr(pe)) error_at(start_loc(pe), "`_` matches everything: it must be the only pattern of the last arm");
            PatCtx pc = {by_ptr, NULL, 0};
            pats[i][j] = resolve_pat(pe, t, true, j ? &pc : &ctx[i]);
            if (j) same_binds(&ctx[i], &pc, pe);
            CPat **q = &pats[i][j];
            if (!pat_useful(done, q, ts, 1)) {
                StrBuf sb = {0};
                cpat_str(&sb, pats[i][j]);
                bool simple = true;
                for (int k = 0; k < pats[i][j]->nsubs; k++) simple = simple && !is_ctor(pats[i][j]->subs[k]);
                if (simple) error_at(start_loc(pe), "this pattern is unreachable: `%s` is already matched by an earlier arm", sb.s);
                error_at(start_loc(pe), "this pattern is unreachable: the arms before it match everything it matches");
            }
        }
        if (!arm->e)
            for (int j = 0; j < arm->npats; j++) PUSH(done.rows, done.n, &pats[i][j]);
    }
    bool has_else = narms && arm_is_else(s->stmts[narms - 1]) && !s->stmts[narms - 1]->e;
    if (!has_else) {
        const char *missing = pat_missing_text(done, t);
        if (missing) {
            error_help("add an arm for %s, or a final `_ => { ... }` arm", strstr(missing, "` and `") ? "each" : "it");
            error_at(s->loc, "`match` on `%s` does not handle every %s: missing %s", type_str(t), is_sum(t) ? "variant" : "value",
                     missing);
        }
    }
    // the code: the arms' tests in order; a guard that fails goes on with the next arm
    int tag = -1;
    if (t->nvariants > 1) {
        tag = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = tag, .m = m, .size = (uint8_t)t->tag_size);
    }
    int bend = new_block();
    for (int i = 0; i < narms; i++) {
        Stmt *arm = s->stmts[i];
        int next = new_block(), body = new_block(), guard_bb = arm->e ? new_block() : body;
        push_scope();
        declare_binds(&ctx[i]);
        int np = arm->npats && !arm_is_else(arm) ? arm->npats : 1;
        // The match is complete (checked above), so a value that reaches the last unguarded
        // arm and fails its other patterns matches its last one: that one needs no test.
        bool last_free = i == narms - 1 && !arm->e;
        for (int j = 0; j < np; j++) {
            int nextpat = j + 1 < np ? new_block() : next;
            if (!(last_free && j == np - 1)) gen_pat_test(pats[i][j], m, tag, nextpat);
            gen_pat_bind(pats[i][j], m, &ctx[i]); // alternatives bind the same names: the arm's variables
            jump(guard_bb);
            if (j + 1 < np) start_block(nextpat);
        }
        if (arm->e) {
            start_block(guard_bb);
            gen_branch(arm->e, body, next);
        }
        start_block(body);
        gen_block(arm->body);
        jump(bend);
        scope = scope->parent;
        start_block(next);
    }
    jump(bend);
    start_block(bend);
}

// `x is P` as a condition: jump to bt (after binding P's names) if x matches, else to bf.
static void gen_is_branch(Expr *e, int bt, int bf) {
    bool binds_ok = is_bind_ok;
    is_bind_ok = false;
    Val v = gen_expr(e->a, NULL);
    bool tuple = v.ty->kind == TY_TUPLE || (v.ty->kind == TY_PTR && v.ty->elem->kind == TY_TUPLE);
    if (!tuple && !is_sum(v.ty) && !(v.ty->kind == TY_PTR && is_sum(v.ty->elem)))
        error_at(e->a->loc, "`is` needs a value of an enum with payloads or a tuple (or a pointer to one), found `%s`", type_str(v.ty));
    Mem m;
    bool by_ptr;
    Type *t = match_subject(v, &m, &by_ptr);
    PatCtx pc = {by_ptr, NULL, 0};
    if (is_wild_expr(e->b)) error_at(e->b->loc, "`x is _` is always true");
    CPat *c = resolve_pat(e->b, t, true, &pc);
    if (pc.nbinds && !binds_ok)
        error_at(pc.binds[0].loc,
                 "`is` can bind names only in the condition of an `if` or `while` (also joined by `&&`); write `_` here");
    declare_binds(&pc);
    gen_pat_test(c, m, -1, bf);
    gen_pat_bind(c, m, &pc);
    jump(bt);
    is_bind_ok = binds_ok;
}

// Does the condition contain an `is`?
static bool has_is(Expr *e) {
    if (!e) return false;
    if (e->kind == E_IS) return true;
    if (has_is(e->a) || has_is(e->b) || has_is(e->c)) return true;
    for (int i = 0; i < e->nargs; i++)
        if (has_is(e->args[i])) return true;
    return false;
}

// `try x` / `try x else v` where x is an Option-like or Result-like enum.
static Val gen_try_sum(Expr *e, Val v) {
    int good, bad, rgood = 0, rbad = 0;
    int k = sum_kind(v.ty, &good, &bad);
    if (!k)
        error_at(e->a->loc, "`try` works on enums shaped like `Option` (`Some(T)`, `None`) or `Result` (`Ok(T)`, `Err(E)`); `%s` is neither",
                 type_str(v.ty));
    if (fn_ret->kind == TY_VOID)
        error_at(e->loc, "`try` in a function that returns nothing would drop the failure; return a status from "
                         "the function, or handle the failure with `if`");
    int rk = sum_kind(fn_ret, &rgood, &rbad);
    Type *errt = k == SK_RESULT ? v.ty->variants[bad].fields[0].ty : NULL;
    if (!e->b) {
        const char *why = NULL;
        if (k == SK_OPTION && rk != SK_OPTION)
            why = sfmt("a `None` can only be passed on by a function that returns an Option-like enum (`Some(T)`, `None`), not `%s`",
                       type_str(fn_ret));
        else if (k == SK_RESULT && rk != SK_RESULT)
            why = sfmt("an `Err` can only be passed on by a function that returns a Result-like enum (`Ok(T)`, `Err(E)`), not `%s`",
                       type_str(fn_ret));
        else if (k == SK_RESULT && !type_eq(fn_ret->variants[rbad].fields[0].ty, errt))
            why = sfmt("the error type of `%s` is `%s`, but the function returns `%s`, whose error type is `%s`", type_str(v.ty),
                       type_str(errt), type_str(fn_ret), type_str(fn_ret->variants[rbad].fields[0].ty));
        if (why) {
            error_help("say what to return on failure: `try ... else VALUE`");
            error_at(e->loc, "%s", why);
        }
    }
    Mem m = stable_mem(v.m);
    int tag = new_vreg(CLS_GP), fail = new_block(), ok = new_block();
    INS(.op = OP_LOAD, .dst = tag, .m = m, .size = (uint8_t)v.ty->tag_size);
    INS(.op = OP_BR, .cc = CC_EQ, .a = tag, .b_imm = true, .imm = bad, .t1 = fail, .t2 = ok);
    terminated = true;
    Checked saved[8]; // the checks that passed before still hold on the way on
    int nsaved = nchecked;
    memcpy(saved, checked, sizeof saved);
    start_block(fail);
    Val rv;
    if (e->b) {
        rv = coerce(gen_expr(e->b, fn_ret), fn_ret, e->b->loc, "`try ... else` value");
    } else if (k == SK_OPTION) {
        rv = make_variant(fn_ret, rbad, NULL, e->loc);
    } else {
        Mem em = m;
        em.disp += (int32_t)v.ty->variants[bad].fields[0].offset;
        Val ev = place_val((Place){.ty = errt, .m = em}, e->loc);
        rv = make_variant(fn_ret, rbad, &ev, e->loc);
    }
    gen_return(rv, true);
    memcpy(checked, saved, sizeof saved);
    nchecked = nsaved;
    keep_checked = true;
    start_block(ok);
    keep_checked = false;
    Field *f = &v.ty->variants[good].fields[0];
    Mem pm = m;
    pm.disp += (int32_t)f->offset;
    Val r = place_val((Place){.ty = f->ty, .m = pm}, e->loc);
    return r;
}

// try e / try e else value: see "Error propagation" in docs/language.md.
static Val gen_try(Expr *e, Type *hint) {
    if (!in_body) error_at(e->loc, "`try` is only allowed inside a function");
    if (defer_depth) error_at(e->loc, "`try` is not allowed inside `defer` (it would return from there)");
    if (fn_ret == ty_infer) clos_check_try(e);
    Val v = gen_expr(e->a, hint);
    if (v.ty->kind == TY_STRUCT && v.ty->sum) return gen_try_sum(e, v);
    Type *t = v.ty;
    bool is_int = t->kind == TY_INT && t->sign;
    if (!is_int && t->kind != TY_BOOL && !is_ptrlike(t))
        error_at(e->a->loc,
                 "`try` needs a value that can report a failure: a signed integer (negative), a `bool` (false) or a "
                 "pointer (null), not `%s`",
                 type_str(t));
    if (fn_ret->kind == TY_VOID)
        error_at(e->loc, "`try` in a function that returns nothing would drop the failure; return a status from "
                         "the function, or handle the failure with `if`");
    int rgood = 0, rbad = 0, rk = sum_kind(fn_ret, &rgood, &rbad); // an Option-like or Result-like result
    Type *rerr = rk == SK_RESULT ? fn_ret->variants[rbad].fields[0].ty : NULL;
    bool to_sum = !e->b && (rk == SK_OPTION || (rk == SK_RESULT && is_int && rerr->kind == TY_INT && rerr->sign &&
                                                  rerr->bits >= t->bits));
    if (!e->b && !to_sum) { // the failure itself is returned: it must fit the function's result
        const char *why = NULL;
        if (is_int && !(fn_ret->kind == TY_INT && fn_ret->sign))
            why = sfmt("an error code (a negative `%s`) cannot be returned from a function that returns `%s`", type_str(t),
                       type_str(fn_ret));
        else if (is_int && fn_ret->bits < t->bits)
            why = sfmt("an error code of type `%s` might not fit in the function's result type `%s`", type_str(t),
                       type_str(fn_ret));
        else if (t->kind == TY_BOOL && fn_ret->kind != TY_BOOL)
            why = sfmt("a failed `bool` (false) cannot be returned from a function that returns `%s`", type_str(fn_ret));
        else if (is_ptrlike(t) && !is_ptrlike(fn_ret))
            why = sfmt("a failed pointer (null) cannot be returned from a function that returns `%s`", type_str(fn_ret));
        if (why) {
            error_help("say what to return on failure: `try ... else VALUE`");
            error_at(e->loc, "%s", why);
        }
    }
    v = stable(v);
    int reg = val_reg(v), fail = new_block(), ok = new_block();
    INS(.op = OP_BR, .cc = is_int ? CC_LT : CC_EQ, .a = reg, .b_imm = true, .imm = 0, .t1 = fail, .t2 = ok);
    terminated = true;
    Checked saved[8]; // the checks that passed before still hold on the way on
    int nsaved = nchecked;
    memcpy(saved, checked, sizeof saved);
    start_block(fail);
    Val rv;
    if (e->b) rv = coerce(gen_expr(e->b, fn_ret), fn_ret, e->b->loc, "`try ... else` value");
    else if (rk == SK_OPTION) rv = make_variant(fn_ret, rbad, NULL, e->loc); // None
    else if (to_sum) {                                                    // Err(code)
        Val code = v_reg(rerr, reg);
        rv = make_variant(fn_ret, rbad, &code, e->loc);
    } else if (is_int) rv = v_reg(fn_ret, reg); // sign-extended already: it is the same number
    else rv = v_imm(fn_ret, 0);               // false, null
    gen_return(rv, true);
    memcpy(checked, saved, sizeof saved);
    nchecked = nsaved;
    keep_checked = true;
    start_block(ok);
    keep_checked = false;
    return v.k == VK_REG ? v_reg(t, reg) : v;
}

// ---------------------------------------------------------------- clos: tuples and closures
//
// A tuple `(A, B, ...)` is a TY_TUPLE: a structural type (one Type per list of element types,
// see tuple_type) laid out exactly like a C struct of its elements; an aggregate, so it lives
// in memory and is passed and returned like a struct. Its elements are `fields` "0", "1", ...
//
// A closure `|A, B| R` is a TY_CLOSURE: an aggregate of CLOSURE_BYTES, the code pointer at
// offset 0 and the values the closure captured (by value, read-only) after it. Its code is an
// ordinary function with one extra parameter, the last: the address of the closure value. A
// plain function in a closure value (`fn` converts to a closure) is called the same way and
// ignores that extra last argument: both targets assign arguments to registers and stack slots
// strictly left to right, so a trailing extra argument changes nothing for the callee. A
// closure literal that captures nothing compiles to a plain function: a `fn(...)` value.
//
// A literal is compiled where it is reached, as its own Func, nested in the compilation of the
// enclosing function (gen_closure_fn saves and restores the per-function state). A name that is
// not found in the closure's own scopes but in an enclosing function's becomes a capture
// (local_var -> clos_capture): a read-only Var at [env + offset].

static Map tuple_types, closure_types; // key of the element / parameter types -> the type

// The tuple type with elements el[0..n) (one Type per distinct list).
static Type *tuple_type(Type **el, int n, Loc loc) {
    StrBuf k = {0};
    sb_puts(&k, "(");
    for (int i = 0; i < n; i++) {
        if (i) sb_puts(&k, ",");
        type_key_sb(&k, el[i]);
    }
    sb_puts(&k, ")");
    Type *t = map_get(&tuple_types, k.s);
    if (t) return t;
    t = new_type(TY_TUPLE);
    t->key = k.s;
    t->loc = loc;
    t->nfields = n;
    t->fields = xalloc(sizeof(Field) * (size_t)(n + 1));
    for (int i = 0; i < n; i++) {
        t->fields[i].name = sfmt("%d", i);
        t->fields[i].ty = el[i];
    }
    t->fields_done = true; // (find_field works on it)
    t->name = type_str(t);
    map_put(&tuple_types, k.s, t);
    return t;
}

// Like a C struct of the elements.
static void tuple_layout(Type *t) {
    int64_t off = 0, al = 1;
    for (int i = 0; i < t->nfields; i++) {
        int64_t a = type_align(t->fields[i].ty);
        off = (off + a - 1) / a * a;
        t->fields[i].offset = off;
        off += type_size(t->fields[i].ty);
        if (a > al) al = a;
        if (off > MAX_OBJECT) error_at(t->loc, "tuple `%s` is too large: objects are limited to 2 GiB", t->name);
    }
    t->size = (off + al - 1) / al * al;
    t->align = al;
    t->laid_out = true;
}

static Type *fn_type_of(Type **params, int n, Type *ret) {
    Type *f = new_type(TY_FN);
    f->params = params;
    f->nparams = n;
    f->ret = ret;
    return f;
}

// The closure type `|params| ret` (one Type per signature); its `elem` is the fn type of the
// same signature (the type its code is called with).
static Type *closure_type(Type **params, int n, Type *ret) {
    StrBuf k = {0};
    sb_puts(&k, "|");
    for (int i = 0; i < n; i++) {
        if (i) sb_puts(&k, ",");
        type_key_sb(&k, params[i]);
    }
    sb_puts(&k, "|");
    type_key_sb(&k, ret);
    Type *t = map_get(&closure_types, k.s);
    if (t) return t;
    t = new_type(TY_CLOSURE);
    t->params = params;
    t->nparams = n;
    t->ret = ret;
    t->elem = fn_type_of(params, n, ret);
    map_put(&closure_types, k.s, t);
    return t;
}

static Type *resolve_clos_type(TypeExpr *te) {
    int n = te->nparams;
    Type **ts = xalloc(sizeof(Type *) * (size_t)(n + 1));
    for (int i = 0; i < n; i++) {
        ts[i] = resolve(te->params[i]);
        if (ts[i]->kind == TY_VOID)
            error_at(te->params[i]->loc, te->kind == TE_TUPLE ? "a tuple element cannot have type `void`"
                                                              : "parameter cannot have type `void`");
    }
    if (te->kind == TE_TUPLE) return tuple_type(ts, n, te->loc);
    return closure_type(ts, n, te->ret ? resolve(te->ret) : ty_void);
}

// ---- tuples: values

// A value that stays the same while later code runs (an element of a tuple being built).
static Val fixed(Val v) {
    if (v.k == VK_REG) return stable(v);
    if (v.k != VK_MEM || !v.lvalue) return v;
    Mem tmp = NOMEM;
    tmp.slot = new_slot(type_size(v.ty), type_align(v.ty));
    emit_memcpy(tmp, v.m, v.ty);
    return v_mem(v.ty, tmp, false, false);
}

// (a, b, ...): element types from the expected tuple type, else from the elements.
static Val gen_tuple(Expr *e, Type *hint) {
    int n = e->nargs;
    Type *ht = hint && hint->kind == TY_TUPLE && hint->nfields == n ? hint : NULL;
    Val *vals = xalloc(sizeof(Val) * (size_t)(n + 1));
    Type **ts = xalloc(sizeof(Type *) * (size_t)(n + 1));
    for (int i = 0; i < n; i++) {
        Type *h = ht ? ht->fields[i].ty : NULL;
        vals[i] = gen_expr(e->args[i], h);
        if (h) vals[i] = coerce(vals[i], h, e->args[i]->loc, "tuple element");
        if (vals[i].ty->kind == TY_VOID) error_at(e->args[i]->loc, "a tuple element cannot be `void`");
        vals[i] = fixed(vals[i]); // later elements may change what this one was read from
        ts[i] = vals[i].ty;
    }
    Type *t = ht ? ht : tuple_type(ts, n, e->loc);
    Mem tmp = NOMEM;
    tmp.slot = new_slot(type_size(t), type_align(t));
    for (int i = 0; i < n; i++) {
        Mem fm = tmp;
        fm.disp += (int32_t)t->fields[i].offset;
        store((Place){.ty = t->fields[i].ty, .m = fm, .mut = true}, vals[i]);
    }
    return v_mem(t, tmp, false, false);
}

static bool is_digits(const char *s) { return *s >= '0' && *s <= '9'; }

// `t.N` on a tuple (st) at m: element N as a place. Also the errors for `.N` on other types.
static Place tuple_elem_place(Expr *e, Type *st, Mem m, bool mut) {
    if (st->kind != TY_TUPLE)
        error_at(e->loc, "`.%s` is an element of a tuple, but this value has type `%s`", e->str, type_str(st));
    if (!is_digits(e->str))
        error_at(e->loc, "a tuple has no field `%s`: its elements are `.0` to `.%d`", e->str, st->nfields - 1);
    int64_t i = strtoll(e->str, NULL, 10);
    if (strlen(e->str) > 9 || i >= st->nfields)
        error_at(e->loc, "tuple `%s` has %d elements: `.%s` is out of range (`.0` to `.%d`)", type_str(st), st->nfields,
                 e->str, st->nfields - 1);
    type_size(st);
    m.disp += (int32_t)st->fields[i].offset;
    return (Place){.ty = st->fields[i].ty, .m = m, .mut = mut};
}

// ---- tuples: destructuring

// The names in tuple pattern `p` (for `let`, `var`, `for`): checked against type t.
static void tuple_pat_check(Expr *p, Type *t, const char ***names, int *nnames) {
    if (t->kind != TY_TUPLE)
        error_at(p->loc, "a tuple pattern cannot take apart a value of type `%s`", type_str(t));
    if (p->nargs != t->nfields)
        error_at(p->loc, "this pattern has %d elements, but the value is a tuple of %d: `%s`", p->nargs, t->nfields,
                 type_str(t));
    for (int i = 0; i < p->nargs; i++) {
        Expr *el = p->args[i];
        if (el->kind == E_TUPLE) {
            tuple_pat_check(el, t->fields[i].ty, names, nnames);
            continue;
        }
        if (strcmp(el->str, "_") == 0) continue;
        for (int j = 0; j < *nnames; j++)
            if (strcmp((*names)[j], el->str) == 0) error_at(el->loc, "`%s` is bound twice in this pattern", el->str);
        PUSH(*names, *nnames, el->str);
    }
}

// Bind the names of pattern p to the elements of the tuple at m (type t). `owned`: the value is a
// temporary nobody else uses, so aggregate elements can stay where they are.
static void tuple_pat_bind(Expr *p, Type *t, Mem m, bool owned, bool mut, Var ***out, int *nout) {
    type_size(t);
    for (int i = 0; i < p->nargs; i++) {
        Expr *el = p->args[i];
        Type *et = t->fields[i].ty;
        Mem em = m;
        em.disp += (int32_t)t->fields[i].offset;
        if (el->kind == E_TUPLE) {
            tuple_pat_bind(el, et, em, owned, mut, out, nout);
            continue;
        }
        if (strcmp(el->str, "_") == 0) continue;
        Var *var = xalloc(sizeof *var);
        var->name = el->str;
        var->ty = et;
        var->mut = mut;
        var->m = NOMEM;
        Val v = place_val((Place){.ty = et, .m = em}, el->loc);
        if (!needs_memory(el->str, et)) {
            var->in_reg = true;
            var->reg = new_vreg(cls_of(et));
            assign_reg(var->reg, v);
        } else if (owned && is_agg(et)) {
            var->m = em; // the element of the temporary becomes the variable
        } else {
            var->m.slot = new_slot(type_size(et), type_align(et));
            store((Place){.ty = et, .m = var->m, .mut = true}, v);
        }
        PUSH(*out, *nout, var);
    }
}

// The variables bound by the pattern become visible (after the value is complete).
static void declare_bound(Var **vars, int n) {
    for (int i = 0; i < n; i++) {
        vars[i]->next = scope->vars;
        scope->vars = vars[i];
        slice_written(vars[i], NULL);
    }
}

// `let (a, b) = e;` / `var (...) = e;`
static void gen_let_tuple(Stmt *s) {
    Expr *p = s->pats[0];
    if (s->align_e) error_at(s->align_e->loc, "`align(N)` applies to one variable, not to the names of a tuple pattern");
    Type *ty = s->tex ? resolve(s->tex) : NULL;
    Val v = gen_expr(s->e, ty);
    if (ty) v = coerce(v, ty, s->e->loc, "initializer");
    const char **names = NULL;
    int nnames = 0;
    tuple_pat_check(p, v.ty, &names, &nnames);
    Var **vars = NULL;
    int nvars = 0;
    tuple_pat_bind(p, v.ty, stable_mem(v.m), !v.lvalue, s->mut, &vars, &nvars);
    declare_bound(vars, nvars);
}

// After an error in `let (a, b) = ...`: its names are poisoned (uses are skipped silently).
static void poison_tuple_pat(Expr *p, bool mut) {
    for (int i = 0; i < p->nargs; i++) {
        if (p->args[i]->kind == E_TUPLE) poison_tuple_pat(p->args[i], mut);
        else if (strcmp(p->args[i]->str, "_") != 0) declare_var(p->args[i]->str, ty_i64, mut)->poisoned = true;
    }
}

// `for (a, b) in xs`: the element (a copy in variable xv) taken apart.
static void bind_for_tuple(Stmt *s, Var *xv) {
    const char **names = NULL;
    int nnames = 0;
    tuple_pat_check(s->pats[0], xv->ty, &names, &nnames);
    Var **vars = NULL;
    int nvars = 0;
    tuple_pat_bind(s->pats[0], xv->ty, xv->m, true, false, &vars, &nvars);
    declare_bound(vars, nvars);
}

// The type a target of `(a, b) = ...` has, when that is known without generating code (it is
// the expected type of the value assigned to it): `x`, `x.f`, `p.f`, `a[i]`, `*p`, `t.0`, nested.
static Type *target_type(Expr *t) {
    Type *bt;
    switch (t->kind) {
    case E_IDENT: {
        if (strcmp(t->str, "_") == 0) return NULL;
        Var *v = find_var(t->str, t->loc);
        return v ? v->ty : NULL;
    }
    case E_FIELD:
        if (alias_unit(t->a) || !(bt = target_type(t->a))) return NULL;
        if (bt->kind == TY_PTR) bt = bt->elem;
        if (bt->kind == TY_TUPLE && is_digits(t->str)) {
            int64_t i = strtoll(t->str, NULL, 10);
            return strlen(t->str) <= 9 && i < bt->nfields ? bt->fields[i].ty : NULL;
        }
        if (bt->kind != TY_STRUCT || bt->sum) return NULL;
        int fi = find_field(bt, t->str);
        return fi >= 0 ? bt->fields[fi].ty : NULL;
    case E_INDEX:
        if (!t->b || t->nargs || !(bt = target_type(t->a))) return NULL;
        if (bt->kind == TY_PTR && bt->elem->kind == TY_ARRAY) bt = bt->elem;
        return bt->kind == TY_ARRAY || bt->kind == TY_SLICE || bt->kind == TY_PTR ? bt->elem : NULL;
    case E_UNARY:
        if (t->op != T_STAR || !(bt = target_type(t->a))) return NULL;
        return bt->kind == TY_PTR && bt->elem->kind != TY_VOID ? bt->elem : NULL;
    case E_TUPLE: {
        Type **ts = xalloc(sizeof(Type *) * (size_t)(t->nargs + 1));
        for (int i = 0; i < t->nargs; i++)
            if (!(ts[i] = target_type(t->args[i]))) return NULL;
        return tuple_type(ts, t->nargs, t->loc);
    }
    default: return NULL;
    }
}

static void assign_target(Expr *t, Val v, Loc loc);

// Store the elements of tuple value v (at a place nothing else changes) into targets `tu`.
static void assign_elems(Expr *tu, Val v, Loc loc) {
    if (v.ty->kind != TY_TUPLE)
        error_at(tu->loc, "cannot assign a value of type `%s` to a tuple of targets", type_str(v.ty));
    if (v.ty->nfields != tu->nargs)
        error_at(tu->loc, "%d targets, but the value is a tuple of %d: `%s`", tu->nargs, v.ty->nfields, type_str(v.ty));
    type_size(v.ty);
    for (int i = 0; i < tu->nargs; i++) {
        Mem em = v.m;
        em.disp += (int32_t)v.ty->fields[i].offset;
        Type *et = v.ty->fields[i].ty;
        assign_target(tu->args[i], is_agg(et) ? v_mem(et, em, false, false) : place_val((Place){.ty = et, .m = em}, loc), loc);
    }
}

static void assign_target(Expr *t, Val v, Loc loc) {
    if (t->kind == E_IDENT && strcmp(t->str, "_") == 0) return;
    if (t->kind == E_TUPLE) {
        assign_elems(t, v, loc);
        return;
    }
    Place p = gen_place(t);
    if (p.slice_part) error_at(t->loc, "the `len` and `ptr` of a slice are read-only; assign a new slice instead");
    if (!p.mut) {
        clos_check_assign(t);
        error_at(t->loc, "cannot assign: target is immutable (a `let` binding, parameter, constant or temporary)");
    }
    store(p, coerce(v, p.ty, t->loc, "assignment"));
    Var *sv = slice_var(t);
    if (sv) slice_written(sv, NULL);
}

// `(a, b) = e;`: e is evaluated completely first, then stored into the targets left to right.
static void gen_assign_tuple(Stmt *s) {
    if (s->op != T_ASSIGN) error_at(s->loc, "operator `%s=` cannot be applied to a tuple of targets", op_str(s->op));
    Expr *tu = s->e, *rhs = s->e2;
    if (rhs->kind == E_TUPLE && rhs->nargs == tu->nargs) { // element by element, typed by the targets
        Val *vals = xalloc(sizeof(Val) * (size_t)(tu->nargs + 1));
        for (int i = 0; i < tu->nargs; i++) {
            Type *h = target_type(tu->args[i]);
            vals[i] = gen_expr(rhs->args[i], h);
            if (h) vals[i] = coerce(vals[i], h, rhs->args[i]->loc, "assignment");
            vals[i] = fixed(vals[i]);
        }
        for (int i = 0; i < tu->nargs; i++) assign_target(tu->args[i], vals[i], rhs->args[i]->loc);
        return;
    }
    Val v = fixed(gen_expr(rhs, NULL)); // a copy: the targets may overlap it
    v.m = stable_mem(v.m);
    assign_elems(tu, v, rhs->loc);
}

// ---- tuples: == and !=

static void tuple_cmp_branch(int op, Val l, Val r, int bt, int bf, Loc loc);

// a == b (or !=) for tuples: elementwise, each pair through the general `==` (gen_binop), left
// to right, stopping at the first difference.
static void tuple_cmp_branch(int op, Val l, Val r, int bt, int bf, Loc loc) {
    if (op != T_EQ && op != T_NE)
        error_at(loc, "operator `%s` cannot be applied to tuples (only `==` and `!=`)", op_str(op));
    if (!type_eq(l.ty, r.ty))
        error_at(loc, "mismatched types for `%s`: `%s` and `%s`", op_str(op), type_str(l.ty), type_str(r.ty));
    if (op == T_NE) {
        int t = bt;
        bt = bf, bf = t;
    }
    Type *t = l.ty;
    type_size(t);
    Mem lm = stable_mem(l.m), rm = stable_mem(r.m);
    for (int i = 0; i < t->nfields; i++) {
        Type *et = t->fields[i].ty;
        Mem a = lm, b = rm;
        a.disp += (int32_t)t->fields[i].offset;
        b.disp += (int32_t)t->fields[i].offset;
        Val ea = is_agg(et) ? v_mem(et, a, true, false) : place_val((Place){.ty = et, .m = a}, loc);
        Val eb = is_agg(et) ? v_mem(et, b, true, false) : place_val((Place){.ty = et, .m = b}, loc);
        int next = i + 1 < t->nfields ? new_block() : bt;
        if (et->kind == TY_TUPLE) {
            tuple_cmp_branch(T_EQ, ea, eb, next, bf, loc);
        } else {
            Val c = gen_binop(T_EQ, ea, eb, loc);
            if (c.k == VK_IMM) jump(c.imm ? next : bf);
            else INS(.op = OP_BR, .cc = CC_NE, .a = c.reg, .b_imm = true, .imm = 0, .t1 = next, .t2 = bf);
            terminated = true;
        }
        if (next != bt) start_block(next);
    }
}

static Val tuple_compare(int op, Val l, Val r, Loc loc) {
    int t = new_vreg(CLS_GP), bt = new_block(), bf = new_block(), bend = new_block();
    tuple_cmp_branch(op, l, r, bt, bf, loc);
    start_block(bt);
    INS(.op = OP_IMM, .dst = t, .imm = 1);
    jump(bend);
    start_block(bf);
    INS(.op = OP_IMM, .dst = t, .imm = 0);
    start_block(bend);
    Val v = v_reg(ty_bool, t);
    v.is_var = true;
    return v;
}

// ---- closures: values

// The closure value of plain function value `fv` (or `null`): the code, no captured values.
static Val closure_of_fn(Type *ct, Val fv) {
    Mem tmp = NOMEM;
    tmp.slot = new_slot(CLOSURE_BYTES, 8);
    if (fv.k == VK_IMM && fits32(fv.imm)) INS(.op = OP_STORE, .m = tmp, .b_imm = true, .imm = fv.imm, .size = 8);
    else INS(.op = OP_STORE, .m = tmp, .a = val_reg(fv), .size = 8);
    return v_mem(ct, tmp, false, false);
}

// coerce(): `fn(A) R` -> `|A| R`, and `null` -> a closure type.
static bool clos_coerce(Val v, Type *to, Val *out) {
    if (v.ty->kind == TY_FN && type_eq(v.ty, to->elem)) {
        *out = closure_of_fn(to, v);
        return true;
    }
    if (v.k == VK_IMM && v.imm == 0 && v.ty->kind == TY_PTR && v.ty->elem->kind == TY_VOID) { // null
        *out = closure_of_fn(to, v);
        return true;
    }
    return false;
}

// prep_cmp(): `f == null` / `f != null` for a closure f compares its code pointer.
static void clos_null_cmp(int tok, Val *l, Val *r, Loc loc) {
    Val *c = l->ty->kind == TY_CLOSURE ? l : r->ty->kind == TY_CLOSURE ? r : NULL, *o = c == l ? r : l;
    if (!c) return;
    bool null = o->k == VK_IMM && o->imm == 0 && is_ptrlike(o->ty);
    if (!null || (tok != T_EQ && tok != T_NE))
        error_at(loc, "a closure can only be compared with `null` (`==`, `!=`), not with `%s`", type_str(o->ty));
    int code = new_vreg(CLS_GP);
    INS(.op = OP_LOAD, .dst = code, .m = c->m, .size = 8);
    *c = v_reg(ptr_to(ty_void), code);
    *o = v_imm(ptr_to(ty_void), 0);
}

// ---- closures: compiling a literal

typedef struct {
    const char *name;
    Var *src;     // the variable read when the closure value is made (in the enclosing function)
    Type *ty;
    int64_t off;  // its place in the closure value (8 + its offset in the environment)
} Capture;

typedef struct ClosCtx {
    struct ClosCtx *parent; // the closure the literal is written in, if any
    Scope *outer;           // the scopes where the literal is: the variables it can capture
    Scope *root;            // the closure's outermost scope (its parameters; captures are added to it)
    int env_reg;            // its hidden last parameter: the address of the closure value
    int64_t env_used;
    Capture *caps;
    int ncaps;
    const char *self_name;  // a local function: its name (`name(...)` in its body calls itself)
    Fn *fn;
    int *self_calls;        // block, instruction of every call of itself (pairs)
    int nself;              // (the length of self_calls)
} ClosCtx;

// local_var(): `name` is no variable of the closure being compiled; is it one of an enclosing
// function? Then it is captured: a read-only copy in the closure's environment.
static Var *clos_capture_in(ClosCtx *c, const char *name) {
    if (c->self_name && strcmp(c->self_name, name) == 0) {
        if (c != clos_cur)
            error_at(cur_loc, "a closure inside the local function `%s` cannot use it (not supported: call it in `%s` itself)",
                     name, name);
        return NULL;
    }
    Var *src = NULL;
    for (Scope *s = c->outer; s && !src; s = s->parent)
        for (Var *v = s->vars; v; v = v->next)
            if (strcmp(v->name, name) == 0) {
                if (v->poisoned) error_silent();
                src = v;
                break;
            }
    if (!src && c->parent) src = clos_capture_in(c->parent, name);
    if (!src) return NULL;
    Type *t = src->ty;
    int64_t al = type_align(t), off = (c->env_used + al - 1) / al * al;
    c->env_used = off + type_size(t);
    Capture cap = {name, src, t, 8 + off};
    PUSH(c->caps, c->ncaps, cap);
    Var *v = xalloc(sizeof *v);
    v->name = name;
    v->ty = t;
    v->m = NOMEM;
    v->m.base = c->env_reg;
    v->m.disp = (int32_t)(8 + off);
    v->captured = true;
    v->next = c->root->vars;
    c->root->vars = v;
    return v;
}

static Var *clos_capture(const char *name) { return clos_capture_in(clos_cur, name); }

// The variable named by the root of place expression `t` (`x`, `x.f`, `x[i]`), if it is a capture.
static Var *captured_root(Expr *t) {
    while (t->kind == E_FIELD || t->kind == E_INDEX) t = t->a;
    if (t->kind != E_IDENT || !clos_cur) return NULL;
    Var *v = find_var(t->str, t->loc);
    return v && v->captured ? v : NULL;
}

static void capture_error(Var *v, Expr *at, const char *what) {
    error_help("to change the variable itself, capture a pointer to it: `let p = &%s;` before the closure, then `*p` inside", v->name);
    error_at(at->loc, "`%s` is captured by value: the closure has its own read-only copy, which cannot be %s", v->name, what);
}

// S_ASSIGN to an immutable place: say so if it is a captured variable.
static void clos_check_assign(Expr *t) {
    Var *v = captured_root(t);
    if (v) capture_error(v, t, "assigned");
}

// The type of x when x (`v`, `v.f`, `v[i]`, ...) is part of the closure's own copy of a captured
// variable *v; NULL when it is not (no capture, or reached through a pointer or a slice).
static Type *captured_part(Expr *x, Var **out) {
    Var *v = captured_root(x);
    if (!v) return NULL;
    Expr *path[64];
    int n = 0;
    for (Expr *k = x; (k->kind == E_FIELD || k->kind == E_INDEX) && n < 64; k = k->a) path[n++] = k;
    Type *t = v->ty;
    for (int i = n - 1; i >= 0; i--) {
        if (path[i]->kind == E_INDEX) {
            if (t->kind != TY_ARRAY) return NULL;
            t = t->elem;
        } else {
            if (t->kind != TY_STRUCT && t->kind != TY_TUPLE) return NULL;
            int fi = t->kind == TY_STRUCT && t->sum ? -1 : find_field(t, path[i]->str);
            if (fi < 0) return NULL;
            t = t->fields[fi].ty;
        }
    }
    *out = v;
    return t;
}

// `&x` where x (or the part of it that `x.f`, `x[i]` name) is a captured copy.
static void clos_check_addr(Expr *x) {
    Var *v;
    if (captured_part(x, &v)) capture_error(v, x, "pointed to (it lives in the closure value)");
}

// `x.m(...)` on a captured struct value, where m takes `self: *T`: it would change the copy.
static void clos_check_method(Expr *c) {
    Var *v;
    Type *t = captured_part(c->a, &v);
    if (!t || t->kind != TY_STRUCT || (!t->sum && find_field(t, c->str) >= 0)) return;
    Decl *tmpl;
    Fn *m = find_method(t, c->str, c->loc, &tmpl);
    bool by_ptr = m ? m->ty->nparams && m->ty->params[0]->kind == TY_PTR
                    : tmpl && tmpl->nparams && tmpl->params[0].tex->kind == TE_PTR;
    if (!by_ptr) return;
    error_help("to change the variable itself, capture a pointer to it: `let p = &%s;` before the closure, then `p.%s(...)` inside",
               v->name, c->str);
    error_at(start_loc(c), "`%s` is captured by value: calling `%s` (which takes `self: *%s`) would change the closure's read-only copy",
             v->name, c->str, t->name);
}

// The per-function state of gen.c: saved around the compilation of a closure's body.
typedef struct {
    Func *F;
    int cur, sret_reg, loop_depth, defer_depth, nchecked, ncold_fn, ncold_loop;
    bool terminated, fn_failed, in_body, keep_checked, is_bind_ok;
    Scope *scope;
    Loop *loop;
    Type *fn_ret;
    Map addr_taken, addr_direct, undef_reported, nonneg;
    Loc cur_loc;
    Checked checked[8];
    RangeFact *range_facts;
    int *cold_fn, *cold_loop;
    int fail_tail[NFAIL];
    const char *fail_file;
    Expr *addr_of_index;
    ClosCtx *clos_cur;
    jmp_buf *recover;
} FnState;

static void fn_state(FnState *s, bool restore) {
#define FS(x) (restore ? ((x) = s->x) : (s->x = (x)))
    FS(F), FS(cur), FS(sret_reg), FS(loop_depth), FS(defer_depth), FS(nchecked), FS(ncold_fn), FS(ncold_loop);
    FS(terminated), FS(fn_failed), FS(in_body), FS(keep_checked), FS(is_bind_ok);
    FS(scope), FS(loop), FS(fn_ret), FS(addr_taken), FS(addr_direct), FS(undef_reported), FS(nonneg);
    FS(cur_loc), FS(range_facts), FS(cold_fn), FS(cold_loop), FS(fail_file), FS(addr_of_index), FS(clos_cur);
#undef FS
    if (restore) {
        memcpy(checked, s->checked, sizeof checked);
        memcpy(fail_tail, s->fail_tail, sizeof fail_tail);
        g_recover = s->recover;
    } else {
        memcpy(s->checked, checked, sizeof checked);
        memcpy(s->fail_tail, fail_tail, sizeof fail_tail);
        s->recover = g_recover;
    }
}

static Map clos_count, clos_used; // per enclosing function: closures so far; symbols taken
static bool *clos_fn_ids;          // per function id: the code of a closure (compiled where it is
static int clos_fn_cap;            // written, so step 6 of gen_module leaves it alone)

static void mark_clos_fn(int id) {
    if (id >= clos_fn_cap) {
        int cap = 2 * (id + 1);
        bool *n = xalloc((size_t)cap);
        if (clos_fn_cap) memcpy(n, clos_fn_ids, (size_t)clos_fn_cap);
        clos_fn_ids = n, clos_fn_cap = cap;
    }
    clos_fn_ids[id] = true;
}

static bool is_clos_fn(int id) { return id < clos_fn_cap && clos_fn_ids[id]; }

// The symbol of a closure in `outer`: `outer.closure1`, ...; a local function `outer.name`.
static const char *clos_symbol(const char *outer, const char *name) {
    for (int k = 1;; k++) {
        const char *s;
        if (name) {
            s = k == 1 ? sfmt("%s.%s", outer, name) : sfmt("%s.%s.%d", outer, name, k);
        } else {
            intptr_t n = (intptr_t)map_get(&clos_count, outer) + 1;
            map_put(&clos_count, outer, (void *)n);
            s = sfmt("%s.closure%d", outer, (int)n);
        }
        if (!map_get(&clos_used, s)) {
            map_put(&clos_used, s, (void *)1);
            return s;
        }
    }
}

static const char *plural(int n) { return n == 1 ? "" : "s"; }

// The `fn` or closure type `hint` written for a parameter of a generic whose type parameters are
// not all known yet: with the parameter types when those are known (the result may not be: it
// is ty_infer then, and the closure's body decides it). NULL if a parameter type is unknown.
static Type *clos_partial_hint(TypeExpr *te, TEnv *env) {
    if (te->kind != TE_FN && te->kind != TE_CLOSURE) return NULL;
    if (!ty_infer) ty_infer = new_type(TY_VOID);
    Type **ps = xalloc(sizeof(Type *) * (size_t)(te->nparams + 1));
    for (int i = 0; i < te->nparams; i++) {
        if (mentions_unbound(te->params[i], env)) return NULL;
        ps[i] = resolve_in(te->params[i], env);
    }
    Type *ret = !te->ret ? ty_void : mentions_unbound(te->ret, env) ? ty_infer : resolve_in(te->ret, env);
    Type *h = new_type(te->kind == TE_FN ? TY_FN : TY_CLOSURE);
    h->params = ps;
    h->nparams = te->nparams;
    h->ret = ret;
    return h;
}

// Compile the body of closure literal `e` (expected type `hint`) as a function of its own, named
// after `outer` (local symbol if `local`). Its captures are in *ctx when it returns.
static Fn *gen_closure_fn(Expr *e, Type *hint, const char *outer, bool local, ClosCtx *ctx) {
    ClosureLit *cl = e->clos;
    if (!ty_infer) ty_infer = new_type(TY_VOID);
    Type *hp = hint && (hint->kind == TY_FN || hint->kind == TY_CLOSURE) ? hint : NULL;
    if (hp && hp->nparams != cl->nparams)
        error_at(e->loc, "this %s takes %d parameter%s, but `%s` takes %d", cl->short_form ? "closure" : "function",
                 cl->nparams, plural(cl->nparams), type_str(hp), hp->nparams);
    Type **pts = xalloc(sizeof(Type *) * (size_t)(cl->nparams + 1));
    for (int i = 0; i < cl->nparams; i++) {
        Param *p = &cl->params[i];
        if (p->tex) {
            pts[i] = resolve(p->tex);
            if (hp && !type_eq(pts[i], hp->params[i]))
                error_at(p->loc, "parameter `%s` has type `%s` here, but `%s` expects `%s`", p->name, type_str(pts[i]),
                         type_str(hp), type_str(hp->params[i]));
        } else if (hp) {
            pts[i] = hp->params[i];
        } else {
            error_at(p->loc, "cannot infer the type of parameter `%s`: write it (`|%s: T| ...`), or use the closure where a function type is expected",
                     p->name, p->name);
        }
        if (pts[i]->kind == TY_VOID) error_at(p->loc, "parameter `%s` cannot have type `void`", p->name);
        for (int j = 0; j < i; j++)
            if (strcmp(cl->params[j].name, p->name) == 0 && strcmp(p->name, "_") != 0)
                error_at(p->loc, "duplicate parameter `%s`", p->name);
    }
    Type *ret = NULL; // NULL: the type of the first `return`
    if (!cl->short_form) {
        ret = cl->ret ? resolve(cl->ret) : ty_void;
        if (hp && hp->ret != ty_infer && !type_eq(ret, hp->ret))
            error_at(e->loc, "this function returns `%s`, but `%s` is expected", type_str(ret), type_str(hp));
    } else if (hp && hp->ret != ty_infer) {
        ret = hp->ret;
    }
    Type *ft = fn_type_of(pts, cl->nparams, ret ? ret : ty_infer);
    Stmt *body = cl->body;
    if (!body) { // `|x| expr`: the expression is returned (or evaluated, for a `void` result)
        Stmt *r = xalloc(sizeof *r);
        r->kind = ret && ret->kind == TY_VOID ? S_EXPR : S_RETURN;
        r->loc = e->a->loc;
        r->e = e->a;
        body = xalloc(sizeof *body);
        body->kind = S_BLOCK;
        body->loc = e->a->loc;
        PUSH(body->stmts, body->nstmts, r);
    }

    const char *sym = clos_symbol(outer, cl->name);
    Decl *d = xalloc(sizeof *d);
    d->kind = D_FN;
    d->loc = e->loc;
    d->name = d->key = sym;
    d->unit = unit_of(e->loc);
    d->params = cl->params;
    d->nparams = cl->nparams;
    d->body = body;
    Fn *f = xalloc(sizeof *f);
    *f = (Fn){sym, ft, d, nfn_list, tenv, cur_inst};
    add_func(f, sym, d, NULL);
    mark_clos_fn(f->id);
    if (local) g_mod.funcs[f->id]->local = true;

    // the closure's function, compiled now; the enclosing one's state waits
    FnState saved;
    fn_state(&saved, false);
    *ctx = (ClosCtx){clos_cur, scope, NULL, -1, 0, NULL, 0, cl->name, f, NULL, 0};
    jmp_buf jb;
    if (setjmp(jb)) { // an error outside the statements of the body
        fn_state(&saved, true);
        fn_failed = true;
        error_silent();
    }
    g_recover = &jb;
    clos_cur = ctx;
    F = g_mod.funcs[f->id];
    cur = 0;
    terminated = true;
    scope = NULL;
    loop = NULL;
    fn_ret = ft->ret;
    loop_depth = defer_depth = 0;
    addr_taken = (Map){0};
    addr_direct = (Map){0};
    undef_reported = (Map){0};
    fn_failed = false;
    nonneg = (Map){0};
    for (int i = 0; i < cl->nparams; i++) map_put(&nonneg, cl->params[i].name, (void *)2);
    scan_nonneg(body);
    nchecked = ncold_fn = ncold_loop = 0;
    cold_fn = cold_loop = NULL;
    range_facts = NULL;
    keep_checked = is_bind_ok = false;
    addr_of_index = NULL;
    for (int k = 0; k < NFAIL; k++) fail_tail[k] = -1;
    scan_stmt(body);
    cur_loc = e->loc;
    start_block(new_block());
    push_scope();
    ctx->root = scope;
    int *params = xalloc(sizeof(int) * (size_t)(cl->nparams + 3));
    int np = 0;
    sret_reg = -1;
    if (ret && is_agg(ret)) params[np++] = sret_reg = new_vreg(CLS_GP);
    for (int i = 0; i < cl->nparams; i++) params[np++] = new_vreg(is_agg(pts[i]) ? CLS_GP : cls_of(pts[i]));
    ctx->env_reg = new_vreg(CLS_GP); // a parameter if anything is captured (added below)
    INS(.op = OP_ENTRY, .args = params, .nargs = np);
    for (int i = 0; i < cl->nparams; i++) {
        Type *pt = pts[i];
        int preg = params[i + (sret_reg >= 0)];
        if (strcmp(cl->params[i].name, "_") == 0) continue;
        Var *v = declare_var(cl->params[i].name, pt, false);
        if (is_agg(pt)) {
            v->m.base = preg;
            slice_written(v, NULL);
        } else if (needs_memory(v->name, pt)) {
            v->m.slot = new_slot(type_size(pt), type_align(pt));
            INS(.op = OP_STORE, .m = v->m, .a = preg, .size = (uint8_t)type_size(pt));
        } else {
            v->in_reg = true;
            v->reg = preg;
        }
    }
    in_body = true;
    gen_block(body);
    bool failed = fn_failed;
    if (!failed) {
        if (!terminated) {
            if (fn_ret->kind == TY_VOID) INS(.op = OP_RET); // (also ty_infer: nothing was returned)
            else if (cur_reachable())
                error_at(e->loc, cl->name ? "function `%s` can reach its end without returning a value"
                                          : "this closure can reach its end without returning a value%s",
                         cl->name ? cl->name : "");
            else INS(.op = OP_RET);
        }
        terminated = true;
        cur_loc = e->loc;
        place_loop_stubs(0, -1);
        gen_fail_tails();
        if (fn_ret == ty_infer) fn_ret = ty_void;
        ft->ret = fn_ret;
        Ins *en = &F->blocks[0].ins[0];
        if (ctx->ncaps) { // the hidden last parameter
            int *na = xalloc(sizeof(int) * (size_t)(en->nargs + 2));
            memcpy(na, en->args, sizeof(int) * (size_t)en->nargs);
            na[en->nargs] = ctx->env_reg;
            en->args = na;
            en->nargs++;
        } else { // a plain function after all: its calls of itself pass no environment
            for (int i = 0; i + 1 < ctx->nself; i += 2) F->blocks[ctx->self_calls[i]].ins[ctx->self_calls[i + 1]].nargs--;
        }
    }
    fn_state(&saved, true);
    if (failed) {
        fn_failed = true;
        error_silent();
    }
    if (ctx->env_used > CLOSURE_ENV_BYTES) {
        StrBuf sb = {0};
        for (int i = 0; i < ctx->ncaps; i++)
            sb_printf(&sb, "%s`%s` (%lld byte%s)", i == 0 ? "" : i == ctx->ncaps - 1 ? " and " : ", ", ctx->caps[i].name,
                      (long long)type_size(ctx->caps[i].ty), plural((int)type_size(ctx->caps[i].ty)));
        int big = 0, clo = -1;
        for (int i = 0; i < ctx->ncaps; i++) {
            if (type_size(ctx->caps[i].ty) > type_size(ctx->caps[big].ty)) big = i;
            if (ctx->caps[i].ty->kind == TY_CLOSURE) clo = i;
        }
        if (clo >= 0)
            error_help("a closure cannot hold another closure (%d bytes): capture a pointer to `%s`, to a copy that lives as long as this closure (e.g. one made with `alloc`)",
                       CLOSURE_BYTES, ctx->caps[clo].name);
        else
            error_help("capture a pointer instead (`let p = &%s;` before the closure), or put the values in a struct and capture a pointer to it",
                       ctx->caps[big].name);
        error_at(e->loc, "this closure captures %s: %lld bytes, but a closure holds at most %d bytes of captured values",
                 sb.s, (long long)ctx->env_used, CLOSURE_ENV_BYTES);
    }
    for (int i = 0; i < ctx->ncaps; i++)
        if (type_align(ctx->caps[i].ty) > 8)
            error_at(e->loc, "this closure captures `%s`, whose type `%s` needs an alignment of %lld; capture a pointer to it",
                     ctx->caps[i].name, type_str(ctx->caps[i].ty), (long long)type_align(ctx->caps[i].ty));
    return f;
}

// A closure literal in an expression: a plain function if it captures nothing (a closure
// value when one is expected), else a closure value holding copies of what it captured.
static Val gen_closure(Expr *e, Type *hint) {
    ClosCtx ctx;
    Fn *f = gen_closure_fn(e, hint, F->name ? F->name : "global", F->local, &ctx);
    if (!ctx.ncaps) {
        Val fv = fn_value(f);
        if (hint && hint->kind == TY_CLOSURE) return closure_of_fn(closure_type(f->ty->params, f->ty->nparams, f->ty->ret), fv);
        return fv;
    }
    if (hint && hint->kind == TY_FN) {
        StrBuf sb = {0};
        for (int i = 0; i < ctx.ncaps && i < 3; i++)
            sb_printf(&sb, "%s`%s`", i == 0 ? "" : i == ctx.ncaps - 1 || i == 2 ? " and " : ", ", ctx.caps[i].name);
        if (ctx.ncaps > 3) sb_puts(&sb, " ...");
        error_help("a plain function type holds no captured values; where you can, take a closure type `%s` instead",
                   type_str(closure_type(hint->params, hint->nparams, hint->ret)));
        error_at(e->loc, "this closure captures %s, so it cannot be a plain `%s`", sb.s, type_str(hint));
    }
    Type *ct = closure_type(f->ty->params, f->ty->nparams, f->ty->ret);
    Mem tmp = NOMEM;
    tmp.slot = new_slot(CLOSURE_BYTES, 8);
    INS(.op = OP_STORE, .m = tmp, .a = fn_value(f).reg, .size = 8);
    for (int i = 0; i < ctx.ncaps; i++) {
        Capture *c = &ctx.caps[i];
        Var *src = c->src;
        Val v = place_val((Place){.ty = src->ty, .is_reg = src->in_reg, .reg = src->reg, .m = src->m}, e->loc);
        Mem dm = tmp;
        dm.disp += (int32_t)c->off;
        store((Place){.ty = c->ty, .m = dm, .mut = true}, v);
    }
    return v_mem(ct, tmp, false, false);
}

// A closure literal in a global initializer (it can capture nothing): its function.
static Fn *const_closure(Expr *e, Type *t, int sym) {
    ClosCtx ctx;
    Scope *saved = scope;
    scope = NULL;
    Fn *f = gen_closure_fn(e, t, g_mod.syms[sym].name ? g_mod.syms[sym].name : "global", g_mod.syms[sym].local, &ctx);
    scope = saved;
    return f;
}

// ---- closures: calls

// The call `e` of a function of type fty: directly (fn >= 0) or through vreg `callee`, with the
// closure's address `env` (>= 0) as the hidden last argument.
static Val emit_call(Expr *e, Type *fty, int fn, int callee, int env) {
    if (e->nargs != fty->nparams)
        error_at(e->loc, "wrong number of arguments: expected %d, found %d", fty->nparams, e->nargs);
    int *args = xalloc(sizeof(int) * (size_t)(e->nargs + 3));
    int n = 0;
    Mem ret_mem = NOMEM;
    if (is_agg(fty->ret)) {
        ret_mem.slot = new_slot(type_size(fty->ret), type_align(fty->ret));
        n++;
    }
    for (int i = 0; i < e->nargs; i++) {
        Type *pt = fty->params[i];
        Val a = coerce(gen_expr(e->args[i], pt), pt, e->args[i]->loc, "argument");
        args[n++] = is_agg(pt) ? agg_arg(a) : val_reg(a);
    }
    if (is_agg(fty->ret)) args[0] = mem_addr(ret_mem);
    if (env >= 0) args[n++] = env;
    int d = is_agg(fty->ret) || fty->ret->kind == TY_VOID ? -1 : new_vreg(cls_of(fty->ret));
    if (fn >= 0) {
        add_ref(fn);
        INS(.op = OP_CALL, .dst = d, .fn = fn, .args = args, .nargs = n);
    } else {
        INS(.op = OP_CALLI, .dst = d, .a = callee, .args = args, .nargs = n);
    }
    if (is_agg(fty->ret)) return v_mem(fty->ret, ret_mem, false, false);
    return d < 0 ? v_void() : v_reg(fty->ret, d);
}

static bool expr_has_call(Expr *e) {
    if (!e) return false;
    if (e->kind == E_CALL) return true;
    if (e->kind == E_CLOSURE) return false; // making a closure runs none of its code
    if (expr_has_call(e->a) || expr_has_call(e->b) || expr_has_call(e->c)) return true;
    for (int i = 0; i < e->nargs; i++)
        if (expr_has_call(e->args[i])) return true;
    return false;
}

// `f(args)` where the callee `c` gave the closure value cv. The call uses the closure as it was
// before the arguments: a closure in memory that a call among the arguments could change is
// copied first (a local variable whose address is never taken cannot change).
static Val call_closure(Expr *e, Expr *c, Val cv) {
    Mem m = cv.m;
    bool private_local = c->kind == E_IDENT && local_var(c->str) && !map_get(&addr_taken, c->str);
    if (cv.lvalue && !private_local) {
        bool calls = false;
        for (int i = 0; i < e->nargs && !calls; i++) calls = expr_has_call(e->args[i]);
        if (calls) {
            Mem tmp = NOMEM;
            tmp.slot = new_slot(CLOSURE_BYTES, 8);
            emit_memcpy(tmp, m, cv.ty);
            m = tmp;
        }
    }
    m = stable_mem(m);
    int code = new_vreg(CLS_GP);
    INS(.op = OP_LOAD, .dst = code, .m = m, .size = 8);
    return emit_call(e, cv.ty->elem, -1, code, mem_addr(m));
}

// gen_call(): calls compiled here - a local function calling itself, and `t.0(x)` (a function
// or closure that is an element of a tuple).
static bool clos_special_call(Expr *e, Val *out) {
    Expr *c = e->a;
    if (c->kind == E_FIELD && clos_cur) clos_check_method(c);
    if (c->kind == E_IDENT && clos_cur && clos_cur->self_name && strcmp(c->str, clos_cur->self_name) == 0) {
        for (Scope *s = scope; s; s = s->parent) // a variable or parameter of that name hides it
            for (Var *v = s->vars; v; v = v->next)
                if (strcmp(v->name, c->str) == 0) return false;
        ClosCtx *k = clos_cur;
        *out = emit_call(e, k->fn->ty, k->fn->id, -1, k->env_reg);
        int bi = cur, ii = F->blocks[cur].n - 1;
        PUSH(k->self_calls, k->nself, bi);
        PUSH(k->self_calls, k->nself, ii);
        return true;
    }
    if (c->kind == E_FIELD && is_digits(c->str)) {
        Val cv = gen_expr(c, NULL);
        if (cv.ty->kind == TY_CLOSURE) *out = call_closure(e, c, cv);
        else if (cv.ty->kind == TY_FN) *out = emit_call(e, cv.ty, -1, val_reg(stable(cv)), -1);
        else error_at(c->loc, "cannot call a value of type `%s`", type_str(cv.ty));
        return true;
    }
    return false;
}

// gen_expr(E_IDENT): a local function's own name is not a value in its body (v1).
static void clos_check_self_value(Expr *e) {
    if (!clos_cur || !clos_cur->self_name || strcmp(e->str, clos_cur->self_name) != 0) return;
    for (Scope *s = scope; s; s = s->parent)
        for (Var *v = s->vars; v; v = v->next)
            if (strcmp(v->name, e->str) == 0) return;
    error_at(e->loc, "the local function `%s` can call itself, but cannot use itself as a value in its own body", e->str);
}

// gen_try(): before its first `return` a closure without a written result type has none.
static void clos_check_try(Expr *e) {
    if (fn_ret == ty_infer)
        error_at(e->loc, "`try` needs the closure's result type: write it (`fn(...) R { ... }`), or return a value before the `try`");
}

// S_RETURN in a closure whose result type is that of its first `return` (fn_ret == ty_infer).
static void clos_return_infer(Stmt *s) {
    Val v = s->e ? gen_expr(s->e, NULL) : v_void();
    if (v.ty->kind == TY_VOID) {
        fn_ret = ty_void;
        run_defers(scope, NULL);
        INS(.op = OP_RET);
        terminated = true;
        return;
    }
    fn_ret = v.ty;
    if (is_agg(v.ty)) { // an aggregate result: the hidden result pointer comes first
        sret_reg = new_vreg(CLS_GP);
        Ins *en = &F->blocks[0].ins[0];
        int *na = xalloc(sizeof(int) * (size_t)(en->nargs + 2));
        na[0] = sret_reg;
        memcpy(na + 1, en->args, sizeof(int) * (size_t)en->nargs);
        en->args = na;
        en->nargs++;
    }
    gen_return(v, false);
}

// ---- tuples: patterns (with the machinery of sum types: a tuple is one constructor whose
// fields are its elements)

// resolve_pat() for a tuple type, or for a tuple pattern `(p, q)`.
static CPat *resolve_tuple_pat(Expr *p, Type *t, bool top, PatCtx *pc) {
    if (t->kind != TY_TUPLE)
        error_at(start_loc(p), "a tuple pattern cannot match a value of type `%s`", type_str(t));
    if (p->kind == E_IDENT && !top) { // a name: a binding of the whole tuple
        CPat *c = new_cpat(CP_BIND, t, p->loc);
        c->name = p->str;
        pat_bind(pc, p->str, t, p->loc);
        return c;
    }
    if (p->kind != E_TUPLE)
        error_at(start_loc(p), "expected a tuple pattern `(a, b, ...)` or `_` for a value of type `%s`", type_str(t));
    if (p->nargs != t->nfields)
        error_at(p->loc, "this pattern has %d elements, but the value is a tuple of %d: `%s`", p->nargs, t->nfields,
                 type_str(t));
    type_size(t);
    CPat *c = new_cpat(CP_TUPLE, t, p->loc);
    c->nsubs = t->nfields;
    c->subs = xalloc(sizeof(CPat *) * (size_t)(t->nfields + 1));
    for (int k = 0; k < t->nfields; k++) c->subs[k] = resolve_pat(p->args[k], t->fields[k].ty, false, pc);
    return c;
}

// pat_missing_text() for a tuple: an example of what no arm matches, or NULL.
static const char *tuple_missing_text(PatRows rows, Type *t) {
    CPat *w[1];
    Type *ts[1] = {t};
    if (!pat_missing(rows, ts, 1, w)) return NULL;
    StrBuf sb = {0};
    sb_puts(&sb, "`");
    cpat_str(&sb, w[0]);
    sb_puts(&sb, "`");
    return sb.s;
}

// ---- global initializers

// const_init() for a tuple, a closure (a function, a literal that captures nothing, null), and a
// function literal where a `fn` is expected. False: not a constant of type t.
static bool clos_const_init(Expr *e, Type *t, int sym, uint8_t *buf, int64_t off) {
    DataReloc dr = {sym, off, -1, -1, 0};
    if (t->kind == TY_TUPLE) {
        if (e->kind != E_TUPLE || e->nargs != t->nfields) return false;
        type_size(t);
        for (int i = 0; i < e->nargs; i++) const_init(e->args[i], t->fields[i].ty, sym, buf, off + t->fields[i].offset);
        return true;
    }
    if (e->kind == E_NULL) return true; // a zero closure
    Fn *f = NULL;
    if (e->kind == E_CLOSURE) {
        f = const_closure(e, t, sym);
    } else if (e->kind == E_IDENT || (e->kind == E_UNARY && e->op == T_AMP && e->a->kind == E_IDENT) ||
               (e->kind == E_FIELD && e->a->kind == E_IDENT)) {
        f = const_fn(e->kind == E_UNARY ? e->a : e);
        if (f && !type_eq(f->ty, t->kind == TY_CLOSURE ? t->elem : t)) f = NULL;
    }
    if (!f) return false;
    dr.target_fn = f->id;
    PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
    return true;
}

// Loops are bracketed by loop_begin/loop_end so the optimizer knows their extent.
static int loop_begin(void) {
    if (terminated) start_block(new_block());
    F->blocks[cur].keep = true; // the preheader
    return cur;
}

static void loop_end(int pre, int first_idx) {
    if (F->norder <= first_idx) return;
    LoopInfo li = {pre, F->order[first_idx], F->order[F->norder - 1]};
    PUSH(F->loops, F->nloops, li);
}

static void gen_block(Stmt *b) {
    push_scope();
    for (int i = 0; i < b->nstmts; i++) gen_stmt(b->stmts[i]);
    if (!terminated) run_defers(scope, scope->parent);
    scope = scope->parent;
}

static void gen_body(Stmt *s) {
    if (s->kind == S_BLOCK) gen_block(s);
    else gen_stmt(s);
}

static void gen_stmt_inner(Stmt *s);
static bool asm_assigns(Stmt *s, const char *name);

// Does the statement assign to a variable called `name`?
static bool assigns_name(Stmt *s, const char *name) {
    if (!s) return false;
    if (s->kind == S_ASSIGN && s->e->kind == E_IDENT && strcmp(s->e->str, name) == 0) return true;
    if (s->kind == S_ASM && asm_assigns(s, name)) return true;
    if (assigns_name(s->body, name) || assigns_name(s->els, name)) return true;
    for (int i = 0; i < s->nstmts; i++)
        if (assigns_name(s->stmts[i], name)) return true;
    return false;
}

// Is the start `a` of the range in `s` known to be >= 0?
static bool start_nonneg(Stmt *s, Val a) {
    if (a.k == VK_IMM) return a.imm >= 0;
    if (!a.ty->sign) return true; // the loop compares unsigned, like the bounds check does
    // `for j in i..n` or `for j in i + 1..n`, where i is an enclosing loop's
    // variable with a known range (i + 1 cannot wrap: i is below its end)
    Expr *e = s->e;
    if (e->kind == E_BINARY && e->op == T_PLUS && e->b->kind == E_INT && e->b->ival <= 1) e = e->a;
    if (e->kind != E_IDENT) return false;
    Var *v = find_var(e->str, e->loc);
    if (!v || !v->in_reg) return false;
    for (RangeFact *f = range_facts; f; f = f->next)
        if (f->reg == v->reg) return true;
    return false;
}

// The range fact for `for <reg> in a..b` (or a..=b), if there is one.
static bool loop_fact(Stmt *s, Place ip, Val a, Val b, RangeFact *out) {
    if (g_unchecked || !ip.is_reg || !start_nonneg(s, a)) return false;
    *out = (RangeFact){.reg = ip.reg, .hi_reg = -1, .next = range_facts};
    if (b.k == VK_IMM) {
        if (b.imm < 0 || b.imm == INT64_MAX) return false;
        out->hi_is_imm = true;
        out->hi_imm = b.imm + (s->incl ? 1 : 0);
        return true;
    }
    if (s->incl || s->e2->kind != E_FIELD || strcmp(s->e2->str, "len") != 0) return false;
    Var *sv = slice_var(s->e2->a); // for i in 0..xs.len
    if (!sv || assigns_name(s->body, sv->name)) return false;
    out->hi_reg = sv->sl_len;
    return true;
}

// Locals that can never be negative, by name: every declaration in the function
// is `var i = <literal>` and every assignment is `i = <literal>` or
// `i += <small literal>`. (An i64 cannot be counted up until it wraps.)
static Map nonneg; // name -> 1 if so, 2 if not

static void scan_nonneg(Stmt *s) {
    if (!s) return;
    const char *name = NULL;
    bool ok = false;
    if (s->kind == S_LET) {
        name = s->name;
        ok = !s->tex && s->e && s->e->kind == E_INT && !s->e->is_char && s->e->ival < ((uint64_t)1 << 62);
    } else if (s->kind == S_ASSIGN && s->e->kind == E_IDENT) {
        name = s->e->str;
        ok = s->e2->kind == E_INT && !s->e2->is_char &&
             ((s->op == T_ASSIGN && s->e2->ival < ((uint64_t)1 << 62)) || (s->op == T_PLUS && s->e2->ival <= 16));
    } else if (s->kind == S_FOR) {
        name = s->name;
    } else if (s->kind == S_ASM) { // an asm output can be anything
        for (int i = 0; i < s->asmst->nops; i++) {
            AsmOpnd *o = &s->asmst->ops[i];
            if ((o->dir == AD_OUT || o->dir == AD_INOUT) && o->e->kind == E_IDENT) map_put(&nonneg, o->e->str, (void *)2);
        }
    }
    if (name && (!ok || !map_get(&nonneg, name))) map_put(&nonneg, name, (void *)(intptr_t)(ok ? 1 : 2));
    scan_nonneg(s->body);
    scan_nonneg(s->els);
    for (int i = 0; i < s->nstmts; i++) scan_nonneg(s->stmts[i]);
}

// Find `i < bound` (or `bound > i`) among the conditions joined by `&&` in `c`
// that gives a range fact for the body of `while c { body }`.
static bool while_fact(Expr *c, Stmt *body, RangeFact *out) {
    if (c->kind == E_BINARY && c->op == T_ANDAND) return while_fact(c->a, body, out) || while_fact(c->b, body, out);
    if (c->kind != E_BINARY || (c->op != T_LT && c->op != T_GT)) return false;
    Expr *var = c->op == T_LT ? c->a : c->b, *bound = c->op == T_LT ? c->b : c->a;
    if (var->kind != E_IDENT || map_get(&nonneg, var->str) != (void *)1) return false;
    Var *v = NULL;
    for (Scope *sc = scope; sc && !v; sc = sc->parent)
        for (Var *x = sc->vars; x && !v; x = x->next)
            if (strcmp(x->name, var->str) == 0) v = x;
    if (!v || !v->in_reg || v->ty != ty_i64) return false;
    // the body may change the variable only with plain statements of its own
    // block: what is generated before the first of them also runs before it
    for (int i = 0; i < body->nstmts; i++) {
        Stmt *st = body->stmts[i];
        if (st->kind == S_ASSIGN && st->e->kind == E_IDENT && strcmp(st->e->str, v->name) == 0) continue;
        if (assigns_name(st, v->name)) return false;
    }
    *out = (RangeFact){.reg = v->reg, .hi_reg = -1, .next = range_facts};
    CV cv;
    if (bound->kind == E_INT || (bound->kind == E_IDENT && !find_var(bound->str, bound->loc))) { // a literal or a named constant
        if (!const_eval(bound, &cv) || cv.kind != 0 || cv.i < 0) return false;
        out->hi_is_imm = true;
        out->hi_imm = cv.i;
        return true;
    }
    if (bound->kind != E_FIELD || strcmp(bound->str, "len") != 0 || bound->a->kind != E_IDENT) return false;
    Var *sv = slice_var(bound->a); // while i < xs.len
    if (sv) {
        if (assigns_name(body, sv->name)) return false;
        out->hi_reg = sv->sl_len;
        return true;
    }
    Var *av = find_var(bound->a->str, bound->loc); // while i < array.len
    if (!av || av->ty->kind != TY_ARRAY) return false;
    out->hi_is_imm = true;
    out->hi_imm = av->ty->len;
    return true;
}

// The body of `while c { ... }` is entered only through c, so an index check
// that c performs every time it turns out true has passed when the body
// starts. Record those of the simple form `xs[i]` (a register variable
// indexing an array or slice variable), as if the body had just made them.
static void note_check(Expr *e) {
    if (e->a->kind != E_IDENT || e->b->kind != E_IDENT || nchecked == 8) return;
    Var *iv = find_var(e->b->str, e->loc), *sv = slice_var(e->a), *av = sv ? NULL : find_var(e->a->str, e->loc);
    if (!iv || !iv->in_reg || iv->ty->kind != TY_INT) return;
    if (sv) checked[nchecked++] = (Checked){iv->reg, sv->sl_len, 0};
    else if (av && av->ty->kind == TY_ARRAY) checked[nchecked++] = (Checked){iv->reg, -1, av->ty->len};
}

// `always`: e is evaluated for its value; otherwise it is a condition that must hold.
static void cond_checks(Expr *e, bool always) {
    if (!e) return;
    bool logic = e->kind == E_BINARY && (e->op == T_ANDAND || e->op == T_OROR);
    if (logic && !always && e->op == T_ANDAND) { // both sides were evaluated, and were true
        cond_checks(e->a, false);
        cond_checks(e->b, false);
        return;
    }
    if (logic) { // only the left side is certain to have been evaluated
        cond_checks(e->a, true);
        return;
    }
    if (e->kind == E_UNARY && e->op == T_AMP && e->a->kind == E_INDEX) { // `&xs[i]` only proves i <= len
        cond_checks(e->a->a, true);
        cond_checks(e->a->b, true);
        return;
    }
    if (e->kind == E_INDEX) note_check(e);
    if (e->kind == E_STRUCT_LIT || e->kind == E_ARRAY_LIT) return;
    cond_checks(e->a, true);
    cond_checks(e->b, true);
    cond_checks(e->c, true);
    for (int i = 0; i < e->nargs; i++) cond_checks(e->args[i], true);
}

// for x in collection { ... }: x is each element of an array or slice in turn, by value.
static void gen_foreach(Stmt *s) {
    Type *elem;
    Mem base = NOMEM;
    Val len;
    Var *sv = slice_var(s->e);
    if (sv) { // the slice as it is now: assigning to the variable in the body does not change the loop
        elem = sv->ty->elem;
        base.base = new_vreg(CLS_GP);
        INS(.op = OP_MOV, .dst = base.base, .a = sv->sl_ptr);
        len = stable((Val){.ty = ty_i64, .k = VK_REG, .reg = sv->sl_len, .is_var = true});
    } else {
        Val c = gen_expr(s->e, NULL);
        Type *ct = c.ty;
        if (ct->kind == TY_ARRAY) { // iterated in place, not copied first
            elem = ct->elem;
            len = v_imm(ty_i64, ct->len);
            if (c.m.base < 0 && c.m.index < 0 && c.m.sym < 0) {
                base = c.m;
            } else {
                base.base = new_vreg(CLS_GP);
                INS(.op = OP_LEA, .dst = base.base, .m = c.m);
            }
        } else if (ct->kind == TY_PTR && ct->elem->kind == TY_ARRAY) {
            elem = ct->elem->elem;
            len = v_imm(ty_i64, ct->elem->len);
            base.base = val_reg(stable(c));
        } else if (ct->kind == TY_SLICE) {
            Mem lm = c.m;
            lm.disp += 8;
            elem = ct->elem;
            base.base = new_vreg(CLS_GP);
            INS(.op = OP_LOAD, .dst = base.base, .m = c.m, .size = 8);
            int lr = new_vreg(CLS_GP);
            INS(.op = OP_LOAD, .dst = lr, .m = lm, .size = 8);
            len = v_reg(ty_i64, lr);
        } else {
            error_at(s->e->loc, "cannot iterate over a value of type `%s` (expected an array, a slice, or a range `a..b`)",
                     type_str(ct));
        }
    }
    push_scope();
    Scope *outer = scope->parent;
    int i = new_vreg(CLS_GP), mark = ncold_loop;
    INS(.op = OP_IMM, .dst = i, .imm = 0);
    int pre = loop_begin(), be = new_block();
    loop_depth++;
    int bc = new_block(), bb = new_block(), bn = new_block();
    jump(bc);
    int first_idx = F->norder;
    start_block(bb);
    // x = collection[i]; no bounds check needed, i < len here
    Val idx = v_reg(ty_i64, i);
    idx.is_var = true;
    Mem em = base;
    mem_index(&em, idx, type_size(elem));
    Val ev = place_val((Place){.ty = elem, .m = em}, s->loc);
    Var *xv = declare_var(s->name ? s->name : "(element)", elem, false); // (`for (a, b) in`: taken apart below)
    if (needs_memory(s->name, elem)) {
        xv->m.slot = new_slot(type_size(elem), type_align(elem));
        store((Place){.ty = elem, .m = xv->m, .mut = true}, ev);
        slice_written(xv, NULL);
    } else {
        xv->in_reg = true;
        xv->reg = ev.reg;
    }
    if (s->npats) bind_for_tuple(s, xv);
    Loop lp = {be, bn, outer, false, loop};
    loop = &lp;
    gen_block(s->body);
    loop = lp.parent;
    cur_loc = s->loc;
    start_block(bn);
    INS(.op = OP_ADD, .dst = i, .a = i, .b_imm = true, .imm = 1);
    start_block(bc);
    if (len.k == VK_IMM && fits32(len.imm))
        INS(.op = OP_BR, .cc = CC_LT, .a = i, .b_imm = true, .imm = len.imm, .t1 = bb, .t2 = be);
    else INS(.op = OP_BR, .cc = CC_LT, .a = i, .b = val_reg(len), .t1 = bb, .t2 = be);
    terminated = true;
    loop_depth--;
    loop_end(pre, first_idx);
    place_loop_stubs(mark, first_idx);
    scope = outer;
    start_block(be);
}

// Undo what an abandoned construct may have left half done.
static void reset_after_error(void) {
    keep_checked = false;
    is_bind_ok = false;
    addr_of_index = NULL;
    nchecked = 0;
    fn_failed = true;
    for (int i = 0; g_prog && i < g_prog->n; i++) g_prog->decls[i]->evaluating = 0;
    for (int i = 0; i < nall_structs; i++) {
        Type *t = all_structs[i];
        if (t->fields_busy || t->computing) {
            t->broken = true;
            t->fields_busy = t->computing = false;
        }
    }
}

// `match` on an integer or bool with guards (`3 if ready => { ... }`): the arms are tried one
// after the other; a guard that fails goes on with the next arm.
static void gen_match_guarded(Stmt *s, Val v) {
    if (v.ty->kind != TY_INT && v.ty->kind != TY_BOOL)
        error_at(s->e->loc, "`match` needs an integer, enum or bool value, found `%s`", type_str(v.ty));
    int reg = val_reg(stable(v)), bend = new_block(), nseen = 0;
    int64_t *seen = NULL; // the values of unguarded arms
    for (int i = 0; i < s->nstmts; i++) {
        Stmt *arm = s->stmts[i];
        int next = new_block(), body = new_block(), guard_bb = arm->e ? new_block() : body;
        if (arm_is_else(arm)) {
            if (i != s->nstmts - 1 && !arm->e) error_at(arm->loc, "the `%s` arm must come last", arm->npats ? "_" : "else");
            jump(guard_bb);
        } else {
            int64_t *mine = NULL;
            int nmine = 0;
            for (int j = 0; j < arm->npats; j++) {
                Expr *pe = arm->pats[j];
                Val p = coerce(gen_expr(pe, v.ty), v.ty, pe->loc, "match pattern");
                if (p.k != VK_IMM) error_at(pe->loc, "match patterns must be compile-time constants");
                for (int k = 0; k < nseen; k++)
                    if (seen[k] == p.imm) error_at(pe->loc, "this value is already matched by an earlier arm");
                for (int k = 0; k < nmine; k++)
                    if (mine[k] == p.imm) error_at(pe->loc, "this value is already matched by an earlier arm");
                PUSH(mine, nmine, p.imm);
                int nextpat = new_block();
                if (fits32(p.imm))
                    INS(.op = OP_BR, .cc = CC_EQ, .a = reg, .b_imm = true, .imm = p.imm, .t1 = guard_bb, .t2 = nextpat);
                else INS(.op = OP_BR, .cc = CC_EQ, .a = reg, .b = val_reg(p), .t1 = guard_bb, .t2 = nextpat);
                terminated = true;
                start_block(nextpat);
            }
            jump(next);
            if (!arm->e)
                for (int k = 0; k < nmine; k++) PUSH(seen, nseen, mine[k]);
        }
        if (arm->e) {
            start_block(guard_bb);
            gen_branch(arm->e, body, next);
        }
        start_block(body);
        gen_block(arm->body);
        jump(bend);
        start_block(next);
    }
    jump(bend);
    start_block(bend);
}

// A statement with an error is abandoned; checking goes on with the next one.
static void gen_stmt(Stmt *s) {
    Loc saved = cur_loc;
    cur_loc = s->loc;
    Scope *sc = scope;
    Var *sc_vars = scope ? scope->vars : NULL;
    Loop *lp = loop;
    int ld = loop_depth, dd = defer_depth;
    RangeFact *rf = range_facts;
    GUARDED(gen_stmt_inner(s), {
        scope = sc;
        if (scope) scope->vars = sc_vars;
        loop = lp;
        loop_depth = ld;
        defer_depth = dd;
        range_facts = rf;
        if (s->kind == S_LET && scope && s->name) declare_var(s->name, ty_i64, s->mut)->poisoned = true;
        if (s->kind == S_LET && scope && !s->name) poison_tuple_pat(s->pats[0], s->mut);
    });
    cur_loc = saved;
}

static void gen_asm(Stmt *s);

static void gen_stmt_inner(Stmt *s) {
    switch (s->kind) {
    case S_ASM: gen_asm(s); break;
    case S_LET: {
        if (!s->name) { // let (a, b) = ...
            gen_let_tuple(s);
            break;
        }
        Type *ty = s->tex ? resolve(s->tex) : NULL;
        if (ty && ty->kind == TY_VOID) error_at(s->loc, "variable `%s` cannot have type `void`", s->name);
        Val v = {0};
        bool has_init = s->e && s->e->kind != E_UNDEF;
        if (has_init) {
            v = gen_expr(s->e, ty);
            if (ty) v = coerce(v, ty, s->e->loc, "initializer");
            else ty = v.ty;
            if (ty->kind == TY_VOID) error_at(s->e->loc, "cannot bind a `void` value to `%s`", s->name);
        } else {
            if (!ty) error_at(s->loc, "`%s` needs a type annotation", s->name);
            if (!s->mut) error_at(s->loc, "`let` binding `%s` must be initialized (use `var`)", s->name);
        }
        Var *var = declare_var(s->name, ty, s->mut);
        scope->vars = var->next; // not visible until fully initialized
        int64_t want_align = 0; // `align(N) var ...`
        if (s->align_e) {
            want_align = align_value(s->align_e);
            if (want_align < type_align(ty))
                error_at(s->align_e->loc, "`align(%lld)` is less than the natural alignment of `%s` (%lld)",
                         (long long)want_align, type_str(ty), (long long)type_align(ty));
            if (want_align > 16)
                error_at(s->align_e->loc, "a local variable can be aligned to at most 16 bytes (the stack's alignment); "
                                          "make it a global");
        }
        if (!needs_memory(s->name, ty)) {
            var->in_reg = true;
            if (has_init && v.k == VK_REG && !v.is_var) {
                var->reg = v.reg; // the temporary becomes the variable
            } else {
                var->reg = new_vreg(cls_of(ty));
                if (has_init) assign_reg(var->reg, v);
                else if (!s->e) assign_reg(var->reg, ty->kind == TY_FLOAT ? v_fimm(ty, 0) : v_imm(ty, 0));
            }
        } else if (has_init && is_agg(ty) && !v.lvalue && (v.m.slot >= 0 || !want_align)) {
            var->m = v.m; // adopt the temporary's storage
            if (want_align && F->slots[v.m.slot].align < want_align) F->slots[v.m.slot].align = want_align;
        } else {
            var->m.slot = new_slot(type_size(ty), want_align > type_align(ty) ? want_align : type_align(ty));
            Place p = {.ty = ty, .m = var->m, .mut = true};
            if (has_init) store(p, v);
            else if (!s->e) { // zero-initialize; `= undefined` skips this
                if (is_agg(ty)) emit_memzero(var->m, ty);
                else store(p, ty->kind == TY_FLOAT ? v_fimm(ty, 0) : v_imm(ty, 0));
            }
        }
        slice_written(var, has_init ? &v : NULL);
        scope->vars = var;
        break;
    }
    case S_ASSIGN: {
        if (s->e->kind == E_TUPLE) { // (a, b) = ...
            gen_assign_tuple(s);
            break;
        }
        Place p = gen_place(s->e);
        if (p.slice_part)
            error_at(s->loc, "the `len` and `ptr` of a slice are read-only; assign a new slice instead");
        if (!p.mut) clos_check_assign(s->e); // a closure's captured copy
        if (!p.mut)
            error_at(s->loc, "cannot assign: target is immutable (a `let` binding, parameter, constant or temporary)");
        if (s->op == T_ASSIGN) {
            Val v = coerce(gen_expr(s->e2, p.ty), p.ty, s->e2->loc, "assignment");
            store(p, v);
            Var *sv = slice_var(s->e);
            if (sv) slice_written(sv, &v);
        } else {
            if (is_agg(p.ty) && !op_overloaded(p.ty)) // trait: `a += b` is `a = a + b` with Add
                error_at(s->loc, "operator `%s=` cannot be applied to `%s`", op_str(s->op), type_str(p.ty));
            Val curv = place_val(p, s->loc);
            bool ptr_arith = p.ty->kind == TY_PTR && (s->op == T_PLUS || s->op == T_MINUS);
            Val r = gen_expr(s->e2, ptr_arith ? ty_i64 : p.ty);
            Val res = coerce(gen_binop(s->op, curv, r, s->loc), p.ty, s->loc, "assignment");
            store(p, res);
        }
        break;
    }
    case S_EXPR:
        gen_expr(s->e, NULL);
        break;
    case S_IF: {
        if (s->tex) { // trait: `if T: Trait`, decided now
            gen_static_if(s);
            break;
        }
        int bt = new_block(), bf = new_block();
        bool binds = has_is(s->e); // `if x is V(a)`: a is visible in the condition after it and in the body
        if (binds) {
            push_scope();
            is_bind_ok = true;
        }
        gen_branch(s->e, bt, bf);
        is_bind_ok = false;
        start_block(bt);
        gen_block(s->body);
        if (binds) scope = scope->parent;
        if (s->els) {
            int bend = new_block();
            jump(bend);
            start_block(bf);
            gen_body(s->els);
            start_block(bend);
        } else {
            start_block(bf);
        }
        break;
    }
    case S_WHILE: {
        if (s->e->kind == E_BOOL && s->e->ival) goto infinite; // `while true` is `loop`
        if (has_is(s->e)) { // `while x is V(a)`: the test comes first (it binds a for the body)
            int pre = loop_begin(), be = new_block(), mark = ncold_loop;
            loop_depth++;
            int bc = new_block(), bb = new_block();
            int first_idx = F->norder;
            start_block(bc);
            Scope *outer = scope;
            push_scope();
            is_bind_ok = true;
            gen_branch(s->e, bb, be);
            is_bind_ok = false;
            start_block(bb);
            Loop lp = {be, bc, outer, false, loop};
            loop = &lp;
            gen_block(s->body);
            loop = lp.parent;
            scope = outer;
            cur_loc = s->loc;
            jump(bc);
            loop_depth--;
            loop_end(pre, first_idx);
            place_loop_stubs(mark, -1);
            start_block(be);
            break;
        }
        // Rotated loop: the test sits at the bottom, one branch per iteration.
        int pre = loop_begin(), be = new_block(), mark = ncold_loop;
        loop_depth++;
        int bc = new_block(), bb = new_block();
        jump(bc);
        int first_idx = F->norder;
        start_block(bb);
        Loop lp = {be, bc, scope, false, loop};
        loop = &lp;
        RangeFact fact;
        bool has_fact = !g_unchecked && while_fact(s->e, s->body, &fact);
        if (has_fact) range_facts = &fact;
        if (!g_unchecked) cond_checks(s->e, false);
        gen_block(s->body);
        if (has_fact) range_facts = fact.next;
        loop = lp.parent;
        cur_loc = s->loc;
        start_block(bc);
        gen_branch(s->e, bb, be);
        loop_depth--;
        loop_end(pre, first_idx);
        place_loop_stubs(mark, first_idx); // between the jump to the test and the body
        start_block(be);
        break;
    }
    infinite:
    case S_LOOP: {
        int pre = loop_begin(), be = new_block(), mark = ncold_loop;
        loop_depth++;
        int bb = new_block();
        int first_idx = F->norder;
        start_block(bb);
        Loop lp = {be, bb, scope, false, loop};
        loop = &lp;
        gen_block(s->body);
        loop = lp.parent;
        jump(bb);
        loop_depth--;
        loop_end(pre, first_idx);
        place_loop_stubs(mark, -1); // after the jump back
        if (lp.brk_used) start_block(be);
        break;
    }
    case S_FOR: {
        if (s->npats && s->e2) error_at(s->pats[0]->loc, "a range gives integers: there is no tuple to take apart");
        if (!s->e2) {
            gen_foreach(s);
            break;
        }
        Val a, b;
        if (is_literalish(s->e, 0) && !is_literalish(s->e2, 0)) {
            b = gen_expr(s->e2, NULL);
            a = gen_expr(s->e, b.ty);
        } else {
            a = gen_expr(s->e, NULL);
            b = gen_expr(s->e2, a.ty);
        }
        if (a.ty->kind != TY_INT) error_at(s->e->loc, "range bounds must be integers, found `%s`", type_str(a.ty));
        b = stable(coerce(b, a.ty, s->e2->loc, "range bound"));
        Type *ty = a.ty;
        push_scope();
        Scope *outer = scope->parent;
        Var *iv = declare_var(s->name, ty, false);
        Place ip = {.ty = ty, .mut = true};
        if (needs_memory(s->name, ty)) {
            iv->m.slot = new_slot(type_size(ty), type_align(ty));
            ip.m = iv->m;
        } else {
            iv->in_reg = ip.is_reg = true;
            iv->reg = ip.reg = new_vreg(CLS_GP);
        }
        store(ip, stable(a));
        int mark = ncold_loop;
        RangeFact fact;
        bool has_fact = loop_fact(s, ip, a, b, &fact);
        if (s->incl) {
            // a..=b: the end can be the largest value of the type, so the test
            // `i <= b` could never fail. Check once that the range is not
            // empty, then run the body until i reaches b; i + 1 may wrap, but
            // only on the way out.
            int be = new_block(), entry = new_block();
            int cc = ty->sign ? CC_LE : CC_BE;
            if (a.k == VK_IMM && b.k == VK_IMM) {
                jump(eval_cc(cc, a.imm, b.imm) ? entry : be);
            } else {
                int ireg = place_val(ip, s->loc).reg;
                if (b.k == VK_IMM && fits32(b.imm))
                    INS(.op = OP_BR, .cc = (uint8_t)cc, .a = ireg, .b_imm = true, .imm = b.imm, .t1 = entry, .t2 = be);
                else INS(.op = OP_BR, .cc = (uint8_t)cc, .a = ireg, .b = val_reg(b), .t1 = entry, .t2 = be);
                terminated = true;
            }
            start_block(entry);
            Val stop = stable(int_arith(T_PLUS, ty, b, v_imm(ty, 1), s->loc)); // b + 1, wrapped
            int pre = loop_begin();
            loop_depth++;
            int bb = new_block(), bn = new_block();
            int first_idx = F->norder;
            start_block(bb);
            Loop lp = {be, bn, outer, false, loop};
            loop = &lp;
            if (has_fact) range_facts = &fact;
            gen_block(s->body);
            if (has_fact) range_facts = fact.next;
            loop = lp.parent;
            cur_loc = s->loc;
            start_block(bn);
            store(ip, int_arith(T_PLUS, ty, place_val(ip, s->loc), v_imm(ty, 1), s->loc));
            int ireg = place_val(ip, s->loc).reg;
            if (stop.k == VK_IMM && fits32(stop.imm))
                INS(.op = OP_BR, .cc = CC_NE, .a = ireg, .b_imm = true, .imm = stop.imm, .t1 = bb, .t2 = be);
            else INS(.op = OP_BR, .cc = CC_NE, .a = ireg, .b = val_reg(stop), .t1 = bb, .t2 = be);
            terminated = true;
            loop_depth--;
            loop_end(pre, first_idx);
            place_loop_stubs(mark, first_idx);
            scope = outer;
            start_block(be);
            break;
        }
        int pre = loop_begin(), be = new_block();
        loop_depth++;
        int bc = new_block(), bb = new_block(), bn = new_block();
        jump(bc);
        int first_idx = F->norder;
        start_block(bb);
        Loop lp = {be, bn, outer, false, loop};
        loop = &lp;
        if (has_fact) range_facts = &fact;
        gen_block(s->body);
        if (has_fact) range_facts = fact.next;
        loop = lp.parent;
        cur_loc = s->loc;
        start_block(bn);
        // cannot overflow: the loop condition guarantees i < end
        if (ip.is_reg) INS(.op = OP_ADD, .dst = ip.reg, .a = ip.reg, .b_imm = true, .imm = 1);
        else store(ip, int3i(OP_ADD, ty, place_val(ip, s->loc).reg, 1));
        start_block(bc);
        int ireg = place_val(ip, s->loc).reg, cc = ty->sign ? CC_LT : CC_B;
        if (b.k == VK_IMM && fits32(b.imm))
            INS(.op = OP_BR, .cc = (uint8_t)cc, .a = ireg, .b_imm = true, .imm = b.imm, .t1 = bb, .t2 = be);
        else INS(.op = OP_BR, .cc = (uint8_t)cc, .a = ireg, .b = val_reg(b), .t1 = bb, .t2 = be);
        terminated = true;
        loop_depth--;
        loop_end(pre, first_idx);
        place_loop_stubs(mark, first_idx);
        scope = outer;
        start_block(be);
        break;
    }
    case S_BREAK:
    case S_CONTINUE:
        if (!loop) error_at(s->loc, "`%s` outside of a loop", s->kind == S_BREAK ? "break" : "continue");
        run_defers(scope, loop->scope);
        if (s->kind == S_BREAK) loop->brk_used = true;
        if (terminated) start_block(new_block());
        jump(s->kind == S_BREAK ? loop->brk : loop->cont);
        break;
    case S_RETURN:
        if (defer_depth) error_at(s->loc, "`return` is not allowed inside `defer`");
        if (fn_ret == ty_infer) { // a closure's first `return` gives its result type
            clos_return_infer(s);
            break;
        }
        if (s->e) {
            if (fn_ret->kind == TY_VOID) error_at(s->loc, "this function does not return a value");
            gen_return(coerce(gen_expr(s->e, fn_ret), fn_ret, s->e->loc, "return value"), false);
        } else {
            if (fn_ret->kind != TY_VOID) error_at(s->loc, "missing return value of type `%s`", type_str(fn_ret));
            run_defers(scope, NULL);
            INS(.op = OP_RET);
            terminated = true;
        }
        break;
    case S_DEFER: {
        if (defer_depth)
            error_at(s->loc, "`%s` is not allowed inside another `defer`", s->on_error ? "errdefer" : "defer");
        DeferRec *d = xalloc(sizeof *d);
        *d = (DeferRec){s->body, scope->vars, scope->defers, s->on_error};
        scope->defers = d;
        break;
    }
    case S_BLOCK:
        gen_block(s);
        break;
    case S_MATCH: {
        Val v = gen_expr(s->e, NULL);
        if (is_sum(v.ty) || (v.ty->kind == TY_PTR && is_sum(v.ty->elem))) {
            gen_match_sum(s, v);
            break;
        }
        if (v.ty->kind == TY_TUPLE || (v.ty->kind == TY_PTR && v.ty->elem->kind == TY_TUPLE)) { // tuple patterns
            gen_match_sum(s, v);
            break;
        }
        bool guarded = false;
        for (int i = 0; i < s->nstmts; i++) guarded = guarded || s->stmts[i]->e;
        if (guarded) {
            gen_match_guarded(s, v);
            break;
        }
        if (v.ty->kind != TY_INT && v.ty->kind != TY_BOOL)
            error_at(s->e->loc, "`match` needs an integer, enum or bool value, found `%s`", type_str(v.ty));
        int reg = val_reg(stable(v)), bend = new_block(), else_arm = -1, nseen = 0;
        int *arm_bb = xalloc(sizeof(int) * (size_t)(s->nstmts + 1));
        int64_t *seen = NULL;
        for (int i = 0; i < s->nstmts; i++) arm_bb[i] = new_block();
        for (int i = 0; i < s->nstmts; i++) { // the tests, in source order
            Stmt *arm = s->stmts[i];
            if (arm_is_else(arm)) {
                if (i != s->nstmts - 1) error_at(arm->loc, "the `%s` arm must come last", arm->npats ? "_" : "else");
                else_arm = i;
                continue;
            }
            for (int j = 0; j < arm->npats; j++) {
                Expr *pe = arm->pats[j];
                Val p = coerce(gen_expr(pe, v.ty), v.ty, pe->loc, "match pattern");
                if (p.k != VK_IMM) error_at(pe->loc, "match patterns must be compile-time constants");
                for (int k = 0; k < nseen; k++)
                    if (seen[k] == p.imm) error_at(pe->loc, "this value is already matched by an earlier arm");
                PUSH(seen, nseen, p.imm);
                int next = new_block();
                if (fits32(p.imm))
                    INS(.op = OP_BR, .cc = CC_EQ, .a = reg, .b_imm = true, .imm = p.imm, .t1 = arm_bb[i], .t2 = next);
                else INS(.op = OP_BR, .cc = CC_EQ, .a = reg, .b = val_reg(p), .t1 = arm_bb[i], .t2 = next);
                terminated = true;
                start_block(next);
            }
        }
        jump(else_arm >= 0 ? arm_bb[else_arm] : bend);
        for (int i = 0; i < s->nstmts; i++) {
            start_block(arm_bb[i]);
            gen_block(s->stmts[i]->body);
            jump(bend);
        }
        start_block(bend);
        break;
    }
    case S_ARM: break; // only reached through S_MATCH
    }
}

// ---------------------------------------------------------------- traits
//
// `trait Name { fn m(self: *Self) R; ... }` declares a trait (traits have their own namespace:
// "Name:trait", scoped like other names); `impl Trait for Type { ... }` implements one. The
// functions of an impl are ordinary methods of the type (`Type.m`, declared in step 4 like any
// method); step 4 then gives every impl the trait's functions it does not write: the type's
// existing method of that name, else the trait's default (its body instantiated for the type,
// with `Self` = the type), else, for std's Eq, Ord, Hash and Display, a derived method (the
// compiler writes its body as a syntax tree, field by field). Impls of a generic struct or enum
// (`impl Eq for Pair[A: Eq, B]`) are generic methods; their defaults and derived methods are made
// per instance when first used (trait_find_method).
//
// The built-in types implement std's traits through the compiler (builtin_impl); their methods
// (`i64.less`, ...) are written, as syntax trees again, when something calls them as methods,
// takes them as values or puts them into a vtable. Operators on structs, enums with payloads and
// `*dyn` values call std's traits (gen_op_trait); `print`/`{}` call Display.
//
// `*dyn Trait` is a TY_STRUCT of two words without a declaration (data pointer, vtable address).
// A vtable is a data symbol `TYPE.vtable.TRAIT` holding the addresses of the type's methods for
// the trait's dispatchable functions (receiver `self: *Self`, no other `Self`), in declaration order.

enum { LT_NONE, LT_EQ, LT_ORD, LT_HASH, LT_DISPLAY, LT_ADD, LT_SUB, LT_MUL, LT_DIV, LT_REM, LT_NEG, LT_SCALAR, NLT };
static const char *const lt_name[NLT] = {"", "Eq", "Ord", "Hash", "Display", "Add", "Sub", "Mul", "Div", "Rem", "Neg", "Scalar"};
static const char *const lt_method[NLT] = {"", "eq", "less", "hash", "fmt", "add", "sub", "mul", "div", "rem", "neg", NULL};

struct Trait {
    const char *name, *key;
    Decl *d;
    int lang;             // LT_*: one of std's traits (declared in the shared namespace), else 0
    Type *dyn;            // `*dyn Trait`, made on first use
    int *slot;            // per function: its place in the vtable, or -1
    const char **why_not; // per function with no slot: why `*dyn` cannot call it
    int nslots;
};

typedef struct Impl {
    Trait *tr;
    Decl *d;    // the `impl` declaration
    Type *ty;   // its type (not generic)
    Decl *gen;  // or its generic struct or enum (every instance whose arguments satisfy d->tbounds)
    bool broken; // it had an error: it counts as an implementation, its gaps are not reported again
} Impl;

static void poison(const char *name);
static void check_tparams(Decl *d);

static Map trait_map;  // "Name:trait" (or "Name:trait@N") -> Trait
static Map impl_map;   // "TRAITKEY|TYPEKEY" (a generic: the generic's key) -> Impl
static Map vtables;    // "TRAITKEY|TYPEKEY" -> the vtable's data symbol + 1
static Impl **impl_list;
static int nimpl_list;
static Trait *lang_trait[NLT];
static Impl builtin_impl_mark, param_impl_mark; // what impl_of returns for the compiler's implementations

// `Self` is one more type parameter of the methods of impls, defaults and derived methods.
static TEnv *env_with_self(TEnv *env, Type *self) {
    int n = env ? env->n : 0;
    TEnv *e = xalloc(sizeof *e);
    e->names = xalloc(sizeof(char *) * (size_t)(n + 1));
    e->types = xalloc(sizeof(Type *) * (size_t)(n + 1));
    for (int i = 0; i < n; i++) e->names[i] = env->names[i], e->types[i] = env->types[i];
    e->names[n] = "Self";
    e->types[n] = self;
    e->n = n + 1;
    return e;
}

static bool op_overloaded(Type *t) { return t->kind == TY_STRUCT; }

static bool is_text_type(Type *t) { // what `{}` prints as text
    return (t->kind == TY_PTR && (is_byte(t->elem) || (t->elem->kind == TY_ARRAY && is_byte(t->elem->elem)))) ||
           (t->kind == TY_SLICE && is_byte(t->elem));
}

static int trait_item(Trait *tr, const char *name) {
    for (int i = 0; i < tr->d->nitems; i++)
        if (strcmp(tr->d->items[i]->name, name) == 0) return i;
    return -1;
}

static bool te_is_self(TypeExpr *te) {
    return te && te->kind == TE_NAME && !te->mod && !te->ntargs && strcmp(te->name, "Self") == 0;
}

static bool te_mentions_self(TypeExpr *te) {
    if (!te) return false;
    switch (te->kind) {
    case TE_NAME:
        if (te_is_self(te)) return true;
        for (int i = 0; i < te->ntargs; i++)
            if (te_mentions_self(te->targs[i])) return true;
        return false;
    case TE_PTR:
    case TE_SLICE:
    case TE_ARRAY: return te_mentions_self(te->elem);
    case TE_FN:
        for (int i = 0; i < te->nparams; i++)
            if (te_mentions_self(te->params[i])) return true;
        return te_mentions_self(te->ret);
    default: return false;
    }
}

// The key under which a type's methods are registered (`Point`, `Pair[]@3[i64,f64]`, `i64`, `*u8`).
static const char *method_key(Type *t) { return t->kind == TY_STRUCT ? t->key : type_str(t); }
static const char *method_name(Type *t) { return t->kind == TY_STRUCT ? t->name : type_str(t); }

// ---- traits and their names

static bool trait_decl_key(Decl *d) {
    if (d->kind == D_TRAIT) {
        const char *k = sfmt("%s:trait", d->name);
        d->key = decl_key_of(d, k);
        if (d->unit) map_put(d->priv ? &d->unit->privs : &d->unit->exports, k, d);
        return true;
    }
    if (d->kind == D_IMPL) {
        d->key = sfmt("impl %s for %s (%s:%d)", d->trait_ref.name, d->name, d->loc.file, d->loc.line);
        return true;
    }
    return false;
}

NORETURN static void unknown_trait(TraitRef *r) {
    if (lookup(&types, r->name, r->loc) || lookup(&aliases, r->name, r->loc) ||
        lookup(&generics, sfmt("%s[]", r->name), r->loc))
        error_at(r->loc, "`%s` is a type, not a trait", r->name);
    Suggest sg = {r->name, NULL, 99};
    sg_unit = unit_of(r->loc);
    for (int i = 0; i < trait_map.cap; i++) {
        const char *k = trait_map.keys[i];
        if (!k) continue;
        const char *suffix = strstr(k, ":trait");
        if (suffix) suggest_try(&sg, sfmt("%.*s%s", (int)(suffix - k), k, suffix + 6), NULL);
    }
    suggest_help(&sg);
    error_at(r->loc, "unknown trait `%s`", r->name);
}

// The trait a bound, an impl or `*dyn` names.
static Trait *trait_of_ref(TraitRef *r) {
    const char *k = sfmt("%s:trait", r->name);
    if (r->mod) {
        Unit *u = alias_named(r->mod, r->loc);
        if (!u) error_at(r->loc, "unknown module `%s` (import it with `import \"...\" as %s;`)", r->mod, r->mod);
        Decl *d = map_get(&u->exports, k);
        if (!d && map_get(&u->privs, k)) error_at(r->loc, "trait `%s` is private to `%s`", r->name, u->file);
        if (!d) error_at(r->loc, "module `%s` (`%s`) has no trait `%s`", r->mod, u->file, r->name);
        Trait *tr = map_get(&trait_map, d->key);
        if (!tr || map_get(&poisoned, d->key)) error_silent();
        return tr;
    }
    Trait *tr = lookup(&trait_map, k, r->loc);
    if (tr) {
        if (map_get(&poisoned, tr->key)) error_silent();
        return tr;
    }
    if (poisoned_name(k, r->loc)) error_silent();
    unknown_trait(r);
}

static Type *item_type(Trait *tr, int i, Type *self);

static Type *dyn_type(Trait *tr) {
    if (!tr->dyn) {
        Type *t = new_type(TY_STRUCT);
        t->name = sfmt("*dyn %s", tr->name);
        t->key = sfmt("*dyn %s", tr->key);
        t->dyn = tr;
        t->fields_done = t->laid_out = true;
        t->size = 16;
        t->align = 8;
        tr->dyn = t;
    }
    return tr->dyn;
}

static Type *dyn_type_of(TypeExpr *te) {
    TraitRef r = {te->name, te->mod, te->loc};
    return dyn_type(trait_of_ref(&r));
}

// Does std's trait `Eq` (...) look as the compiler expects? (Only a program without std/core
// could declare them otherwise.)
static void check_lang_shape(Trait *tr) {
    static const int nparams[NLT] = {0, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1, 0};
    static const bool by_ptr[NLT] = {0, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0};
    int k = tr->lang;
    Decl *d = tr->d;
    bool ok = k == LT_SCALAR ? d->nitems == 0 : d->nitems == 1;
    if (ok && k != LT_SCALAR) {
        Decl *m = d->items[0];
        ok = strcmp(m->name, lt_method[k]) == 0 && m->nparams == nparams[k] &&
             (by_ptr[k] ? m->params[0].tex->kind == TE_PTR && te_is_self(m->params[0].tex->elem) : te_is_self(m->params[0].tex));
    }
    if (!ok) lang_trait[k] = NULL, tr->lang = LT_NONE; // (then it is an ordinary trait)
    if (!ok)
        error_at(d->loc, "trait `%s` has a meaning for the compiler: it must be declared as in std/core (%s)", tr->name,
                 k == LT_SCALAR ? "no functions" : sfmt("one function `%s`", lt_method[k]));
}

static void declare_trait(Decl *d) {
    Trait *old = map_get(&trait_map, d->key);
    if (old) {
        if (old->d->loc.file && d->loc.file && strcmp(old->d->loc.file, d->loc.file) != 0)
            error_help("the other `%s` is declared at %s:%d; the names of a file imported without `as` are shared by the whole program",
                       d->name, old->d->loc.file, old->d->loc.line);
        error_at(d->loc, "trait `%s` is already defined", d->name);
    }
    Trait *tr = xalloc(sizeof *tr);
    tr->name = d->name;
    tr->key = d->key;
    tr->d = d;
    tr->slot = xalloc(sizeof(int) * (size_t)(d->nitems + 1));
    tr->why_not = xalloc(sizeof(char *) * (size_t)(d->nitems + 1));
    for (int i = 0; i < d->nitems; i++) {
        Decl *m = d->items[i];
        for (int j = 0; j < i; j++)
            if (strcmp(d->items[j]->name, m->name) == 0) error_at(m->loc, "duplicate function `%s` in trait `%s`", m->name, d->name);
        bool by_ptr = m->nparams > 0 && m->params[0].tex->kind == TE_PTR && te_is_self(m->params[0].tex->elem);
        bool by_val = m->nparams > 0 && te_is_self(m->params[0].tex);
        bool other = te_mentions_self(m->tex);
        for (int j = 1; j < m->nparams; j++) other = other || te_mentions_self(m->params[j].tex);
        tr->slot[i] = -1;
        if (by_ptr && !other) tr->slot[i] = tr->nslots++;
        else tr->why_not[i] = !by_ptr && !by_val ? "it has no receiver `self: *Self`"
                              : by_val            ? "it takes `self` by value"
                                                  : "`Self` appears in its signature besides the receiver";
    }
    map_put(&trait_map, d->key, tr);
    for (int k = 1; k < NLT; k++)
        if (strcmp(d->key, sfmt("%s:trait", lt_name[k])) == 0) {
            tr->lang = k;
            lang_trait[k] = tr;
            check_lang_shape(tr);
        }
    // the signatures, once, with `Self` an opaque type (unknown types and the like are reported here)
    Type *self = new_type(TY_STRUCT);
    self->name = self->key = "Self";
    self->param = self->fields_done = self->laid_out = true;
    self->size = self->align = 8;
    for (int i = 0; i < d->nitems; i++) item_type(tr, i, self);
}

// The signature of function `i` of trait `tr` for the type `self`.
static Type *item_type(Trait *tr, int i, Type *self) {
    TEnv *saved = tenv;
    tenv = env_with_self(NULL, self);
    Type *ft = fn_signature(tr->d->items[i]);
    tenv = saved;
    return ft;
}

// `fn less(self: *Point, other: *Point) bool`, for messages.
static const char *item_sig_str(Trait *tr, int i, Type *self) {
    Decl *m = tr->d->items[i];
    Type *ft = item_type(tr, i, self);
    StrBuf sb = {0};
    sb_printf(&sb, "fn %s(", m->name);
    for (int k = 0; k < m->nparams; k++) sb_printf(&sb, "%s%s: %s", k ? ", " : "", m->params[k].name, type_str(ft->params[k]));
    sb_puts(&sb, ")");
    if (ft->ret->kind != TY_VOID) sb_printf(&sb, " %s", type_str(ft->ret));
    return sb.s;
}

static const char *fn_type_str(Type *ft) { return type_str(ft); }

// ---- who implements what

// The std traits that built-in types implement through the compiler.
static bool builtin_impl(Type *t, Trait *tr) {
    bool num = t->kind == TY_INT || t->kind == TY_FLOAT, ptr = t->kind == TY_PTR || t->kind == TY_FN;
    switch (tr->lang) {
    case LT_EQ: return num || ptr || t->kind == TY_BOOL;
    case LT_ORD: return num || ptr;
    case LT_HASH: return t->kind == TY_INT || t->kind == TY_BOOL || ptr;
    case LT_DISPLAY: return num || ptr || t->kind == TY_BOOL || (t->kind == TY_SLICE && is_byte(t->elem));
    case LT_ADD: case LT_SUB: case LT_MUL: case LT_DIV: case LT_NEG: return num;
    case LT_REM: return t->kind == TY_INT;
    case LT_SCALAR: return num || ptr || t->kind == TY_BOOL;
    default: return false;
    }
}

static Impl *impl_of(Type *t, Trait *tr);

// Do the type arguments of instance `t` satisfy the bounds of generic impl `im`? (The first that
// does not: *bad_arg, *bad_tr.)
static bool impl_args_ok(Impl *im, Type *t, int *bad_arg, Trait **bad_tr) {
    Decl *d = im->d;
    if (!d->tbounds) return true;
    for (int i = 0; i < d->ntparams; i++)
        for (int j = 0; j < d->tbounds[i].n; j++) {
            Trait *b = trait_of_ref(&d->tbounds[i].refs[j]);
            if (!impl_of(t->env->types[i], b)) {
                if (bad_arg) *bad_arg = i, *bad_tr = b;
                return false;
            }
        }
    return true;
}

// How `t` implements `tr`: an impl, a mark for the compiler's own implementations, or NULL.
// (Tuples: lead's decision for v1 is that clos's tuples have a built-in `==` only; a structural
// implementation of std's traits for them would be decided here.)
static Impl *impl_of(Type *t, Trait *tr) {
    if (t->param) {
        for (int i = 0; i < t->npbounds; i++)
            if (t->pbounds[i] == tr) return &param_impl_mark;
        return NULL;
    }
    if (builtin_impl(t, tr)) return &builtin_impl_mark;
    if (t->dyn) return NULL;
    if (t->kind == TY_STRUCT) {
        Impl *im = map_get(&impl_map, sfmt("%s|%s", tr->key, t->key));
        if (im) return im;
        if (t->env) {
            im = map_get(&impl_map, sfmt("%s|%s", tr->key, t->decl->key));
            if (im && (im->broken || impl_args_ok(im, t, NULL, NULL))) return im;
        }
        return NULL;
    }
    if (t->kind == TY_INT || t->kind == TY_FLOAT || t->kind == TY_BOOL) return map_get(&impl_map, sfmt("%s|%s", tr->key, t->name));
    return NULL;
}

static bool derivable(Trait *tr) { return tr->lang == LT_EQ || tr->lang == LT_ORD || tr->lang == LT_HASH || tr->lang == LT_DISPLAY; }

// A help line saying how `t` could implement `tr`.
static void impl_help(Type *t, Trait *tr) {
    if (t->kind == TY_STRUCT && t->env && !t->dyn) {
        Impl *im = map_get(&impl_map, sfmt("%s|%s", tr->key, t->decl->key));
        int bad = 0;
        Trait *btr = NULL;
        if (im && !impl_args_ok(im, t, &bad, &btr)) {
            error_help("`impl %s for %s[...]` needs `%s: %s`, and `%s` does not implement `%s`", tr->name, t->decl->name,
                       im->d->tparams[bad], btr->name, type_str(t->env->types[bad]), btr->name);
            return;
        }
        error_help("an impl for a generic type covers every instance: `impl %s for %s[...] { ... }`", tr->name, t->decl->name);
        return;
    }
    if (t->kind != TY_STRUCT || t->dyn || t->param) return;
    StrBuf sb = {0};
    bool have_all = true;
    for (int i = 0; i < tr->d->nitems; i++) {
        if (tr->d->items[i]->body) continue;
        Fn *f = map_get(&fns, sfmt("%s.%s", t->key, tr->d->items[i]->name));
        have_all = have_all && f && type_eq(f->ty, item_type(tr, i, t));
        sb_printf(&sb, "%s%s { ... }", sb.len ? " " : "", item_sig_str(tr, i, t));
    }
    if (have_all) error_help("`%s` has the methods `%s` needs: declare `impl %s for %s {}`", type_str(t), tr->name, tr->name, type_str(t));
    else if (derivable(tr))
        error_help("add `impl %s for %s {}` (derived: %s), or write `%s` in it", tr->name, type_str(t),
                   tr->lang == LT_EQ ? "compares the fields" : tr->lang == LT_ORD ? "orders by the fields"
                   : tr->lang == LT_HASH ? "hashes the fields" : "prints the fields",
                   item_sig_str(tr, 0, t));
    else error_help("add `impl %s for %s { %s }`", tr->name, type_str(t), sb.len ? sb.s : "");
}

// The name of generic `g` in messages (`max`, `Vec.sort_ord`).
static const char *generic_label(Decl *g) { return g->name; }

// Instantiation of generic `g` with `ta`: every bound must hold (an error at `at` otherwise).
static void check_bounds(Decl *g, Type **ta, Loc at) {
    for (int i = 0; i < g->ntparams; i++) {
        if (!ta[i]) continue;
        for (int j = 0; j < g->tbounds[i].n; j++) {
            Trait *tr = trait_of_ref(&g->tbounds[i].refs[j]);
            Impl *im = impl_of(ta[i], tr);
            if (im) continue;
            impl_help(ta[i], tr);
            if (ta[i]->param)
                error_at(at, "`%s` requires `%s: %s`, but the type parameter `%s` is not known to implement `%s` (add it to its bounds)",
                         generic_label(g), g->tparams[i], tr->name, ta[i]->name, tr->name);
            error_at(at, "`%s` requires `%s: %s`, but `%s` does not implement `%s`", generic_label(g), g->tparams[i], tr->name,
                     type_str(ta[i]), tr->name);
        }
    }
}

// ---- impls

static void declare_impl(Decl *d) {
    Impl *im = xalloc(sizeof *im);
    im->d = d;
    d->insts = im; // (an impl's `insts` holds its Impl)
    Trait *tr = im->tr = trait_of_ref(&d->trait_ref);
    if (d->ntparams) { // a generic struct or enum: `impl Eq for Pair[A: Eq, B]`
        Decl *g;
        if (d->tex->mod) {
            g = qual_decl(d->tex->mod, d->tex->name, true, d->tex->loc);
        } else {
            g = lookup(&generics, sfmt("%s[]", d->name), d->loc);
            if (!g) {
                if (lookup(&types, d->name, d->loc) || lookup(&aliases, d->name, d->loc))
                    error_at(d->loc, "`%s` is not generic: write `impl %s for %s`", d->name, tr->name, d->name);
                unknown_name(d->loc, d->name, SUG_TYPE, sfmt("unknown type `%s`", d->name));
            }
        }
        if (map_get(&poisoned, g->key)) error_silent();
        if (g->kind != D_STRUCT && g->kind != D_ENUM)
            error_at(d->loc, "`%s` is a generic type alias: write the impl for the struct or enum it names", d->name);
        if (g->ntparams != d->ntparams)
            error_at(d->loc, "`%s` has %d type parameter%s, the impl names %d", d->name, g->ntparams, g->ntparams == 1 ? "" : "s",
                     d->ntparams);
        check_tparams(d);
        for (int i = 0; d->tbounds && i < d->ntparams; i++)
            for (int j = 0; j < d->tbounds[i].n; j++) trait_of_ref(&d->tbounds[i].refs[j]);
        im->gen = g;
    } else {
        if (!d->tex->mod && lookup(&enum_decls, d->name, d->loc))
            error_at(d->loc, "`%s` is a plain enum, another name for `i32`: an impl is for a struct, an enum with payloads, a generic type or a built-in type",
                     d->name);
        Type *t = resolve(d->tex);
        if (t->kind == TY_STRUCT && t->env)
            error_at(d->loc, "an impl covers every instance of a generic type: write `impl %s for %s[...]` with parameter names",
                     tr->name, t->decl->name);
        bool ok = (t->kind == TY_STRUCT && !t->dyn && !t->param) || t->kind == TY_INT || t->kind == TY_FLOAT || t->kind == TY_BOOL;
        if (!ok)
            error_at(d->loc, "an impl is for a struct, an enum with payloads, a generic type or a built-in type such as `i64`, not `%s`",
                     type_str(t));
        im->ty = t;
    }
    if (tr->lang == LT_SCALAR)
        error_at(d->trait_ref.loc, "`Scalar` cannot be implemented: the compiler implements it for the built-in scalar types");
    if (im->ty && builtin_impl(im->ty, tr))
        error_at(d->loc, "`%s` implements `%s` already (built in)", type_str(im->ty), tr->name);
    const char *k = sfmt("%s|%s", tr->key, im->gen ? im->gen->key : method_key(im->ty));
    Impl *old = map_get(&impl_map, k);
    const char *tname = im->gen ? sfmt("%s[...]", im->gen->name) : type_str(im->ty);
    if (old) {
        error_help("the other impl is at %s:%d", old->d->loc.file, old->d->loc.line);
        error_at(d->loc, "`%s` already implements `%s`", tname, tr->name);
    }
    // coherence: only where the trait or the type is declared
    Unit *tu = im->gen ? im->gen->unit : im->ty->kind == TY_STRUCT ? im->ty->decl->unit : NULL;
    if (d->unit != tr->d->unit && d->unit != tu)
        error_at(d->loc, "`impl %s for %s` must be in the file that declares the trait (%s)%s", tr->name, tname, tr->d->unit->file,
                 tu ? sfmt(" or the one that declares `%s` (%s)", tname, tu->file) : "");
    map_put(&impl_map, k, im);
    PUSH(impl_list, nimpl_list, im);
}

// If `t` is a built-in type with a built-in implementation of a std trait whose function is
// called `name`, that trait (a method of the same name cannot come from elsewhere).
static Trait *builtin_method_owner(Type *t, const char *name) {
    if (t->kind == TY_STRUCT) return NULL;
    for (int k = 1; k < NLT; k++)
        if (lt_method[k] && strcmp(lt_method[k], name) == 0 && lang_trait[k] && builtin_impl(t, lang_trait[k])) return lang_trait[k];
    return NULL;
}

// Step 4: a function written in an impl (of a non-generic type) is a method of the type.
static void declare_impl_fn(Decl *d) {
    Impl *im = d->owner->insts;
    if (!im || im->broken || !im->ty) error_silent();
    Type *t = im->ty;
    Trait *tr = im->tr;
    const char *m = strchr(d->name, '.') + 1;
    int it = trait_item(tr, m);
    if (it < 0) {
        Suggest sg = {m, NULL, 99};
        sg_unit = NULL;
        for (int i = 0; i < tr->d->nitems; i++) suggest_try(&sg, tr->d->items[i]->name, NULL);
        suggest_help(&sg);
        error_at(d->loc, "`%s` is not a function of trait `%s`", m, tr->name);
    }
    TEnv *fe = env_with_self(NULL, t), *saved = tenv;
    tenv = fe;
    Type *ft = fn_signature(d);
    tenv = saved;
    d->name = sfmt("%s.%s", method_name(t), m);
    d->key = sfmt("%s.%s", method_key(t), m);
    if (map_get(&fns, d->key) || map_get(&gmethods, d->key)) error_at(d->loc, "function `%s` is already defined", d->name);
    if (t->kind == TY_STRUCT && !t->sum && find_field(t, m) >= 0)
        error_at(d->loc, "struct `%s` already has a field named `%s`", t->name, m);
    if (t->kind == TY_STRUCT && t->sum && variant_index(t, m) >= 0)
        error_at(d->loc, "enum `%s` already has a variant named `%s`", t->name, m);
    Trait *owner = builtin_method_owner(t, m);
    if (owner) error_at(d->loc, "`%s` already has a method `%s` (from its built-in `%s`)", type_str(t), m, owner->name);
    Type *want = item_type(tr, it, t);
    if (!type_eq(ft, want))
        error_at(d->loc, "`%s` does not match the function `%s` of trait `%s`: expected `%s`, found `%s`", d->name, m, tr->name,
                 fn_type_str(want), fn_type_str(ft));
    Fn *f = xalloc(sizeof *f);
    *f = (Fn){d->name, ft, d, nfn_list, fe, NULL};
    map_put(&fns, d->key, f);
    add_func(f, d->name, d, t);
}

// An instance of a function written in an impl of a generic type has the trait's signature.
static void check_impl_sig(Decl *g, Type *ft, Type *recv) {
    Impl *im = g->owner->insts;
    if (!im || !recv) return;
    const char *m = strrchr(g->name, '.') + 1;
    int it = trait_item(im->tr, m);
    Type *want = it >= 0 ? item_type(im->tr, it, recv) : ft;
    if (!type_eq(ft, want))
        error_at(g->loc, "`%s.%s` does not match the function `%s` of trait `%s`: expected `%s`, found `%s`", recv->name, m, m,
                 im->tr->name, fn_type_str(want), fn_type_str(ft));
}

// Step 4: a function written in an impl of a generic type is a generic method of the type.
static void declare_impl_generic_fn(Decl *d) {
    Impl *im = d->owner->insts;
    if (!im || im->broken || !im->gen) error_silent();
    Decl *sd = im->gen;
    Trait *tr = im->tr;
    const char *m = strchr(d->name, '.') + 1;
    if (trait_item(tr, m) < 0) {
        Suggest sg = {m, NULL, 99};
        sg_unit = NULL;
        for (int i = 0; i < tr->d->nitems; i++) suggest_try(&sg, tr->d->items[i]->name, NULL);
        suggest_help(&sg);
        error_at(d->loc, "`%s` is not a function of trait `%s`", m, tr->name);
    }
    for (int i = 0; i < sd->nparams; i++)
        if (strcmp(sd->params[i].name, m) == 0) error_at(d->loc, "struct `%s` already has a field named `%s`", sd->name, m);
    if (sd->kind == D_ENUM)
        for (int i = 0; i < sd->nmembers; i++)
            if (strcmp(sd->members[i], m) == 0) error_at(d->loc, "enum `%s` already has a variant named `%s`", sd->name, m);
    d->name = sfmt("%s.%s", sd->name, m);
    d->key = sfmt("%s.%s", sd->key, m);
    if (map_get(&gmethods, d->key)) error_at(d->loc, "function `%s` is already defined", d->name);
    map_put(&gmethods, d->key, d);
}

// A method of type `t` made by the compiler from declaration `d` (a trait's default, or a body it
// wrote): `Self` is `t`. Errors in its body are followed by a note naming `at`.
static Fn *make_method_fn(Decl *d, Type *t, Loc at) {
    TEnv *fe = env_with_self(NULL, t);
    Inst *in = new_inst(d->name, at);
    TEnv *saved = tenv;
    Inst *saved_inst = cur_inst;
    tenv = fe;
    cur_inst = in;
    Type *ft = fn_signature(d);
    tenv = saved;
    cur_inst = saved_inst;
    Fn *f = xalloc(sizeof *f);
    *f = (Fn){d->name, ft, d, def_checking ? -1 : nfn_list, fe, in};
    if (!def_checking) {
        map_put(&fns, d->key, f);
        add_func(f, no_spaces(d->name), d, t);
    }
    return f;
}

// A copy of trait function `i` as a method of `t` (body: its default, or `body`).
static Decl *method_decl(Trait *tr, int i, Type *t, Stmt *body, Loc loc) {
    Decl *it = tr->d->items[i], *d = xalloc(sizeof *d);
    *d = *it;
    d->name = sfmt("%s.%s", method_name(t), it->name);
    d->key = sfmt("%s.%s", method_key(t), it->name);
    if (body) {
        d->body = body;
        d->loc = loc;
    }
    return d;
}

static Map def_failed;

static Fn *default_instance(Trait *tr, int i, Type *t, Loc at) {
    if (map_get(&def_failed, sfmt("%p", (void *)tr->d->items[i]))) error_silent(); // (reported at its definition)
    return make_method_fn(method_decl(tr, i, t, NULL, at), t, at);
}

static Fn *derived_instance(Trait *tr, int i, Type *t, Loc at);

// Step 4: impl `im` gets every function of its trait.
static void impl_item(Impl *im, int i) {
    Trait *tr = im->tr;
    Type *t = im->ty;
    Decl *it = tr->d->items[i];
    const char *k = sfmt("%s.%s", method_key(t), it->name);
    if (map_get(&poisoned, k)) error_silent();
    Type *want = item_type(tr, i, t);
    Fn *f = map_get(&fns, k);
    if (f) { // written in the impl, or a method of the type declared elsewhere
        if (!type_eq(f->ty, want))
            error_at(f->d->loc, "`%s` cannot be the function `%s` of trait `%s`: expected `%s`, found `%s`", f->name, it->name,
                     tr->name, fn_type_str(want), fn_type_str(f->ty));
        return;
    }
    if (map_get(&gmethods, k))
        error_at(im->d->loc, "`%s.%s` has type parameters of its own: it cannot be the function `%s` of trait `%s`", method_name(t),
                 it->name, it->name, tr->name);
    Trait *owner = builtin_method_owner(t, it->name);
    if (owner) error_at(im->d->loc, "`%s` already has a method `%s` (from its built-in `%s`)", type_str(t), it->name, owner->name);
    if (t->kind == TY_STRUCT && !t->sum && find_field(t, it->name) >= 0)
        error_at(im->d->loc, "struct `%s` has a field `%s`: it cannot also have the method `%s` of trait `%s`", t->name, it->name,
                 it->name, tr->name);
    if (it->body) {
        default_instance(tr, i, t, im->d->loc);
        return;
    }
    if (derivable(tr) && t->kind == TY_STRUCT) {
        derived_instance(tr, i, t, im->d->loc);
        return;
    }
    error_help("add `%s { ... }` to the impl", item_sig_str(tr, i, t));
    error_at(im->d->loc, "`%s` does not implement `%s`: missing method `%s`", type_str(t), tr->name, it->name);
}

// Step 4 for an impl of a generic type: what the instances will get must exist.
static void generic_impl_item(Impl *im, int i) {
    Trait *tr = im->tr;
    Decl *it = tr->d->items[i], *g = im->gen;
    if (map_get(&gmethods, sfmt("%s.%s", g->key, it->name))) return; // written in the impl, or `fn G[T].m` elsewhere
    if (it->body || derivable(tr)) return;
    error_help("add `fn %s(...) { ... }` to the impl", it->name);
    error_at(im->d->loc, "`%s[...]` does not implement `%s`: missing method `%s`", g->name, tr->name, it->name);
}

static void complete_impl(Impl *im) {
    if (im->broken) return;
    for (int i = 0; i < im->tr->d->nitems; i++) {
        bool failed = false;
        GUARDED(if (im->ty) impl_item(im, i); else generic_impl_item(im, i), failed = true);
        if (failed) im->broken = true;
    }
}

// A method that an impl gives instance `st` of a generic type (a default or derived one; those
// written in the impl are generic methods, found before this is asked).
static Fn *param_method(Type *st, const char *name);

static Fn *trait_find_method(Type *st, const char *name, Loc loc) {
    if (st->param) return param_method(st, name);
    if (st->dyn || !st->env) return NULL;
    for (int i = 0; i < nimpl_list; i++) {
        Impl *im = impl_list[i];
        if (im->gen != st->decl) continue;
        int it = trait_item(im->tr, name);
        if (it < 0) continue;
        if (im->broken) error_silent();
        int bad = 0;
        Trait *btr = NULL;
        if (!impl_args_ok(im, st, &bad, &btr))
            error_at(loc, "`%s.%s` comes from `impl %s for %s[...]`, which requires `%s: %s`, but `%s` does not implement `%s`",
                     st->name, name, im->tr->name, st->decl->name, im->d->tparams[bad], btr->name,
                     type_str(st->env->types[bad]), btr->name);
        if (im->tr->d->items[it]->body) return default_instance(im->tr, it, st, loc);
        if (derivable(im->tr)) return derived_instance(im->tr, it, st, loc);
    }
    return NULL;
}

// `v.name()` where v's type has no method `name`: if a trait has a function of that name, the
// error says which trait the type does not implement.
static void trait_no_method(Type *st, const char *name, Loc loc) {
    Trait *found = NULL;
    for (int k = 1; k < NLT && !found; k++)
        if (lang_trait[k] && lt_method[k] && strcmp(lt_method[k], name) == 0) found = lang_trait[k];
    for (int i = 0; i < trait_map.cap && !found; i++) {
        Trait *tr = trait_map.vals[i];
        if (trait_map.keys[i] && trait_item(tr, name) >= 0 && (!tr->d->priv || tr->d->unit == unit_of(loc))) found = tr;
    }
    if (st->param && (!found || impl_of(st, found))) { // nothing of its bounds has that name
        StrBuf sb = {0};
        for (int i = 0; i < st->npbounds; i++) sb_printf(&sb, "%s`%s`", i ? ", " : "", st->pbounds[i]->name);
        error_at(loc, st->npbounds ? "`%s` has no method `%s`: its bounds (%s) have no function of that name"
                                   : "`%s` has no method `%s`: it is a type parameter without bounds%s",
                 st->name, name, sb.len ? sb.s : "");
    }
    if (!found || impl_of(st, found)) return;
    impl_help(st, found);
    if (st->param)
        error_at(loc, "`%s` has no method `%s`: the type parameter `%s` is not known to implement `%s` (add it to its bounds)",
                 st->name, name, st->name, found->name);
    error_at(loc, "`%s` has no method `%s`: `%s` does not implement `%s`", type_str(st), name, type_str(st), found->name);
}

// ---- the methods of built-in types

static Fn *builtin_method(Type *t, Trait *tr, Loc loc);

// Method `name` of built-in type `t`: from an impl of a trait of the program, or one of std's
// traits that the compiler implements.
static Fn *prim_method(Type *t, const char *name, Loc loc) {
    if (t->kind == TY_STRUCT || t->kind == TY_VOID) return NULL;
    Fn *f = map_get(&fns, sfmt("%s.%s", method_key(t), name));
    if (f) return f;
    Trait *tr = builtin_method_owner(t, name);
    return tr ? builtin_method(t, tr, loc) : NULL;
}

static Fn *trait_static_fn(Type *t, const char *name, Loc loc) {
    if (t->kind == TY_STRUCT) return NULL;
    return prim_method(t, name, loc);
}

// Is `t` one of the type arguments in force?
static bool is_type_arg(Type *t) {
    for (int i = 0; tenv && i < tenv->n; i++)
        if (tenv->types[i] && type_eq(tenv->types[i], t)) return true;
    return false;
}

static Val dyn_word(Val d, int word);

// `v.name(...)` where v is a built-in type (or a pointer to one), or a `*dyn`: the callee (or the
// function pointer from the vtable) and the receiver. False: not such a call.
static bool trait_method_recv(Val bv, Type *st, Expr *c, Fn **direct, Type **fty, int *callee, Val *self) {
    if (st->dyn) { // through the vtable
        Trait *tr = st->dyn;
        int it = trait_item(tr, c->str);
        if (it < 0) {
            Suggest sg = {c->str, NULL, 99};
            sg_unit = NULL;
            for (int i = 0; i < tr->d->nitems; i++) suggest_try(&sg, tr->d->items[i]->name, NULL);
            suggest_help(&sg);
            error_at(c->loc, "trait `%s` has no function `%s`", tr->name, c->str);
        }
        if (tr->slot[it] < 0) error_at(c->loc, "`%s` cannot be called through `%s`: %s", c->str, st->name, tr->why_not[it]);
        Val d = bv;
        if (bv.ty->kind == TY_PTR) d = v_mem(st, (Mem){val_reg(bv), -1, 1, 0, -1, -1}, true, true);
        else d.m = stable_mem(d.m);
        Val data = dyn_word(d, 0), vt = dyn_word(d, 1);
        int fp = new_vreg(CLS_GP);
        Mem fm = NOMEM;
        fm.base = val_reg(vt);
        fm.disp = 8 * tr->slot[it];
        INS(.op = OP_LOAD, .dst = fp, .m = fm, .size = 8);
        *fty = item_type(tr, it, ty_void); // the receiver: the data pointer, a *void
        *callee = fp;
        *self = v_reg(ptr_to(ty_void), val_reg(data));
        *direct = NULL;
        return true;
    }
    Fn *f = NULL;
    Type *rt = st; // the type whose method it is
    if (bv.ty->kind == TY_PTR && st->kind != TY_STRUCT && is_type_arg(bv.ty) && (f = prim_method(bv.ty, c->str, c->loc)))
        rt = bv.ty; // `x.fmt(out)` with `T = *u8`: the pointer's own method (not the pointee's)
    if (!f && st->kind != TY_STRUCT) f = prim_method(st, c->str, c->loc);
    if (!f) return false;
    Type *p0 = f->ty->nparams ? f->ty->params[0] : NULL;
    if (!p0 || !(type_eq(p0, rt) || (p0->kind == TY_PTR && type_eq(p0->elem, rt))))
        error_at(c->loc, "`%s` cannot be called as a method: its first parameter is not `%s` or `*%s`", f->name, type_str(rt),
                 type_str(rt));
    if (rt == st && bv.ty->kind == TY_PTR && type_eq(p0, bv.ty)) {
        *self = bv; // through a pointer: that pointer
    } else {
        Val v = bv;
        if (rt == st && bv.ty->kind == TY_PTR) {
            Mem m = NOMEM;
            m.base = val_reg(bv);
            v = place_val((Place){.ty = st, .m = m}, c->loc);
        }
        if (type_eq(p0, rt)) {
            *self = v;
        } else { // a pointer to a copy of the value
            Mem tmp = NOMEM;
            tmp.slot = new_slot(type_size(rt), type_align(rt));
            store((Place){.ty = rt, .m = tmp, .mut = true}, v);
            *self = v_reg(p0, mem_addr(tmp));
        }
    }
    *direct = f;
    return true;
}

// ---- syntax trees for the methods the compiler writes

static Expr *ast_e(ExprKind k, Loc l) {
    Expr *e = xalloc(sizeof *e);
    e->kind = k;
    e->loc = l;
    return e;
}
static Expr *ast_id(const char *name, Loc l) {
    Expr *e = ast_e(E_IDENT, l);
    e->str = name;
    return e;
}
static Expr *ast_un(int op, Expr *a, Loc l) {
    Expr *e = ast_e(E_UNARY, l);
    e->op = op;
    e->a = a;
    return e;
}
static Expr *ast_bin(int op, Expr *a, Expr *b, Loc l) {
    Expr *e = ast_e(E_BINARY, l);
    e->op = op;
    e->a = a;
    e->b = b;
    return e;
}
static Expr *ast_field(Expr *a, const char *name, Loc l) {
    Expr *e = ast_e(E_FIELD, l);
    e->a = a;
    e->str = name;
    return e;
}
static Expr *ast_index(Expr *a, Expr *i, Loc l) {
    Expr *e = ast_e(E_INDEX, l);
    e->a = a;
    e->b = i;
    return e;
}
static Expr *ast_str(const char *s, Loc l) {
    Expr *e = ast_e(E_STR, l);
    e->str = s;
    e->slen = (int)strlen(s);
    return e;
}
static Expr *ast_int(int64_t v, Loc l) {
    Expr *e = ast_e(E_INT, l);
    e->ival = (uint64_t)v;
    return e;
}
static Expr *ast_call(Expr *callee, Loc l, int n, ...) {
    Expr *e = ast_e(E_CALL, l);
    e->a = callee;
    va_list ap;
    va_start(ap, n);
    for (int i = 0; i < n; i++) {
        Expr *a = va_arg(ap, Expr *);
        PUSH(e->args, e->nargs, a);
    }
    va_end(ap);
    return e;
}
static Stmt *ast_s(StmtKind k, Loc l) {
    Stmt *s = xalloc(sizeof *s);
    s->kind = k;
    s->loc = l;
    return s;
}
static void ast_add(Stmt *block, Stmt *s) { PUSH(block->stmts, block->nstmts, s); }
static Stmt *ast_block(Loc l) { return ast_s(S_BLOCK, l); }
static Stmt *ast_ret(Expr *e, Loc l) {
    Stmt *s = ast_s(S_RETURN, l);
    s->e = e;
    return s;
}
static Stmt *ast_expr(Expr *e, Loc l) {
    Stmt *s = ast_s(S_EXPR, l);
    s->e = e;
    return s;
}
static Stmt *ast_if(Expr *c, Stmt *then, Loc l) { // if c { then }
    Stmt *s = ast_s(S_IF, l), *b = ast_block(l);
    s->e = c;
    ast_add(b, then);
    s->body = b;
    return s;
}
static Stmt *ast_assign(Expr *lhs, Expr *rhs, Loc l) {
    Stmt *s = ast_s(S_ASSIGN, l);
    s->e = lhs;
    s->e2 = rhs;
    s->op = T_ASSIGN;
    return s;
}
static Expr *ast_bool(bool v, Loc l) {
    Expr *e = ast_e(E_BOOL, l);
    e->ival = v;
    return e;
}

// The value of a field (or an element) and where its text comes from, for the derived methods.
typedef struct {
    Trait *tr;
    Loc loc;
    Expr *out; // Display: the FmtOut
    int depth; // nested arrays: the loop variables #i0, #i1, ...
} Derive;

static Expr *internal(const char *name, Loc l) { return ast_id(name, l); } // `#format`, ...: see trait_builtin

static Stmt *derive_text(Derive *dv, const char *text) { // #format(out, "text") with `{` and `}` doubled
    StrBuf sb = {0};
    sb_puts(&sb, "");
    for (const char *p = text; *p; p++) sb_puts(&sb, *p == '{' ? "{{" : *p == '}' ? "}}" : (char[2]){*p, 0});
    return ast_expr(ast_call(internal("#format", dv->loc), dv->loc, 2, dv->out, ast_str(sb.s, dv->loc)), dv->loc);
}

// Statements for one pair of values (a, b) of type `t` (b unused for Hash and Display), added to `blk`.
static void derive_pair(Derive *dv, Stmt *blk, Expr *a, Expr *b, Type *t) {
    Loc l = dv->loc;
    if (t->kind == TY_ARRAY || (t->kind == TY_SLICE && !is_byte(t->elem) && dv->tr->lang == LT_DISPLAY)) {
        const char *iv = sfmt("#i%d", dv->depth++);
        Stmt *loop = ast_s(S_FOR, l), *body = ast_block(l);
        loop->name = iv;
        loop->e = ast_int(0, l);
        loop->e2 = t->kind == TY_ARRAY ? ast_int(t->len, l) : ast_field(a, "len", l);
        loop->body = body;
        if (dv->tr->lang == LT_DISPLAY) {
            ast_add(blk, derive_text(dv, "["));
            ast_add(body, ast_if(ast_bin(T_GT, ast_id(iv, l), ast_int(0, l), l), derive_text(dv, ", "), l));
        }
        derive_pair(dv, body, ast_index(a, ast_id(iv, l), l), b ? ast_index(b, ast_id(iv, l), l) : NULL, t->elem);
        ast_add(blk, loop);
        if (dv->tr->lang == LT_DISPLAY) ast_add(blk, derive_text(dv, "]"));
        dv->depth--;
        return;
    }
    switch (dv->tr->lang) {
    case LT_EQ: // if a != b { return false; }
        ast_add(blk, ast_if(ast_bin(T_NE, a, b, l), ast_ret(ast_bool(false, l), l), l));
        break;
    case LT_ORD: // if a < b { return true; } if b < a { return false; }
        ast_add(blk, ast_if(ast_bin(T_LT, a, b, l), ast_ret(ast_bool(true, l), l), l));
        ast_add(blk, ast_if(ast_bin(T_LT, b, a, l), ast_ret(ast_bool(false, l), l), l));
        break;
    case LT_HASH: // #h = #combine(#h, #hash(a));
        ast_add(blk, ast_assign(ast_id("#h", l),
                                ast_call(internal("#combine", l), l, 2, ast_id("#h", l), ast_call(internal("#hash", l), l, 1, a)), l));
        break;
    default: // Display: #format(out, "{}", a), text in quotes
        ast_add(blk, ast_expr(ast_call(internal("#format", l), l, 3, dv->out, ast_str(is_text_type(t) ? "\"{}\"" : "{}", l), a), l));
        break;
    }
}

// Can `t` be part of a derived implementation of `tr`? (Arrays of such, and for Display slices.)
static bool derive_field_ok(Trait *tr, Type *t) {
    while (t->kind == TY_ARRAY || (tr->lang == LT_DISPLAY && t->kind == TY_SLICE && !is_byte(t->elem))) t = t->elem;
    if (t->dyn) return t->dyn == tr && tr->lang == LT_DISPLAY; // a `*dyn Display` field prints through its vtable
    return impl_of(t, tr) != NULL;
}

// A derived method of struct or sum type `t` for std's trait `tr` (the function of the trait
// is `i`), written as a syntax tree and compiled like any method.
static Fn *derived_instance(Trait *tr, int i, Type *t, Loc at) {
    type_size(t);
    Decl *it = tr->d->items[i];
    const char *pself = it->params[0].name;
    const char *pother = tr->lang == LT_EQ || tr->lang == LT_ORD ? it->params[1].name : NULL; // the second value
    // every field must implement the trait
    if (t->sum) {
        for (int v = 0; v < t->nvariants; v++)
            for (int k = 0; k < t->variants[v].nfields; k++) {
                Field *f = &t->variants[v].fields[k];
                if (!derive_field_ok(tr, f->ty)) {
                    impl_help(f->ty, tr);
                    const char *what = t->variants[v].form == VF_STRUCT ? sfmt("%s.%s", t->variants[v].name, f->name)
                                                                         : sfmt("%s(%d)", t->variants[v].name, k);
                    error_at(at, "cannot derive `%s` for `%s`: the payload `%s` (`%s`) does not implement `%s`", tr->name,
                             type_str(t), what, type_str(f->ty), tr->name);
                }
            }
    } else {
        for (int k = 0; k < t->nfields; k++)
            if (!derive_field_ok(tr, t->fields[k].ty)) {
                impl_help(t->fields[k].ty, tr);
                error_at(at, "cannot derive `%s` for `%s`: field `%s` (`%s`) does not implement `%s`", tr->name, type_str(t),
                         t->fields[k].name, type_str(t->fields[k].ty), tr->name);
            }
    }
    Loc l = at;
    Derive dv = {tr, l, tr->lang == LT_DISPLAY ? ast_id(it->params[1].name, l) : NULL, 0};
    Stmt *body = ast_block(l);
    const char *tname = t->env ? t->decl->name : t->name;
    if (tr->lang == LT_HASH) { // var #h: u64 = 0;  (an enum: the tag's hash)
        Stmt *s = ast_s(S_LET, l);
        s->name = "#h";
        s->mut = true;
        TypeExpr *te = xalloc(sizeof *te);
        te->kind = TE_NAME;
        te->name = "u64";
        te->loc = l;
        s->tex = te;
        s->e = t->sum ? ast_call(internal("#hash", l), l, 1, ast_call(internal("#tag", l), l, 1, ast_id(pself, l))) : ast_int(0, l);
        ast_add(body, s);
    }
    if (!t->sum) {
        if (tr->lang == LT_DISPLAY) ast_add(body, derive_text(&dv, sfmt(t->nfields ? "%s { " : "%s {}", tname)));
        for (int k = 0; k < t->nfields; k++) {
            if (tr->lang == LT_DISPLAY) ast_add(body, derive_text(&dv, sfmt("%s%s: ", k ? ", " : "", t->fields[k].name)));
            derive_pair(&dv, body, ast_field(ast_id(pself, l), t->fields[k].name, l),
                        pother ? ast_field(ast_id(pother, l), t->fields[k].name, l) : NULL, t->fields[k].ty);
        }
        if (tr->lang == LT_DISPLAY && t->nfields) ast_add(body, derive_text(&dv, " }"));
    } else {
        Expr *tag_a = ast_call(internal("#tag", l), l, 1, ast_id(pself, l));
        if (tr->lang == LT_EQ) // if #tag(self) != #tag(other) { return false; }
            ast_add(body, ast_if(ast_bin(T_NE, tag_a, ast_call(internal("#tag", l), l, 1, ast_id(pother, l)), l),
                                 ast_ret(ast_bool(false, l), l), l));
        if (tr->lang == LT_ORD) // if #tag(self) != #tag(other) { return #tag(self) < #tag(other); }
            ast_add(body, ast_if(ast_bin(T_NE, tag_a, ast_call(internal("#tag", l), l, 1, ast_id(pother, l)), l),
                                 ast_ret(ast_bin(T_LT, tag_a, ast_call(internal("#tag", l), l, 1, ast_id(pother, l)), l), l), l));
        // match self { V(#a0, ...) => { match other { V(#b0, ...) => { ... } _ => {} } } ... }
        Stmt *m = ast_s(S_MATCH, l);
        m->e = ast_id(pself, l);
        bool every = true;
        for (int v = 0; v < t->nvariants; v++) {
            Variant *var = &t->variants[v];
            if (!var->nfields && tr->lang != LT_DISPLAY) {
                every = false;
                continue;
            }
            Stmt *arm = ast_s(S_ARM, l), *ab = ast_block(l);
            Expr *pa = NULL, *pb = NULL;
            if (var->form == VF_UNIT) {
                pa = ast_id(var->name, l);
            } else {
                pa = ast_e(var->form == VF_TUPLE ? E_CALL : E_PATFIELDS, l);
                pb = ast_e(pa->kind, l);
                pa->a = ast_id(var->name, l);
                pb->a = ast_id(var->name, l);
                for (int k = 0; k < var->nfields; k++) {
                    Expr *xa = ast_id(sfmt("#a%d", k), l), *xb = ast_id(sfmt("#b%d", k), l);
                    if (var->form == VF_STRUCT) {
                        int n = pa->nargs;
                        PUSH(pa->names, n, var->fields[k].name);
                        n = pb->nargs;
                        PUSH(pb->names, n, var->fields[k].name);
                    }
                    PUSH(pa->args, pa->nargs, xa);
                    PUSH(pb->args, pb->nargs, xb);
                }
            }
            PUSH(arm->pats, arm->npats, pa);
            arm->body = ab;
            Stmt *inner = ab; // what compares the payloads
            if (pother) { // match other { V(#b0, ...) => { ... } _ => {} }
                Stmt *m2 = ast_s(S_MATCH, l), *arm2 = ast_s(S_ARM, l), *rest = ast_s(S_ARM, l);
                m2->e = ast_id(pother, l);
                PUSH(arm2->pats, arm2->npats, pb);
                arm2->body = ast_block(l);
                rest->body = ast_block(l);
                PUSH(rest->pats, rest->npats, ast_id("_", l));
                PUSH(m2->stmts, m2->nstmts, arm2);
                PUSH(m2->stmts, m2->nstmts, rest);
                ast_add(ab, m2);
                inner = arm2->body;
            }
            if (tr->lang == LT_DISPLAY)
                ast_add(inner, derive_text(&dv, var->form == VF_UNIT ? var->name
                                               : var->form == VF_TUPLE ? sfmt("%s(", var->name) : sfmt("%s { ", var->name)));
            for (int k = 0; k < var->nfields; k++) {
                if (tr->lang == LT_DISPLAY && (k || var->form == VF_STRUCT))
                    ast_add(inner, derive_text(&dv, var->form == VF_STRUCT ? sfmt("%s%s: ", k ? ", " : "", var->fields[k].name) : ", "));
                derive_pair(&dv, inner, ast_un(T_STAR, ast_id(sfmt("#a%d", k), l), l),
                            pother ? ast_un(T_STAR, ast_id(sfmt("#b%d", k), l), l) : NULL, var->fields[k].ty);
            }
            if (tr->lang == LT_DISPLAY && var->form != VF_UNIT) ast_add(inner, derive_text(&dv, var->form == VF_TUPLE ? ")" : " }"));
            PUSH(m->stmts, m->nstmts, arm);
        }
        if (!every) {
            Stmt *rest = ast_s(S_ARM, l);
            rest->body = ast_block(l);
            PUSH(rest->pats, rest->npats, ast_id("_", l));
            PUSH(m->stmts, m->nstmts, rest);
        }
        if (m->nstmts > (every ? 0 : 1)) ast_add(body, m);
    }
    switch (tr->lang) {
    case LT_EQ: ast_add(body, ast_ret(ast_bool(true, l), l)); break;
    case LT_ORD: ast_add(body, ast_ret(ast_bool(false, l), l)); break;
    case LT_HASH: ast_add(body, ast_ret(ast_id("#h", l), l)); break;
    default: break;
    }
    return make_method_fn(method_decl(tr, i, t, body, at), t, at);
}

// The method of built-in type `t` for std's trait `tr`, written by the compiler.
static Fn *builtin_method(Type *t, Trait *tr, Loc loc) {
    Decl *it = tr->d->items[0];
    const char *key = sfmt("%s.%s", method_key(t), it->name);
    Fn *f = map_get(&fns, key);
    if (f) return f;
    Loc l = it->loc;
    Expr *a = ast_id(it->params[0].name, l), *b = it->nparams > 1 ? ast_id(it->params[1].name, l) : NULL;
    Stmt *body = ast_block(l);
    switch (tr->lang) {
    case LT_EQ: ast_add(body, ast_ret(ast_bin(T_EQ, ast_un(T_STAR, a, l), ast_un(T_STAR, b, l), l), l)); break;
    case LT_ORD: ast_add(body, ast_ret(ast_bin(T_LT, ast_un(T_STAR, a, l), ast_un(T_STAR, b, l), l), l)); break;
    case LT_HASH: ast_add(body, ast_ret(ast_call(internal("#hash", l), l, 1, ast_un(T_STAR, a, l)), l)); break;
    case LT_DISPLAY: ast_add(body, ast_expr(ast_call(internal("#format", l), l, 3, b, ast_str("{}", l), ast_un(T_STAR, a, l)), l)); break;
    case LT_NEG: ast_add(body, ast_ret(ast_un(T_MINUS, a, l), l)); break;
    default: {
        static const int ops[NLT] = {[LT_ADD] = T_PLUS, [LT_SUB] = T_MINUS, [LT_MUL] = T_STAR, [LT_DIV] = T_SLASH, [LT_REM] = T_PERCENT};
        ast_add(body, ast_ret(ast_bin(ops[tr->lang], a, b, l), l));
    }
    }
    return make_method_fn(method_decl(tr, 0, t, body, l), t, loc);
}

// ---- calls the compiler emits

// Call `f` with argument registers argv[] (aggregates: pointers to copies); the result.
static Val call_fn(Fn *f, int *argv, int n) {
    Type *ft = f->ty;
    int *args = xalloc(sizeof(int) * (size_t)(n + 2)), k = 0;
    Mem ret_mem = NOMEM;
    if (is_agg(ft->ret)) {
        ret_mem.slot = new_slot(type_size(ft->ret), type_align(ft->ret));
        args[k++] = mem_addr(ret_mem);
    }
    for (int i = 0; i < n; i++) args[k++] = argv[i];
    int d = is_agg(ft->ret) || ft->ret->kind == TY_VOID ? -1 : new_vreg(cls_of(ft->ret));
    if (f->id >= 0) add_ref(f->id);
    INS(.op = OP_CALL, .dst = d, .fn = f->id, .args = args, .nargs = k);
    if (is_agg(ft->ret)) return v_mem(ft->ret, ret_mem, false, false);
    return d < 0 ? v_void() : v_reg(ft->ret, d);
}

// The address of an aggregate value (the object itself when it is one).
static int addr_of_val(Val v) { return mem_addr(v.m); }

// Function `i` of trait `tr` for type `t` (an impl's, a default, derived or built in).
static Fn *method_of(Type *t, Trait *tr, int i, Loc loc) {
    const char *name = tr->d->items[i]->name;
    Fn *f;
    if (t->kind == TY_STRUCT) {
        Decl *tmpl;
        f = find_method(t, name, loc, &tmpl);
    } else {
        f = prim_method(t, name, loc);
    }
    if (!f) error_silent(); // (the impl had an error)
    return f;
}

static Val dyn_word(Val d, int word) {
    Mem m = d.m;
    m.disp += 8 * word;
    int r = new_vreg(CLS_GP);
    INS(.op = OP_LOAD, .dst = r, .m = m, .size = 8);
    return v_reg(ptr_to(ty_void), r);
}

static bool null_literal(Val v) { return v.k == VK_IMM && v.imm == 0 && is_ptrlike(v.ty); }

// `==` and `!=` on `*dyn` values: with `null`, the data pointer; otherwise both words.
static Val dyn_compare(int op, Val l, Val r, Loc loc) {
    if (op != T_EQ && op != T_NE)
        error_at(loc, "operator `%s` cannot be applied to `%s` (only `==` and `!=`)", op_str(op), type_str(l.ty->dyn ? l.ty : r.ty));
    bool lnull = null_literal(l), rnull = null_literal(r);
    if (lnull || rnull) {
        Val d = lnull ? r : l;
        if (!d.ty->dyn) error_at(loc, "mismatched types for `%s`: `%s` and `%s`", op_str(op), type_str(l.ty), type_str(r.ty));
        return gen_binop(op, dyn_word(d, 0), v_imm(ptr_to(ty_void), 0), loc);
    }
    if (!type_eq(l.ty, r.ty))
        error_at(loc, "mismatched types for `%s`: `%s` and `%s` (use `as` to convert)", op_str(op), type_str(l.ty), type_str(r.ty));
    Val l0 = dyn_word(l, 0), r0 = dyn_word(r, 0), l1 = dyn_word(l, 1), r1 = dyn_word(r, 1);
    Val e0 = gen_binop(T_EQ, l0, r0, loc), e1 = gen_binop(T_EQ, l1, r1, loc);
    Val both = int_arith(T_AMP, ty_bool, e0, e1, loc);
    return op == T_EQ ? both : int3i(OP_XOR, ty_bool, val_reg(both), 1);
}

// Operators on structs, enums with payloads, type parameters and `*dyn`: std's traits.
static Val gen_op_trait(int op, Val l, Val r, Loc loc) {
    Type *t = op_overloaded(l.ty) ? l.ty : r.ty;
    if (l.ty->dyn || r.ty->dyn) return dyn_compare(op, l, r, loc);
    bool cmp = op >= T_EQ && op <= T_GE;
    int lt = op == T_PLUS ? LT_ADD : op == T_MINUS ? LT_SUB : op == T_STAR ? LT_MUL : op == T_SLASH ? LT_DIV
           : op == T_PERCENT ? LT_REM : op == T_EQ || op == T_NE ? LT_EQ : cmp ? LT_ORD : LT_NONE;
    if (!lt) error_at(loc, "operator `%s` cannot be applied to `%s`", op_str(op), type_str(t));
    if (!type_eq(l.ty, r.ty))
        error_at(loc, "mismatched types for `%s`: `%s` and `%s`", op_str(op), type_str(l.ty), type_str(r.ty));
    Trait *tr = lang_trait[lt];
    if (!tr) error_at(loc, "operator `%s` on `%s` needs std/core's trait `%s`", op_str(op), type_str(t), lt_name[lt]);
    if (!impl_of(t, tr)) {
        impl_help(t, tr);
        if (t->param)
            error_at(loc, "operator `%s` cannot be applied to `%s`: the type parameter `%s` is not known to implement `%s` (add it to its bounds)",
                     op_str(op), t->name, t->name, tr->name);
        error_at(loc, "operator `%s` cannot be applied to `%s` and `%s`: `%s` does not implement `%s`", op_str(op), type_str(t),
                 type_str(t), type_str(t), tr->name);
    }
    Fn *f = method_of(t, tr, 0, loc);
    if (lt == LT_EQ || lt == LT_ORD) { // by address: eq(&a, &b), less(&a, &b)
        bool swap = op == T_GT || op == T_LE;
        int argv[2] = {addr_of_val(swap ? r : l), addr_of_val(swap ? l : r)};
        Val res = call_fn(f, argv, 2);
        if (op == T_NE || op == T_LE || op == T_GE) res = int3i(OP_XOR, ty_bool, val_reg(res), 1);
        return res;
    }
    int argv[2] = {agg_arg(l), agg_arg(r)}; // by value: add(a, b)
    return call_fn(f, argv, 2);
}

static Val gen_neg_trait(Val v, Loc loc) {
    Type *t = v.ty;
    Trait *tr = lang_trait[LT_NEG];
    if (t->dyn) error_at(loc, "cannot negate a value of type `%s`", type_str(t));
    if (!tr) error_at(loc, "`-` on `%s` needs std/core's trait `Neg`", type_str(t));
    if (!impl_of(t, tr)) {
        impl_help(t, tr);
        error_at(loc, "cannot negate a value of type `%s`: `%s` does not implement `Neg`", type_str(t), type_str(t));
    }
    int argv[1] = {agg_arg(v)};
    return call_fn(method_of(t, tr, 0, loc), argv, 1);
}

// ---- *dyn Trait

// The vtable of `t` for `tr`: a data symbol holding the addresses of t's methods.
static int vtable_sym(Type *t, Trait *tr, Loc loc) {
    const char *k = sfmt("%s|%s", tr->key, method_key(t));
    intptr_t id = (intptr_t)map_get(&vtables, k);
    if (id) return (int)id - 1;
    int64_t size = tr->nslots ? 8 * (int64_t)tr->nslots : 8;
    uint8_t *bytes = xalloc((size_t)size);
    int sym = add_sym(no_spaces(sfmt("%s.vtable.%s", method_name(t), tr->name)), SEC_DATA, size, 8, bytes);
    g_mod.syms[sym].local = true;
    map_put(&vtables, k, (void *)(intptr_t)(sym + 1));
    for (int i = 0; i < tr->d->nitems; i++) {
        if (tr->slot[i] < 0) continue;
        Fn *f = method_of(t, tr, i, loc);
        DataReloc r = {sym, 8 * (int64_t)tr->slot[i], -1, f->id, 0};
        PUSH(g_mod.drelocs, g_mod.ndrelocs, r);
    }
    return sym;
}

// `*T` (or `null`) where a `*dyn Trait` is expected.
static Val coerce_dyn(Val v, Type *to, Loc loc, const char *what) {
    Trait *tr = to->dyn;
    Mem tmp = NOMEM;
    if (null_literal(v)) {
        tmp.slot = new_slot(16, 8);
        emit_memzero(tmp, to);
        return v_mem(to, tmp, false, false);
    }
    if (v.ty->kind != TY_PTR || v.ty->elem->kind == TY_VOID)
        error_at(loc, "type mismatch in %s: expected `%s`, found `%s` (a pointer to a type that implements `%s` converts)", what,
                 type_str(to), type_str(v.ty), tr->name);
    Type *t = v.ty->elem;
    if (!impl_of(t, tr)) {
        impl_help(t, tr);
        error_at(loc, "type mismatch in %s: expected `%s`, found `%s`: `%s` does not implement `%s`", what, type_str(to),
                 type_str(v.ty), type_str(t), tr->name);
    }
    int data = val_reg(v);
    tmp.slot = new_slot(16, 8);
    INS(.op = OP_STORE, .m = tmp, .a = data, .size = 8);
    Mem vm = tmp;
    vm.disp += 8;
    if (def_checking || t->param) {
        INS(.op = OP_STORE, .m = vm, .b_imm = true, .imm = 0, .size = 8);
    } else {
        Mem sm = NOMEM;
        sm.sym = vtable_sym(t, tr, loc);
        INS(.op = OP_STORE, .m = vm, .a = mem_addr(sm), .size = 8);
    }
    return v_mem(to, tmp, false, false);
}

// ---- Display: print, println, `{}`

static Trait *display_trait(Type *t, Loc loc, const char *what) {
    Trait *tr = lang_trait[LT_DISPLAY];
    if (t->dyn) {
        if (tr && t->dyn == tr) return tr;
        error_at(loc, "cannot %s a value of type `%s`: only `*dyn Display` can be printed through its vtable", what, type_str(t));
    }
    if (!tr) error_at(loc, "cannot %s a value of type `%s` (std/core's trait `Display` is missing)", what, type_str(t));
    if (!impl_of(t, tr)) {
        impl_help(t, tr);
        if (t->param)
            error_at(loc, "cannot %s a value of type `%s`: the type parameter `%s` is not known to implement `Display` (add it to its bounds)",
                     what, t->name, t->name);
        error_at(loc, "cannot %s a value of type `%s`: `%s` does not implement `Display`", what, type_str(t), type_str(t));
    }
    return tr;
}

// out.fmt(&a): a's Display writes into the FmtOut `out`.
static void display_call(int out, Val a, Trait *tr, Loc loc) {
    if (a.ty->dyn) {
        Val d = a;
        d.m = stable_mem(d.m);
        Val data = dyn_word(d, 0), vt = dyn_word(d, 1);
        int fp = new_vreg(CLS_GP);
        Mem fm = NOMEM;
        fm.base = val_reg(vt);
        fm.disp = 8 * tr->slot[0];
        INS(.op = OP_LOAD, .dst = fp, .m = fm, .size = 8);
        int *args = xalloc(sizeof(int) * 2);
        args[0] = val_reg(data);
        args[1] = out;
        INS(.op = OP_CALLI, .a = fp, .args = args, .nargs = 2);
        return;
    }
    int argv[2] = {addr_of_val(a), out};
    call_fn(method_of(a.ty, tr, 0, loc), argv, 2);
}

static void trait_print(Val a, Loc loc) {
    Trait *tr = display_trait(a.ty, loc, "print");
    Mem om;
    int out = new_fmtout("rt_fmt_to_stdout", loc, &om);
    display_call(out, a, tr, loc);
}

static void trait_check_spec(bool has_spec, Type *t, Loc at, Loc arg_loc) {
    display_trait(t, arg_loc, "format");
    if (has_spec) error_at(at, "a format spec cannot be applied to `%s` (its `Display` writes it): write `{}`", type_str(t));
}

static void trait_fmt_value(int out, Val a, Loc loc) { display_call(out, a, display_trait(a.ty, loc, "format"), loc); }

// ---- functions only the compiler's own syntax trees call

static Val mix64(Val x, Loc loc) { // MurmurHash3's 64-bit finalizer
    x = int_arith(T_CARET, ty_u64, x, int_arith(T_SHR, ty_u64, x, v_imm(ty_u64, 33), loc), loc);
    x = int_arith(T_STAR, ty_u64, x, v_imm(ty_u64, (int64_t)0xff51afd7ed558ccdULL), loc);
    x = int_arith(T_CARET, ty_u64, x, int_arith(T_SHR, ty_u64, x, v_imm(ty_u64, 33), loc), loc);
    x = int_arith(T_STAR, ty_u64, x, v_imm(ty_u64, (int64_t)0xc4ceb9fe1a85ec53ULL), loc);
    return int_arith(T_CARET, ty_u64, x, int_arith(T_SHR, ty_u64, x, v_imm(ty_u64, 33), loc), loc);
}

static bool trait_builtin(Expr *e, const char *name, Val *out) {
    if (strcmp(name, "#format") == 0) { // format(out, "...", ...)
        *out = gen_format(e, "format", FMT_FORMAT);
        return true;
    }
    if (strcmp(name, "#hash") == 0) { // the Hash of a value: scalars mixed here, others their `hash`
        Val v = gen_expr(e->args[0], NULL);
        if (v.ty->kind == TY_INT || v.ty->kind == TY_BOOL || is_ptrlike(v.ty)) {
            *out = mix64(gen_cast(v, ty_u64, e->loc), e->loc);
            return true;
        }
        Trait *tr = lang_trait[LT_HASH];
        if (!tr || !impl_of(v.ty, tr)) error_at(e->loc, "internal error: `%s` has no Hash", type_str(v.ty));
        Fn *f = method_of(v.ty, tr, 0, e->loc);
        Val p;
        if (is_agg(v.ty)) p = v_reg(ptr_to(v.ty), addr_of_val(v));
        else {
            Mem tmp = NOMEM;
            tmp.slot = new_slot(type_size(v.ty), type_align(v.ty));
            store((Place){.ty = v.ty, .m = tmp, .mut = true}, v);
            p = v_reg(ptr_to(v.ty), mem_addr(tmp));
        }
        int argv[1] = {val_reg(p)};
        *out = call_fn(f, argv, 1);
        return true;
    }
    if (strcmp(name, "#combine") == 0) { // boost's hash_combine: h ^ (x + 0x9e3779b97f4a7c15 + (h << 6) + (h >> 2))
        Val h = stable(gen_expr(e->args[0], ty_u64)), x = gen_expr(e->args[1], ty_u64);
        Val s = int_arith(T_PLUS, ty_u64, x, v_imm(ty_u64, (int64_t)0x9e3779b97f4a7c15ULL), e->loc);
        s = int_arith(T_PLUS, ty_u64, s, int_arith(T_SHL, ty_u64, h, v_imm(ty_u64, 6), e->loc), e->loc);
        s = int_arith(T_PLUS, ty_u64, s, int_arith(T_SHR, ty_u64, h, v_imm(ty_u64, 2), e->loc), e->loc);
        *out = int_arith(T_CARET, ty_u64, h, s, e->loc);
        return true;
    }
    if (strcmp(name, "#tag") == 0) { // the variant index of *p
        Val p = gen_expr(e->args[0], NULL);
        Type *t = p.ty->elem;
        type_size(t);
        Mem m = NOMEM;
        m.base = val_reg(p);
        int r = new_vreg(CLS_GP);
        INS(.op = OP_LOAD, .dst = r, .m = m, .size = (uint8_t)t->tag_size);
        *out = v_reg(ty_u32, r);
        return true;
    }
    return false;
}

// ---- `if T: Trait`

static void gen_static_if(Stmt *s) {
    Type *t = resolve(s->tex);
    Trait **missing = NULL;
    int nmissing = 0;
    for (int i = 0; i < s->nbounds; i++) {
        Trait *tr = trait_of_ref(&s->bounds[i]);
        if (!impl_of(t, tr)) PUSH(missing, nmissing, tr);
    }
    if (!nmissing) {
        gen_block(s->body);
        return;
    }
    if (t->param) { // a definition check: the then branch where T also has them, then the else branch
        int saved = t->npbounds;
        Trait **all = xalloc(sizeof(Trait *) * (size_t)(t->npbounds + nmissing + 1));
        memcpy(all, t->pbounds, sizeof(Trait *) * (size_t)t->npbounds);
        memcpy(all + t->npbounds, missing, sizeof(Trait *) * (size_t)nmissing);
        Trait **old = t->pbounds;
        t->pbounds = all;
        t->npbounds += nmissing;
        GUARDED(gen_block(s->body), { t->pbounds = old; t->npbounds = saved; error_silent(); });
        t->pbounds = old;
        t->npbounds = saved;
    }
    if (s->els) gen_body(s->els);
}

// ---- definition checks of generics with bounds
//
// A generic that has bounds is compiled once with an opaque type for each type parameter (a
// TY_STRUCT with `param` set, which implements exactly its bounds), into a Func that is then
// dropped: operators, methods and Display on such a value go through the bounds' traits, and
// nothing else applies to it (no fields, casts or literals). Generics it calls are only
// instantiated as far as their signatures (def_instance), with their own bounds checked.

static int nparams_made;
static void gen_fn(Fn *f);

static Type *new_param(const char *name, Bounds *b1, Bounds *b2) {
    Type *t = new_type(TY_STRUCT);
    t->name = name;
    t->key = sfmt("%s#%d", name, ++nparams_made);
    t->param = true;
    t->fields_done = t->laid_out = true;
    t->size = 8;
    t->align = 8;
    for (int pass = 0; pass < 2; pass++) {
        Bounds *b = pass ? b2 : b1;
        for (int j = 0; b && j < b->n; j++) {
            Trait *tr = trait_of_ref(&b->refs[j]);
            PUSH(t->pbounds, t->npbounds, tr);
        }
    }
    return t;
}

// `T: Eq + Ord`, for the notes of definition checks.
static const char *bounds_str(Decl *g, Type **ps, int n) {
    StrBuf sb = {0};
    for (int i = 0; i < n; i++) {
        if (i) sb_puts(&sb, ", ");
        sb_printf(&sb, "`%s", ps[i]->name);
        for (int j = 0; j < ps[i]->npbounds; j++) sb_printf(&sb, "%s%s", j ? " + " : ": ", ps[i]->pbounds[j]->name);
        sb_puts(&sb, "`");
    }
    return sb.s;
}

// A generic's instance during a definition check: its signature only.
static Fn *def_instance(Decl *g, Type **ta, Type *recv) {
    TEnv *saved = tenv;
    tenv = make_env(g, ta);
    if (g->owner) tenv = env_with_self(tenv, recv);
    Type *ft = fn_signature(g);
    tenv = saved;
    Fn *f = xalloc(sizeof *f);
    *f = (Fn){g->name, ft, g, -1, NULL, NULL};
    return f;
}

// Method `name` of a type parameter: a function of one of its bounds.
static Fn *param_method(Type *st, const char *name) {
    for (int i = 0; i < st->npbounds; i++) {
        Trait *tr = st->pbounds[i];
        int it = trait_item(tr, name);
        if (it < 0) continue;
        Fn *f = xalloc(sizeof *f);
        *f = (Fn){sfmt("%s.%s", st->name, name), item_type(tr, it, st), tr->d->items[it], -1, NULL, NULL};
        return f;
    }
    return NULL;
}

static void trait_no_field(Type *st, const char *name, Loc loc) {
    if (st->dyn) error_at(loc, "`%s` has no field `%s` (a trait object is used through its trait's functions)", st->name, name);
    error_at(loc, "the type parameter `%s` has no field `%s`: only its bounds' functions apply to it", st->name, name);
}


// Compile generic `g` (a function, a method, a function of an impl) with opaque type parameters.
static void def_check(Decl *g) {
    Decl *sd = NULL; // the generic struct or enum of a method
    if (g->owner && g->owner->kind == D_IMPL) {
        Impl *im = g->owner->insts;
        if (!im || im->broken) return;
        sd = im->gen;
    } else if (g->recv_generic) {
        const char *dot = strrchr(g->key, '.');
        if (dot) sd = map_get(&generics, xstrndup(g->key, (size_t)(dot - g->key)));
    }
    bool any = false;
    for (int i = 0; i < g->ntparams; i++) {
        any = any || (g->tbounds && g->tbounds[i].n);
        any = any || (sd && i < g->nrecv_tparams && sd->tbounds && sd->tbounds[i].n);
    }
    if (!any) return;
    tenv = NULL;
    cur_inst = NULL;
    Type **ps = xalloc(sizeof(Type *) * (size_t)(g->ntparams + 1));
    for (int i = 0; i < g->ntparams; i++)
        ps[i] = new_param(g->tparams[i], g->tbounds ? &g->tbounds[i] : NULL,
                          sd && i < g->nrecv_tparams && sd->tbounds ? &sd->tbounds[i] : NULL);
    Type *recv = sd ? instantiate_struct(sd, ps, g->loc) : NULL;
    TEnv *env = make_env(g, ps);
    if (g->owner) env = env_with_self(env, recv);
    Inst *in = new_inst(g->name, g->loc);
    in->def_check = bounds_str(g, ps, g->ntparams);
    tenv = env;
    cur_inst = in;
    Type *ft = fn_signature(g);
    if (g->owner && g->owner->kind == D_IMPL) check_impl_sig(g, ft, recv);
    Fn f = {g->name, ft, g, -1, env, in};
    gen_fn(&f);
}

// A trait's default, compiled with `Self` an opaque type that implements the trait.
static void def_check_default(Trait *tr, int i) {
    Decl *it = tr->d->items[i];
    tenv = NULL;
    cur_inst = NULL;
    Type *self = new_param("Self", NULL, NULL);
    PUSH(self->pbounds, self->npbounds, tr);
    TEnv *env = env_with_self(NULL, self);
    Inst *in = new_inst(sfmt("%s.%s", tr->name, it->name), it->loc);
    in->def_check = sfmt("`Self: %s`", tr->name);
    tenv = env;
    cur_inst = in;
    Type *ft = fn_signature(it);
    Fn f = {in->name, ft, it, -1, env, in};
    gen_fn(&f);
}

static void def_checks(void) {
    Program *prog = g_prog;
    def_checking = true;
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind == D_FN && d->ntparams && !map_get(&poisoned, d->key) &&
            !(d->owner && d->owner->insts && ((Impl *)d->owner->insts)->broken)) {
            int before = g_nerrors;
            GUARDED(def_check(d), {});
            if (g_nerrors > before) poison(d->key); // its uses would only repeat the error
        }
        if (d->kind == D_TRAIT && map_get(&trait_map, d->key))
            for (int k = 0; k < d->nitems; k++) {
                if (!d->items[k]->body) continue;
                int before = g_nerrors;
                GUARDED(def_check_default(map_get(&trait_map, d->key), k), {});
                if (g_nerrors > before) map_put(&def_failed, sfmt("%p", (void *)d->items[k]), (void *)1);
            }
    }
    def_checking = false;
    tenv = NULL;
    cur_inst = NULL;
}

// ---- the steps of gen_module

static void trait_steps(int step) {
    Program *prog = g_prog;
    switch (step) {
    case 1: // the traits; the bounds of generics name traits
        for (int i = 0; i < prog->n; i++)
            if (prog->decls[i]->kind == D_TRAIT) GUARDED(declare_trait(prog->decls[i]), poison(prog->decls[i]->key));
        for (int i = 0; i < prog->n; i++) {
            Decl *d = prog->decls[i];
            if (!d->tbounds || d->owner || d->kind == D_IMPL) continue; // (an impl checks its own)
            for (int k = 0; k < d->ntparams; k++)
                for (int j = 0; j < d->tbounds[k].n; j++) GUARDED(trait_of_ref(&d->tbounds[k].refs[j]), poison(d->key));
        }
        break;
    case 3: // the impls
        for (int i = 0; i < prog->n; i++) {
            Decl *d = prog->decls[i];
            if (d->kind == D_IMPL) GUARDED(declare_impl(d), { if (d->insts) ((Impl *)d->insts)->broken = true; });
        }
        break;
    case 4: // what the impls do not write
        for (int i = 0; i < nimpl_list; i++) complete_impl(impl_list[i]);
        break;
    case 6: // generics with bounds, checked at their definition
        def_checks();
        break;
    default: break;
    }
}

// ---------------------------------------------------------------- functions

// Record every local whose address is taken (`&x`, `&x.f`, `&x[i]`): those
// must live in memory rather than in a register.
static void scan_expr(Expr *e) {
    if (!e) return;
    if (e->kind == E_UNARY && e->op == T_AMP) {
        Expr *root = e->a;
        bool indexed = false; // `&x[i]` reaches through x, it does not expose x's own storage
        while (root->kind == E_FIELD || root->kind == E_INDEX) {
            if (root->kind == E_INDEX) indexed = true;
            root = root->a;
        }
        if (root->kind == E_IDENT) {
            map_put(&addr_taken, root->str, (void *)1);
            if (!indexed) map_put(&addr_direct, root->str, (void *)1);
        }
    }
    scan_expr(e->a);
    scan_expr(e->b);
    scan_expr(e->c);
    for (int i = 0; i < e->nargs; i++) scan_expr(e->args[i]);
}

static void scan_stmt(Stmt *s) {
    if (!s) return;
    scan_expr(s->e);
    scan_expr(s->e2);
    if (s->kind == S_ASM)
        for (int i = 0; i < s->asmst->nops; i++) scan_expr(s->asmst->ops[i].e);
    scan_stmt(s->body);
    scan_stmt(s->els);
    for (int i = 0; i < s->nstmts; i++) scan_stmt(s->stmts[i]);
}

static void gen_fn(Fn *f) {
    Decl *d = f->d;
    Type *ft = f->ty;
    tenv = f->env; // an instance of a generic: its type arguments, and where it came from
    cur_inst = f->inst;
    F = f->id >= 0 ? g_mod.funcs[f->id] : xalloc(sizeof(Func)); // trait: a definition check builds IR it drops
    cur = 0;
    terminated = true;
    scope = NULL;
    loop = NULL;
    fn_ret = ft->ret;
    loop_depth = defer_depth = 0;
    addr_taken = (Map){0};
    addr_direct = (Map){0};
    undef_reported = (Map){0};
    fn_failed = false;
    nonneg = (Map){0};
    for (int i = 0; i < d->nparams; i++) map_put(&nonneg, d->params[i].name, (void *)2);
    scan_nonneg(d->body);
    nchecked = ncold_fn = ncold_loop = 0;
    range_facts = NULL;
    for (int k = 0; k < NFAIL; k++) fail_tail[k] = -1;
    scan_stmt(d->body);

    cur_loc = d->loc;
    start_block(new_block());
    push_scope();
    int *params = xalloc(sizeof(int) * (size_t)(ft->nparams + 1));
    int np = 0;
    sret_reg = -1;
    if (is_agg(ft->ret)) params[np++] = sret_reg = new_vreg(CLS_GP);
    for (int i = 0; i < ft->nparams; i++) params[np++] = new_vreg(is_agg(ft->params[i]) ? CLS_GP : cls_of(ft->params[i]));
    INS(.op = OP_ENTRY, .args = params, .nargs = np);
    for (int i = 0; i < ft->nparams; i++) {
        Type *pt = ft->params[i];
        int preg = params[i + (sret_reg >= 0)];
        Var *v = declare_var(d->params[i].name, pt, false);
        if (is_agg(pt)) {
            v->m.base = preg; // the caller handed us a private copy
            slice_written(v, NULL);
        } else if (needs_memory(v->name, pt)) {
            v->m.slot = new_slot(type_size(pt), type_align(pt));
            INS(.op = OP_STORE, .m = v->m, .a = preg, .size = (uint8_t)type_size(pt));
        } else {
            v->in_reg = true;
            v->reg = preg;
        }
    }

    in_body = true;
    gen_block(d->body);
    in_body = false;
    if (fn_failed) return; // its IR is incomplete; it is never compiled further

    if (!terminated) {
        if (ft->ret->kind == TY_VOID) INS(.op = OP_RET);
        else if (cur_reachable()) error_at(d->loc, "function `%s` can reach its end without returning a value", f->name);
        else INS(.op = OP_RET);
    }
    terminated = true;
    cur_loc = d->loc;
    place_loop_stubs(0, -1);
    gen_fail_tails();
}

// ---------------------------------------------------------------- top level

// `key` (the key of `name`) must not be taken by another declaration. The one exception:
// a generic struct `S[T]` and a non-generic struct `S` may both exist (brackets tell them apart).
enum { NAME_OTHER, NAME_STRUCT, NAME_GENERIC_STRUCT };
static Map first_decl; // key -> the first declaration with that key (for "already defined")
static void check_free_name(const char *key, const char *name, Loc loc, int kind) {
    Type *t = map_get(&types, key);
    const char *at = strchr(key, '@');
    const char *gkey = at ? sfmt("%.*s[]%s", (int)(at - key), key, at) : sfmt("%s[]", key);
    Decl *g = map_get(&generics, gkey);
    bool clash = map_get(&fns, key) || map_get(&globals, key) || map_get(&consts, key) || map_get(&aliases, key) ||
                 map_get(&gfns, key);
    if (kind == NAME_GENERIC_STRUCT) clash = clash || g || (t && (t->kind != TY_STRUCT || map_get(&enum_decls, key)));
    else if (kind == NAME_STRUCT) clash = clash || t || (g && g->kind == D_ALIAS);
    else clash = clash || t || g;
    if (clash) {
        Decl *o = map_get(&first_decl, key);
        if (!o && g) o = g;
        if (o && o->loc.file && loc.file && strcmp(o->loc.file, loc.file) != 0)
            error_help("the other `%s` is declared at %s:%d; the names of a file imported without `as` are shared by the whole program",
                       name, o->loc.file, o->loc.line);
        error_at(loc, "`%s` is already defined", name);
    }
}

// The type of function `d` (its parameters and result, resolved in the current type arguments).
static Type *fn_signature(Decl *d) {
    Type *ft = new_type(TY_FN);
    ft->nparams = d->nparams;
    ft->params = xalloc(sizeof(Type *) * (size_t)d->nparams);
    for (int i = 0; i < d->nparams; i++) {
        ft->params[i] = resolve(d->params[i].tex);
        if (ft->params[i]->kind == TY_VOID)
            error_at(d->params[i].loc, "parameter `%s` cannot have type `void`", d->params[i].name);
        for (int j = 0; j < i; j++)
            if (strcmp(d->params[j].name, d->params[i].name) == 0)
                error_at(d->params[i].loc, "duplicate parameter `%s`", d->params[i].name);
    }
    ft->ret = d->tex ? resolve(d->tex) : ty_void;
    return ft;
}

// Is `d` outside the shared namespace (private, or in a file imported only with `as`)? Its
// symbol in the executable is then a local one: another file may use the same name.
static bool decl_scoped(Decl *d) { return d && d->unit && (d->priv || !d->unit->open); }

// Does the name of type `t` involve such a declaration?
static bool type_scoped(Type *t) {
    switch (t->kind) {
    case TY_STRUCT:
        if (decl_scoped(t->decl)) return true;
        if (t->env)
            for (int i = 0; i < t->env->n; i++)
                if (type_scoped(t->env->types[i])) return true;
        return false;
    case TY_PTR:
    case TY_SLICE:
    case TY_ARRAY: return type_scoped(t->elem);
    case TY_FN:
    case TY_CLOSURE:
        for (int i = 0; i < t->nparams; i++)
            if (type_scoped(t->params[i])) return true;
        return type_scoped(t->ret);
    case TY_TUPLE:
        for (int i = 0; i < t->nfields; i++)
            if (type_scoped(t->fields[i].ty)) return true;
        return false;
    default: return false;
    }
}

// Give function `f` its id's place in the module (its code is generated in step 6).
// `recv`: the struct of a method.
static void add_func(Fn *f, const char *symbol, Decl *d, Type *recv) {
    PUSH(fn_list, nfn_list, f);
    Func *fu = xalloc(sizeof *fu);
    fu->local = decl_scoped(d) || (recv && type_scoped(recv));
    if (f->env)
        for (int i = 0; i < f->env->n; i++) fu->local = fu->local || type_scoped(f->env->types[i]);
    fu->name = symbol;
    fu->id = f->id;
    fu->file = d->loc.file;
    fu->line = d->loc.line;
    PUSH(g_mod.funcs, g_mod.nfuncs, fu);
}

static const char *const builtin_type_names[] = {"void", "bool", "i8", "i16", "i32", "i64", "u8", "u16",
                                                "u32", "u64", "f32", "f64", "isize", "usize"};

static void check_tparams(Decl *d) {
    for (int i = 0; i < d->ntparams; i++) {
        for (size_t k = 0; k < sizeof builtin_type_names / sizeof *builtin_type_names; k++)
            if (strcmp(d->tparams[i], builtin_type_names[k]) == 0)
                error_at(d->loc, "`%s` is a built-in type and cannot be the name of a type parameter%s", d->tparams[i],
                         d->recv_generic && i < d->nrecv_tparams
                             ? " (a method cannot be declared for one instance: write the struct's parameters, `fn S[T].name`)"
                             : "");
        for (int j = 0; j < i; j++)
            if (strcmp(d->tparams[i], d->tparams[j]) == 0) error_at(d->loc, "duplicate type parameter `%s`", d->tparams[i]);
    }
}

// A generic function or method: registered as a template, instantiated when used.
static void declare_generic_fn(Decl *d) {
    if (d->owner) { // trait: a method of an impl for a generic type
        declare_impl_generic_fn(d);
        return;
    }
    check_tparams(d);
    const char *dot = strchr(d->name, '.');
    if (!dot) {
        if (strcmp(d->name, "main") == 0) error_at(d->loc, "`main` cannot be generic");
        check_free_name(d->key, d->name, d->loc, NAME_OTHER);
        map_put(&gfns, d->key, d);
        return;
    }
    const char *sname = xstrndup(d->name, (size_t)(dot - d->name));
    Decl *sd;
    if (d->recv_generic) {
        sd = lookup(&generics, sfmt("%s[]", sname), d->loc);
        if (!sd || (sd->kind != D_STRUCT && sd->kind != D_ENUM)) {
            if (lookup(&types, sname, d->loc)) error_at(d->loc, "struct `%s` is not generic: write `fn %s.%s`", sname, sname, dot + 1);
            error_at(d->loc, "`%s` is not a generic struct type", sname);
        }
        const char *what = sd->kind == D_ENUM ? "enum" : "struct";
        if (sd->ntparams != d->nrecv_tparams)
            error_at(d->loc, "%s `%s` has %d type parameter%s, the method names %d", what, sname, sd->ntparams,
                     sd->ntparams == 1 ? "" : "s", d->nrecv_tparams);
        for (int i = 0; i < sd->nparams; i++)
            if (strcmp(sd->params[i].name, dot + 1) == 0)
                error_at(d->loc, "struct `%s` already has a field named `%s`", sname, dot + 1);
        if (sd->kind == D_ENUM)
            for (int i = 0; i < sd->nmembers; i++)
                if (strcmp(sd->members[i], dot + 1) == 0)
                    error_at(d->loc, "enum `%s` already has a variant named `%s`", sname, dot + 1);
    } else {
        Type *recv = lookup(&types, sname, d->loc);
        if (!recv || recv->kind != TY_STRUCT) error_at(d->loc, "`%s` is not a struct type", sname);
        if (find_field(recv, dot + 1) >= 0)
            error_at(d->loc, "struct `%s` already has a field named `%s`", recv->name, dot + 1);
        if (recv->sum && variant_index(recv, dot + 1) >= 0)
            error_at(d->loc, "enum `%s` already has a variant named `%s`", recv->name, dot + 1);
        sd = recv->decl;
        d->key = sfmt("%s.%s", recv->key, dot + 1);
        if (map_get(&fns, d->key) || map_get(&gmethods, d->key)) error_at(d->loc, "function `%s` is already defined", d->name);
        map_put(&gmethods, d->key, d);
        return;
    }
    d->key = sfmt("%s.%s", sd->key, dot + 1);
    if (map_get(&gmethods, d->key)) error_at(d->loc, "function `%s` is already defined", d->name);
    map_put(&gmethods, d->key, d);
}

static void declare_fn(Decl *d) {
    if (d->ntparams) {
        declare_generic_fn(d);
        return;
    }
    if (d->owner) { // trait: a method of an impl
        declare_impl_fn(d);
        return;
    }
    Type *ft = fn_signature(d);

    const char *dot = strchr(d->name, '.');
    Type *recv = NULL;
    if (dot) {
        const char *sname = xstrndup(d->name, (size_t)(dot - d->name));
        recv = lookup(&types, sname, d->loc);
        if (!recv || recv->kind != TY_STRUCT) {
            if (lookup(&generics, sfmt("%s[]", sname), d->loc))
                error_at(d->loc, "methods of the generic struct `%s` are declared as `fn %s[T].%s(...)`", sname, sname, dot + 1);
            error_at(d->loc, "`%.*s` is not a struct type", (int)(dot - d->name), d->name);
        }
        d->name = sfmt("%s.%s", recv->name, dot + 1); // written through an alias: file it under the struct
        dot = strchr(d->name, '.');
        d->key = sfmt("%s.%s", recv->key, dot + 1);
    }
    if (map_get(&fns, d->key) || (recv && map_get(&gmethods, d->key))) error_at(d->loc, "function `%s` is already defined", d->name);
    if (!recv) check_free_name(d->key, d->name, d->loc, NAME_OTHER);
    if (recv && find_field(recv, dot + 1) >= 0)
        error_at(d->loc, "struct `%s` already has a field named `%s`", recv->name, dot + 1);
    if (recv && recv->sum && variant_index(recv, dot + 1) >= 0)
        error_at(d->loc, "enum `%s` already has a variant named `%s`", recv->name, dot + 1);
    if (strcmp(d->name, "main") == 0) {
        bool ok = ft->ret->kind == TY_VOID || type_eq(ft->ret, ty_i64) || type_eq(ft->ret, ty_i32);
        if (ft->nparams == 2)
            ok = ok && type_eq(ft->params[0], ty_i64) && type_eq(ft->params[1], ptr_to(ptr_to(ty_u8)));
        else if (ft->nparams != 0) ok = false;
        if (!ok)
            error_at(d->loc, "`main` must be `fn main()` or `fn main(argc: i64, argv: **u8)`, returning nothing or an integer exit code");
        if (d->priv) error_at(d->loc, "`main` cannot be private");
    }

    Fn *f = xalloc(sizeof *f);
    *f = (Fn){d->name, ft, d, nfn_list, NULL, NULL};
    map_put(&fns, d->key, f);
    add_func(f, d->name, d, recv);
}

static void put_le(uint8_t *p, uint64_t v, int n) {
    for (int i = 0; i < n; i++) p[i] = (uint8_t)(v >> (8 * i));
}

// Write the constant initializer `e` of type `t` into buf[off...] of data symbol `sym`.
// Evaluate a scalar initializer with exactly the typed constant folding that ordinary code
// gets (wrapping at the declared width, unsigned division and shifts, f32 rounding, range
// checks on literals). Returns false if the expression needs any run-time computation.
static bool const_scalar(Expr *e, Type *t, Val *out) {
    static Func scratch;
    Func *saved_f = F;
    int saved_cur = cur;
    bool saved_term = terminated;
    Scope *saved_scope = scope;
    Loop *saved_loop = loop;
    Loc saved_loc = cur_loc;
    memset(&scratch, 0, sizeof scratch);
    bool saved_body = in_body;
    F = &scratch, terminated = true, scope = NULL, loop = NULL, in_body = false;
    Val v = coerce(gen_expr(e, t), t, e->loc, "initializer");
    in_body = saved_body;
    bool emitted = scratch.nblocks > 0; // anything emitted means it was not a constant
    F = saved_f, cur = saved_cur, terminated = saved_term, scope = saved_scope, loop = saved_loop, cur_loc = saved_loc;
    *out = v;
    return !emitted && (v.k == VK_IMM || v.k == VK_FIMM);
}

// The function a global initializer names: `f`, `Type.f`, `mod.f`, `mod.Type.f`, `f[T]`.
static Fn *const_fn(Expr *e) {
    if (e->kind == E_IDENT) return lookup(&fns, e->str, e->loc);
    if (e->kind == E_INDEX) {
        Decl *g = generic_fn_named(e->a);
        return g ? explicit_instance(e, g) : NULL;
    }
    if (e->kind != E_FIELD) return NULL;
    if (alias_unit(e->a)) {
        Decl *d = qual_decl(e->a->str, e->str, false, e->loc);
        return d->kind == D_FN && !d->ntparams ? map_get(&fns, d->key) : NULL;
    }
    Type *nt = type_named_by(e->a);
    Decl *tmpl;
    return nt && nt->kind == TY_STRUCT ? find_method(nt, e->str, e->loc, &tmpl) : NULL;
}

// Is the literal `e` one of struct type `t` (without reporting anything if not)?
static bool struct_lit_is(Expr *e, Type *t) {
    if (e->tex) return resolve(e->tex) == t;
    if (lookup(&types, e->str, e->loc) == t) return true;
    return t->env && lookup(&generics, sfmt("%s[]", e->str), e->loc) == t->decl;
}

static void const_init(Expr *e, Type *t, int sym, uint8_t *buf, int64_t off) {
    Val cv;
    if (e->kind == E_IDENT || (e->kind == E_FIELD && alias_unit(e->a))) { // look through named constants
        Decl *c = const_named(e);
        if (c && (is_agg(t) || is_ptrlike(t))) {
            const_init(c->init, t, sym, buf, off);
            return;
        }
    }
    DataReloc dr = {sym, off, -1, -1, 0};
    switch (t->kind) {
    case TY_INT:
        if (const_scalar(e, t, &cv) && cv.k == VK_IMM) {
            put_le(buf + off, (uint64_t)cv.imm, t->bits / 8);
            return;
        }
        break;
    case TY_FLOAT:
        if (const_scalar(e, t, &cv) && cv.k == VK_FIMM) {
            double d = cv.fimm;
            float f = (float)d;
            memcpy(buf + off, t->bits == 32 ? (void *)&f : (void *)&d, (size_t)(t->bits / 8));
            return;
        }
        break;
    case TY_BOOL:
        if (const_scalar(e, t, &cv) && cv.k == VK_IMM) {
            buf[off] = (uint8_t)cv.imm;
            return;
        }
        break;
    case TY_PTR:
        if (e->kind == E_NULL) return;
        if (e->kind == E_STR && (t->elem->kind == TY_VOID || (t->elem->kind == TY_INT && t->elem->bits == 8))) {
            dr.target_sym = str_sym(e->str, e->slen);
            PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
            return;
        }
        if (e->kind == E_UNARY && e->op == T_AMP && (e->a->kind == E_IDENT || qual_var(e->a))) {
            Var *g = e->a->kind == E_IDENT ? lookup(&globals, e->a->str, e->a->loc) : qual_var(e->a);
            if (g && (type_eq(g->ty, t->elem) || ptr_compatible(ptr_to(g->ty), t))) {
                dr.target_sym = g->m.sym;
                PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
                return;
            }
        }
        break;
    case TY_FN:
        if (e->kind == E_NULL) return;
        if (e->kind == E_CLOSURE && clos_const_init(e, t, sym, buf, off)) return; // a function literal
        if (e->kind == E_IDENT || (e->kind == E_UNARY && e->op == T_AMP && e->a->kind == E_IDENT) ||
            (e->kind == E_FIELD && e->a->kind == E_IDENT)) {
            Fn *f = const_fn(e->kind == E_UNARY ? e->a : e);
            if (f && type_eq(f->ty, t)) {
                dr.target_fn = f->id;
                PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
                return;
            }
        }
        break;
    case TY_SLICE: {
        // a string, `&array`, or `array[lo..hi]` with constant bounds, of a global array
        if (e->kind == E_STR && type_eq(t->elem, ty_u8)) {
            dr.target_sym = str_sym(e->str, e->slen);
            PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
            put_le(buf + off + 8, (uint64_t)e->slen, 8);
            return;
        }
        Expr *arr = e->kind == E_UNARY && e->op == T_AMP ? e->a : e->kind == E_SLICE ? e->a : NULL;
        Var *g = arr && arr->kind == E_IDENT ? lookup(&globals, arr->str, arr->loc) : arr ? qual_var(arr) : NULL;
        if (g && g->ty->kind == TY_ARRAY && type_eq(g->ty->elem, t->elem)) {
            int64_t lo = 0, hi = g->ty->len;
            if (e->kind == E_SLICE) {
                if (e->b) lo = const_int(e->b, "the slice start in a global initializer");
                if (e->c) hi = const_int(e->c, "the slice end in a global initializer");
                if (lo < 0 || lo > hi || hi > g->ty->len)
                    error_at(e->loc, "slice [%lld..%lld] is out of range for an array of length %lld", (long long)lo,
                             (long long)hi, (long long)g->ty->len);
            }
            dr.target_sym = g->m.sym;
            dr.addend = lo * type_size(t->elem);
            PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
            put_le(buf + off + 8, (uint64_t)(hi - lo), 8);
            return;
        }
        break;
    }
    case TY_ARRAY:
        if (e->kind == E_ARRAY_LIT) {
            if (e->nargs > t->len) error_at(e->loc, "too many elements: array has length %lld", (long long)t->len);
            for (int i = 0; i < e->nargs; i++) const_init(e->args[i], t->elem, sym, buf, off + i * type_size(t->elem));
            return;
        }
        break;
    case TY_TUPLE:
    case TY_CLOSURE:
        if (clos_const_init(e, t, sym, buf, off)) return;
        break;
    case TY_STRUCT:
        if (t->sum) {
            if (const_variant(e, t, sym, buf, off)) return;
            break;
        }
        if (e->kind == E_STRUCT_LIT && struct_lit_is(e, t)) {
            if (t->decl && t->decl->is_union && e->nargs > 1) error_at(e->args[1]->loc, "a union literal sets at most one field");
            for (int i = 0; i < e->nargs; i++) {
                int fi = find_field(t, e->names[i]);
                if (fi < 0)
                    unknown_member(e->args[i]->loc, t, NULL, e->names[i],
                                   sfmt("struct `%s` has no field `%s`", t->name, e->names[i]));
                const_init(e->args[i], t->fields[fi].ty, sym, buf, off + t->fields[fi].offset);
            }
            return;
        }
        break;
    default: break;
    }
    error_at(e->loc, "initializer is not a compile-time constant of type `%s`", type_str(t));
}

// gen_module, step 1 for one declaration: the name of a type, constant or alias.
static void declare_name(Decl *d) {
    if (d->ntparams && (d->kind == D_STRUCT || d->kind == D_ALIAS || d->kind == D_ENUM)) { // Name[T]: a template
        check_tparams(d);
        check_free_name(decl_key_of(d, d->name), d->name, d->loc,
                        d->kind != D_ALIAS ? NAME_GENERIC_STRUCT : NAME_OTHER);
        map_put(&generics, d->key, d);
    } else if (d->kind == D_STRUCT || (d->kind == D_ENUM && d->sum)) { // a struct, or an enum with payloads
        check_free_name(d->key, d->name, d->loc, NAME_STRUCT);
        Type *t = new_type(TY_STRUCT);
        t->name = d->name;
        t->key = d->key;
        t->decl = d;
        t->sum = d->kind == D_ENUM;
        map_put(&types, d->key, t);
        PUSH(all_structs, nall_structs, t);
    } else if (d->kind == D_ENUM) {
        check_free_name(d->key, d->name, d->loc, NAME_OTHER);
        map_put(&types, d->key, ty_i32);
        map_put(&enum_decls, d->key, d);
    } else if (d->kind == D_CONST) {
        check_free_name(d->key, d->name, d->loc, NAME_OTHER);
        map_put(&consts, d->key, d);
    } else if (d->kind == D_ALIAS) {
        check_free_name(d->key, d->name, d->loc, NAME_OTHER);
        map_put(&aliases, d->key, d);
    }
}

// Step 2: the values of an enum's members.
static void declare_members(Decl *d) {
    int64_t nextv = 0;
    for (int j = 0; j < d->nmembers; j++) {
        if (d->member_vals[j]) nextv = const_int(d->member_vals[j], "enum value");
        const char *key = sfmt("%s.%s", d->key, d->members[j]);
        if (map_get(&enum_vals, key)) error_at(d->loc, "duplicate enum member `%s.%s`", d->name, d->members[j]);
        int64_t *box = xalloc(sizeof *box);
        *box = nextv++;
        map_put(&enum_vals, key, box);
    }
}

// Step 5: a global variable's type and storage ...
static void declare_global(Decl *d) {
    check_free_name(d->key, d->name, d->loc, NAME_OTHER);
    Type *t;
    CV cv;
    if (d->tex) t = resolve(d->tex);
    else if (d->init->kind == E_STR) t = ptr_to(ty_u8);
    else if (const_eval(d->init, &cv)) t = cv.kind == 0 ? ty_i64 : cv.kind == 1 ? ty_f64 : ty_bool;
    else error_at(d->loc, "cannot infer the type of global `%s`; add a type annotation", d->name);
    if (t->kind == TY_VOID) error_at(d->loc, "global `%s` cannot have type `void`", d->name);
    bool zero = !d->init || d->init->kind == E_UNDEF;
    int64_t al = type_align(t);
    if (is_agg(t) && type_size(t) >= 16 && al < 16) al = 16;
    if (d->align_e) {
        int64_t req = align_value(d->align_e);
        if (req < type_align(t))
            error_at(d->align_e->loc, "`align(%lld)` is less than the natural alignment of `%s` (%lld)", (long long)req,
                     type_str(t), (long long)type_align(t));
        if (req > al) al = req;
    }
    Var *v = xalloc(sizeof *v);
    v->name = d->name;
    v->ty = t;
    v->mut = true;
    v->m = NOMEM;
    v->m.sym = add_sym(d->name, zero ? SEC_BSS : SEC_DATA, type_size(t), al, NULL);
    g_mod.syms[v->m.sym].local = decl_scoped(d);
    map_put(&globals, d->key, v);
}

// ... and its initial value.
static void init_global(Decl *d) {
    Var *v = map_get(&globals, d->key);
    uint8_t *buf = xalloc((size_t)type_size(v->ty) + 8);
    const_init(d->init, v->ty, v->m.sym, buf, 0);
    g_mod.syms[v->m.sym].bytes = buf;
}

static void poison(const char *name) { map_put(&poisoned, name, (void *)1); }

// The notes after an error in the code of a generic instance: where it was instantiated,
// and so on back to ordinary code (a long chain shows its 5 innermost and 3 outermost steps).
static const char *inst_notes(void) {
    if (!cur_inst) return NULL;
    StrBuf sb = {0};
    int n = 0;
    for (Inst *in = cur_inst; in; in = in->parent) n++;
    int i = 0;
    for (Inst *in = cur_inst; in; in = in->parent, i++) {
        if (n > 8 && i == 5) sb_printf(&sb, "      = note: ... %d more ...\n", n - 8);
        if (n > 8 && i >= 5 && i < n - 3) continue;
        if (in->def_check) sb_printf(&sb, "      = note: in `%s`, checked for any %s\n", in->name, in->def_check); // trait
        else sb_printf(&sb, "      = note: in `%s`, instantiated at %s:%d:%d\n", in->name, in->at.file, in->at.line, in->at.col);
    }
    return sb.s;
}

void gen_module(Program *prog) {
    errors_finish(); // after syntax errors the program is not checked any further
    g_err_same_line = false;
    g_prog = prog;
    ty_void = prim("void", TY_VOID, 0, false);
    ty_bool = prim("bool", TY_BOOL, 8, false);
    ty_i8 = prim("i8", TY_INT, 8, true);
    ty_i16 = prim("i16", TY_INT, 16, true);
    ty_i32 = prim("i32", TY_INT, 32, true);
    ty_i64 = prim("i64", TY_INT, 64, true);
    ty_u8 = prim("u8", TY_INT, 8, false);
    ty_u16 = prim("u16", TY_INT, 16, false);
    ty_u32 = prim("u32", TY_INT, 32, false);
    ty_u64 = prim("u64", TY_INT, 64, false);
    ty_f32 = prim("f32", TY_FLOAT, 32, true);
    ty_f64 = prim("f64", TY_FLOAT, 64, true);
    map_put(&types, "isize", ty_i64);
    map_put(&types, "usize", ty_u64);
    (void)ty_i8, (void)ty_i16, (void)ty_u16, (void)ty_u32, (void)ty_f32;
    g_error_notes = inst_notes;

    // 0. files and the keys of their names
    for (int i = 0; i < prog->nunits; i++) map_put(&units_by_file, prog->units[i]->file, prog->units[i]);
    for (int i = 0; i < prog->nunits; i++) prog->units[i]->scoped = !prog->units[i]->open;
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->priv && d->unit) d->unit->scoped = true;
    }
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (trait_decl_key(d)) continue; // trait: traits and impls (traits have their own namespace)
        bool generic_type = d->ntparams && (d->kind == D_STRUCT || d->kind == D_ALIAS || d->kind == D_ENUM);
        const char *ename = generic_type ? sfmt("%s[]", d->name) : d->name;
        d->key = strchr(d->name, '.') ? d->name : decl_key_of(d, ename); // (methods get theirs in step 4)
        if (d->unit && !strchr(d->name, '.')) map_put(d->priv ? &d->unit->privs : &d->unit->exports, ename, d);
        const char *bkey = strchr(d->name, '.') ? NULL : decl_key_of(d, d->name);
        if (bkey && !map_get(&first_decl, bkey)) map_put(&first_decl, bkey, d);
    }
    for (int i = 0; i < prog->nunits; i++) { // an alias may not hide a name of its own file
        Unit *u = prog->units[i];
        for (int j = 0; j < u->aliases.cap; j++) {
            const char *a = u->aliases.keys[j];
            if (!a) continue;
            Decl *d = map_get(&u->exports, a);
            if (!d) d = map_get(&u->privs, a);
            if (d) GUARDED(error_at(*(Loc *)map_get(&u->alias_locs, a), "module name `%s` is already the name of a declaration in this file (line %d)", a, d->loc.line), {});
        }
    }

    // 1. type names and constants
    for (int i = 0; i < prog->n; i++) GUARDED(declare_name(prog->decls[i]), {});
    trait_steps(1); // trait: the traits
    // 2. enum members
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind == D_ENUM && !d->sum) GUARDED(declare_members(d), poison(d->key));
    }
    // type aliases (after the enums, whose members an alias can take over)
    for (int i = 0; i < prog->n; i++)
        if (prog->decls[i]->kind == D_ALIAS && !prog->decls[i]->ntparams)
            GUARDED(resolve_alias(prog->decls[i]), poison(prog->decls[i]->key));
    // 3. struct layouts
    for (int i = 0; i < prog->n; i++)
        if ((prog->decls[i]->kind == D_STRUCT || (prog->decls[i]->kind == D_ENUM && prog->decls[i]->sum)) &&
            !prog->decls[i]->ntparams) {
            Type *t = map_get(&types, prog->decls[i]->key);
            if (t && t->kind == TY_STRUCT && t->decl == prog->decls[i] && !t->broken) GUARDED(type_size(t), {});
        }
    trait_steps(3); // trait: the impls
    // 4. function signatures
    for (int i = 0; i < prog->n; i++)
        if (prog->decls[i]->kind == D_FN) GUARDED(declare_fn(prog->decls[i]), poison(prog->decls[i]->key));
    trait_steps(4); // trait: each impl gets the methods it does not write (existing, default, derived)
    // 5. globals
    for (int i = 0; i < prog->n; i++)
        if (prog->decls[i]->kind == D_VAR) GUARDED(declare_global(prog->decls[i]), poison(prog->decls[i]->key));
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind != D_VAR || !d->init || d->init->kind == E_UNDEF || !map_get(&globals, d->key)) continue;
        GUARDED(init_global(d), poison(d->key));
    }
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind == D_CONST)
            GUARDED(if (!is_const_expr(d->init))
                        error_at(d->init->loc, "`const` initializer must be a compile-time constant expression"),
                    {});
    }
    // the runtime's handlers for failed checks (std/core); without them a check fails with raw system calls
    static const char *const fail_fn_names[NFAIL] = {"rt_index_fail", "rt_slice_fail", "rt_assert_fail"};
    static const char *const fail_var_names[4] = {"rt_fail_a", "rt_fail_b", "rt_fail_c", "rt_fail_line"};
    have_rt = true;
    for (int k = 0; k < NFAIL; k++) {
        Fn *f = fail_fns[k] = map_get(&fns, fail_fn_names[k]);
        if (!f || f->ty->nparams != 1 || !type_eq(f->ty->params[0], ptr_to(ty_u8)) || f->ty->ret->kind != TY_VOID)
            have_rt = false;
    }
    for (int k = 0; k < 4; k++) {
        fail_vars[k] = map_get(&globals, fail_var_names[k]);
        if (!fail_vars[k] || !type_eq(fail_vars[k]->ty, ty_i64)) have_rt = false;
    }
    trait_steps(6); // trait: definition checks of generics with bounds
    // 6. function bodies
    for (int i = 0; i < nfn_list; i++)
        if (!is_clos_fn(fn_list[i]->id)) GUARDED(gen_fn(fn_list[i]), {}); // (closures are compiled where they are written)
    errors_finish();

    Fn *mainf = map_get(&fns, "main"), *exitf = map_get(&fns, "exit");
    g_mod.main_fn = mainf ? mainf->id : -1;
    g_mod.main_returns_value = mainf && mainf->ty->ret->kind != TY_VOID;
    g_mod.exit_fn = exitf && exitf->ty->nparams == 1 && type_eq(exitf->ty->params[0], ty_i64) ? exitf->id : -1;
    // optional: the runtime may ask the entry stub for the initial stack pointer (argc, argv, envp)
    Var *sp = map_get(&globals, "rt_entry_sp");
    g_mod.entry_sp_sym = sp && type_eq(sp->ty, ptr_to(ty_i64)) ? sp->m.sym : -1;
}

// ---------------------------------------------------------------- inline assembly
//
// `asm ARCH (operands) { "text" ... }`: the operands are checked and evaluated here, the text is
// assembled once with stand-in registers to report mistakes (asm_check), and the block becomes
// OP_ASM (inputs in args) followed by one OP_ASMOUT per output; the outputs are then stored into
// their places. A block for the other architecture is checked the same way but compiled into
// unreachable code, so it costs nothing.

// Does the asm statement write the variable `name`?
static bool asm_assigns(Stmt *s, const char *name) {
    for (int i = 0; i < s->asmst->nops; i++) {
        AsmOpnd *o = &s->asmst->ops[i];
        if ((o->dir == AD_OUT || o->dir == AD_INOUT) && o->e->kind == E_IDENT && strcmp(o->e->str, name) == 0) return true;
    }
    return false;
}

static void gen_asm(Stmt *s) {
    AsmStmt *a = s->asmst;
    int arch = strcmp(a->arch_name, "x86_64") == 0 ? ARCH_X86_64 : strcmp(a->arch_name, "aarch64") == 0 ? ARCH_AARCH64 : -1;
    if (arch < 0) {
        if (strcmp(a->arch_name, "arm64") == 0) error_help("the architecture is called `aarch64` here");
        else if (strcmp(a->arch_name, "x64") == 0 || strcmp(a->arch_name, "amd64") == 0) error_help("the architecture is called `x86_64` here");
        error_at(a->arch_loc, "unknown architecture `%s` after `asm` (expected `x86_64` or `aarch64`)", a->arch_name);
    }
    bool selected = arch == g_target_arch;
    AsmBlock ab = {.arch = arch};
    Place *places = xalloc(sizeof(Place) * (size_t)(a->nops + 1));
    Type **tys = xalloc(sizeof(Type *) * (size_t)(a->nops + 1));
    int *args = xalloc(sizeof(int) * (size_t)(a->nops + 1));
    int nargs = 0;
    bool mem_clobber = false;
    Loc nomem_loc = {0};
    int after = -1;
    if (!selected) { // checked like real code, but never run
        after = new_block();
        jump(after);
    }
    // registers: operands and clobbers (packed masks: GP bits 0-31, FP bits 32-63)
    uint64_t in_regs = 0, out_regs = 0, clob_regs = 0;
#define RBITP(cls, r) ((uint64_t)1 << ((r) + ((cls) == CLS_FP ? 32 : 0)))
    for (int i = 0; i < a->nops; i++) {
        AsmOpnd *o = &a->ops[i];
        if (o->dir == AD_NOMEM) {
            if (ab.nomem) error_at(o->loc, "`nomem` is given twice");
            ab.nomem = true;
            nomem_loc = o->loc;
            continue;
        }
        if (o->dir == AD_CLOBBER) {
            for (int k = 0; k < o->nclobbers; k++) {
                const char *n = o->clobbers[k];
                if (strcmp(n, "memory") == 0) {
                    mem_clobber = true;
                    continue;
                }
                if (strcmp(n, "flags") == 0 || strcmp(n, "cc") == 0) continue;
                int cls, reg;
                if (!asm_register(arch, n, &cls, &reg))
                    error_at(o->clob_locs[k], "unknown register `%s` for %s (or `memory`, `flags`)", n, a->arch_name);
                if (arch == ARCH_AARCH64 && cls == CLS_GP && reg == 30) {
                    ab.clobbers_lr = true;
                    continue;
                }
                const char *why = asm_reg_reserved(arch, cls, reg);
                if (why) error_at(o->clob_locs[k], "`%s` cannot be clobbered: %s", n, why);
                if (clob_regs & RBITP(cls, reg)) error_at(o->clob_locs[k], "`%s` is clobbered twice", n);
                clob_regs |= RBITP(cls, reg);
            }
            continue;
        }
        AsmOp op = {.dir = (uint8_t)o->dir, .fixed = AK_CLASS, .in_idx = -1, .out_idx = -1, .loc = o->loc};
        op.name = o->name ? o->name : o->e->kind == E_IDENT ? o->e->str : NULL;
        for (int k = 0; k < ab.nops && op.name; k++)
            if (ab.ops[k].name && strcmp(ab.ops[k].name, op.name) == 0)
                error_at(o->loc, "two operands are called `%s`; name one of them with `name = ...`", op.name);
        if (o->dir == AD_CONST) {
            CV cv;
            if (!const_eval(o->e, &cv) || cv.kind != 0) error_at(o->e->loc, "a `const` operand must be a compile-time integer");
            op.cval = cv.i;
            PUSH(ab.ops, ab.nops, op);
            continue;
        }
        // where: reg, freg or a register name
        int wcls = -1;
        if (strcmp(o->where, "reg") == 0) wcls = CLS_GP;
        else if (strcmp(o->where, "freg") == 0) wcls = CLS_FP;
        else {
            int reg;
            if (!asm_register(arch, o->where, &wcls, &reg)) {
                error_help("write `reg` (the compiler picks an integer register), `freg` (a float register) or a register name");
                error_at(o->where_loc, "unknown register `%s` for %s", o->where, a->arch_name);
            }
            const char *why = asm_reg_reserved(arch, wcls, reg);
            if (arch == ARCH_AARCH64 && wcls == CLS_GP && reg == 30) why = "it is the link register (it may only be clobbered)";
            if (why) error_at(o->where_loc, "`%s` cannot be an operand: %s", o->where, why);
            op.fixed = reg;
        }
        op.cls = (uint8_t)wcls;
        // the value
        Type *ty;
        if (o->dir == AD_IN) {
            Val v = gen_expr(o->e, wcls == CLS_FP ? NULL : NULL);
            ty = v.ty;
            if (ty->kind != TY_INT && ty->kind != TY_BOOL && ty->kind != TY_FLOAT && !is_ptrlike(ty))
                error_at(o->e->loc, "an asm operand must be an integer, bool, pointer, function or float, not `%s`", type_str(ty));
            if ((ty->kind == TY_FLOAT) != (wcls == CLS_FP))
                error_at(o->e->loc, "`%s` needs %s register (`%s`), not `%s`", type_str(ty),
                         ty->kind == TY_FLOAT ? "a float" : "an integer", ty->kind == TY_FLOAT ? "freg" : "reg", o->where);
            op.in_idx = nargs;
            args[nargs++] = val_reg(v);
        } else {
            Place p = gen_place(o->e);
            if (p.slice_part) error_at(o->e->loc, "the `len` and `ptr` of a slice are read-only");
            if (!p.mut) error_at(o->e->loc, "an asm output must be assignable (a `var`, a field or element of one, or memory through a pointer)");
            ty = p.ty;
            if (ty->kind != TY_INT && ty->kind != TY_BOOL && ty->kind != TY_FLOAT && !is_ptrlike(ty))
                error_at(o->e->loc, "an asm operand must be an integer, bool, pointer, function or float, not `%s`", type_str(ty));
            if ((ty->kind == TY_FLOAT) != (wcls == CLS_FP))
                error_at(o->e->loc, "`%s` needs %s register (`%s`), not `%s`", type_str(ty),
                         ty->kind == TY_FLOAT ? "a float" : "an integer", ty->kind == TY_FLOAT ? "freg" : "reg", o->where);
            places[ab.nops] = p;
            if (o->dir == AD_INOUT) {
                op.in_idx = nargs;
                args[nargs++] = val_reg(stable(place_val(p, o->e->loc)));
            }
            op.out_idx = ab.nout++;
        }
        tys[ab.nops] = ty;
        op.size = (uint8_t)type_size(ty);
        op.sign = tsign(ty);
        op.is_bool = ty->kind == TY_BOOL;
        if (op.fixed != AK_CLASS) {
            uint64_t bit = RBITP(wcls, op.fixed);
            if (op.dir != AD_OUT) {
                if (in_regs & bit) error_at(o->where_loc, "two inputs are in `%s`", o->where);
                in_regs |= bit;
            }
            if (op.dir != AD_IN) {
                if (out_regs & bit) error_at(o->where_loc, "two outputs are in `%s`", o->where);
                out_regs |= bit;
            }
        }
        PUSH(ab.ops, ab.nops, op);
    }
    if (ab.nomem && mem_clobber) error_at(nomem_loc, "`nomem` contradicts `clobber(memory)`");
    // (a clobber may also name an operand's register: every fixed register counts as destroyed anyway)
    ab.fixed_mask = in_regs | out_regs | clob_regs;
    ab.nin = nargs;
#undef RBITP
    // the text: one AsmLine per line of each string
    for (int i = 0; i < a->nstrs; i++) {
        Expr *e = a->strs[i];
        int start = 0;
        for (int j = 0; j <= e->slen; j++)
            if (j == e->slen || e->str[j] == '\n') {
                AsmLine ln = {e->str + start, j - start, e->loc, e->raw, start};
                PUSH(ab.lines, ab.nlines, ln);
                start = j + 1;
            }
    }
    asm_check(&ab);
    if (!selected) {
        start_block(after);
        return;
    }
    PUSH(g_mod.asms, g_mod.nasms, ab);
    INS(.op = OP_ASM, .imm = g_mod.nasms - 1, .args = args, .nargs = nargs);
    int *outs = xalloc(sizeof(int) * (size_t)(ab.nout + 1));
    for (int k = 0; k < ab.nout; k++) {
        int i = 0;
        while (ab.ops[i].out_idx != k) i++;
        outs[k] = new_vreg(ab.ops[i].cls);
        INS(.op = OP_ASMOUT, .dst = outs[k], .imm = k);
    }
    for (int i = 0; i < ab.nops; i++) {
        AsmOp *op = &ab.ops[i];
        if (op->out_idx < 0) continue;
        Val v = v_reg(tys[i], outs[op->out_idx]);
        if (tys[i]->kind == TY_BOOL) { // keep only the low byte
            int d = new_vreg(CLS_GP);
            INS(.op = OP_EXT, .dst = d, .a = v.reg, .size = 1, .sign = false);
            v = v_reg(tys[i], d);
        } else {
            v = normalize(v);
        }
        store(places[i], v);
    }
}

// alignof(T) and offsetof(T, field), when `e` is a call of one of them (and no function of that
// name hides it): their value, a compile-time constant.
static bool layout_builtin(Expr *e, int64_t *out) {
    if (e->kind != E_CALL || e->a->kind != E_IDENT) return false;
    const char *name = e->a->str;
    bool off = strcmp(name, "offsetof") == 0;
    if (!off && strcmp(name, "alignof") != 0) return false;
    if (lookup(&fns, name, e->a->loc) || lookup(&gfns, name, e->a->loc) || (F && find_var(name, e->a->loc))) return false;
    if (e->nargs != (off ? 2 : 1))
        error_at(e->loc, off ? "`offsetof` takes a struct type and a field name" : "`alignof` takes one argument, a type");
    TypeExpr *te = expr_to_type(e->args[0]);
    if (!te) error_at(e->args[0]->loc, "`%s` needs a type here", name);
    Type *t = resolve(te);
    if (t->kind == TY_VOID) error_at(e->args[0]->loc, "`void` has no %s", off ? "fields" : "alignment");
    if (!off) {
        *out = type_align(t);
        return true;
    }
    if (t->kind != TY_STRUCT) error_at(e->args[0]->loc, "`offsetof` needs a struct or union type, found `%s`", type_str(t));
    if (e->args[1]->kind != E_IDENT) error_at(e->args[1]->loc, "the second argument of `offsetof` is a field name");
    int fi = find_field(t, e->args[1]->str);
    if (fi < 0)
        unknown_member(e->args[1]->loc, t, NULL, e->args[1]->str,
                       sfmt("%s `%s` has no field `%s`", t->decl && t->decl->is_union ? "union" : "struct", t->name, e->args[1]->str));
    *out = t->fields[fi].offset;
    return true;
}
