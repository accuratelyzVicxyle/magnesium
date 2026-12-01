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
static Stmt *parse_stmt(void);
static Stmt *parse_block(void);
static int nesting; // current recursion depth of the parser itself
static void enter(Loc loc);

// ---------------------------------------------------------------- types

static bool type_start(void) {
    TokKind k = peek()->kind;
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
            do {
                if (at(T_RBRACK)) break;
                TypeExpr *a = parse_type();
                PUSH(te->targs, te->ntargs, a);
            } while (accept(T_COMMA));
            if (!te->ntargs) error_at(peek()->loc, "expected a type argument, found `]`");
            expect(T_RBRACK, "`]`");
        }
        break;
    case T_STAR:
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
        te->len = parse_expr();
        no_struct_lit = saved;
        expect(T_RBRACK, "`]`");
        te->elem = parse_type();
        break;
    }
    case T_FN:
        te->kind = TE_FN;
        expect(T_LPAREN, "`(`");
        while (!at(T_RPAREN)) {
            if (at(T_IDENT) && peek2(1)->kind == T_COLON) pos += 2; // optional name
            TypeExpr *p = parse_type();
            PUSH(te->params, te->nparams, p);
            if (!accept(T_COMMA)) break;
        }
        expect(T_RPAREN, "`)`");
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
        no_struct_lit = saved;
        expect(T_RPAREN, "`)`");
        return e;
    }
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
        eof_guard(t);
        error_at(t->loc, "expected an expression, found `%.*s`", t->len, t->start);
    }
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

static bool type_only_at(int i) {
    while (toks[i].kind == T_STAR) i++;
    if (toks[i].kind == T_FN) return true;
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

static Expr *parse_postfix(void) {
    Expr *e = parse_primary();
    for (;;) {
        Token *t = peek();
        if (accept(T_LPAREN)) {
            Expr *c = new_expr(E_CALL, t->loc);
            c->a = e;
            bool saved = no_struct_lit;
            no_struct_lit = false;
            while (!at(T_RPAREN)) {
                Expr *arg = parse_expr();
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
            f->str = expect(T_IDENT, "a field name after `.`")->str;
            e = fin(f);
            if (e->a->kind == E_IDENT && struct_lit_ahead() && !no_struct_lit) { // m.Name { ... }
                Expr *sl = new_expr(E_STRUCT_LIT, e->loc);
                sl->tex = expr_type(e);
                sl->str = sl->tex->name;
                next();
                e = parse_struct_body(sl);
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

static Expr *parse_binary(int minprec) {
    enter(peek()->loc);
    Expr *lhs = parse_cast();
    for (;;) {
        Token *t = peek();
        int prec = binprec(t->kind);
        if (!prec || prec < minprec) {
            nesting--;
            return lhs;
        }
        next();
        Expr *rhs = parse_binary(prec + 1);
        if (prec == 3 && binprec(peek()->kind) == 3)
            error_at(peek()->loc, "comparison operators cannot be chained; use parentheses");
        Expr *e = new_expr(E_BINARY, t->loc);
        e->op = t->kind;
        e->a = lhs;
        e->b = rhs;
        lhs = fin(e);
    }
}

static Expr *parse_expr(void) { return parse_binary(1); }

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

static bool is_priv(int i) { // `priv` before a declaration (a contextual keyword)
    if (toks[i].kind != T_IDENT || strcmp(toks[i].str, "priv") != 0) return false;
    TokKind k = toks[i + 1].kind;
    return k == T_FN || k == T_STRUCT || k == T_ENUM || k == T_CONST || k == T_VAR || k == T_IMPORT ||
           (k == T_IDENT && strcmp(toks[i + 1].str, "type") == 0);
}

static bool decl_start(int i) {
    if (is_priv(i)) return true;
    TokKind k = toks[i].kind;
    if (k == T_FN || k == T_STRUCT || k == T_ENUM || k == T_CONST || k == T_VAR || k == T_IMPORT) return true;
    return k == T_IDENT && strcmp(toks[i].str, "type") == 0 && toks[i + 1].kind == T_IDENT;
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

static Stmt *parse_if(void) {
    Stmt *s = new_stmt(S_IF, next()->loc);
    s->e = parse_header_expr();
    s->body = parse_block();
    if (accept(T_ELSE)) {
        enter(s->loc); // an `else if` chain is as deep as it is long
        s->els = at(T_IF) ? parse_if() : parse_block();
        nesting--;
    }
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
        s->name = expect(T_IDENT, "a loop variable name")->str;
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
                    Expr *p = parse_header_expr();
                    PUSH(arm->pats, arm->npats, p);
                } while (accept(T_COMMA));
            }
            expect(T_ARROW, "`=>`");
            arm->body = parse_block();
            accept(T_COMMA);
            PUSH(s->stmts, s->nstmts, arm);
        }
        next();
        return s;
    case T_LBRACE: return parse_block();
    default: return parse_simple();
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
    do {
        if (at(T_RBRACK) && d->ntparams > first) break;
        const char *n = expect(T_IDENT, "a type parameter name")->str;
        PUSH(d->tparams, d->ntparams, n);
    } while (accept(T_COMMA));
    expect(T_RBRACK, "`]`");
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
            d = new_decl(D_STRUCT, peek()->loc);
            d->name = expect(T_IDENT, "a struct name")->str;
            if (accept(T_LBRACK)) parse_tparams(d);
            expect(T_LBRACE, "`{`");
            while (!at(T_RBRACE)) {
                Param p = {0};
                Token *fn = expect(T_IDENT, "a field name");
                p.name = fn->str;
                p.loc = fn->loc;
                expect(T_COLON, "`:`");
                p.tex = parse_type();
                PUSH(d->params, d->nparams, p);
                if (!accept(T_COMMA) && !accept(T_SEMI)) break;
            }
            expect(T_RBRACE, "`}`");
            break;
        case T_ENUM:
            next();
            d = new_decl(D_ENUM, peek()->loc);
            d->name = expect(T_IDENT, "an enum name")->str;
            expect(T_LBRACE, "`{`");
            while (!at(T_RBRACE)) {
                const char *m = expect(T_IDENT, "an enum member name")->str;
                Expr *v = accept(T_ASSIGN) ? parse_expr() : NULL;
                int n = d->nmembers;
                PUSH(d->members, n, m);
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
    }

    toks = saved_toks;
    pos = saved_pos;
    eof_error = saved_eof;
    return unit;
}
