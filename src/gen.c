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

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

Module g_mod;
int g_target_os;

// ---------------------------------------------------------------- types

typedef enum { TY_VOID, TY_BOOL, TY_INT, TY_FLOAT, TY_PTR, TY_ARRAY, TY_STRUCT, TY_FN } TypeKind;

typedef struct Type Type;

typedef struct {
    const char *name;
    Type *ty;
    int64_t offset;
} Field;

struct Type {
    TypeKind kind;
    int bits;  // TY_INT, TY_FLOAT
    bool sign; // TY_INT
    Type *elem;  // TY_PTR, TY_ARRAY
    int64_t len; // TY_ARRAY
    // TY_STRUCT
    const char *name;
    Decl *decl;
    Field *fields;
    int nfields;
    bool fields_done, laid_out, computing;
    int64_t size, align;
    // TY_FN
    Type *ret;
    Type **params;
    int nparams;
    Type *ptr_cache;
};

typedef struct {
    const char *name;
    Type *ty;
    Decl *d;
    int id;
} Fn;

typedef struct Var {
    const char *name;
    Type *ty;
    bool in_reg;
    int reg; // home vreg when in_reg
    Mem m;   // home memory otherwise
    bool mut;
    struct Var *next;
} Var;

typedef struct DeferRec {
    Stmt *s;
    Var *vars_at;
    struct DeferRec *next;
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
} Val;

typedef struct {
    Type *ty;
    bool is_reg;
    int reg;
    Mem m;
    bool mut;
} Place;

#define NOMEM ((Mem){-1, -1, 1, 0, -1, -1})

static Map types, fns, globals, consts, enum_vals;
static Fn **fn_list;
static int nfn_list;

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
static Loc cur_loc; // source position of the statement being compiled

static Type *new_type(TypeKind k) {
    Type *t = xalloc(sizeof *t);
    t->kind = k;
    return t;
}

static Type *prim(const char *name, TypeKind k, int bits, bool sign) {
    Type *t = new_type(k);
    t->bits = bits;
    t->sign = sign;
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

static bool is_agg(Type *t) { return t->kind == TY_STRUCT || t->kind == TY_ARRAY; }
static bool is_ptrlike(Type *t) { return t->kind == TY_PTR || t->kind == TY_FN; }
static int cls_of(Type *t) { return t->kind == TY_FLOAT ? CLS_XMM : CLS_GP; }
static bool tsign(Type *t) { return t->kind == TY_INT && t->sign; }

static bool type_eq(Type *a, Type *b) {
    if (a == b) return true;
    if (a->kind != b->kind) return false;
    switch (a->kind) {
    case TY_INT: return a->bits == b->bits && a->sign == b->sign;
    case TY_FLOAT: return a->bits == b->bits;
    case TY_PTR: return type_eq(a->elem, b->elem);
    case TY_ARRAY: return a->len == b->len && type_eq(a->elem, b->elem);
    case TY_FN:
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
    case TY_FN:
        sb_puts(sb, "fn(");
        for (int i = 0; i < t->nparams; i++) {
            if (i) sb_puts(sb, ", ");
            type_str_sb(sb, t->params[i]);
        }
        sb_puts(sb, ")");
        if (t->ret->kind != TY_VOID) {
            sb_puts(sb, " ");
            type_str_sb(sb, t->ret);
        }
        break;
    }
}

static const char *type_str(Type *t) {
    StrBuf sb = {0};
    type_str_sb(&sb, t);
    return sb.s;
}

typedef struct CV CV;
static Type *resolve(TypeExpr *te);
static bool const_eval(Expr *e, CV *out);

static void ensure_fields(Type *t) {
    if (t->fields_done) return;
    t->fields_done = true;
    Decl *d = t->decl;
    t->nfields = d->nparams;
    t->fields = xalloc(sizeof(Field) * (size_t)d->nparams);
    for (int i = 0; i < d->nparams; i++) {
        for (int j = 0; j < i; j++)
            if (strcmp(d->params[j].name, d->params[i].name) == 0)
                error_at(d->params[i].loc, "duplicate field `%s` in struct `%s`", d->params[i].name, t->name);
        t->fields[i].name = d->params[i].name;
        t->fields[i].ty = resolve(d->params[i].tex);
        if (t->fields[i].ty->kind == TY_VOID)
            error_at(d->params[i].loc, "field `%s` cannot have type `void`", d->params[i].name);
    }
}

static int64_t type_size(Type *t);

static int64_t type_align(Type *t) {
    switch (t->kind) {
    case TY_ARRAY: return type_align(t->elem);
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
    case TY_ARRAY: return t->len * type_size(t->elem);
    case TY_STRUCT:
        if (!t->laid_out) {
            ensure_fields(t);
            if (t->computing)
                error_at(t->decl->loc, "struct `%s` contains itself by value (use a pointer)", t->name);
            t->computing = true;
            int64_t off = 0, al = 1;
            for (int i = 0; i < t->nfields; i++) {
                int64_t a = type_align(t->fields[i].ty);
                off = (off + a - 1) / a * a;
                t->fields[i].offset = off;
                off += type_size(t->fields[i].ty);
                if (a > al) al = a;
            }
            t->size = (off + al - 1) / al * al;
            t->align = al;
            t->computing = false;
            t->laid_out = true;
        }
        return t->size;
    }
    return 0;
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
    case E_IDENT: {
        Decl *c = map_get(&consts, e->str);
        if (!c) {
            if (!builtin_const(e->str, &bc)) return false;
            *out = (CV){2, bc, 0};
            return true;
        }
        if (c->evaluating) error_at(c->loc, "constant `%s` is defined in terms of itself", c->name);
        c->evaluating++;
        bool ok = const_eval(c->init, out);
        c->evaluating--;
        if (ok && c->tex) {
            Type *t = resolve(c->tex);
            if (t->kind == TY_FLOAT && out->kind == 0) *out = (CV){1, 0, (double)out->i};
            else if (t->kind == TY_INT && out->kind == 0) out->i = wrap_int(t, out->i);
        }
        return ok;
    }
    case E_FIELD:
        if (e->a->kind == E_IDENT) {
            int64_t *v = map_get(&enum_vals, sfmt("%s.%s", e->a->str, e->str));
            if (v) {
                *out = (CV){0, *v, 0};
                return true;
            }
        }
        return false;
    case E_CAST: {
        if (!const_eval(e->a, &a)) return false;
        Type *t = resolve(e->tex);
        if (t->kind == TY_INT) {
            int64_t v = a.kind == 1 ? (int64_t)a.f : a.i;
            *out = (CV){0, wrap_int(t, v), 0};
        } else if (t->kind == TY_FLOAT) {
            double f = a.kind == 1 ? a.f : (double)a.i;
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
    switch (e->kind) {
    case E_INT: case E_FLOAT: case E_STR: case E_BOOL: case E_NULL: case E_SIZEOF: return true;
    case E_IDENT: return map_get(&consts, e->str) || map_get(&fns, e->str) || builtin_const(e->str, &bc);
    case E_FIELD: return e->a->kind == E_IDENT && map_get(&enum_vals, sfmt("%s.%s", e->a->str, e->str));
    case E_UNARY: return e->op != T_AMP && e->op != T_STAR && is_const_expr(e->a);
    case E_CAST: return is_const_expr(e->a);
    case E_BINARY: return is_const_expr(e->a) && is_const_expr(e->b);
    case E_STRUCT_LIT:
    case E_ARRAY_LIT:
        for (int i = 0; i < e->nargs; i++)
            if (!is_const_expr(e->args[i])) return false;
        return true;
    default: return false;
    }
}

static Type *resolve(TypeExpr *te) {
    switch (te->kind) {
    case TE_NAME: {
        Type *t = map_get(&types, te->name);
        if (!t) error_at(te->loc, "unknown type `%s`", te->name);
        return t;
    }
    case TE_PTR: return ptr_to(resolve(te->elem));
    case TE_ARRAY: {
        int64_t n = const_int(te->len, "array length");
        if (n < 0) error_at(te->loc, "array length cannot be negative");
        Type *el = resolve(te->elem);
        if (el->kind == TY_VOID) error_at(te->loc, "array element type cannot be `void`");
        return array_of(el, n);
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
    }
    return NULL;
}

// ---------------------------------------------------------------- IR building

int add_sym(const char *name, int sect, int64_t size, int64_t align, const uint8_t *bytes) {
    Sym s = {name, (uint8_t)sect, size, align, NULL, false, 0};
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

static Ins *emit(Ins i) {
    if (terminated) start_block(new_block()); // unreachable code still gets type-checked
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
    else if (!v.is_var && last_def_is(v.reg)) F->blocks[cur].ins[F->blocks[cur].n - 1].dst = dst;
    else if (v.reg != dst) INS(.op = OP_MOV, .dst = dst, .a = v.reg);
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

static Var *find_var(const char *name) {
    for (Scope *s = scope; s; s = s->parent)
        for (Var *v = s->vars; v; v = v->next)
            if (strcmp(v->name, name) == 0) return v;
    return map_get(&globals, name);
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
static Place gen_place(Expr *e);
static void gen_stmt(Stmt *s);
static void gen_branch(Expr *e, int bt, int bf);

static bool ptr_compatible(Type *from, Type *to) {
    if (from->kind != TY_PTR || to->kind != TY_PTR) return false;
    if (from->elem->kind == TY_VOID || to->elem->kind == TY_VOID) return true;
    return from->elem->kind == TY_ARRAY && type_eq(from->elem->elem, to->elem); // *[N]T -> *T
}

static Val coerce(Val v, Type *to, Loc loc, const char *what) {
    if (type_eq(v.ty, to)) return v;
    if (ptr_compatible(v.ty, to)) {
        v.ty = to;
        return v;
    }
    error_at(loc, "type mismatch in %s: expected `%s`, found `%s`", what, type_str(to), type_str(v.ty));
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
        if (v.k == VK_IMM) return v_fimm(to, u64 ? (double)(uint64_t)v.imm : (double)v.imm);
        d = new_vreg(CLS_XMM);
        INS(.op = u64 ? OP_UI2F : OP_SI2F, .dst = d, .a = v.reg, .size = (uint8_t)(to->bits / 8));
        return v_reg(to, d);
    }
    if (fk == TY_FLOAT && tk == TY_INT) {
        bool u64 = !to->sign && to->bits == 64;
        if (v.k == VK_FIMM) {
            double f = v.fimm;
            if (f != f) return v_imm(to, 0);
            if (u64) return v_imm(to, f >= 18446744073709551616.0 || f < 0 ? 0 : (int64_t)(uint64_t)f);
            return v_imm(to, f >= 9223372036854775808.0 || f < -9223372036854775808.0 ? 0 : (int64_t)f);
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
        if (find_var(e->str)) return false;
        Decl *c = map_get(&consts, e->str);
        return c && !c->tex && is_literalish(c->init, depth + 1);
    }
    default: return false;
    }
}

static Val int_literal(Loc loc, Type *hint, uint64_t mag, bool neg, bool is_char) {
    if (hint && hint->kind == TY_FLOAT) return v_fimm(hint, neg ? -(double)mag : (double)mag);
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

    if (is_cmp) {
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

// Compile a condition as control flow: jump to `bt` when true, `bf` when false.
static void gen_branch(Expr *e, int bt, int bf) {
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

static Fn *need_fn(const char *name, Loc loc) {
    Fn *f = map_get(&fns, name);
    if (!f) error_at(loc, "the runtime function `%s` is missing (is the standard library loaded?)", name);
    return f;
}

static void call_void1(const char *name, int arg, Loc loc) {
    Fn *f = need_fn(name, loc);
    int *args = xalloc(sizeof(int));
    args[0] = arg;
    add_ref(f->id);
    INS(.op = OP_CALL, .fn = f->id, .args = args, .nargs = 1);
}

// Compiler-provided functions. Returns false if `name` is not one of them.
static bool gen_builtin(Expr *e, const char *name, Val *out) {
    *out = v_void();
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
        for (int i = 0; i < e->nargs; i++) {
            Val a = gen_expr(e->args[i], NULL);
            Loc loc = e->args[i]->loc;
            Type *t = a.ty;
            if (t->kind == TY_PTR && t->elem->kind == TY_INT && t->elem->bits == 8) call_void1("print_str", val_reg(a), loc);
            else if (t->kind == TY_INT) call_void1(t->sign ? "print_int" : "print_uint", val_reg(a), loc);
            else if (t->kind == TY_BOOL) call_void1("print_bool", val_reg(a), loc);
            else if (t->kind == TY_FLOAT) call_void1("print_float", val_reg(gen_cast(a, ty_f64, loc)), loc);
            else if (is_ptrlike(t)) call_void1("print_hex", val_reg(a), loc);
            else error_at(loc, "cannot print a value of type `%s`", type_str(t));
        }
        if (name[5]) call_void1("print_char", val_reg(v_imm(ty_u8, '\n')), e->loc);
        return true;
    }
    return false;
}

static Val gen_call(Expr *e) {
    Expr *c = e->a;
    Type *fty = NULL;
    Fn *direct = NULL;
    int callee = -1;
    Val self = {0};
    int has_self = 0;

    if (c->kind == E_IDENT && !find_var(c->str)) {
        direct = map_get(&fns, c->str);
        Val bv;
        if (!direct && gen_builtin(e, c->str, &bv)) return bv;
        if (!direct) error_at(c->loc, "undefined function `%s`", c->str);
    } else if (c->kind == E_FIELD && c->a->kind == E_IDENT && !find_var(c->a->str) && map_get(&types, c->a->str)) {
        direct = map_get(&fns, sfmt("%s.%s", c->a->str, c->str)); // Type.function(...)
        if (!direct) error_at(c->loc, "type `%s` has no function `%s`", c->a->str, c->str);
    } else if (c->kind == E_FIELD) {
        Val bv = gen_expr(c->a, NULL);
        Type *st = bv.ty->kind == TY_PTR ? bv.ty->elem : bv.ty;
        if (st->kind != TY_STRUCT) error_at(c->loc, "type `%s` has no method `%s`", type_str(bv.ty), c->str);
        Mem sm = NOMEM;
        if (bv.ty->kind == TY_PTR) sm.base = val_reg(bv);
        else sm = bv.m;
        int fi = find_field(st, c->str);
        if (fi >= 0) { // function pointer stored in a field
            sm.disp += (int32_t)st->fields[fi].offset;
            Val fv = place_val((Place){.ty = st->fields[fi].ty, .m = sm, .mut = true}, c->loc);
            if (fv.ty->kind != TY_FN) error_at(c->loc, "field `%s` is not a function", c->str);
            fty = fv.ty;
            callee = fv.reg;
        } else {
            direct = map_get(&fns, sfmt("%s.%s", st->name, c->str));
            if (!direct) error_at(c->loc, "struct `%s` has no field or method `%s`", st->name, c->str);
            Type *p0 = direct->ty->nparams ? direct->ty->params[0] : NULL;
            if (p0 && p0->kind == TY_PTR && p0->elem == st) self = v_reg(p0, mem_addr(sm));
            else if (p0 == st) self = v_mem(st, sm, true, false);
            else error_at(c->loc, "`%s.%s` cannot be called as a method: its first parameter is not `%s` or `*%s`",
                          st->name, c->str, st->name, st->name);
            has_self = 1;
        }
    } else {
        Val cv = gen_expr(c, NULL);
        if (cv.ty->kind != TY_FN) error_at(c->loc, "cannot call a value of type `%s`", type_str(cv.ty));
        fty = cv.ty;
        callee = val_reg(stable(cv));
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

static Val gen_expr(Expr *e, Type *hint) {
    switch (e->kind) {
    case E_INT: return int_literal(e->loc, hint, e->ival, false, e->is_char);
    case E_FLOAT: return v_fimm(hint && hint->kind == TY_FLOAT ? hint : ty_f64, e->fval);
    case E_BOOL: return v_imm(ty_bool, (int64_t)e->ival);
    case E_NULL: return v_imm(hint && is_ptrlike(hint) ? hint : ptr_to(ty_void), 0);
    case E_STR: {
        Mem m = NOMEM;
        m.sym = str_sym(e->str, e->slen);
        return v_reg(ptr_to(ty_u8), mem_addr(m));
    }
    case E_UNDEF: error_at(e->loc, "`undefined` is only allowed as a variable initializer");
    case E_SIZEOF: {
        Type *ty = resolve(e->tex);
        if (ty->kind == TY_VOID) error_at(e->loc, "`void` has no size");
        return int_literal(e->loc, hint, (uint64_t)type_size(ty), false, false);
    }
    case E_IDENT: {
        Var *v = find_var(e->str);
        if (v) return place_val((Place){.ty = v->ty, .is_reg = v->in_reg, .reg = v->reg, .m = v->m, .mut = v->mut}, e->loc);
        Decl *c = map_get(&consts, e->str);
        if (c) {
            if (c->evaluating) error_at(c->loc, "constant `%s` is defined in terms of itself", c->name);
            c->evaluating++;
            Scope *saved = scope; // constants only see global names
            scope = NULL;
            Val cv;
            if (c->tex) {
                Type *ct = resolve(c->tex);
                cv = coerce(gen_expr(c->init, ct), ct, c->init->loc, "constant");
            } else {
                cv = gen_expr(c->init, hint);
            }
            scope = saved;
            c->evaluating--;
            cv.lvalue = false;
            return cv;
        }
        Fn *f = map_get(&fns, e->str);
        if (f) return fn_value(f);
        bool bc;
        if (builtin_const(e->str, &bc)) return v_imm(ty_bool, bc);
        if (map_get(&types, e->str)) error_at(e->loc, "`%s` is a type, not a value", e->str);
        error_at(e->loc, "undefined name `%s`", e->str);
    }
    case E_UNARY:
        switch (e->op) {
        case T_MINUS: {
            if (e->a->kind == E_INT) return int_literal(e->loc, hint, e->a->ival, true, false);
            Val v = gen_expr(e->a, hint);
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
            if (e->a->kind == E_IDENT && !find_var(e->a->str)) {
                Fn *f = map_get(&fns, e->a->str);
                if (f) return fn_value(f);
            }
            Place p = gen_place(e->a);
            if (p.is_reg) fatal("internal error: address of a register variable");
            return v_reg(ptr_to(p.ty), mem_addr(p.m));
        }
        default: return place_val(gen_place(e), e->loc); // T_STAR
        }
    case E_BINARY: return gen_binary(e, hint);
    case E_CALL: return gen_call(e);
    case E_FIELD:
        if (e->a->kind == E_IDENT && !find_var(e->a->str)) {
            int64_t *ev = map_get(&enum_vals, sfmt("%s.%s", e->a->str, e->str));
            if (ev) return v_imm(ty_i32, *ev);
            if (map_get(&types, e->a->str)) {
                Fn *f = map_get(&fns, sfmt("%s.%s", e->a->str, e->str)); // Type.function as a value
                if (f) return fn_value(f);
                error_at(e->loc, "`%s` has no member `%s`", e->a->str, e->str);
            }
        }
        return place_val(gen_place(e), e->loc);
    case E_INDEX: return place_val(gen_place(e), e->loc);
    case E_CAST: {
        Type *to = resolve(e->tex);
        if (e->a->kind == E_INT && to->kind == TY_INT) return v_imm(to, (int64_t)e->a->ival); // literal: just wrap
        Val v = gen_expr(e->a, NULL);
        if (is_agg(v.ty) || is_agg(to) || to->kind == TY_VOID || v.ty->kind == TY_VOID) {
            if (type_eq(v.ty, to)) return v;
            error_at(e->loc, "cannot cast `%s` to `%s`", type_str(v.ty), type_str(to));
        }
        return gen_cast(v, to, e->loc);
    }
    case E_STRUCT_LIT: {
        Type *st = map_get(&types, e->str);
        if (!st) error_at(e->loc, "unknown type `%s`", e->str);
        if (st->kind != TY_STRUCT) error_at(e->loc, "`%s` is not a struct type", e->str);
        Mem tmp = NOMEM;
        tmp.slot = new_slot(type_size(st), type_align(st));
        if (e->nargs < st->nfields) emit_memzero(tmp, st);
        for (int i = 0; i < e->nargs; i++) {
            int fi = find_field(st, e->names[i]);
            if (fi < 0) error_at(e->args[i]->loc, "struct `%s` has no field `%s`", st->name, e->names[i]);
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

static Place gen_place(Expr *e) {
    switch (e->kind) {
    case E_IDENT: {
        Var *v = find_var(e->str);
        if (v) return (Place){.ty = v->ty, .is_reg = v->in_reg, .reg = v->reg, .m = v->m, .mut = v->mut};
        if (map_get(&consts, e->str) && !is_agg(gen_expr(e, NULL).ty))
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
        Val b = gen_expr(e->a, NULL);
        Type *bt = b.ty, *elem;
        Mem m = NOMEM;
        bool mut = true;
        if (bt->kind == TY_ARRAY) {
            m = b.m;
            elem = bt->elem;
            mut = b.lvalue && b.mut; // temporaries are not assignable
        } else if (bt->kind == TY_PTR && bt->elem->kind == TY_ARRAY) {
            m.base = val_reg(b);
            elem = bt->elem->elem;
        } else if (bt->kind == TY_PTR) {
            if (bt->elem->kind == TY_VOID) error_at(e->loc, "cannot index `*void`; cast it first");
            m.base = val_reg(b);
            elem = bt->elem;
        } else {
            error_at(e->loc, "cannot index a value of type `%s`", type_str(bt));
        }
        Val iv = gen_expr(e->b, ty_i64);
        if (iv.ty->kind != TY_INT) error_at(e->b->loc, "expected an integer index, found `%s`", type_str(iv.ty));
        mem_index(&m, iv, type_size(elem));
        return (Place){.ty = elem, .m = m, .mut = mut};
    }
    case E_FIELD: {
        Val b = gen_expr(e->a, NULL);
        Type *st = b.ty->kind == TY_PTR ? b.ty->elem : b.ty;
        if (st->kind != TY_STRUCT) error_at(e->loc, "type `%s` has no field `%s`", type_str(b.ty), e->str);
        int fi = find_field(st, e->str);
        if (fi < 0) error_at(e->loc, "struct `%s` has no field `%s`", st->name, e->str);
        Mem m = NOMEM;
        bool mut = true;
        if (b.ty->kind == TY_PTR) m.base = val_reg(b);
        else m = b.m, mut = b.lvalue && b.mut;
        m.disp += (int32_t)st->fields[fi].offset;
        return (Place){.ty = st->fields[fi].ty, .m = m, .mut = mut};
    }
    default: break;
    }
    Val v = gen_expr(e, NULL);
    if (is_agg(v.ty)) return (Place){.ty = v.ty, .m = v.m, .mut = v.lvalue && v.mut};
    error_at(e->loc, "expression is not addressable");
}

// ---------------------------------------------------------------- statements

static void run_defers(Scope *from, Scope *until) {
    for (Scope *s = from; s != until; s = s->parent) {
        for (DeferRec *d = s->defers; d; d = d->next) {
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

static bool any_defers(void) {
    for (Scope *s = scope; s; s = s->parent)
        if (s->defers) return true;
    return false;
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

static void gen_stmt(Stmt *s) {
    Loc saved = cur_loc;
    cur_loc = s->loc;
    gen_stmt_inner(s);
    cur_loc = saved;
}

static void gen_stmt_inner(Stmt *s) {
    switch (s->kind) {
    case S_LET: {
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
        if (!needs_memory(s->name, ty)) {
            var->in_reg = true;
            if (has_init && v.k == VK_REG && !v.is_var) {
                var->reg = v.reg; // the temporary becomes the variable
            } else {
                var->reg = new_vreg(cls_of(ty));
                if (has_init) assign_reg(var->reg, v);
                else if (!s->e) assign_reg(var->reg, ty->kind == TY_FLOAT ? v_fimm(ty, 0) : v_imm(ty, 0));
            }
        } else if (has_init && is_agg(ty) && !v.lvalue) {
            var->m = v.m; // adopt the temporary's storage
        } else {
            var->m.slot = new_slot(type_size(ty), type_align(ty));
            Place p = {.ty = ty, .m = var->m, .mut = true};
            if (has_init) store(p, v);
            else if (!s->e) { // zero-initialize; `= undefined` skips this
                if (is_agg(ty)) emit_memzero(var->m, ty);
                else store(p, ty->kind == TY_FLOAT ? v_fimm(ty, 0) : v_imm(ty, 0));
            }
        }
        scope->vars = var;
        break;
    }
    case S_ASSIGN: {
        Place p = gen_place(s->e);
        if (!p.mut)
            error_at(s->loc, "cannot assign: target is immutable (a `let` binding, parameter, constant or temporary)");
        if (s->op == T_ASSIGN) {
            store(p, coerce(gen_expr(s->e2, p.ty), p.ty, s->e2->loc, "assignment"));
        } else {
            if (is_agg(p.ty)) error_at(s->loc, "operator `%s=` cannot be applied to `%s`", op_str(s->op), type_str(p.ty));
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
        int bt = new_block(), bf = new_block();
        gen_branch(s->e, bt, bf);
        start_block(bt);
        gen_block(s->body);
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
        // Rotated loop: the test sits at the bottom, one branch per iteration.
        int pre = loop_begin(), be = new_block();
        loop_depth++;
        int bc = new_block(), bb = new_block();
        jump(bc);
        int first_idx = F->norder;
        start_block(bb);
        Loop lp = {be, bc, scope, false, loop};
        loop = &lp;
        gen_block(s->body);
        loop = lp.parent;
        cur_loc = s->loc;
        start_block(bc);
        gen_branch(s->e, bb, be);
        loop_depth--;
        loop_end(pre, first_idx);
        start_block(be);
        break;
    }
    infinite:
    case S_LOOP: {
        int pre = loop_begin(), be = new_block();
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
        if (lp.brk_used) start_block(be);
        break;
    }
    case S_FOR: {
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
        int pre = loop_begin(), be = new_block();
        loop_depth++;
        int bc = new_block(), bb = new_block(), bn = new_block();
        jump(bc);
        int first_idx = F->norder;
        start_block(bb);
        Loop lp = {be, bn, outer, false, loop};
        loop = &lp;
        gen_block(s->body);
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
        if (s->e) {
            if (fn_ret->kind == TY_VOID) error_at(s->loc, "this function does not return a value");
            Val v = coerce(gen_expr(s->e, fn_ret), fn_ret, s->e->loc, "return value");
            if (is_agg(fn_ret)) {
                Mem out = NOMEM;
                out.base = sret_reg;
                emit_memcpy(out, v.m, fn_ret);
                run_defers(scope, NULL);
                INS(.op = OP_RET);
            } else {
                if (any_defers()) v = stable(v); // the value is fixed before deferred code runs
                run_defers(scope, NULL);
                if (v.k == VK_IMM) INS(.op = OP_RET, .b_imm = true, .imm = v.imm);
                else INS(.op = OP_RET, .a = val_reg(v));
            }
        } else {
            if (fn_ret->kind != TY_VOID) error_at(s->loc, "missing return value of type `%s`", type_str(fn_ret));
            run_defers(scope, NULL);
            INS(.op = OP_RET);
        }
        terminated = true;
        break;
    case S_DEFER: {
        if (defer_depth) error_at(s->loc, "`defer` is not allowed inside another `defer`");
        DeferRec *d = xalloc(sizeof *d);
        *d = (DeferRec){s->body, scope->vars, scope->defers};
        scope->defers = d;
        break;
    }
    case S_BLOCK:
        gen_block(s);
        break;
    case S_MATCH: {
        Val v = gen_expr(s->e, NULL);
        if (v.ty->kind != TY_INT && v.ty->kind != TY_BOOL)
            error_at(s->e->loc, "`match` needs an integer, enum or bool value, found `%s`", type_str(v.ty));
        int reg = val_reg(stable(v)), bend = new_block(), else_arm = -1, nseen = 0;
        int *arm_bb = xalloc(sizeof(int) * (size_t)(s->nstmts + 1));
        int64_t *seen = NULL;
        for (int i = 0; i < s->nstmts; i++) arm_bb[i] = new_block();
        for (int i = 0; i < s->nstmts; i++) { // the tests, in source order
            Stmt *arm = s->stmts[i];
            if (arm->npats == 0) {
                if (i != s->nstmts - 1) error_at(arm->loc, "the `else` arm must come last");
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

// ---------------------------------------------------------------- functions

// Record every local whose address is taken (`&x`, `&x.f`, `&x[i]`): those
// must live in memory rather than in a register.
static void scan_expr(Expr *e) {
    if (!e) return;
    if (e->kind == E_UNARY && e->op == T_AMP) {
        Expr *root = e->a;
        while (root->kind == E_FIELD || root->kind == E_INDEX) root = root->a;
        if (root->kind == E_IDENT) map_put(&addr_taken, root->str, (void *)1);
    }
    scan_expr(e->a);
    scan_expr(e->b);
    for (int i = 0; i < e->nargs; i++) scan_expr(e->args[i]);
}

static void scan_stmt(Stmt *s) {
    if (!s) return;
    scan_expr(s->e);
    scan_expr(s->e2);
    scan_stmt(s->body);
    scan_stmt(s->els);
    for (int i = 0; i < s->nstmts; i++) scan_stmt(s->stmts[i]);
}

static void gen_fn(Fn *f) {
    Decl *d = f->d;
    Type *ft = f->ty;
    F = g_mod.funcs[f->id];
    cur = 0;
    terminated = true;
    scope = NULL;
    loop = NULL;
    fn_ret = ft->ret;
    loop_depth = defer_depth = 0;
    addr_taken = (Map){0};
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
        } else if (needs_memory(v->name, pt)) {
            v->m.slot = new_slot(type_size(pt), type_align(pt));
            INS(.op = OP_STORE, .m = v->m, .a = preg, .size = (uint8_t)type_size(pt));
        } else {
            v->in_reg = true;
            v->reg = preg;
        }
    }

    gen_block(d->body);

    if (!terminated) {
        if (ft->ret->kind == TY_VOID) INS(.op = OP_RET);
        else if (cur_reachable()) error_at(d->loc, "function `%s` can reach its end without returning a value", d->name);
        else INS(.op = OP_RET);
    }
}

// ---------------------------------------------------------------- top level

static void check_free_name(const char *name, Loc loc) {
    if (map_get(&types, name) || map_get(&fns, name) || map_get(&globals, name) || map_get(&consts, name))
        error_at(loc, "`%s` is already defined", name);
}

static void declare_fn(Decl *d) {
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
    if (map_get(&fns, d->name)) error_at(d->loc, "function `%s` is already defined", d->name);
    check_free_name(d->name, d->loc);

    const char *dot = strchr(d->name, '.');
    if (dot) {
        Type *recv = map_get(&types, xstrndup(d->name, (size_t)(dot - d->name)));
        if (!recv || recv->kind != TY_STRUCT)
            error_at(d->loc, "`%.*s` is not a struct type", (int)(dot - d->name), d->name);
        if (find_field(recv, dot + 1) >= 0)
            error_at(d->loc, "struct `%s` already has a field named `%s`", recv->name, dot + 1);
    }
    if (strcmp(d->name, "main") == 0) {
        bool ok = ft->ret->kind == TY_VOID || type_eq(ft->ret, ty_i64) || type_eq(ft->ret, ty_i32);
        if (ft->nparams == 2)
            ok = ok && type_eq(ft->params[0], ty_i64) && type_eq(ft->params[1], ptr_to(ptr_to(ty_u8)));
        else if (ft->nparams != 0) ok = false;
        if (!ok)
            error_at(d->loc, "`main` must be `fn main()` or `fn main(argc: i64, argv: **u8)`, returning nothing or an integer exit code");
    }

    Fn *f = xalloc(sizeof *f);
    *f = (Fn){d->name, ft, d, nfn_list};
    map_put(&fns, d->name, f);
    PUSH(fn_list, nfn_list, f);
    Func *fu = xalloc(sizeof *fu);
    fu->name = d->name;
    fu->id = f->id;
    fu->file = d->loc.file;
    fu->line = d->loc.line;
    PUSH(g_mod.funcs, g_mod.nfuncs, fu);
}

static void put_le(uint8_t *p, uint64_t v, int n) {
    for (int i = 0; i < n; i++) p[i] = (uint8_t)(v >> (8 * i));
}

// Write the constant initializer `e` of type `t` into buf[off...] of data symbol `sym`.
static void const_init(Expr *e, Type *t, int sym, uint8_t *buf, int64_t off) {
    CV cv;
    if (e->kind == E_IDENT) { // look through named constants
        Decl *c = map_get(&consts, e->str);
        if (c && (is_agg(t) || is_ptrlike(t))) {
            const_init(c->init, t, sym, buf, off);
            return;
        }
    }
    DataReloc dr = {sym, off, -1, -1, 0};
    switch (t->kind) {
    case TY_INT:
        if (const_eval(e, &cv) && cv.kind == 0) {
            put_le(buf + off, (uint64_t)cv.i, t->bits / 8);
            return;
        }
        break;
    case TY_FLOAT:
        if (const_eval(e, &cv) && cv.kind != 2) {
            double d = cv.kind == 1 ? cv.f : (double)cv.i;
            float f = (float)d;
            memcpy(buf + off, t->bits == 32 ? (void *)&f : (void *)&d, (size_t)(t->bits / 8));
            return;
        }
        break;
    case TY_BOOL:
        if (const_eval(e, &cv) && cv.kind == 2) {
            buf[off] = (uint8_t)cv.i;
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
        if (e->kind == E_UNARY && e->op == T_AMP && e->a->kind == E_IDENT) {
            Var *g = map_get(&globals, e->a->str);
            if (g && (type_eq(g->ty, t->elem) || ptr_compatible(ptr_to(g->ty), t))) {
                dr.target_sym = g->m.sym;
                PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
                return;
            }
        }
        break;
    case TY_FN:
        if (e->kind == E_NULL) return;
        if (e->kind == E_IDENT || (e->kind == E_UNARY && e->op == T_AMP && e->a->kind == E_IDENT) ||
            (e->kind == E_FIELD && e->a->kind == E_IDENT)) {
            Fn *f = map_get(&fns, e->kind == E_IDENT ? e->str
                                  : e->kind == E_FIELD ? sfmt("%s.%s", e->a->str, e->str) : e->a->str);
            if (f && type_eq(f->ty, t)) {
                dr.target_fn = f->id;
                PUSH(g_mod.drelocs, g_mod.ndrelocs, dr);
                return;
            }
        }
        break;
    case TY_ARRAY:
        if (e->kind == E_ARRAY_LIT) {
            if (e->nargs > t->len) error_at(e->loc, "too many elements: array has length %lld", (long long)t->len);
            for (int i = 0; i < e->nargs; i++) const_init(e->args[i], t->elem, sym, buf, off + i * type_size(t->elem));
            return;
        }
        break;
    case TY_STRUCT:
        if (e->kind == E_STRUCT_LIT && map_get(&types, e->str) == t) {
            for (int i = 0; i < e->nargs; i++) {
                int fi = find_field(t, e->names[i]);
                if (fi < 0) error_at(e->args[i]->loc, "struct `%s` has no field `%s`", t->name, e->names[i]);
                const_init(e->args[i], t->fields[fi].ty, sym, buf, off + t->fields[fi].offset);
            }
            return;
        }
        break;
    default: break;
    }
    error_at(e->loc, "initializer is not a compile-time constant of type `%s`", type_str(t));
}

void gen_module(Program *prog) {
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

    // 1. type names and constants
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind == D_STRUCT) {
            check_free_name(d->name, d->loc);
            Type *t = new_type(TY_STRUCT);
            t->name = d->name;
            t->decl = d;
            map_put(&types, d->name, t);
        } else if (d->kind == D_ENUM) {
            check_free_name(d->name, d->loc);
            map_put(&types, d->name, ty_i32);
        } else if (d->kind == D_CONST) {
            check_free_name(d->name, d->loc);
            map_put(&consts, d->name, d);
        }
    }
    // 2. enum members
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind != D_ENUM) continue;
        int64_t nextv = 0;
        for (int j = 0; j < d->nmembers; j++) {
            if (d->member_vals[j]) nextv = const_int(d->member_vals[j], "enum value");
            const char *key = sfmt("%s.%s", d->name, d->members[j]);
            if (map_get(&enum_vals, key)) error_at(d->loc, "duplicate enum member `%s`", key);
            int64_t *box = xalloc(sizeof *box);
            *box = nextv++;
            map_put(&enum_vals, key, box);
        }
    }
    // 3. struct layouts
    for (int i = 0; i < prog->n; i++)
        if (prog->decls[i]->kind == D_STRUCT) type_size(map_get(&types, prog->decls[i]->name));
    // 4. function signatures
    for (int i = 0; i < prog->n; i++)
        if (prog->decls[i]->kind == D_FN) declare_fn(prog->decls[i]);
    // 5. globals
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind != D_VAR) continue;
        check_free_name(d->name, d->loc);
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
        Var *v = xalloc(sizeof *v);
        v->name = d->name;
        v->ty = t;
        v->mut = true;
        v->m = NOMEM;
        v->m.sym = add_sym(d->name, zero ? SEC_BSS : SEC_DATA, type_size(t), al, NULL);
        map_put(&globals, d->name, v);
    }
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind != D_VAR || !d->init || d->init->kind == E_UNDEF) continue;
        Var *v = map_get(&globals, d->name);
        uint8_t *buf = xalloc((size_t)type_size(v->ty) + 8);
        const_init(d->init, v->ty, v->m.sym, buf, 0);
        g_mod.syms[v->m.sym].bytes = buf;
    }
    for (int i = 0; i < prog->n; i++) {
        Decl *d = prog->decls[i];
        if (d->kind == D_CONST && !is_const_expr(d->init))
            error_at(d->init->loc, "`const` initializer must be a compile-time constant expression");
    }
    // 6. function bodies
    for (int i = 0; i < nfn_list; i++) gen_fn(fn_list[i]);

    Fn *mainf = map_get(&fns, "main"), *exitf = map_get(&fns, "exit");
    g_mod.main_fn = mainf ? mainf->id : -1;
    g_mod.main_returns_value = mainf && mainf->ty->ret->kind != TY_VOID;
    g_mod.exit_fn = exitf && exitf->ty->nparams == 1 && type_eq(exitf->ty->params[0], ty_i64) ? exitf->id : -1;
}
