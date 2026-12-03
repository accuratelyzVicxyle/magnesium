// Magnesium compiler - recursive-descent parser.
#include "magnesium.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

const char *g_lib_dir;

static Token *toks;
static int pos;
static bool no_struct_lit; // set while parsing `if`/`while`/`for` headers
static bool in_pattern;    // parsing a pattern: call arguments are patterns, `V { f, g: p }` is a field pattern
static bool in_closure_params; // parsing the parameters of a closure (type or literal): `|` ends them
static Map imported;
static bool eof_error; // an error at the end of this file was reported (report no second one)

// A second error at the end of the file (an unclosed block inside an unclosed block ...)
// says nothing new.
static void eof_guard(Token *t) {
    if (t->kind != T_EOF) return;
    if (eof_error) error_silent();
    eof_error = true;
}

static Token *peek(void) { return &toks[pos]; }
static Token *peek2(int n) {
    for (int i = 0; i < n; i++)
        if (toks[pos + i].kind == T_EOF) return &toks[pos + i];
    return &toks[pos + n];
}
static Token *next(void) {
    Token *t = &toks[pos];
    if (t->kind != T_EOF) pos++;
    return t;
}
static bool at(TokKind k) { return peek()->kind == k; }
static bool accept(TokKind k) {
    if (!at(k)) return false;
    next();
    return true;
}
static Token *expect(TokKind k, const char *what) {
    Token *t = peek();
    if (t->kind != k) {
        eof_guard(t);
        error_at(t->loc, "expected %s, found `%.*s`", what, t->len, t->start);
    }
    return next();
}

static Expr *parse_expr(void);
static Expr *parse_struct_body(Expr *e);
static Expr *parse_pattern(void);
static bool field_pattern_ahead(void);
static Expr *parse_field_pattern(Expr *head);
static Stmt *parse_stmt(void);
static Stmt *parse_block(void);
static Expr *parse_closure(Token *t);
static Expr *parse_fn_literal(Loc loc, const char *name);
static Stmt *new_stmt(StmtKind k, Loc loc);
static bool trait_decl_start(int i);
static int nesting; // current recursion depth of the parser itself
static void enter(Loc loc);
static bool tok_is(const Token *t, const char *s);
static bool align_attr_at(int i, bool top);
static Expr *parse_align_attr(void);
static struct Decl *new_decl(DeclKind k, Loc loc);
static void parse_tparams(struct Decl *d);

// ---------------------------------------------------------------- types

static bool type_start(void) {
    TokKind k = peek()->kind;
    if (k == T_LPAREN || k == T_PIPE || k == T_OROR) return k == T_LPAREN || !in_closure_params; // (A, B); |A| R
    return k == T_IDENT || k == T_STAR || k == T_LBRACK || k == T_FN;
}

static TypeExpr *parse_type_inner(void);

static TypeExpr *parse_type(void) {
    enter(peek()->loc);
    TypeExpr *te = parse_type_inner();
    nesting--;
    return te;
}

static TypeExpr *parse_type_inner(void) {
    TypeExpr *te = xalloc(sizeof *te);
    Token *t = next();
    te->loc = t->loc;
    bool saved_cp = in_closure_params; // between brackets and parentheses `|` starts a type again
    switch (t->kind) {
    case T_IDENT:
        te->kind = TE_NAME;
        te->name = t->str;
        if (at(T_DOT) && peek2(1)->kind == T_IDENT) { // mod.Name
            next();
            te->mod = te->name;
            te->name = next()->str;
        }
        if (accept(T_LBRACK)) { // Name[A, B]
            in_closure_params = false;
            do {
                if (at(T_RBRACK)) break;
                TypeExpr *a = parse_type();
                PUSH(te->targs, te->ntargs, a);
            } while (accept(T_COMMA));
            if (!te->ntargs) error_at(peek()->loc, "expected a type argument, found `]`");
            expect(T_RBRACK, "`]`");
            in_closure_params = saved_cp;
        }
        break;
    case T_STAR:
        if (at(T_IDENT) && strcmp(peek()->str, "dyn") == 0 && peek2(1)->kind == T_IDENT) { // trait: *dyn Trait
            next();
            te->kind = TE_DYN;
            te->name = next()->str;
            if (at(T_DOT) && peek2(1)->kind == T_IDENT) { // *dyn m.Trait
                next();
                te->mod = te->name;
                te->name = next()->str;
            }
            break;
        }
        te->kind = TE_PTR;
        te->elem = parse_type();
        break;
    case T_LBRACK: {
        if (accept(T_RBRACK)) { // []T
            te->kind = TE_SLICE;
            te->elem = parse_type();
            break;
        }
        te->kind = TE_ARRAY;
        bool saved = no_struct_lit;
        no_struct_lit = false;
        in_closure_params = false;
        te->len = parse_expr();
        in_closure_params = saved_cp;
        no_struct_lit = saved;
        expect(T_RBRACK, "`]`");
        te->elem = parse_type();
        break;
    }
    case T_FN:
        te->kind = TE_FN;
        expect(T_LPAREN, "`(`");
        in_closure_params = false;
        while (!at(T_RPAREN)) {
            if (at(T_IDENT) && peek2(1)->kind == T_COLON) pos += 2; // optional name
            TypeExpr *p = parse_type();
            PUSH(te->params, te->nparams, p);
            if (!accept(T_COMMA)) break;
        }
        expect(T_RPAREN, "`)`");
        in_closure_params = saved_cp; // `|f: fn()| ...`: that `|` ends the closure's parameters
        if (type_start()) te->ret = parse_type();
        break;
    case T_LPAREN: // (A, B, ...): a tuple
        te->kind = TE_TUPLE;
        in_closure_params = false;
        do {
            if (at(T_RPAREN)) break; // `(A, B,)`
            TypeExpr *el = parse_type();
            PUSH(te->params, te->nparams, el);
        } while (accept(T_COMMA));
        if (te->nparams < 2)
            error_at(t->loc, te->nparams ? "a tuple type has at least two elements (write the type without parentheses)"
                                         : "`()` is not a type (a function that returns nothing has no result type)");
        expect(T_RPAREN, "`)`");
        in_closure_params = saved_cp;
        break;
    case T_PIPE:
    case T_OROR: // |A, B| R: a closure; `||` has no parameters
        te->kind = TE_CLOSURE;
        if (t->kind == T_PIPE) {
            in_closure_params = true;
            while (!at(T_PIPE)) {
                TypeExpr *p = parse_type();
                PUSH(te->params, te->nparams, p);
                if (!accept(T_COMMA)) break;
            }
            expect(T_PIPE, "`|` after the closure's parameter types");
            in_closure_params = saved_cp;
        }
        if (type_start()) te->ret = parse_type();
        break;
    default:
        eof_guard(t);
        error_at(t->loc, "expected a type, found `%.*s`", t->len, t->start);
    }
    return te;
}

// ---------------------------------------------------------------- expressions

static Expr *new_expr(ExprKind k, Loc loc) {
    Expr *e = xalloc(sizeof *e);
    e->kind = k;
    e->loc = loc;
    return e;
}

// The compiler walks syntax trees recursively, so absurdly deep ones (machine-generated
// code, mostly) are refused here with an error instead of overflowing the stack later.
#define MAX_NESTING 1500

static void enter(Loc loc) {
    if (++nesting > MAX_NESTING)
        error_at(loc, "code is nested too deeply (more than %d levels)", MAX_NESTING);
}

// Call on every finished interior node: records how tall the tree under it is.
static Expr *fin(Expr *e) {
    int d = 0;
    if (e->a && e->a->depth > d) d = e->a->depth;
    if (e->b && e->b->depth > d) d = e->b->depth;
    if (e->c && e->c->depth > d) d = e->c->depth;
    for (int i = 0; i < e->nargs; i++)
        if (e->args[i]->depth > d) d = e->args[i]->depth;
    e->depth = d + 1;
    if (e->depth > MAX_NESTING)
        error_at(e->loc, "expression is too deep or too long (more than %d levels); split it into several statements",
                 MAX_NESTING);
    return e;
}

static Expr *parse_primary(void) {
    Token *t = next();
    Expr *e;
    switch (t->kind) {
    case T_INT:
    case T_CHAR:
        e = new_expr(E_INT, t->loc);
        e->ival = t->ival;
        e->is_char = t->kind == T_CHAR;
        return e;
    case T_FLOAT:
        e = new_expr(E_FLOAT, t->loc);
        e->fval = t->fval;
        return e;
    case T_STR:
        e = new_expr(E_STR, t->loc);
        e->str = t->str;
        e->slen = t->slen;
        e->raw = t->start;
        return e;
    case T_TRUE:
    case T_FALSE:
        e = new_expr(E_BOOL, t->loc);
        e->ival = t->kind == T_TRUE;
        return e;
    case T_NULL: return new_expr(E_NULL, t->loc);
    case T_UNDEFINED: return new_expr(E_UNDEF, t->loc);
    case T_SIZEOF:
        e = new_expr(E_SIZEOF, t->loc);
        expect(T_LPAREN, "`(` after `sizeof`");
        e->tex = parse_type();
        expect(T_RPAREN, "`)`");
        return e;
    case T_LPAREN: {
        bool saved = no_struct_lit;
        no_struct_lit = false;
        e = parse_expr();
        if (at(T_COMMA)) { // (a, b, ...): a tuple
            Expr *tu = new_expr(E_TUPLE, t->loc);
            PUSH(tu->args, tu->nargs, e);
            while (accept(T_COMMA) && !at(T_RPAREN)) {
                Expr *el = parse_expr();
                PUSH(tu->args, tu->nargs, el);
            }
            if (tu->nargs < 2) error_at(t->loc, "a tuple has at least two elements; `(x,)` is not a tuple");
            e = fin(tu);
        }
        no_struct_lit = saved;
        expect(T_RPAREN, "`)`");
        return e;
    }
    case T_PIPE:
    case T_OROR: return parse_closure(t); // |x, y| body; || body
    case T_FN:
        if (!at(T_LPAREN)) goto bad;
        return parse_fn_literal(t->loc, NULL); // fn(x: T) R { ... }
    case T_LBRACK: {
        e = new_expr(E_ARRAY_LIT, t->loc);
        bool saved = no_struct_lit;
        no_struct_lit = false;
        while (!at(T_RBRACK)) {
            Expr *el = parse_expr();
            PUSH(e->args, e->nargs, el);
            if (!accept(T_COMMA)) break;
        }
        no_struct_lit = saved;
        expect(T_RBRACK, "`]`");
        return fin(e);
    }
    case T_IDENT:
        if (in_pattern && field_pattern_ahead()) { // V { f, g: p }
            e = new_expr(E_IDENT, t->loc);
            e->str = t->str;
            return parse_field_pattern(e);
        }
        // `Name { field: value, ... }` or `Name {}`
        if (at(T_LBRACE) && no_struct_lit && peek2(1)->kind == T_IDENT && peek2(2)->kind == T_COLON)
            error_at(t->loc, "a struct literal in a condition or loop header needs parentheses: `(%s { ... })`", t->str);
        if (at(T_LBRACE) && !no_struct_lit &&
            (peek2(1)->kind == T_RBRACE ||
             (peek2(1)->kind == T_IDENT && peek2(2)->kind == T_COLON))) {
            e = new_expr(E_STRUCT_LIT, t->loc);
            e->str = t->str;
            next();
            return parse_struct_body(e);
        }
        e = new_expr(E_IDENT, t->loc);
        e->str = t->str;
        return e;
    default:
    bad:
        eof_guard(t);
        error_at(t->loc, "expected an expression, found `%.*s`", t->len, t->start);
    }
}

// `|x, y: T| body` (after the first `|` or `||`): body is a block or an expression.
static Expr *parse_closure(Token *t) {
    Expr *e = new_expr(E_CLOSURE, t->loc);
    ClosureLit *cl = xalloc(sizeof *cl);
    e->clos = cl;
    cl->short_form = true;
    if (t->kind == T_PIPE) {
        bool saved = in_closure_params;
        in_closure_params = true;
        while (!at(T_PIPE)) {
            Param p = {0};
            Token *pn = expect(T_IDENT, "a parameter name");
            p.loc = pn->loc;
            p.name = pn->str;
            if (accept(T_COLON)) p.tex = parse_type();
            PUSH(cl->params, cl->nparams, p);
            if (!accept(T_COMMA)) break;
        }
        in_closure_params = saved;
        expect(T_PIPE, "`|` after the closure's parameters");
    }
    enter(t->loc);
    if (at(T_LBRACE)) {
        bool saved = no_struct_lit;
        no_struct_lit = false;
        cl->body = parse_block();
        no_struct_lit = saved;
    } else {
        e->a = parse_expr();
        TokKind k = peek()->kind;
        if (k == T_ASSIGN || (k >= T_PLUSEQ && k <= T_SHREQ)) { // `|x| total += x`: an assignment is the body
            Stmt *as = new_stmt(S_ASSIGN, next()->loc);
            as->e = e->a;
            as->op = k == T_ASSIGN ? T_ASSIGN : T_PLUS + (k - T_PLUSEQ);
            as->e2 = parse_expr();
            cl->body = new_stmt(S_BLOCK, e->a->loc);
            PUSH(cl->body->stmts, cl->body->nstmts, as);
            e->a = NULL;
        }
    }
    nesting--;
    return fin(e);
}

// `fn(x: T, ...) R { ... }` (after `fn`), and a local function `fn name(...)` (with `name`).
static Expr *parse_fn_literal(Loc loc, const char *name) {
    Expr *e = new_expr(E_CLOSURE, loc);
    ClosureLit *cl = xalloc(sizeof *cl);
    e->clos = cl;
    cl->name = name;
    if (name && at(T_LBRACK)) error_at(peek()->loc, "a local function cannot be generic; declare `%s` at the top level", name);
    expect(T_LPAREN, "`(`");
    while (!at(T_RPAREN)) {
        Param p = {0};
        Token *pn = expect(T_IDENT, "a parameter name");
        p.loc = pn->loc;
        p.name = pn->str;
        expect(T_COLON, "`:` after the parameter name");
        p.tex = parse_type();
        PUSH(cl->params, cl->nparams, p);
        if (!accept(T_COMMA)) break;
    }
    expect(T_RPAREN, "`)`");
    if (type_start()) cl->ret = parse_type();
    bool saved = no_struct_lit;
    no_struct_lit = false;
    enter(loc);
    cl->body = parse_block();
    nesting--;
    no_struct_lit = saved;
    return fin(e);
}

// `(a, (b, _))` after `let`, `var` and `for`: names to bind, `_`, nested tuples.
static Expr *parse_tuple_pat(void) {
    Expr *e = new_expr(E_TUPLE, expect(T_LPAREN, "`(`")->loc);
    enter(e->loc);
    do {
        if (at(T_RPAREN)) break;
        Expr *el;
        if (at(T_LPAREN)) {
            el = parse_tuple_pat();
        } else {
            Token *n = expect(T_IDENT, "a name, `_` or `(` in the tuple pattern");
            el = new_expr(E_IDENT, n->loc);
            el->str = n->str;
        }
        PUSH(e->args, e->nargs, el);
    } while (accept(T_COMMA));
    nesting--;
    if (e->nargs < 2) error_at(e->loc, "a tuple pattern has at least two elements");
    expect(T_RPAREN, "`)`");
    return fin(e);
}

// Does the token at index i start something that can only be a type (so that inside
// `name[...]` it is a type argument, not an index)? `[]T`, `[N]T`, `fn(...)`, and those
// behind `*`. Everything else (`i64`, `*u8`, `Vec[i64]`, `m.T`) is parsed as an expression,
// which the checker reads as a type when `name` is generic.
static int skip_brackets(int i) { // i is at `[` or `(`: the index after the matching closer, or -1
    int depth = 0;
    for (;; i++) {
        TokKind k = toks[i].kind;
        if (k == T_EOF) return -1;
        if (k == T_LBRACK || k == T_LPAREN) depth++;
        if ((k == T_RBRACK || k == T_RPAREN) && --depth == 0) return i + 1;
    }
}

static bool type_only_at(int i);

// `(` at i: a tuple with an element that can only be a type, `(i64, []u8)`?
static bool tuple_type_only_at(int i) {
    if (type_only_at(i + 1)) return true;
    int depth = 0;
    for (int k = i;; k++) {
        TokKind kk = toks[k].kind;
        if (kk == T_EOF) return false;
        if (kk == T_LPAREN || kk == T_LBRACK || kk == T_LBRACE) depth++;
        if ((kk == T_RPAREN || kk == T_RBRACK || kk == T_RBRACE) && --depth == 0) return false;
        if (kk == T_COMMA && depth == 1 && type_only_at(k + 1)) return true;
    }
}

static bool type_only_at(int i) {
    int stars = i;
    while (toks[i].kind == T_STAR) i++;
    if (i > stars && toks[i].kind == T_IDENT && strcmp(toks[i].str, "dyn") == 0 && toks[i + 1].kind == T_IDENT)
        return true; // trait: `*dyn Trait`
    if (toks[i].kind == T_FN || toks[i].kind == T_PIPE || toks[i].kind == T_OROR) return true;
    if (toks[i].kind == T_LPAREN) return tuple_type_only_at(i);
    if (toks[i].kind != T_LBRACK) return false;
    if (toks[i + 1].kind == T_RBRACK) return true; // []T
    int j = skip_brackets(i);                      // [N] followed by an element type
    if (j < 0) return false;
    TokKind k = toks[j].kind;
    return k == T_IDENT || k == T_STAR || k == T_FN || (k == T_LBRACK && type_only_at(j));
}

static Expr *index_item(void) {
    if (type_only_at(pos)) {
        Expr *e = new_expr(E_TYPE, peek()->loc);
        e->tex = parse_type();
        return e;
    }
    return parse_expr();
}

// `Name[A] {`, `m.Name {` and `m.Name[A] {` start a struct literal (like `Name {`).
static bool struct_lit_type(Expr *e) {
    if (e->kind == E_INDEX) e = e->a;
    if (e->kind == E_FIELD) e = e->a;
    return e->kind == E_IDENT;
}

// The type an expression spells, when it can be read as one (`i64`, `*T`, `m.Name`,
// `Vec[i64]`, or a type parsed among type arguments); NULL otherwise.
TypeExpr *expr_to_type(Expr *e) {
    TypeExpr *te;
    switch (e->kind) {
    case E_TYPE: return e->tex;
    case E_IDENT:
        te = xalloc(sizeof *te);
        te->kind = TE_NAME;
        te->loc = e->loc;
        te->name = e->str;
        return te;
    case E_FIELD:
        if (e->a->kind != E_IDENT) return NULL;
        te = xalloc(sizeof *te);
        te->kind = TE_NAME;
        te->loc = e->a->loc;
        te->mod = e->a->str;
        te->name = e->str;
        return te;
    case E_UNARY: {
        if (e->op != T_STAR) return NULL;
        TypeExpr *el = expr_to_type(e->a);
        if (!el) return NULL;
        te = xalloc(sizeof *te);
        te->kind = TE_PTR;
        te->loc = e->loc;
        te->elem = el;
        return te;
    }
    case E_TUPLE: // `Vec[(i64, *u8)]` read as an expression
        te = xalloc(sizeof *te);
        te->kind = TE_TUPLE;
        te->loc = e->loc;
        for (int i = 0; i < e->nargs; i++) {
            TypeExpr *el = expr_to_type(e->args[i]);
            if (!el) return NULL;
            PUSH(te->params, te->nparams, el);
        }
        return te;
    case E_INDEX: {
        if (!e->b) return NULL;
        TypeExpr *base = expr_to_type(e->a);
        if (!base || base->kind != TE_NAME || base->ntargs) return NULL;
        te = xalloc(sizeof *te);
        *te = *base;
        te->targs = NULL;
        te->ntargs = 0;
        int n = e->nargs ? e->nargs : 1;
        for (int i = 0; i < n; i++) {
            TypeExpr *a = expr_to_type(e->nargs ? e->args[i] : e->b);
            if (!a) return NULL;
            PUSH(te->targs, te->ntargs, a);
        }
        return te;
    }
    default: return NULL;
    }
}

static TypeExpr *expr_type(Expr *e) {
    TypeExpr *te = expr_to_type(e);
    if (!te) error_at(e->loc, "expected a struct type before `{`");
    return te;
}

static bool struct_lit_ahead(void) {
    return at(T_LBRACE) && (peek2(1)->kind == T_RBRACE || (peek2(1)->kind == T_IDENT && peek2(2)->kind == T_COLON));
}

static TypeExpr *expr_type(Expr *e);

static Expr *parse_struct_body(Expr *e) {
    bool saved = no_struct_lit;
    no_struct_lit = false;
    while (!at(T_RBRACE)) {
        Token *fn = expect(T_IDENT, "a field name");
        expect(T_COLON, "`:`");
        Expr *v = parse_expr();
        int n = e->nargs;
        PUSH(e->names, n, fn->str);
        PUSH(e->args, e->nargs, v);
        if (!accept(T_COMMA)) break;
    }
    no_struct_lit = saved;
    expect(T_RBRACE, "`}`");
    return fin(e);
}

// In a pattern, `{` after a variant starts a field pattern when what follows can only be
// one: `{ name,`, `{ name:` or `{ name }` (a block cannot start that way).
static bool field_pattern_ahead(void) {
    if (!at(T_LBRACE) || peek2(1)->kind != T_IDENT) return false;
    TokKind k = peek2(2)->kind;
    return k == T_COMMA || k == T_COLON || k == T_RBRACE;
}

// `head { f, g: p, ... }`: the fields of a variant's payload, each bound to a name
// (`f` is short for `f: f`) or matched against a sub-pattern.
static Expr *parse_field_pattern(Expr *head) {
    Expr *e = new_expr(E_PATFIELDS, peek()->loc);
    e->a = head;
    next(); // {
    while (!at(T_RBRACE)) {
        Token *fn = expect(T_IDENT, "a field name");
        Expr *p;
        if (accept(T_COLON)) {
            p = parse_pattern();
        } else {
            p = new_expr(E_IDENT, fn->loc);
            p->str = fn->str;
        }
        int n = e->nargs;
        PUSH(e->names, n, fn->str);
        PUSH(e->args, e->nargs, p);
        if (!accept(T_COMMA)) break;
    }
    expect(T_RBRACE, "`}`");
    return fin(e);
}

// The variant written before `{` in `E[A].V {` or `m.E.V {` (a struct-like variant's literal).
static bool variant_prefix(Expr *e) {
    if (e->kind == E_INDEX) e = e->a;
    if (e->kind == E_FIELD) e = e->a;
    return e->kind == E_IDENT;
}

static Expr *parse_postfix(void) {
    Expr *e = parse_primary();
    if (e->kind == E_PATFIELDS) return e; // nothing follows a field pattern (as after `E.V { ... }` below)
    for (;;) {
        Token *t = peek();
        if (accept(T_LPAREN)) {
            Expr *c = new_expr(E_CALL, t->loc);
            c->a = e;
            bool saved = no_struct_lit;
            no_struct_lit = false;
            // alignof(T) and offsetof(T, f) take a type first (written as it would be among type arguments)
            bool type_first = e->kind == E_IDENT && (strcmp(e->str, "alignof") == 0 || strcmp(e->str, "offsetof") == 0);
            while (!at(T_RPAREN)) {
                Expr *arg = in_pattern ? parse_pattern() : type_first && !c->nargs ? index_item() : parse_expr();
                PUSH(c->args, c->nargs, arg);
                if (!accept(T_COMMA)) break;
            }
            no_struct_lit = saved;
            expect(T_RPAREN, "`)`");
            e = fin(c);
        } else if (accept(T_LBRACK)) {
            // a[i], or a slice: a[lo..hi], a[lo..], a[..hi], a[..]
            Expr *ix = new_expr(E_INDEX, t->loc);
            ix->a = e;
            bool saved = no_struct_lit;
            no_struct_lit = false;
            if (!at(T_DOTDOT) && !at(T_DOTDOTEQ)) ix->b = index_item();
            if (at(T_DOTDOTEQ)) error_at(peek()->loc, "a slice excludes its end: write `lo..hi`, not `lo..=hi`");
            if ((!ix->b || ix->b->kind != E_TYPE) && accept(T_DOTDOT)) {
                ix->kind = E_SLICE;
                if (!at(T_RBRACK)) ix->c = parse_expr();
            } else if (ix->b && at(T_COMMA)) { // type arguments: f[A, B]
                PUSH(ix->args, ix->nargs, ix->b);
                while (accept(T_COMMA) && !at(T_RBRACK)) {
                    Expr *it = index_item();
                    PUSH(ix->args, ix->nargs, it);
                }
            }
            no_struct_lit = saved;
            expect(T_RBRACK, "`]`");
            e = fin(ix);
            if (in_pattern && field_pattern_ahead()) return parse_field_pattern(e);
            if (struct_lit_type(e) && no_struct_lit && at(T_LBRACE) && peek2(1)->kind == T_IDENT &&
                peek2(2)->kind == T_COLON)
                error_at(e->loc, "a struct literal in a condition or loop header needs parentheses: `(%s[...] { ... })`",
                         e->a->str);
            if (struct_lit_type(e) && struct_lit_ahead() && !no_struct_lit) {
                Expr *sl = new_expr(E_STRUCT_LIT, e->loc);
                sl->tex = expr_type(e);
                sl->str = sl->tex->name;
                next();
                e = parse_struct_body(sl);
            }
        } else if (accept(T_DOT)) {
            Expr *f = new_expr(E_FIELD, t->loc);
            f->a = e;
            if (at(T_INT)) { // t.0: an element of a tuple
                f->str = sfmt("%llu", (unsigned long long)next()->ival);
                e = fin(f);
                continue;
            }
            f->str = expect(T_IDENT, "a field name after `.`")->str;
            e = fin(f);
            if (in_pattern && field_pattern_ahead()) return parse_field_pattern(e);
            if (e->a->kind == E_IDENT && struct_lit_ahead() && !no_struct_lit) { // m.Name { ... }
                Expr *sl = new_expr(E_STRUCT_LIT, e->loc);
                sl->tex = expr_type(e);
                sl->str = sl->tex->name;
                next();
                e = parse_struct_body(sl);
            } else if (e->a->kind != E_IDENT && variant_prefix(e->a) && struct_lit_ahead() && !no_struct_lit) {
                // E[A].V { ... }, m.E.V { ... }: a variant of an enum with payloads
                Expr *sl = new_expr(E_STRUCT_LIT, e->loc), *prefix = e->a;
                sl->str = e->str;
                next();
                e = parse_struct_body(sl); // (the type is no part of the literal's height)
                e->a = prefix;
            }
        } else {
            return e;
        }
    }
}

static Expr *parse_unary(void) {
    Token *t = peek();
    switch (t->kind) {
    case T_MINUS:
    case T_BANG:
    case T_TILDE:
    case T_AMP:
    case T_STAR: {
        next();
        Expr *e = new_expr(E_UNARY, t->loc);
        e->op = t->kind;
        enter(t->loc);
        e->a = parse_unary();
        nesting--;
        return fin(e);
    }
    case T_TRY: { // try x / try x else value
        next();
        Expr *e = new_expr(E_TRY, t->loc);
        enter(t->loc);
        e->a = parse_unary();
        if (accept(T_ELSE)) e->b = parse_unary();
        nesting--;
        return fin(e);
    }
    case T_ANDAND: { // `&&x` is `&(&x)`
        next();
        Expr *inner = new_expr(E_UNARY, t->loc);
        inner->op = T_AMP;
        inner->a = parse_unary();
        Expr *e = new_expr(E_UNARY, t->loc);
        e->op = T_AMP;
        e->a = fin(inner);
        return fin(e);
    }
    default: return parse_postfix();
    }
}

static Expr *parse_cast(void) {
    Expr *e = parse_unary();
    while (at(T_AS)) {
        Expr *c = new_expr(E_CAST, next()->loc);
        c->a = e;
        c->tex = parse_type();
        e = fin(c);
    }
    return e;
}

static int binprec(TokKind k) {
    switch (k) {
    case T_OROR: return 1;
    case T_ANDAND: return 2;
    case T_EQ: case T_NE: case T_LT: case T_LE: case T_GT: case T_GE: return 3;
    case T_PIPE: return 4;
    case T_CARET: return 5;
    case T_AMP: return 6;
    case T_SHL: case T_SHR: return 7;
    case T_PLUS: case T_MINUS: return 8;
    case T_STAR: case T_SLASH: case T_PERCENT: return 9;
    default: return 0;
    }
}

// `is` after a complete expression (a contextual keyword: anywhere else it is a name)
static bool at_is(void) { return at(T_IDENT) && strcmp(peek()->str, "is") == 0; }

static Expr *parse_binary(int minprec) {
    enter(peek()->loc);
    Expr *lhs = parse_cast();
    for (;;) {
        Token *t = peek();
        if (at_is() && minprec <= 3) { // x is Pattern: as tight as a comparison
            next();
            Expr *e = new_expr(E_IS, t->loc);
            e->a = lhs;
            e->b = parse_pattern();
            if (binprec(peek()->kind) == 3 || at_is())
                error_at(peek()->loc, "comparison operators cannot be chained; use parentheses");
            lhs = fin(e);
            continue;
        }
        int prec = binprec(t->kind);
        if (!prec || prec < minprec) {
            nesting--;
            return lhs;
        }
        next();
        Expr *rhs = parse_binary(prec + 1);
        if (prec == 3 && (binprec(peek()->kind) == 3 || at_is()))
            error_at(peek()->loc, "comparison operators cannot be chained; use parentheses");
        Expr *e = new_expr(E_BINARY, t->loc);
        e->op = t->kind;
        e->a = lhs;
        e->b = rhs;
        lhs = fin(e);
    }
}

static Expr *parse_expr(void) { return parse_binary(1); }

// A pattern: an expression read in pattern mode (see E_PATFIELDS). A `match` arm's patterns
// are whole expressions (integer patterns are constant expressions, as before); after `is`
// and inside a variant's parentheses a pattern stops before a comparison, `&&` or `||`, so
// that `x is Some(v) && v > 0` reads as expected.
static Expr *parse_pattern_prec(int minprec) {
    bool saved = no_struct_lit, saved_pat = in_pattern;
    no_struct_lit = true;
    in_pattern = true;
    Expr *e = parse_binary(minprec);
    no_struct_lit = saved;
    in_pattern = saved_pat;
    return e;
}

static Expr *parse_pattern(void) { return parse_pattern_prec(4); }

static Expr *parse_header_expr(void) {
    bool saved = no_struct_lit;
    no_struct_lit = true;
    Expr *e = parse_expr();
    no_struct_lit = saved;
    return e;
}

// ---------------------------------------------------------------- statements

static Stmt *new_stmt(StmtKind k, Loc loc) {
    Stmt *s = xalloc(sizeof *s);
    s->kind = k;
    s->loc = loc;
    return s;
}

// ---------------------------------------------------------------- error recovery
//
// After a syntax error the parser skips to a point where it can go on: the end
// of the statement (or of the declaration) that contains the error.

static bool first_on_line(int i) { return i == 0 || toks[i - 1].loc.line != toks[i].loc.line; }

static bool stmt_keyword(TokKind k) {
    return k == T_LET || k == T_VAR || k == T_IF || k == T_WHILE || k == T_FOR || k == T_LOOP || k == T_RETURN ||
           k == T_DEFER || k == T_ERRDEFER || k == T_MATCH || k == T_BREAK || k == T_CONTINUE;
}

// Skip the rest of the statement that started at token `start`: up to and including a
// `;` or a balanced `{ ... }` at its own level, or up to (not including) the `}` that
// closes the enclosing block or a statement keyword that starts a new line.
// Braces the failed construct opened (from token `start` on) and did not close yet.
static int open_braces(int start) {
    int depth = 0;
    for (int i = start; i < pos; i++) depth += (toks[i].kind == T_LBRACE) - (toks[i].kind == T_RBRACE);
    return depth > 0 ? depth : 0;
}

static void skip_statement(int start) {
    int depth = open_braces(start);
    for (;;) {
        Token *t = peek();
        if (t->kind == T_EOF) return;
        if (depth == 0) {
            if (t->kind == T_SEMI) {
                next();
                return;
            }
            if (t->kind == T_RBRACE) return;
            if (pos > start && stmt_keyword(t->kind) && first_on_line(pos)) return;
        }
        if (t->kind == T_LBRACE) depth++;
        if (t->kind == T_RBRACE && --depth == 0) {
            next();
            if (!at(T_ELSE)) return;
            continue;
        }
        next();
    }
}

static bool low_decl_start(int i); // union / packed / align(N) declarations

static bool is_priv(int i) { // `priv` before a declaration (a contextual keyword)
    if (toks[i].kind != T_IDENT || strcmp(toks[i].str, "priv") != 0) return false;
    TokKind k = toks[i + 1].kind;
    return k == T_FN || k == T_STRUCT || k == T_ENUM || k == T_CONST || k == T_VAR || k == T_IMPORT ||
           (k == T_IDENT && strcmp(toks[i + 1].str, "type") == 0) || low_decl_start(i + 1) ||
           (k == T_IDENT && toks[i + 2].kind == T_IDENT && (strcmp(toks[i + 1].str, "trait") == 0 ||
                                                           strcmp(toks[i + 1].str, "impl") == 0)); // trait
}

static bool decl_start(int i) {
    if (is_priv(i)) return true;
    TokKind k = toks[i].kind;
    if (k == T_FN || k == T_STRUCT || k == T_ENUM || k == T_CONST || k == T_VAR || k == T_IMPORT) return true;
    if (low_decl_start(i)) return true;
    if (trait_decl_start(i)) return true; // trait
    return k == T_IDENT && strcmp(toks[i].str, "type") == 0 && toks[i + 1].kind == T_IDENT;
}

// `union Name`, `packed struct|union`, `align(N) ...` at the start of a top-level declaration
static bool low_decl_start(int i) {
    if (tok_is(&toks[i], "union") && toks[i + 1].kind == T_IDENT) return true;
    if (tok_is(&toks[i], "packed") && (toks[i + 1].kind == T_STRUCT || tok_is(&toks[i + 1], "union"))) return true;
    return align_attr_at(i, true);
}

// The rest of a struct or union declaration, after `struct`/`union`.
static Decl *parse_struct_decl(bool is_union) {
    Decl *d = new_decl(D_STRUCT, peek()->loc);
    d->is_union = is_union;
    d->name = expect(T_IDENT, is_union ? "a union name" : "a struct name")->str;
    if (accept(T_LBRACK)) parse_tparams(d);
    expect(T_LBRACE, "`{`");
    while (!at(T_RBRACE)) {
        Param p = {0};
        if (tok_is(peek(), "align") && peek2(1)->kind == T_LPAREN) p.align_e = parse_align_attr();
        Token *fn = expect(T_IDENT, "a field name");
        p.name = fn->str;
        p.loc = fn->loc;
        expect(T_COLON, "`:`");
        p.tex = parse_type();
        PUSH(d->params, d->nparams, p);
        if (!accept(T_COMMA) && !accept(T_SEMI)) break;
    }
    expect(T_RBRACE, "`}`");
    return d;
}

// `[align(N)] [packed] (struct | union) ...` or `align(N) var ...`
static Decl *parse_low_decl(void) {
    Expr *al = NULL;
    Loc al_loc = peek()->loc;
    if (tok_is(peek(), "align")) {
        al = parse_align_attr();
        if (tok_is(peek(), "align")) error_at(peek()->loc, "`align` is given twice");
    }
    bool packed = false;
    if (tok_is(peek(), "packed") && (peek2(1)->kind == T_STRUCT || tok_is(peek2(1), "union"))) {
        next();
        packed = true;
    }
    Decl *d;
    if (at(T_VAR) && !packed) {
        next();
        d = new_decl(D_VAR, peek()->loc);
        d->name = expect(T_IDENT, "a variable name")->str;
        if (accept(T_COLON)) d->tex = parse_type();
        if (accept(T_ASSIGN)) d->init = parse_expr();
        else if (!d->tex) error_at(peek()->loc, "global variable needs a type or an initializer");
        expect(T_SEMI, "`;`");
    } else if (at(T_STRUCT) || tok_is(peek(), "union")) {
        bool is_union = !at(T_STRUCT);
        next();
        d = parse_struct_decl(is_union);
    } else {
        Token *t = peek();
        eof_guard(t);
        error_at(t->loc, "expected `struct`, `union`%s after %s, found `%.*s`", packed ? "" : ", `packed` or `var`",
                 packed ? "`packed`" : "`align(...)`", t->len, t->start);
    }
    d->packed = packed;
    d->align_e = al;
    d->align_loc = al_loc;
    return d;
}

// Skip to the next declaration: a declaration keyword at the start of a line, outside braces.
static void skip_declaration(int start) {
    int depth = open_braces(start);
    for (;;) {
        Token *t = peek();
        if (t->kind == T_EOF) return;
        if (depth <= 0 && pos > start && first_on_line(pos) && decl_start(pos)) return;
        if (t->kind == T_LBRACE) depth++;
        if (t->kind == T_RBRACE) depth--;
        next();
    }
}

static Stmt *parse_block(void) {
    Stmt *b = new_stmt(S_BLOCK, expect(T_LBRACE, "`{`")->loc);
    enter(b->loc);
    while (!at(T_RBRACE)) {
        if (at(T_EOF)) {
            eof_guard(peek());
            error_at(b->loc, "unclosed `{`");
        }
        jmp_buf jb, *saved = g_recover;
        int start = pos, saved_nesting = nesting;
        bool saved_nsl = no_struct_lit;
        g_recover = &jb;
        if (setjmp(jb) == 0) {
            Stmt *s = parse_stmt();
            PUSH(b->stmts, b->nstmts, s);
        } else {
            nesting = saved_nesting;
            no_struct_lit = saved_nsl;
            in_closure_params = false;
            skip_statement(start);
        }
        g_recover = saved;
    }
    nesting--;
    next();
    return b;
}

static Stmt *parse_simple(void) {
    Loc loc = peek()->loc;
    Expr *e = parse_expr();
    TokKind k = peek()->kind;
    Stmt *s;
    if (k == T_ASSIGN || (k >= T_PLUSEQ && k <= T_SHREQ)) {
        s = new_stmt(S_ASSIGN, next()->loc);
        s->e = e;
        s->op = k == T_ASSIGN ? T_ASSIGN : T_PLUS + (k - T_PLUSEQ);
        s->e2 = parse_expr();
    } else {
        s = new_stmt(S_EXPR, loc);
        s->e = e;
    }
    expect(T_SEMI, "`;`");
    return s;
}

static void parse_bounds(TraitRef **refs, int *n);

static Stmt *parse_if(void) {
    Stmt *s = new_stmt(S_IF, next()->loc);
    if (at(T_IDENT) && peek2(1)->kind == T_COLON) { // trait: `if T: Trait { ... }`, decided when compiling
        TypeExpr *te = xalloc(sizeof *te);
        te->kind = TE_NAME;
        te->loc = peek()->loc;
        te->name = next()->str;
        next(); // :
        s->tex = te;
        parse_bounds(&s->bounds, &s->nbounds);
    } else
    s->e = parse_header_expr();
    s->body = parse_block();
    if (accept(T_ELSE)) {
        enter(s->loc); // an `else if` chain is as deep as it is long
        s->els = at(T_IF) ? parse_if() : parse_block();
        nesting--;
    }
    return s;
}

// ---------------------------------------------------------------- low-level syntax (contextual words)
//
// `asm ARCH (...) { "..." }`, `align(N)` before a declaration, `union`, `packed`: none of these
// words is reserved; each is special only where it cannot mean anything else.

static bool tok_is(const Token *t, const char *s) { return t->kind == T_IDENT && strcmp(t->str, s) == 0; }

// The index of the token after the `)` matching the `(` at token i (or the EOF token).
static int after_parens(int i) {
    int depth = 0;
    for (;; i++) {
        if (toks[i].kind == T_EOF) return i;
        if (toks[i].kind == T_LPAREN) depth++;
        if (toks[i].kind == T_RPAREN && --depth == 0) return i + 1;
    }
}

// `align ( ... )` at token i, followed by something it can apply to (`k` checks that token).
static bool align_attr_at(int i, bool top) {
    if (!tok_is(&toks[i], "align") || toks[i + 1].kind != T_LPAREN) return false;
    const Token *t = &toks[after_parens(i + 1)];
    if (t->kind == T_VAR || (!top && t->kind == T_LET)) return true;
    if (!top) return false;
    return t->kind == T_STRUCT || tok_is(t, "union") || tok_is(t, "packed") || tok_is(t, "align");
}

// `asm` followed by a name (two names in a row are never an expression)
static bool asm_start(void) { return tok_is(peek(), "asm") && peek2(1)->kind == T_IDENT; }

static Expr *parse_align_attr(void) { // `align ( Expr )`
    next();
    expect(T_LPAREN, "`(` after `align`");
    Expr *e = parse_expr();
    expect(T_RPAREN, "`)`");
    return e;
}

static Stmt *parse_asm(void) {
    Stmt *s = new_stmt(S_ASM, next()->loc);
    AsmStmt *a = xalloc(sizeof *a);
    s->asmst = a;
    Token *arch = expect(T_IDENT, "an architecture after `asm` (`x86_64` or `aarch64`)");
    a->arch_name = arch->str;
    a->arch_loc = arch->loc;
    if (accept(T_LPAREN)) {
        while (!at(T_RPAREN)) {
            AsmOpnd o = {0};
            o.loc = peek()->loc;
            if (peek()->kind == T_IDENT && peek2(1)->kind == T_ASSIGN) {
                o.name = next()->str;
                next();
            }
            Token *k = peek();
            if (k->kind == T_IN || tok_is(k, "out") || tok_is(k, "inout")) {
                next();
                o.dir = k->kind == T_IN ? AD_IN : tok_is(k, "out") ? AD_OUT : AD_INOUT;
                expect(T_LPAREN, "`(` and `reg`, `freg` or a register name");
                Token *w = expect(T_IDENT, "`reg`, `freg` or a register name");
                o.where = w->str;
                o.where_loc = w->loc;
                expect(T_RPAREN, "`)`");
                o.e = parse_expr();
            } else if (k->kind == T_CONST) {
                next();
                o.dir = AD_CONST;
                if (!o.name) error_at(k->loc, "a `const` operand needs a name: `name = const value`");
                o.e = parse_expr();
            } else if (!o.name && tok_is(k, "clobber")) {
                next();
                o.dir = AD_CLOBBER;
                expect(T_LPAREN, "`(` after `clobber`");
                while (!at(T_RPAREN)) {
                    Token *r = expect(T_IDENT, "a register name, `memory` or `flags`");
                    int n = o.nclobbers;
                    PUSH(o.clobbers, n, r->str);
                    PUSH(o.clob_locs, o.nclobbers, r->loc);
                    if (!accept(T_COMMA)) break;
                }
                expect(T_RPAREN, "`)`");
            } else if (!o.name && tok_is(k, "nomem")) {
                next();
                o.dir = AD_NOMEM;
            } else {
                eof_guard(k);
                error_at(k->loc, "expected an asm operand (`in(...)`, `out(...)`, `inout(...)`, `name = const ...`, "
                                 "`clobber(...)` or `nomem`), found `%.*s`", k->len, k->start);
            }
            PUSH(a->ops, a->nops, o);
            if (!accept(T_COMMA)) break;
        }
        expect(T_RPAREN, "`)`");
    }
    expect(T_LBRACE, "`{` and the assembly text (string literals)");
    while (!at(T_RBRACE)) {
        Token *t = peek();
        if (t->kind != T_STR) {
            eof_guard(t);
            error_at(t->loc, "expected the assembly text as a string literal, found `%.*s`", t->len, t->start);
        }
        next();
        Expr *e = new_expr(E_STR, t->loc);
        e->str = t->str;
        e->slen = t->slen;
        e->raw = t->start;
        PUSH(a->strs, a->nstrs, e);
    }
    next();
    return s;
}

static Stmt *parse_stmt(void) {
    Token *t = peek();
    Stmt *s;
    switch (t->kind) {
    case T_LET:
    case T_VAR:
        next();
        s = new_stmt(S_LET, t->loc);
        s->mut = t->kind == T_VAR;
        if (at(T_LPAREN)) { // let (a, b) = ...: the elements of a tuple
            Expr *pat = parse_tuple_pat();
            PUSH(s->pats, s->npats, pat);
            if (accept(T_COLON)) s->tex = parse_type();
            expect(T_ASSIGN, "`=`: a destructuring `let` needs a value");
            s->e = parse_expr();
            expect(T_SEMI, "`;`");
            return s;
        }
        s->name = expect(T_IDENT, "a variable name")->str;
        if (accept(T_COLON)) s->tex = parse_type();
        if (accept(T_ASSIGN)) s->e = parse_expr();
        else if (!s->tex) error_at(peek()->loc, "expected `:` or `=` in variable declaration");
        expect(T_SEMI, "`;`");
        return s;
    case T_IF: return parse_if();
    case T_WHILE:
        next();
        s = new_stmt(S_WHILE, t->loc);
        s->e = parse_header_expr();
        s->body = parse_block();
        return s;
    case T_FOR: {
        next();
        s = new_stmt(S_FOR, t->loc);
        if (at(T_LPAREN)) { // for (a, b) in pairs
            Expr *pat = parse_tuple_pat();
            PUSH(s->pats, s->npats, pat);
        } else {
            s->name = expect(T_IDENT, "a loop variable name")->str;
        }
        expect(T_IN, "`in`");
        s->e = parse_header_expr();
        if (at(T_DOTDOT) || at(T_DOTDOTEQ)) { // for i in a..b / a..=b; otherwise for x in collection
            s->incl = next()->kind == T_DOTDOTEQ;
            s->e2 = parse_header_expr();
        }
        s->body = parse_block();
        return s;
    }
    case T_LOOP:
        next();
        s = new_stmt(S_LOOP, t->loc);
        s->body = parse_block();
        return s;
    case T_BREAK:
    case T_CONTINUE:
        next();
        s = new_stmt(t->kind == T_BREAK ? S_BREAK : S_CONTINUE, t->loc);
        expect(T_SEMI, "`;`");
        return s;
    case T_RETURN:
        next();
        s = new_stmt(S_RETURN, t->loc);
        if (!at(T_SEMI)) s->e = parse_expr();
        expect(T_SEMI, "`;`");
        return s;
    case T_DEFER:
    case T_ERRDEFER:
        next();
        s = new_stmt(S_DEFER, t->loc);
        s->on_error = t->kind == T_ERRDEFER;
        s->body = at(T_LBRACE) ? parse_block() : parse_simple();
        return s;
    case T_MATCH:
        // match value { 1, 2 => { ... }  3 => { ... }  else => { ... } }
        next();
        s = new_stmt(S_MATCH, t->loc);
        s->e = parse_header_expr();
        expect(T_LBRACE, "`{` after the matched value");
        while (!at(T_RBRACE)) {
            Stmt *arm = new_stmt(S_ARM, peek()->loc);
            if (!accept(T_ELSE)) {
                do {
                    Expr *p = parse_pattern_prec(1);
                    PUSH(arm->pats, arm->npats, p);
                } while (accept(T_COMMA));
            }
            if (accept(T_IF)) arm->e = parse_header_expr(); // a guard
            expect(T_ARROW, "`=>`");
            arm->body = parse_block();
            accept(T_COMMA);
            PUSH(s->stmts, s->nstmts, arm);
        }
        next();
        return s;
    case T_LBRACE: return parse_block();
    case T_FN:
        if (peek2(1)->kind == T_IDENT) { // a local function: a `let` of a function literal that may call itself
            next();
            Token *nm = next();
            s = new_stmt(S_LET, t->loc);
            s->name = nm->str;
            s->e = parse_fn_literal(nm->loc, nm->str);
            return s;
        }
        return parse_simple();
    default:
        if (asm_start()) return parse_asm();
        if (align_attr_at(pos, false)) { // align(N) var x ...
            Expr *al = parse_align_attr();
            s = parse_stmt();
            s->align_e = al;
            return s;
        }
        return parse_simple();
    }
}

// ---------------------------------------------------------------- declarations

static Decl *new_decl(DeclKind k, Loc loc) {
    Decl *d = xalloc(sizeof *d);
    d->kind = k;
    d->loc = loc;
    return d;
}

// `[A, B]` after the name of a generic: the type parameter names.
static void parse_tparams(Decl *d) {
    int first = d->ntparams;
    Bounds *got = NULL; // trait: the bounds written in these brackets (`T: Eq + Hash`), by position
    int ngot = 0;
    do {
        if (at(T_RBRACK) && d->ntparams > first) break;
        const char *n = expect(T_IDENT, "a type parameter name")->str;
        PUSH(d->tparams, d->ntparams, n);
        Bounds b = {NULL, 0};
        if (accept(T_COLON)) parse_bounds(&b.refs, &b.n);
        PUSH(got, ngot, b);
    } while (accept(T_COMMA));
    expect(T_RBRACK, "`]`");
    bool any = d->tbounds != NULL;
    for (int i = 0; i < ngot; i++) any = any || got[i].n > 0;
    if (any) { // parallel to tparams (a method's second list `fn S[T].m[U]` adds to the first)
        Bounds *tb = xalloc(sizeof(Bounds) * (size_t)(d->ntparams + 1));
        if (d->tbounds) memcpy(tb, d->tbounds, sizeof(Bounds) * (size_t)first);
        for (int i = 0; i < ngot; i++) tb[first + i] = got[i];
        d->tbounds = tb;
    }
}

static Decl *parse_fn(void) {
    Decl *d = new_decl(D_FN, expect(T_FN, "`fn`")->loc);
    Token *name = expect(T_IDENT, "a function name");
    d->loc = name->loc;
    d->name = name->str;
    if (accept(T_LBRACK)) parse_tparams(d); // fn f[T] / fn S[T].m
    if (accept(T_DOT)) { // method: fn Type.name(...)
        d->name = sfmt("%s.%s", d->name, expect(T_IDENT, "a method name")->str);
        d->recv_generic = d->ntparams > 0;
        d->nrecv_tparams = d->ntparams;
        if (accept(T_LBRACK)) parse_tparams(d); // its own: fn S[T].m[U]
    }
    expect(T_LPAREN, "`(`");
    while (!at(T_RPAREN)) {
        Param p = {0};
        Token *pn = expect(T_IDENT, "a parameter name");
        p.loc = pn->loc;
        p.name = pn->str;
        expect(T_COLON, "`:` after the parameter name");
        p.tex = parse_type();
        PUSH(d->params, d->nparams, p);
        if (!accept(T_COMMA)) break;
    }
    expect(T_RPAREN, "`)`");
    if (type_start()) d->tex = parse_type();
    d->body = parse_block();
    return d;
}

// ---------------------------------------------------------------- traits
//
// `trait Name { fn m(self: *Self) R; fn d(self: *Self) { ... } }`, `impl Trait for Type { fn m(...) { ... } }`,
// bounds `T: A + B`. The functions of an impl are methods of the type: they are added to the program
// as ordinary method declarations (`Type.m`, owner = the impl), after the impl itself.

// `A + m.B + ...` after `T:` (in type parameters, and in `if T: ...`).
static void parse_bounds(TraitRef **refs, int *n) {
    do {
        Token *t = expect(T_IDENT, "a trait name");
        TraitRef r = {t->str, NULL, t->loc};
        if (at(T_DOT) && peek2(1)->kind == T_IDENT) { // m.Trait
            next();
            r.mod = r.name;
            r.name = next()->str;
        }
        PUSH(*refs, *n, r);
    } while (accept(T_PLUS));
}

static TypeExpr *te_named(const char *name, Loc loc) {
    TypeExpr *te = xalloc(sizeof *te);
    te->kind = TE_NAME;
    te->name = name;
    te->loc = loc;
    return te;
}

// In the signature of an impl's function, `Self` is the impl's type written out (`Point`, `Pair[A, B]`),
// so the method is exactly the one written as `fn Pair[A, B].m(self: *Pair[A, B])`.
static TypeExpr *self_replaced(TypeExpr *te, Decl *impl) {
    if (!te) return NULL;
    switch (te->kind) {
    case TE_NAME:
        if (!te->mod && !te->ntargs && strcmp(te->name, "Self") == 0) {
            TypeExpr *r = xalloc(sizeof *r);
            *r = *impl->tex;
            r->loc = te->loc;
            for (int i = 0; i < impl->ntparams; i++) {
                TypeExpr *a = te_named(impl->tparams[i], te->loc);
                PUSH(r->targs, r->ntargs, a);
            }
            return r;
        }
        if (te->ntargs) {
            TypeExpr *r = xalloc(sizeof *r);
            *r = *te;
            r->targs = NULL;
            r->ntargs = 0;
            for (int i = 0; i < te->ntargs; i++) {
                TypeExpr *a = self_replaced(te->targs[i], impl);
                PUSH(r->targs, r->ntargs, a);
            }
            return r;
        }
        return te;
    case TE_PTR:
    case TE_SLICE:
    case TE_ARRAY: {
        TypeExpr *r = xalloc(sizeof *r);
        *r = *te;
        r->elem = self_replaced(te->elem, impl);
        return r;
    }
    case TE_FN: {
        TypeExpr *r = xalloc(sizeof *r);
        *r = *te;
        r->params = NULL;
        r->nparams = 0;
        for (int i = 0; i < te->nparams; i++) {
            TypeExpr *a = self_replaced(te->params[i], impl);
            PUSH(r->params, r->nparams, a);
        }
        r->ret = self_replaced(te->ret, impl);
        return r;
    }
    default: return te;
    }
}

// A function inside `trait { }` (`;` instead of a body: a required one) or `impl { }`.
static Decl *parse_item_fn(Decl *owner) {
    bool in_trait = owner->kind == D_TRAIT;
    const char *what = in_trait ? "a trait" : "an `impl`";
    if (!at(T_FN)) {
        eof_guard(peek());
        error_at(peek()->loc, "expected `fn` (%s holds functions only), found `%.*s`", what, peek()->len, peek()->start);
    }
    Decl *d = new_decl(D_FN, next()->loc);
    Token *name = expect(T_IDENT, "a function name");
    d->loc = name->loc;
    d->name = name->str;
    d->owner = owner;
    if (at(T_DOT)) error_at(peek()->loc, "a function in %s is written without its type: `fn %s(...)`", what, name->str);
    if (at(T_LBRACK)) error_at(peek()->loc, "a function in %s cannot have type parameters of its own", what);
    expect(T_LPAREN, "`(`");
    while (!at(T_RPAREN)) {
        Param p = {0};
        Token *pn = expect(T_IDENT, "a parameter name");
        p.loc = pn->loc;
        p.name = pn->str;
        expect(T_COLON, "`:` after the parameter name");
        p.tex = parse_type();
        PUSH(d->params, d->nparams, p);
        if (!accept(T_COMMA)) break;
    }
    expect(T_RPAREN, "`)`");
    if (type_start()) d->tex = parse_type();
    if (in_trait && accept(T_SEMI)) return d; // required: no body
    d->body = parse_block();
    if (!in_trait) { // a method of the impl's type
        d->name = sfmt("%s.%s", owner->name, name->str);
        d->tparams = owner->tparams;
        d->ntparams = owner->ntparams;
        d->nrecv_tparams = owner->ntparams;
        d->recv_generic = owner->ntparams > 0;
        d->tbounds = owner->tbounds;
        for (int i = 0; i < d->nparams; i++) d->params[i].tex = self_replaced(d->params[i].tex, owner);
        d->tex = self_replaced(d->tex, owner);
    }
    return d;
}

static Decl *parse_trait(void) {
    next(); // trait
    Token *n = expect(T_IDENT, "a trait name");
    Decl *d = new_decl(D_TRAIT, n->loc);
    d->name = n->str;
    if (at(T_LBRACK)) error_at(peek()->loc, "a trait cannot have type parameters");
    expect(T_LBRACE, "`{` after the trait name");
    while (!at(T_RBRACE)) {
        if (at(T_EOF)) {
            eof_guard(peek());
            error_at(d->loc, "unclosed `{` of trait `%s`", d->name);
        }
        Decl *m = parse_item_fn(d);
        PUSH(d->items, d->nitems, m);
    }
    next();
    return d;
}

static Decl *parse_impl(void) {
    Token *kw = next(); // impl
    Decl *d = new_decl(D_IMPL, kw->loc);
    Token *tn = expect(T_IDENT, "a trait name after `impl`");
    d->trait_ref = (TraitRef){tn->str, NULL, tn->loc};
    if (at(T_DOT) && peek2(1)->kind == T_IDENT) { // impl m.Trait
        next();
        d->trait_ref.mod = d->trait_ref.name;
        d->trait_ref.name = next()->str;
    }
    if (at(T_LBRACK)) error_at(peek()->loc, "a trait cannot have type arguments");
    expect(T_FOR, "`for` after the trait name");
    if (at(T_STAR) || at(T_LBRACK) || at(T_FN) || at(T_LPAREN))
        error_at(peek()->loc, "an `impl` is for a named type: a struct, an enum with payloads, a generic type or a built-in type such as `i64`");
    Token *n = expect(T_IDENT, "a type name after `for`");
    d->tex = te_named(n->str, n->loc);
    if (at(T_DOT) && peek2(1)->kind == T_IDENT) { // impl Trait for m.Type
        next();
        d->tex->mod = d->tex->name;
        d->tex->name = next()->str;
    }
    d->name = d->tex->name;
    d->loc = n->loc;
    if (accept(T_LBRACK)) parse_tparams(d); // the type's parameters, as in `fn Pair[A, B].m`: `impl Eq for Pair[A: Eq, B: Eq]`
    expect(T_LBRACE, "`{`");
    while (!at(T_RBRACE)) {
        if (at(T_EOF)) {
            eof_guard(peek());
            error_at(kw->loc, "unclosed `{` of `impl %s for %s`", d->trait_ref.name, d->name);
        }
        Decl *m = parse_item_fn(d);
        PUSH(d->items, d->nitems, m);
    }
    next();
    return d;
}

static bool trait_decl_start(int i) { // `trait Name` / `impl Name` at the start of a declaration
    if (toks[i].kind != T_IDENT || toks[i + 1].kind != T_IDENT) return false;
    return strcmp(toks[i].str, "trait") == 0 || strcmp(toks[i].str, "impl") == 0;
}

static bool is_file(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

static char *resolve_import(const char *from_file, const char *name) {
    const char *slash = strrchr(from_file, '/');
    char *dir = slash ? xstrndup(from_file, (size_t)(slash - from_file)) : ".";
    char *cands[4] = {
        sfmt("%s/%s", dir, name),
        sfmt("%s/%s.mg", dir, name),
        g_lib_dir ? sfmt("%s/%s.mg", g_lib_dir, name) : NULL,
        g_lib_dir ? sfmt("%s/%s", g_lib_dir, name) : NULL,
    };
    for (int i = 0; i < 4; i++)
        if (cands[i] && is_file(cands[i])) return cands[i];
    return NULL;
}

const char *g_stdin_name;
char *g_stdin_text;

// Parse a file (once) and return its unit; `plain` is false for `import "x" as m;`.
static Unit *parse_unit(Program *prog, const char *path, const Loc *from, bool plain);

void parse_file(Program *prog, const char *path, const Loc *from) { parse_unit(prog, path, from, true); }

static Unit *parse_unit(Program *prog, const char *path, const Loc *from, bool plain) {
    char real[PATH_MAX], stdin_real[PATH_MAX];
    bool is_stdin = g_stdin_name && (strcmp(path, g_stdin_name) == 0 ||
                                     (realpath(path, real) && realpath(g_stdin_name, stdin_real) &&
                                      strcmp(real, stdin_real) == 0));
    if (!realpath(path, real)) {
        if (is_stdin && strlen(path) < sizeof real) strcpy(real, path); // an unsaved buffer
        else if (from) error_at(*from, "cannot open `%s`", path);
        else fatal("cannot open `%s`", path);
    }
    Unit *unit = map_get(&imported, real);
    if (unit) {
        if (plain) unit->open = true;
        return unit;
    }
    char *src = is_stdin ? g_stdin_text : read_file(path);
    if (!src) fatal("cannot read `%s`", path);
    const char *file = xstrndup(path, strlen(path));
    register_source(file, src);
    unit = xalloc(sizeof *unit);
    unit->file = file;
    unit->id = prog->nunits;
    unit->open = plain;
    PUSH(prog->units, prog->nunits, unit);
    map_put(&imported, xstrndup(real, strlen(real)), unit);

    Token *saved_toks = toks;
    int saved_pos = pos;
    bool saved_eof = eof_error;
    g_err_same_line = true;
    int lex_errors = g_nerrors;
    toks = lex(file, src);
    pos = 0;
    no_struct_lit = false;
    eof_error = false;
    if (g_nerrors > lex_errors) pos = -1; // its tokens are not trustworthy: do not parse this file

    while (pos >= 0 && !at(T_EOF)) {
        bool priv = is_priv(pos);
        if (priv) next();
        Token *t = peek();
        Decl *d = NULL;
        jmp_buf jb, *saved_recover = g_recover;
        int start = pos;
        g_recover = &jb;
        if (setjmp(jb) != 0) {
            g_recover = saved_recover;
            nesting = 0;
            no_struct_lit = false;
            in_closure_params = false;
            skip_declaration(start);
            continue;
        }
        switch (t->kind) {
        case T_IMPORT: {
            if (priv) error_at(t->loc, "`priv` is not allowed before `import`");
            next();
            Token *s = expect(T_STR, "a string after `import`");
            Token *as = NULL;
            if (accept(T_AS)) as = expect(T_IDENT, "a module name after `as`");
            expect(T_SEMI, "`;`");
            char *p = resolve_import(file, s->str);
            if (!p) error_at(s->loc, "cannot find module `%s`", s->str);
            Unit *u = parse_unit(prog, p, &s->loc, !as);
            if (as) {
                Unit *old = map_get(&unit->aliases, as->str);
                if (old && old != u) {
                    Loc *ol = map_get(&unit->alias_locs, as->str);
                    error_at(as->loc, "module name `%s` is already used for another import (line %d)", as->str,
                             ol->line);
                }
                Loc *l = xalloc(sizeof *l);
                *l = as->loc;
                map_put(&unit->aliases, as->str, u);
                if (!old) map_put(&unit->alias_locs, as->str, l);
            }
            g_recover = saved_recover;
            continue;
        }
        case T_FN: d = parse_fn(); break;
        case T_STRUCT:
            next();
            d = parse_struct_decl(false);
            break;
        case T_ENUM:
            next();
            d = new_decl(D_ENUM, peek()->loc);
            d->name = expect(T_IDENT, "an enum name")->str;
            if (accept(T_LBRACK)) parse_tparams(d); // enum Option[T]: a sum type
            d->sum = d->ntparams > 0;
            expect(T_LBRACE, "`{`");
            while (!at(T_RBRACE)) {
                Token *mt = expect(T_IDENT, "an enum member name");
                VariantDecl var = {mt->str, mt->loc, VF_UNIT, NULL, 0};
                if (accept(T_LPAREN)) { // Name(A, B)
                    var.form = VF_TUPLE;
                    while (!at(T_RPAREN)) {
                        Param p = {0};
                        p.loc = peek()->loc;
                        p.name = sfmt("%d", var.nfields);
                        p.tex = parse_type();
                        PUSH(var.fields, var.nfields, p);
                        if (!accept(T_COMMA)) break;
                    }
                    expect(T_RPAREN, "`)`");
                } else if (accept(T_LBRACE)) { // Name { a: A, b: B }
                    var.form = VF_STRUCT;
                    while (!at(T_RBRACE)) {
                        Param p = {0};
                        Token *fn = expect(T_IDENT, "a field name");
                        p.name = fn->str;
                        p.loc = fn->loc;
                        expect(T_COLON, "`:`");
                        p.tex = parse_type();
                        PUSH(var.fields, var.nfields, p);
                        if (!accept(T_COMMA)) break;
                    }
                    expect(T_RBRACE, "`}`");
                }
                if (var.form != VF_UNIT) d->sum = true;
                Expr *v = accept(T_ASSIGN) ? parse_expr() : NULL;
                int n = d->nmembers;
                PUSH(d->members, n, mt->str);
                n = d->nmembers;
                PUSH(d->variants, n, var);
                PUSH(d->member_vals, d->nmembers, v);
                if (!accept(T_COMMA)) break;
            }
            expect(T_RBRACE, "`}`");
            break;
        case T_CONST:
            next();
            d = new_decl(D_CONST, peek()->loc);
            d->name = expect(T_IDENT, "a constant name")->str;
            if (accept(T_COLON)) d->tex = parse_type();
            expect(T_ASSIGN, "`=`");
            d->init = parse_expr();
            expect(T_SEMI, "`;`");
            break;
        case T_VAR:
            next();
            d = new_decl(D_VAR, peek()->loc);
            d->name = expect(T_IDENT, "a variable name")->str;
            if (accept(T_COLON)) d->tex = parse_type();
            if (accept(T_ASSIGN)) d->init = parse_expr();
            else if (!d->tex) error_at(peek()->loc, "global variable needs a type or an initializer");
            expect(T_SEMI, "`;`");
            break;
        case T_LET:
            error_at(t->loc, "`let` is not allowed at top level; use `const` or `var`");
        case T_IDENT:
            if (low_decl_start(pos)) { // union, packed, align(N)
                d = parse_low_decl();
                break;
            }
            if (trait_decl_start(pos)) { // trait: `trait Name { ... }`, `impl Trait for Type { ... }`
                if (priv && strcmp(t->str, "impl") == 0) error_at(t->loc, "`priv` is not allowed before `impl`");
                d = strcmp(t->str, "trait") == 0 ? parse_trait() : parse_impl();
                break;
            }
            // `type Name = T;` (`type` is only special here, so it stays usable as a name)
            if (strcmp(t->str, "type") == 0 && peek2(1)->kind == T_IDENT) {
                next();
                d = new_decl(D_ALIAS, peek()->loc);
                d->name = next()->str;
                if (accept(T_LBRACK)) parse_tparams(d);
                expect(T_ASSIGN, "`=` after the alias name");
                d->tex = parse_type();
                expect(T_SEMI, "`;`");
                break;
            }
            // fallthrough
        default:
            error_at(t->loc, "expected a declaration, found `%.*s`", t->len, t->start);
        }
        g_recover = saved_recover;
        d->priv = priv;
        d->unit = unit;
        PUSH(prog->decls, prog->n, d);
        for (int i = 0; d->kind == D_IMPL && i < d->nitems; i++) { // trait: an impl's functions are methods
            d->items[i]->unit = unit;
            PUSH(prog->decls, prog->n, d->items[i]);
        }
        for (int i = 0; d->kind == D_TRAIT && i < d->nitems; i++) d->items[i]->unit = unit;
    }

    toks = saved_toks;
    pos = saved_pos;
    eof_error = saved_eof;
    return unit;
}
