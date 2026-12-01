// mgfmt/parser - a recursive-descent parser for Magnesium, written in Magnesium.
//
// It follows src/parse.c function for function: the same grammar, the same
// operator precedence, the same error messages. What it builds is different:
// a tree (mgfmt/ast) that keeps parentheses and refers back to the tokens, so
// the source can be printed again from it.
//
// Like the C parser it refuses code that is nested more than 1500 levels deep,
// so nothing built on the tree has to fear for its stack.
//
// Names: Parser, parse_*.
import "support";
import "lexer";
import "ast";

struct Parser {
    lx: *Lexer,
    toks: *Token,
    sig: *i64, // indexes of the tokens that are not comments; the last one is EOF
    nsig: i64,
    pos: i64, // index into `sig` of the next token
    last: i64, // token index of the token consumed last
    no_struct_lit: bool, // set while parsing `if`/`while`/`for`/`match` headers
    nesting: i64, // how deep the parser's own recursion is
    failed: bool,
    msg: ByteBuf,
}

// ---------------------------------------------------------------- tokens

fn Parser.peek(self: *Parser) i64 { return self.sig[self.pos]; }

fn Parser.kind(self: *Parser) i32 { return self.toks[self.sig[self.pos]].kind; }

// Kind of the token `n` places ahead; EOF if the file ends before that.
fn Parser.kind_at(self: *Parser, n: i64) i32 {
    var i = self.pos + n;
    if i >= self.nsig { i = self.nsig - 1; }
    return self.toks[self.sig[i]].kind;
}

fn Parser.at(self: *Parser, kind: i32) bool { return self.toks[self.sig[self.pos]].kind == kind; }

fn Parser.next(self: *Parser) i64 {
    let t = self.sig[self.pos];
    if self.toks[t].kind != TK.EOF {
        self.pos += 1;
        self.last = t;
    }
    return t;
}

fn Parser.accept(self: *Parser, kind: i32) bool {
    if !self.at(kind) { return false; }
    self.next();
    return true;
}

// True while a `closer`-terminated list or block has more to parse.
fn Parser.more(self: *Parser, closer: i32) bool { return !self.failed && !self.at(closer); }

// Report an error at token `tok`. Only the first error is reported; after it
// the parser sees nothing but the end of the file, so every loop winds down.
fn Parser.error_at(self: *Parser, tok: i64, msg: *u8) {
    if self.failed { return; }
    self.failed = true;
    let t = &self.toks[tok];
    diag_error_at(self.lx.file, self.lx.src, t.line, t.col, msg);
    self.pos = self.nsig - 1;
}

// "expected <what>, found `<the next token>`"
fn Parser.error_expected(self: *Parser, what: *u8) {
    if self.failed { return; }
    let t = &self.toks[self.peek()];
    self.msg.clear();
    self.msg.puts("expected ");
    self.msg.puts(what);
    self.msg.puts(", found `");
    if t.kind == TK.EOF { self.msg.puts("end of file"); } else { self.msg.write(self.lx.src + t.start, t.len); }
    self.msg.put('`');
    self.error_at(self.peek(), self.msg.cstr());
}

fn Parser.expect(self: *Parser, kind: i32, what: *u8) i64 {
    if !self.at(kind) { self.error_expected(what); }
    return self.next();
}

// After a list element: consume the comma, if there is one, and say whether
// the list may continue. A comma right before `closer` is marked optional.
fn Parser.list_comma(self: *Parser, closer: i32) bool {
    if !self.at(TK.COMMA) { return false; }
    let comma = self.next();
    if self.at(closer) { self.toks[comma].flags |= TF_OPTIONAL; }
    return true;
}

fn Parser.finish(self: *Parser, n: *Ast) *Ast {
    n.end = self.last;
    return n;
}

// One level deeper into the grammar (a block, an operand, an `else if`, a
// type inside a type). `tok` is where to complain if that is too deep.
fn Parser.enter(self: *Parser, tok: i64) {
    self.nesting += 1;
    if self.nesting > AST_MAX_NESTING { self.error_at(tok, "code is nested too deeply (more than 1500 levels)"); }
}

fn Parser.check_depth(self: *Parser, n: *Ast, tok: i64) {
    if n.depth > AST_MAX_NESTING {
        self.error_at(tok,
                      "expression is too deep or too long (more than 1500 levels); split it into several statements");
    }
}

// Finish an expression node that has operands: record how tall the tree under
// it is, and refuse it at token `tok` if that is too tall. (Recursion depth
// alone does not catch `a + a + a + ...`, which the parser loops over.)
fn Parser.fin(self: *Parser, n: *Ast, tok: i64) *Ast {
    var d = 0;
    if n.a != null && n.a.depth > d { d = n.a.depth; }
    if n.b != null && n.b.depth > d { d = n.b.depth; }
    if n.c != null && n.c.depth > d { d = n.c.depth; }
    for i in 0..n.nkids {
        if n.kids[i].depth > d { d = n.kids[i].depth; }
    }
    n.depth = d + 1;
    self.check_depth(n, tok);
    return self.finish(n);
}

// ---------------------------------------------------------------- types

fn parse_type_start(p: *Parser) bool {
    let k = p.kind();
    return k == TK.IDENT || k == TK.STAR || k == TK.LBRACK || k == TK.FN;
}

fn parse_type(p: *Parser) *Ast {
    p.enter(p.peek());
    let n = parse_type_inner(p);
    p.nesting -= 1;
    return n;
}

fn parse_type_inner(p: *Parser) *Ast {
    if !parse_type_start(p) {
        p.error_expected("a type");
        return ast_new(AK.TypeName, p.peek());
    }
    let t = p.next();
    var n: *Ast = null;
    match p.toks[t].kind {
        TK.IDENT => {
            n = ast_new(AK.TypeName, t);
            n.name = t;
            if p.at(TK.DOT) && p.kind_at(1) == TK.IDENT { // mod.Name
                p.next();
                n.name = p.next();
                n.flags |= AF_QUALIFIED;
            }
            if p.accept(TK.LBRACK) { // Name[A, B]
                if p.at(TK.RBRACK) { p.error_expected("a type argument"); }
                while p.more(TK.RBRACK) {
                    ast_add(n, parse_type(p));
                    if !p.list_comma(TK.RBRACK) { break; }
                }
                p.expect(TK.RBRACK, "`]`");
            }
        }
        TK.STAR => {
            n = ast_new(AK.TypePtr, t);
            n.a = parse_type(p);
        }
        TK.LBRACK => {
            if p.accept(TK.RBRACK) {
                n = ast_new(AK.TypeSlice, t);
                n.a = parse_type(p);
            } else {
                n = ast_new(AK.TypeArray, t);
                let saved = p.no_struct_lit;
                p.no_struct_lit = false;
                n.a = parse_expr(p);
                p.no_struct_lit = saved;
                p.expect(TK.RBRACK, "`]`");
                n.b = parse_type(p);
            }
        }
        else => {
            n = ast_new(AK.TypeFn, t);
            p.expect(TK.LPAREN, "`(`");
            while p.more(TK.RPAREN) {
                let param = ast_new(AK.TypeParam, p.peek());
                if p.at(TK.IDENT) && p.kind_at(1) == TK.COLON { // optional name
                    param.name = p.next();
                    p.next();
                }
                param.a = parse_type(p);
                ast_add(n, p.finish(param));
                if !p.list_comma(TK.RPAREN) { break; }
            }
            p.expect(TK.RPAREN, "`)`");
            if parse_type_start(p) { n.a = parse_type(p); }
        }
    }
    return p.finish(n);
}

// ---------------------------------------------------------------- expressions

fn parse_primary(p: *Parser) *Ast {
    let t = p.peek();
    var n: *Ast = null;
    match p.toks[t].kind {
        TK.INT => { p.next(); return ast_new(AK.Int, t); }
        TK.CHAR => { p.next(); return ast_new(AK.Char, t); }
        TK.FLOAT => { p.next(); return ast_new(AK.Float, t); }
        TK.STR => { p.next(); return ast_new(AK.Str, t); }
        TK.TRUE, TK.FALSE => { p.next(); return ast_new(AK.Bool, t); }
        TK.NULL => { p.next(); return ast_new(AK.Null, t); }
        TK.UNDEFINED => { p.next(); return ast_new(AK.Undefined, t); }
        TK.SIZEOF => {
            p.next();
            n = ast_new(AK.SizeOf, t);
            p.expect(TK.LPAREN, "`(` after `sizeof`");
            n.a = parse_type(p);
            p.expect(TK.RPAREN, "`)`");
        }
        TK.LPAREN => {
            p.next();
            n = ast_new(AK.Paren, t);
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            n.a = parse_expr(p);
            p.no_struct_lit = saved;
            p.expect(TK.RPAREN, "`)`");
            n.depth = n.a.depth; // parentheses are no level of their own
        }
        TK.LBRACK => {
            p.next();
            n = ast_new(AK.ArrayLit, t);
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            while p.more(TK.RBRACK) {
                ast_add(n, parse_expr(p));
                if !p.list_comma(TK.RBRACK) { break; }
            }
            p.no_struct_lit = saved;
            p.expect(TK.RBRACK, "`]`");
            return p.fin(n, t);
        }
        TK.IDENT => {
            p.next();
            // `Name { field: value, ... }` or `Name {}`
            let k1 = p.kind_at(1);
            if p.at(TK.LBRACE) && p.no_struct_lit && k1 == TK.IDENT && p.kind_at(2) == TK.COLON {
                p.msg.clear();
                p.msg.puts("a struct literal in a condition or loop header needs parentheses: `(");
                p.msg.write(p.lx.src + p.toks[t].start, p.toks[t].len);
                p.msg.puts(" { ... })`");
                p.error_at(t, p.msg.cstr());
            }
            if p.at(TK.LBRACE) && !p.no_struct_lit &&
               (k1 == TK.RBRACE || (k1 == TK.IDENT && p.kind_at(2) == TK.COLON)) {
                n = ast_new(AK.StructLit, t);
                n.name = t;
                p.next();
                let saved = p.no_struct_lit;
                p.no_struct_lit = false;
                while p.more(TK.RBRACE) {
                    let init = ast_new(AK.FieldInit, p.peek());
                    init.name = p.expect(TK.IDENT, "a field name");
                    p.expect(TK.COLON, "`:`");
                    init.a = parse_expr(p);
                    init.depth = init.a.depth;
                    ast_add(n, p.finish(init));
                    if !p.list_comma(TK.RBRACE) { break; }
                }
                p.no_struct_lit = saved;
                p.expect(TK.RBRACE, "`}`");
                return p.fin(n, t);
            } else {
                n = ast_new(AK.Ident, t);
                n.name = t;
            }
        }
        else => {
            p.error_expected("an expression");
            return ast_new(AK.Ident, t);
        }
    }
    return p.finish(n);
}

// Index into `sig` just after the bracket or parenthesis that closes the one at `i`, or -1.
fn parse_skip_brackets(p: *Parser, start: i64) i64 {
    var depth = 0;
    var i = start;
    while i < p.nsig {
        let k = p.toks[p.sig[i]].kind;
        if k == TK.EOF { return -1; }
        if k == TK.LBRACK || k == TK.LPAREN { depth += 1; }
        if k == TK.RBRACK || k == TK.RPAREN {
            depth -= 1;
            if depth == 0 { return i + 1; }
        }
        i += 1;
    }
    return -1;
}

// Does the token at `sig[i]` start something that can only be a type (so that inside
// `name[...]` it is a type argument)? `[]T`, `[N]T`, `fn(...)`, and those behind `*`.
// The same rule as type_only_at() in src/parse.c.
fn parse_type_only_at(p: *Parser, start: i64) bool {
    var i = start;
    while p.toks[p.sig[i]].kind == TK.STAR { i += 1; }
    let k0 = p.toks[p.sig[i]].kind;
    if k0 == TK.FN { return true; }
    if k0 != TK.LBRACK { return false; }
    if p.toks[p.sig[i + 1]].kind == TK.RBRACK { return true; }
    let j = parse_skip_brackets(p, i);
    if j < 0 { return false; }
    let k = p.toks[p.sig[j]].kind;
    return k == TK.IDENT || k == TK.STAR || k == TK.FN || (k == TK.LBRACK && parse_type_only_at(p, j));
}

fn parse_index_item(p: *Parser) *Ast {
    if parse_type_only_at(p, p.pos) { return parse_type(p); }
    return parse_expr(p);
}

// `Name[A] {`, `m.Name {` and `m.Name[A] {` start a struct literal (like `Name {`).
fn parse_struct_lit_type(e: *Ast) bool {
    var b = e;
    if b.kind == AK.Index { b = b.a; }
    if b.kind == AK.Field { b = b.a; }
    return b.kind == AK.Ident;
}

fn parse_struct_lit_ahead(p: *Parser) bool {
    let k1 = p.kind_at(1);
    return p.at(TK.LBRACE) && (k1 == TK.RBRACE || (k1 == TK.IDENT && p.kind_at(2) == TK.COLON));
}

// The fields of a struct literal, from its `{`; `n` is the StructLit.
fn parse_struct_body(p: *Parser, n: *Ast, t: i64) *Ast {
    p.next();
    let saved = p.no_struct_lit;
    p.no_struct_lit = false;
    while p.more(TK.RBRACE) {
        let init = ast_new(AK.FieldInit, p.peek());
        init.name = p.expect(TK.IDENT, "a field name");
        p.expect(TK.COLON, "`:`");
        init.a = parse_expr(p);
        init.depth = init.a.depth;
        ast_add(n, p.finish(init));
        if !p.list_comma(TK.RBRACE) { break; }
    }
    p.no_struct_lit = saved;
    p.expect(TK.RBRACE, "`}`");
    let ty = n.a; // the type is no part of the literal's height (as in the compiler)
    n.a = null;
    p.fin(n, t);
    n.a = ty;
    return n;
}

// Can `e` (the type of a struct literal) be read as a type? (src/parse.c: expr_to_type)
fn parse_spells_type(p: *Parser, e: *Ast) bool {
    if ast_is_type(e) || e.kind == AK.Ident { return true; }
    if e.kind == AK.Field { return e.a.kind == AK.Ident; }
    if e.kind == AK.Unary { return p.toks[e.name].kind == TK.STAR && parse_spells_type(p, e.a); }
    if e.kind == AK.Index && e.flags & AF_RANGE == 0 && e.b != null {
        if !(e.a.kind == AK.Ident || (e.a.kind == AK.Field && e.a.a.kind == AK.Ident)) { return false; }
        if e.flags & AF_TARGS != 0 {
            for k in 0..e.nkids {
                if !parse_spells_type(p, e.kids[k]) { return false; }
            }
            return true;
        }
        return parse_spells_type(p, e.b);
    }
    return false;
}

fn parse_postfix(p: *Parser) *Ast {
    var e = parse_primary(p);
    loop {
        if p.at(TK.LPAREN) {
            let open = p.next();
            let call = ast_new(AK.Call, e.tok);
            call.a = e;
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            while p.more(TK.RPAREN) {
                ast_add(call, parse_expr(p));
                if !p.list_comma(TK.RPAREN) { break; }
            }
            p.no_struct_lit = saved;
            p.expect(TK.RPAREN, "`)`");
            e = p.fin(call, open);
        } else if p.at(TK.LBRACK) {
            let open = p.next();
            let ix = ast_new(AK.Index, e.tok);
            ix.a = e;
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            // a[i], or a slice: a[lo..hi], a[lo..], a[..hi], a[..]; or type arguments f[A, B]
            if !p.at(TK.DOTDOT) && !p.at(TK.DOTDOTEQ) { ix.b = parse_index_item(p); }
            if p.at(TK.DOTDOTEQ) { p.error_at(p.peek(), "a slice excludes its end: write `lo..hi`, not `lo..=hi`"); }
            if p.at(TK.DOTDOT) && (ix.b == null || !ast_is_type(ix.b)) {
                ix.flags |= AF_RANGE;
                ix.name = p.next();
                if !p.at(TK.RBRACK) { ix.c = parse_expr(p); }
            } else if ix.b != null && p.at(TK.COMMA) {
                ix.flags |= AF_TARGS;
                ast_add(ix, ix.b);
                while p.list_comma(TK.RBRACK) && !p.at(TK.RBRACK) && !p.failed { ast_add(ix, parse_index_item(p)); }
            }
            p.no_struct_lit = saved;
            p.expect(TK.RBRACK, "`]`");
            e = p.fin(ix, open);
            if parse_struct_lit_type(e) && p.no_struct_lit && p.at(TK.LBRACE) && p.kind_at(1) == TK.IDENT &&
               p.kind_at(2) == TK.COLON {
                let name = e.a.tok;
                var nt = name;
                if e.a.kind == AK.Field { nt = e.a.name; }
                p.msg.clear();
                p.msg.puts("a struct literal in a condition or loop header needs parentheses: `(");
                p.msg.write(p.lx.src + p.toks[nt].start, p.toks[nt].len);
                p.msg.puts("[...] { ... })`");
                p.error_at(open, p.msg.cstr());
            }
            if parse_struct_lit_type(e) && parse_struct_lit_ahead(p) && !p.no_struct_lit {
                if !parse_spells_type(p, e) { p.error_at(open, "expected a struct type before `{`"); }
                let sl = ast_new(AK.StructLit, e.tok);
                sl.a = e;
                e = parse_struct_body(p, sl, open);
            }
        } else if p.at(TK.DOT) {
            let dot = p.next();
            let f = ast_new(AK.Field, e.tok);
            f.a = e;
            f.name = p.expect(TK.IDENT, "a field name after `.`");
            e = p.fin(f, dot);
            if e.a.kind == AK.Ident && parse_struct_lit_ahead(p) && !p.no_struct_lit { // m.Name { ... }
                let sl = ast_new(AK.StructLit, e.tok);
                sl.a = e;
                e = parse_struct_body(p, sl, dot);
            }
        } else {
            return e;
        }
    }
}

fn parse_unary(p: *Parser) *Ast {
    let t = p.peek();
    match p.toks[t].kind {
        TK.MINUS, TK.BANG, TK.TILDE, TK.AMP, TK.STAR => {
            p.next();
            let n = ast_new(AK.Unary, t);
            n.name = t;
            p.enter(t);
            n.a = parse_unary(p);
            p.nesting -= 1;
            return p.fin(n, t);
        }
        // try x / try x else value
        TK.TRY => {
            p.next();
            let n = ast_new(AK.Try, t);
            p.enter(t);
            n.a = parse_unary(p);
            if p.accept(TK.ELSE) { n.b = parse_unary(p); }
            p.nesting -= 1;
            return p.fin(n, t);
        }
        // `&&x` is `&(&x)`; the tree keeps it as one operator token, two levels tall
        TK.ANDAND => {
            p.next();
            let n = ast_new(AK.Unary, t);
            n.name = t;
            n.a = parse_unary(p);
            p.fin(n, t);
            n.depth += 1;
            p.check_depth(n, t);
            return n;
        }
    }
    return parse_postfix(p);
}

fn parse_cast(p: *Parser) *Ast {
    var e = parse_unary(p);
    while p.at(TK.AS) {
        let n = ast_new(AK.Cast, e.tok);
        n.name = p.next();
        n.a = e;
        n.b = parse_type(p);
        e = p.fin(n, n.name);
    }
    return e;
}

fn parse_binary(p: *Parser, min_prec: i64) *Ast {
    p.enter(p.peek());
    var lhs = parse_cast(p);
    loop {
        let op = p.peek();
        let prec = ast_binary_prec(p.toks[op].kind);
        if prec == 0 || prec < min_prec {
            p.nesting -= 1;
            return lhs;
        }
        p.next();
        let rhs = parse_binary(p, prec + 1);
        if prec == 3 && ast_binary_prec(p.kind()) == 3 {
            p.error_at(p.peek(), "comparison operators cannot be chained; use parentheses");
        }
        let n = ast_new(AK.Binary, lhs.tok);
        n.name = op;
        n.a = lhs;
        n.b = rhs;
        lhs = p.fin(n, op);
    }
}

fn parse_expr(p: *Parser) *Ast { return parse_binary(p, 1); }

// An expression in a statement header, where `name {` starts the body rather
// than a struct literal.
fn parse_header_expr(p: *Parser) *Ast {
    let saved = p.no_struct_lit;
    p.no_struct_lit = true;
    let e = parse_expr(p);
    p.no_struct_lit = saved;
    return e;
}

// ---------------------------------------------------------------- statements

fn parse_block(p: *Parser) *Ast {
    let b = ast_new(AK.Block, p.peek());
    p.expect(TK.LBRACE, "`{`");
    p.enter(b.tok);
    while p.more(TK.RBRACE) {
        if p.at(TK.EOF) {
            p.error_at(b.tok, "unclosed `{`");
            break;
        }
        ast_add(b, parse_stmt(p));
    }
    p.nesting -= 1;
    p.next();
    return p.finish(b);
}

// An assignment or an expression statement, with its `;`.
fn parse_simple(p: *Parser) *Ast {
    let first = p.peek();
    let e = parse_expr(p);
    let k = p.kind();
    var s: *Ast = null;
    if k == TK.ASSIGN || (k >= TK.PLUSEQ && k <= TK.SHREQ) {
        s = ast_new(AK.Assign, first);
        s.name = p.next();
        s.a = e;
        s.b = parse_expr(p);
    } else {
        s = ast_new(AK.ExprStmt, first);
        s.a = e;
    }
    p.expect(TK.SEMI, "`;`");
    return p.finish(s);
}

fn parse_if(p: *Parser) *Ast {
    let s = ast_new(AK.If, p.next());
    s.a = parse_header_expr(p);
    s.b = parse_block(p);
    if p.accept(TK.ELSE) {
        p.enter(s.tok); // an `else if` chain is as deep as it is long
        if p.at(TK.IF) { s.c = parse_if(p); } else { s.c = parse_block(p); }
        p.nesting -= 1;
    }
    return p.finish(s);
}

fn parse_stmt(p: *Parser) *Ast {
    let t = p.peek();
    var s: *Ast = null;
    match p.toks[t].kind {
        TK.LET, TK.VAR => {
            p.next();
            s = ast_new(AK.Let, t);
            if p.toks[t].kind == TK.VAR { s.flags |= AF_MUT; }
            s.name = p.expect(TK.IDENT, "a variable name");
            if p.accept(TK.COLON) { s.a = parse_type(p); }
            if p.accept(TK.ASSIGN) {
                s.b = parse_expr(p);
            } else if s.a == null {
                p.error_at(p.peek(), "expected `:` or `=` in variable declaration");
            }
            p.expect(TK.SEMI, "`;`");
        }
        TK.IF => { return parse_if(p); }
        TK.WHILE => {
            p.next();
            s = ast_new(AK.While, t);
            s.a = parse_header_expr(p);
            s.b = parse_block(p);
        }
        TK.FOR => {
            p.next();
            s = ast_new(AK.For, t);
            s.name = p.expect(TK.IDENT, "a loop variable name");
            p.expect(TK.IN, "`in`");
            s.a = parse_header_expr(p);
            // `for i in a..b`, `for i in a..=b`, or `for x in collection`
            if p.at(TK.DOTDOT) || p.at(TK.DOTDOTEQ) {
                if p.at(TK.DOTDOTEQ) { s.flags |= AF_INCLUSIVE; }
                p.next();
                s.b = parse_header_expr(p);
            }
            s.c = parse_block(p);
        }
        TK.LOOP => {
            p.next();
            s = ast_new(AK.Loop, t);
            s.a = parse_block(p);
        }
        TK.BREAK, TK.CONTINUE => {
            p.next();
            if p.toks[t].kind == TK.BREAK { s = ast_new(AK.Break, t); } else { s = ast_new(AK.Continue, t); }
            p.expect(TK.SEMI, "`;`");
        }
        TK.RETURN => {
            p.next();
            s = ast_new(AK.Return, t);
            if !p.at(TK.SEMI) { s.a = parse_expr(p); }
            p.expect(TK.SEMI, "`;`");
        }
        TK.DEFER, TK.ERRDEFER => {
            p.next();
            s = ast_new(AK.Defer, t);
            s.name = t;
            if p.at(TK.LBRACE) { s.a = parse_block(p); } else { s.a = parse_simple(p); }
        }
        TK.MATCH => {
            // match value { 1, 2 => { ... }  3 => { ... }  else => { ... } }
            p.next();
            s = ast_new(AK.Match, t);
            s.a = parse_header_expr(p);
            p.expect(TK.LBRACE, "`{` after the matched value");
            while p.more(TK.RBRACE) {
                let arm = ast_new(AK.Arm, p.peek());
                if !p.accept(TK.ELSE) {
                    loop {
                        ast_add(arm, parse_header_expr(p));
                        if !p.accept(TK.COMMA) { break; }
                    }
                }
                p.expect(TK.ARROW, "`=>`");
                arm.a = parse_block(p);
                p.finish(arm);
                if p.at(TK.COMMA) { p.toks[p.next()].flags |= TF_OPTIONAL; }
                ast_add(s, arm);
            }
            p.next();
        }
        TK.LBRACE => { return parse_block(p); }
        else => { return parse_simple(p); }
    }
    return p.finish(s);
}

// ---------------------------------------------------------------- declarations

// `[A, B]` after the name of a generic: the type parameter names.
fn parse_tparams(p: *Parser) *Ast {
    let n = ast_new(AK.TypeParams, p.next());
    loop {
        if p.at(TK.RBRACK) && n.nkids > 0 { break; }
        let id = ast_new(AK.Ident, p.peek());
        id.name = p.expect(TK.IDENT, "a type parameter name");
        ast_add(n, p.finish(id));
        if p.failed || !p.list_comma(TK.RBRACK) { break; }
    }
    p.expect(TK.RBRACK, "`]`");
    return p.finish(n);
}

fn parse_fn(p: *Parser) *Ast {
    let d = ast_new(AK.Fn, p.next());
    d.name = p.expect(TK.IDENT, "a function name");
    if p.at(TK.LBRACK) { d.tp = parse_tparams(p); } // fn f[T] / fn S[T].m
    if p.accept(TK.DOT) { // method: fn Type.name(...)
        d.flags |= AF_METHOD;
        p.expect(TK.IDENT, "a method name");
        if p.at(TK.LBRACK) { d.tp2 = parse_tparams(p); } // its own: fn S[T].m[U]
    }
    p.expect(TK.LPAREN, "`(`");
    while p.more(TK.RPAREN) {
        let param = ast_new(AK.Param, p.peek());
        param.name = p.expect(TK.IDENT, "a parameter name");
        p.expect(TK.COLON, "`:` after the parameter name");
        param.a = parse_type(p);
        ast_add(d, p.finish(param));
        if !p.list_comma(TK.RPAREN) { break; }
    }
    p.expect(TK.RPAREN, "`)`");
    if parse_type_start(p) { d.a = parse_type(p); }
    d.b = parse_block(p);
    return p.finish(d);
}

// One top-level declaration. `import` is recorded, not followed.
// `priv` before a declaration (a contextual keyword, like `type`).
fn parse_is_priv(p: *Parser) bool {
    if p.kind() != TK.IDENT || !p.lx.text_is(p.peek(), "priv") { return false; }
    let k = p.kind_at(1);
    if k == TK.FN || k == TK.STRUCT || k == TK.ENUM || k == TK.CONST || k == TK.VAR || k == TK.IMPORT { return true; }
    return k == TK.IDENT && p.lx.text_is(p.sig[p.pos + 1], "type");
}

fn parse_decl(p: *Parser) *Ast {
    if parse_is_priv(p) {
        let pt = p.next();
        if p.at(TK.IMPORT) {
            p.error_at(p.peek(), "`priv` is not allowed before `import`");
            return ast_new(AK.Const, pt);
        }
        let d = parse_decl_inner(p);
        d.flags |= AF_PRIV;
        d.tok = pt;
        return d;
    }
    return parse_decl_inner(p);
}

fn parse_decl_inner(p: *Parser) *Ast {
    let t = p.peek();
    var d: *Ast = null;
    match p.toks[t].kind {
        TK.IMPORT => {
            p.next();
            d = ast_new(AK.Import, t);
            d.name = p.expect(TK.STR, "a string after `import`");
            if p.accept(TK.AS) {
                d.flags |= AF_ALIAS;
                p.expect(TK.IDENT, "a module name after `as`");
            }
            p.expect(TK.SEMI, "`;`");
        }
        TK.FN => { return parse_fn(p); }
        TK.STRUCT => {
            p.next();
            d = ast_new(AK.Struct, t);
            d.name = p.expect(TK.IDENT, "a struct name");
            if p.at(TK.LBRACK) { d.tp = parse_tparams(p); }
            p.expect(TK.LBRACE, "`{`");
            while p.more(TK.RBRACE) {
                let field = ast_new(AK.StructField, p.peek());
                field.name = p.expect(TK.IDENT, "a field name");
                p.expect(TK.COLON, "`:`");
                field.a = parse_type(p);
                ast_add(d, p.finish(field));
                if p.at(TK.SEMI) {
                    let semi = p.next();
                    p.toks[semi].flags |= TF_FIELD_SEP;
                    if p.at(TK.RBRACE) { p.toks[semi].flags |= TF_OPTIONAL; }
                } else if !p.list_comma(TK.RBRACE) {
                    break;
                }
            }
            p.expect(TK.RBRACE, "`}`");
        }
        TK.ENUM => {
            p.next();
            d = ast_new(AK.Enum, t);
            d.name = p.expect(TK.IDENT, "an enum name");
            p.expect(TK.LBRACE, "`{`");
            while p.more(TK.RBRACE) {
                let member = ast_new(AK.EnumMember, p.peek());
                member.name = p.expect(TK.IDENT, "an enum member name");
                if p.accept(TK.ASSIGN) { member.a = parse_expr(p); }
                ast_add(d, p.finish(member));
                if !p.list_comma(TK.RBRACE) { break; }
            }
            p.expect(TK.RBRACE, "`}`");
        }
        TK.CONST => {
            p.next();
            d = ast_new(AK.Const, t);
            d.name = p.expect(TK.IDENT, "a constant name");
            if p.accept(TK.COLON) { d.a = parse_type(p); }
            p.expect(TK.ASSIGN, "`=`");
            d.b = parse_expr(p);
            p.expect(TK.SEMI, "`;`");
        }
        TK.VAR => {
            p.next();
            d = ast_new(AK.GlobalVar, t);
            d.name = p.expect(TK.IDENT, "a variable name");
            if p.accept(TK.COLON) { d.a = parse_type(p); }
            if p.accept(TK.ASSIGN) {
                d.b = parse_expr(p);
            } else if d.a == null {
                p.error_at(p.peek(), "global variable needs a type or an initializer");
            }
            p.expect(TK.SEMI, "`;`");
        }
        TK.LET => {
            p.error_at(t, "`let` is not allowed at top level; use `const` or `var`");
            return ast_new(AK.Const, t);
        }
        else => {
            // `type Name = T;` - `type` is only special here, so it stays usable as a name
            if p.toks[t].kind == TK.IDENT && p.lx.text_is(t, "type") && p.kind_at(1) == TK.IDENT {
                p.next();
                d = ast_new(AK.TypeAlias, t);
                d.name = p.next();
                if p.at(TK.LBRACK) { d.tp = parse_tparams(p); }
                p.expect(TK.ASSIGN, "`=` after the alias name");
                d.a = parse_type(p);
                p.expect(TK.SEMI, "`;`");
            } else {
                p.error_expected("a declaration");
                return ast_new(AK.Const, t);
            }
        }
    }
    return p.finish(d);
}

// Parse a whole file from its tokens. Returns the File node, or null after
// reporting the first syntax error.
fn parse_file(lx: *Lexer) *Ast {
    let p: *Parser = arena_alloc(sizeof(Parser));
    p.lx = lx;
    p.toks = lx.toks;
    p.sig = arena_alloc(lx.ntoks * sizeof(i64));
    for i in 0..lx.ntoks {
        if !lex_is_comment(lx.toks[i].kind) {
            p.sig[p.nsig] = i;
            p.nsig += 1;
        }
    }
    p.last = p.sig[0];
    let file = ast_new(AK.File, p.sig[0]);
    while p.more(TK.EOF) { ast_add(file, parse_decl(p)); }
    let failed = p.failed;
    p.msg.release();
    if failed { return null; }
    return p.finish(file);
}
