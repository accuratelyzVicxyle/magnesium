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
    if (t->kind != k) error_at(t->loc, "expected %s, found `%.*s`", what, t->len, t->start);
    return next();
}

static Expr *parse_expr(void);
static Stmt *parse_stmt(void);
static Stmt *parse_block(void);

// ---------------------------------------------------------------- types

static bool type_start(void) {
    TokKind k = peek()->kind;
    return k == T_IDENT || k == T_STAR || k == T_LBRACK || k == T_FN;
}

static TypeExpr *parse_type(void) {
    TypeExpr *te = xalloc(sizeof *te);
    Token *t = next();
    te->loc = t->loc;
    switch (t->kind) {
    case T_IDENT:
        te->kind = TE_NAME;
        te->name = t->str;
        break;
    case T_STAR:
        te->kind = TE_PTR;
        te->elem = parse_type();
        break;
    case T_LBRACK: {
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
        return e;
    }
    case T_IDENT:
        // `Name { field: value, ... }` or `Name {}`
        if (at(T_LBRACE) && !no_struct_lit &&
            (peek2(1)->kind == T_RBRACE ||
             (peek2(1)->kind == T_IDENT && peek2(2)->kind == T_COLON))) {
            e = new_expr(E_STRUCT_LIT, t->loc);
            e->str = t->str;
            next();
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
            return e;
        }
        e = new_expr(E_IDENT, t->loc);
        e->str = t->str;
        return e;
    default:
        error_at(t->loc, "expected an expression, found `%.*s`", t->len, t->start);
    }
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
            e = c;
        } else if (accept(T_LBRACK)) {
            Expr *ix = new_expr(E_INDEX, t->loc);
            ix->a = e;
            bool saved = no_struct_lit;
            no_struct_lit = false;
            ix->b = parse_expr();
            no_struct_lit = saved;
            expect(T_RBRACK, "`]`");
            e = ix;
        } else if (accept(T_DOT)) {
            Expr *f = new_expr(E_FIELD, t->loc);
            f->a = e;
            f->str = expect(T_IDENT, "a field name after `.`")->str;
            e = f;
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
        e->a = parse_unary();
        return e;
    }
    case T_ANDAND: { // `&&x` is `&(&x)`
        next();
        Expr *inner = new_expr(E_UNARY, t->loc);
        inner->op = T_AMP;
        inner->a = parse_unary();
        Expr *e = new_expr(E_UNARY, t->loc);
        e->op = T_AMP;
        e->a = inner;
        return e;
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
        e = c;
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
    Expr *lhs = parse_cast();
    for (;;) {
        Token *t = peek();
        int prec = binprec(t->kind);
        if (!prec || prec < minprec) return lhs;
        next();
        Expr *rhs = parse_binary(prec + 1);
        if (prec == 3 && binprec(peek()->kind) == 3)
            error_at(peek()->loc, "comparison operators cannot be chained; use parentheses");
        Expr *e = new_expr(E_BINARY, t->loc);
        e->op = t->kind;
        e->a = lhs;
        e->b = rhs;
        lhs = e;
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

static Stmt *parse_block(void) {
    Stmt *b = new_stmt(S_BLOCK, expect(T_LBRACE, "`{`")->loc);
    while (!at(T_RBRACE)) {
        if (at(T_EOF)) error_at(b->loc, "unclosed `{`");
        Stmt *s = parse_stmt();
        PUSH(b->stmts, b->nstmts, s);
    }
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
    if (accept(T_ELSE)) s->els = at(T_IF) ? parse_if() : parse_block();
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
        expect(T_DOTDOT, "`..`");
        s->e2 = parse_header_expr();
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
        next();
        s = new_stmt(S_DEFER, t->loc);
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

static Decl *parse_fn(void) {
    Decl *d = new_decl(D_FN, expect(T_FN, "`fn`")->loc);
    Token *name = expect(T_IDENT, "a function name");
    d->loc = name->loc;
    d->name = name->str;
    if (accept(T_DOT)) // method: fn Type.name(...)
        d->name = sfmt("%s.%s", d->name, expect(T_IDENT, "a method name")->str);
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

void parse_file(Program *prog, const char *path, const Loc *from) {
    char real[PATH_MAX];
    if (!realpath(path, real)) {
        if (from) error_at(*from, "cannot open `%s`", path);
        fatal("cannot open `%s`", path);
    }
    if (map_get(&imported, real)) return;
    map_put(&imported, xstrndup(real, strlen(real)), (void *)1);

    char *src = read_file(path);
    if (!src) fatal("cannot read `%s`", path);
    const char *file = xstrndup(path, strlen(path));
    register_source(file, src);

    Token *saved_toks = toks;
    int saved_pos = pos;
    toks = lex(file, src);
    pos = 0;
    no_struct_lit = false;

    while (!at(T_EOF)) {
        Token *t = peek();
        Decl *d = NULL;
        switch (t->kind) {
        case T_IMPORT: {
            next();
            Token *s = expect(T_STR, "a string after `import`");
            expect(T_SEMI, "`;`");
            char *p = resolve_import(file, s->str);
            if (!p) error_at(s->loc, "cannot find module `%s`", s->str);
            parse_file(prog, p, &s->loc);
            continue;
        }
        case T_FN: d = parse_fn(); break;
        case T_STRUCT:
            next();
            d = new_decl(D_STRUCT, peek()->loc);
            d->name = expect(T_IDENT, "a struct name")->str;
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
        default:
            error_at(t->loc, "expected a declaration, found `%.*s`", t->len, t->start);
        }
        PUSH(prog->decls, prog->n, d);
    }

    toks = saved_toks;
    pos = saved_pos;
}
