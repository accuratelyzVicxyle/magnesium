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
    in_pattern: bool, // parsing a pattern: call arguments are patterns, `V { f, g: p }` is a field pattern
    in_closure_params: bool, // parsing the parameters of a closure (type or literal): `|` ends them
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
    if k == TK.LPAREN { return true; } // (A, B)
    if k == TK.PIPE || k == TK.OROR { return !p.in_closure_params; } // |A| R
    return k == TK.IDENT || k == TK.STAR || k == TK.LBRACK || k == TK.FN;
}

fn parse_type(p: *Parser) *Ast {
    p.enter(p.peek());
    let n = parse_type_inner(p);
    p.nesting -= 1;
    return n;
}

fn parse_type_inner(p: *Parser) *Ast {
    let k0 = p.kind();
    if !parse_type_start(p) && k0 != TK.PIPE && k0 != TK.OROR {
        p.error_expected("a type");
        return ast_new(AK.TypeName, p.peek());
    }
    let t = p.next();
    var n: *Ast = null;
    let saved_cp = p.in_closure_params; // between brackets and parentheses `|` starts a type again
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
                p.in_closure_params = false;
                if p.at(TK.RBRACK) { p.error_expected("a type argument"); }
                while p.more(TK.RBRACK) {
                    ast_add(n, parse_type(p));
                    if !p.list_comma(TK.RBRACK) { break; }
                }
                p.expect(TK.RBRACK, "`]`");
                p.in_closure_params = saved_cp;
            }
        }
        TK.LPAREN => { // (A, B, ...): a tuple
            n = ast_new(AK.TypeTuple, t);
            p.in_closure_params = false;
            while p.more(TK.RPAREN) {
                ast_add(n, parse_type(p));
                if !p.list_comma(TK.RPAREN) { break; }
            }
            if n.nkids == 1 { p.error_at(t, "a tuple type has at least two elements (write the type without parentheses)"); }
            if n.nkids == 0 { p.error_at(t, "`()` is not a type (a function that returns nothing has no result type)"); }
            p.expect(TK.RPAREN, "`)`");
            p.in_closure_params = saved_cp;
        }
        TK.PIPE, TK.OROR => { // |A, B| R: a closure; `||` has no parameters
            n = ast_new(AK.TypeClosure, t);
            if p.toks[t].kind == TK.PIPE {
                p.in_closure_params = true;
                while p.more(TK.PIPE) {
                    ast_add(n, parse_type(p));
                    if !p.list_comma(TK.PIPE) { break; }
                }
                p.expect(TK.PIPE, "`|` after the closure's parameter types");
                p.in_closure_params = saved_cp;
            }
            if parse_type_start(p) { n.a = parse_type(p); }
        }
        TK.STAR => {
            if p.at(TK.IDENT) && p.lx.text_is(p.peek(), "dyn") && p.kind_at(1) == TK.IDENT { // *dyn Trait
                n = ast_new(AK.TypeDyn, t);
                p.next();
                n.name = p.next();
                if p.at(TK.DOT) && p.kind_at(1) == TK.IDENT { // *dyn m.Trait
                    p.next();
                    n.name = p.next();
                    n.flags |= AF_QUALIFIED;
                }
                return p.finish(n);
            }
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
                p.in_closure_params = false;
                n.a = parse_expr(p);
                p.in_closure_params = saved_cp;
                p.no_struct_lit = saved;
                p.expect(TK.RBRACK, "`]`");
                n.b = parse_type(p);
            }
        }
        else => {
            n = ast_new(AK.TypeFn, t);
            p.expect(TK.LPAREN, "`(`");
            p.in_closure_params = false;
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
            p.in_closure_params = saved_cp; // `|f: fn()| ...`: that `|` ends the closure's parameters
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
            if p.at(TK.COMMA) { // (a, b, ...): a tuple
                let tu = ast_new(AK.Tuple, t);
                ast_add(tu, n.a);
                while p.list_comma(TK.RPAREN) && !p.at(TK.RPAREN) && !p.failed { ast_add(tu, parse_expr(p)); }
                if tu.nkids < 2 { p.error_at(t, "a tuple has at least two elements; `(x,)` is not a tuple"); }
                p.no_struct_lit = saved;
                p.expect(TK.RPAREN, "`)`");
                return p.fin(tu, t);
            }
            p.no_struct_lit = saved;
            p.expect(TK.RPAREN, "`)`");
            n.depth = n.a.depth; // parentheses are no level of their own
        }
        TK.PIPE, TK.OROR => { return parse_closure(p); } // |x, y| body; || body
        TK.FN => {
            if p.kind_at(1) != TK.LPAREN {
                p.error_expected("an expression");
                return ast_new(AK.Ident, t);
            }
            return parse_fn_literal(p, -1); // fn(x: T) R { ... }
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
            if p.in_pattern && parse_field_pattern_ahead(p) { // V { f, g: p }
                let id = ast_new(AK.Ident, t);
                id.name = t;
                return parse_field_pattern(p, p.finish(id));
            }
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
    if i > start && p.toks[p.sig[i]].kind == TK.IDENT && p.lx.text_is(p.sig[i], "dyn") &&
       p.toks[p.sig[i + 1]].kind == TK.IDENT {
        return true; // *dyn Trait
    }
    let k0 = p.toks[p.sig[i]].kind;
    if k0 == TK.FN || k0 == TK.PIPE || k0 == TK.OROR { return true; }
    if k0 == TK.LPAREN { return parse_tuple_type_only_at(p, i); }
    if k0 != TK.LBRACK { return false; }
    if p.toks[p.sig[i + 1]].kind == TK.RBRACK { return true; }
    let j = parse_skip_brackets(p, i);
    if j < 0 { return false; }
    let k = p.toks[p.sig[j]].kind;
    return k == TK.IDENT || k == TK.STAR || k == TK.FN || (k == TK.LBRACK && parse_type_only_at(p, j));
}

// `(` at sig index `start`: a tuple with an element that can only be a type, `(i64, []u8)`?
fn parse_tuple_type_only_at(p: *Parser, start: i64) bool {
    if parse_type_only_at(p, start + 1) { return true; }
    var depth = 0;
    var i = start;
    while i < p.nsig {
        let k = p.toks[p.sig[i]].kind;
        if k == TK.EOF { return false; }
        if k == TK.LPAREN || k == TK.LBRACK || k == TK.LBRACE { depth += 1; }
        if k == TK.RPAREN || k == TK.RBRACK || k == TK.RBRACE {
            depth -= 1;
            if depth == 0 { return false; }
        }
        if k == TK.COMMA && depth == 1 && parse_type_only_at(p, i + 1) { return true; }
        i += 1;
    }
    return false;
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
    if e.kind == AK.Tuple {
        for k in 0..e.nkids {
            if !parse_spells_type(p, e.kids[k]) { return false; }
        }
        return true;
    }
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

// In a pattern, `{` after a variant starts a field pattern when what follows can only be
// one: `{ name,`, `{ name:` or `{ name }` (a block cannot start that way). As in src/parse.c.
fn parse_field_pattern_ahead(p: *Parser) bool {
    if !p.at(TK.LBRACE) || p.kind_at(1) != TK.IDENT { return false; }
    let k = p.kind_at(2);
    return k == TK.COMMA || k == TK.COLON || k == TK.RBRACE;
}

// `head { f, g: p, ... }`: the payload fields of a variant, each bound to a name or matched
// against a sub-pattern.
fn parse_field_pattern(p: *Parser, head: *Ast) *Ast {
    let n = ast_new(AK.FieldPat, head.tok);
    n.a = head;
    let open = p.next(); // {
    while p.more(TK.RBRACE) {
        let field = ast_new(AK.PatField, p.peek());
        field.name = p.expect(TK.IDENT, "a field name");
        if p.accept(TK.COLON) {
            field.a = parse_pattern(p);
            field.depth = field.a.depth;
        }
        ast_add(n, p.finish(field));
        if !p.list_comma(TK.RBRACE) { break; }
    }
    p.expect(TK.RBRACE, "`}`");
    return p.fin(n, open);
}

fn parse_postfix(p: *Parser) *Ast {
    var e = parse_primary(p);
    if e.kind == AK.FieldPat { return e; } // nothing follows a field pattern (as after `E.V { ... }` below)
    loop {
        if p.at(TK.LPAREN) {
            let open = p.next();
            let call = ast_new(AK.Call, e.tok);
            call.a = e;
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            // alignof(T) and offsetof(T, f) take a type first
            let type_first = e.kind == AK.Ident && (p.lx.text_is(e.name, "alignof") || p.lx.text_is(e.name, "offsetof"));
            while p.more(TK.RPAREN) {
                if p.in_pattern { ast_add(call, parse_pattern(p)); } else if type_first && call.nkids == 0 { ast_add(call, parse_index_item(p)); } else { ast_add(call, parse_expr(p)); }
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
            if p.in_pattern && parse_field_pattern_ahead(p) { return parse_field_pattern(p, e); }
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
            if p.at(TK.INT) { // t.0: an element of a tuple
                f.name = p.next();
                e = p.fin(f, dot);
                continue;
            }
            f.name = p.expect(TK.IDENT, "a field name after `.`");
            e = p.fin(f, dot);
            if p.in_pattern && parse_field_pattern_ahead(p) { return parse_field_pattern(p, e); }
            if e.a.kind == AK.Ident && parse_struct_lit_ahead(p) && !p.no_struct_lit { // m.Name { ... }
                let sl = ast_new(AK.StructLit, e.tok);
                sl.a = e;
                e = parse_struct_body(p, sl, dot);
            } else if e.a.kind != AK.Ident && parse_struct_lit_type(e.a) && parse_struct_lit_ahead(p) && !p.no_struct_lit {
                let sl = ast_new(AK.StructLit, e.tok); // E[A].V { ... }, m.E.V { ... }: a variant of an enum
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

// `is` after a complete expression (a contextual keyword: anywhere else it is a name).
fn parse_at_is(p: *Parser) bool { return p.at(TK.IDENT) && p.lx.text_is(p.peek(), "is"); }

fn parse_binary(p: *Parser, min_prec: i64) *Ast {
    p.enter(p.peek());
    var lhs = parse_cast(p);
    loop {
        let op = p.peek();
        if parse_at_is(p) && min_prec <= 3 { // x is Pattern: as tight as a comparison
            p.next();
            let n = ast_new(AK.Is, lhs.tok);
            n.name = op;
            n.a = lhs;
            n.b = parse_pattern(p);
            if ast_binary_prec(p.kind()) == 3 || parse_at_is(p) {
                p.error_at(p.peek(), "comparison operators cannot be chained; use parentheses");
            }
            lhs = p.fin(n, op);
            continue;
        }
        let prec = ast_binary_prec(p.toks[op].kind);
        if prec == 0 || prec < min_prec {
            p.nesting -= 1;
            return lhs;
        }
        p.next();
        let rhs = parse_binary(p, prec + 1);
        if prec == 3 && (ast_binary_prec(p.kind()) == 3 || parse_at_is(p)) {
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

// A pattern: an expression read in pattern mode. A `match` arm's patterns are whole
// expressions (integer patterns are constant expressions); after `is` and inside a variant's
// parentheses a pattern stops before a comparison, `&&` or `||`. As in src/parse.c.
fn parse_pattern_prec(p: *Parser, min_prec: i64) *Ast {
    let saved = p.no_struct_lit;
    let saved_pat = p.in_pattern;
    p.no_struct_lit = true;
    p.in_pattern = true;
    let e = parse_binary(p, min_prec);
    p.no_struct_lit = saved;
    p.in_pattern = saved_pat;
    return e;
}

fn parse_pattern(p: *Parser) *Ast { return parse_pattern_prec(p, 4); }

// An expression in a statement header, where `name {` starts the body rather
// than a struct literal.
fn parse_header_expr(p: *Parser) *Ast {
    let saved = p.no_struct_lit;
    p.no_struct_lit = true;
    let e = parse_expr(p);
    p.no_struct_lit = saved;
    return e;
}

// `|x, y: T| body` (at the `|` or `||`): the body is a block, an expression, or an assignment
// (`|x| total += x`). As parse_closure in src/parse.c.
fn parse_closure(p: *Parser) *Ast {
    let t = p.next();
    let n = ast_new(AK.Closure, t);
    if p.toks[t].kind == TK.PIPE {
        let saved = p.in_closure_params;
        p.in_closure_params = true;
        while p.more(TK.PIPE) {
            let param = ast_new(AK.Param, p.peek());
            param.name = p.expect(TK.IDENT, "a parameter name");
            if p.accept(TK.COLON) { param.a = parse_type(p); }
            ast_add(n, p.finish(param));
            if !p.list_comma(TK.PIPE) { break; }
        }
        p.in_closure_params = saved;
        p.expect(TK.PIPE, "`|` after the closure's parameters");
    }
    p.enter(t);
    if p.at(TK.LBRACE) {
        let saved = p.no_struct_lit;
        p.no_struct_lit = false;
        n.a = parse_block(p);
        p.no_struct_lit = saved;
    } else {
        let body = parse_expr(p);
        let k = p.kind();
        if k == TK.ASSIGN || (k >= TK.PLUSEQ && k <= TK.SHREQ) { // an assignment is the body
            let s = ast_new(AK.Assign, body.tok);
            s.name = p.next();
            s.a = body;
            s.b = parse_expr(p);
            n.a = p.finish(s);
        } else {
            n.a = body;
        }
    }
    p.nesting -= 1;
    if n.a.kind != AK.Assign && n.a.kind != AK.Block { return p.fin(n, t); }
    n.depth = 1; // (a statement body is no part of the expression's height, as in the compiler)
    p.check_depth(n, t);
    return p.finish(n);
}

// `fn(x: T, ...) R { ... }` (at the `fn`), or a local function `fn name(...) ...` (`name`: its
// name token, the `fn` already taken).
fn parse_fn_literal(p: *Parser, fn_tok: i64) *Ast {
    var n: *Ast = null;
    if fn_tok < 0 {
        n = ast_new(AK.FnLit, p.next());
    } else {
        n = ast_new(AK.LocalFn, fn_tok);
        n.name = p.expect(TK.IDENT, "a function name");
        if p.at(TK.LBRACK) {
            p.msg.clear();
            p.msg.puts("a local function cannot be generic; declare `");
            p.msg.write(p.lx.src + p.toks[n.name].start, p.toks[n.name].len);
            p.msg.puts("` at the top level");
            p.error_at(p.peek(), p.msg.cstr());
        }
    }
    p.expect(TK.LPAREN, "`(`");
    while p.more(TK.RPAREN) {
        let param = ast_new(AK.Param, p.peek());
        param.name = p.expect(TK.IDENT, "a parameter name");
        p.expect(TK.COLON, "`:` after the parameter name");
        param.a = parse_type(p);
        ast_add(n, p.finish(param));
        if !p.list_comma(TK.RPAREN) { break; }
    }
    p.expect(TK.RPAREN, "`)`");
    if parse_type_start(p) { n.a = parse_type(p); }
    let saved = p.no_struct_lit;
    p.no_struct_lit = false;
    p.enter(n.tok);
    n.b = parse_block(p);
    p.nesting -= 1;
    p.no_struct_lit = saved;
    n.depth = 1;
    p.check_depth(n, n.tok);
    return p.finish(n);
}

// `(a, (b, _))` after `let`, `var` and `for`: names to bind, `_`, nested tuples.
fn parse_tuple_pat(p: *Parser) *Ast {
    let n = ast_new(AK.Tuple, p.peek());
    let open = p.expect(TK.LPAREN, "`(`");
    p.enter(open);
    while p.more(TK.RPAREN) {
        if p.at(TK.LPAREN) {
            ast_add(n, parse_tuple_pat(p));
        } else {
            let id = ast_new(AK.Ident, p.peek());
            id.name = p.expect(TK.IDENT, "a name, `_` or `(` in the tuple pattern");
            ast_add(n, p.finish(id));
        }
        if !p.list_comma(TK.RPAREN) { break; }
    }
    p.nesting -= 1;
    if n.nkids < 2 { p.error_at(open, "a tuple pattern has at least two elements"); }
    p.expect(TK.RPAREN, "`)`");
    return p.fin(n, open);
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
    if p.at(TK.IDENT) && p.kind_at(1) == TK.COLON { // `if T: Trait`, decided when compiling
        let c = ast_new(AK.TypeCond, p.peek());
        c.name = p.next();
        p.next();
        parse_bounds(p, c);
        s.a = p.finish(c);
    } else {
        s.a = parse_header_expr(p);
    }
    s.b = parse_block(p);
    if p.accept(TK.ELSE) {
        p.enter(s.tok); // an `else if` chain is as deep as it is long
        if p.at(TK.IF) { s.c = parse_if(p); } else { s.c = parse_block(p); }
        p.nesting -= 1;
    }
    return p.finish(s);
}

// ---------------------------------------------------------------- low-level syntax (contextual words)
//
// `asm ARCH (...) { "..." }`, `align(N)` in front of a declaration, `union`, `packed`: as in
// src/parse.c, none of these words is reserved.

// The token after the `)` that matches the `(` at sig index i (or EOF).
fn parse_after_parens(p: *Parser, i: i64) i64 {
    var depth = 0;
    var k = i;
    while k < p.nsig - 1 {
        let kind = p.toks[p.sig[k]].kind;
        if kind == TK.LPAREN { depth += 1; }
        if kind == TK.RPAREN {
            depth -= 1;
            if depth == 0 { return k + 1; }
        }
        k += 1;
    }
    return p.nsig - 1;
}

fn Parser.word_at(self: *Parser, n: i64, s: *u8) bool {
    var i = self.pos + n;
    if i >= self.nsig { i = self.nsig - 1; }
    return self.toks[self.sig[i]].kind == TK.IDENT && self.lx.text_is(self.sig[i], s);
}

// `align ( ... )` at sig index `at`, in front of what it can apply to
fn parse_align_attr_at(p: *Parser, at: i64, top: bool) bool {
    if at + 1 >= p.nsig || p.toks[p.sig[at]].kind != TK.IDENT || !p.lx.text_is(p.sig[at], "align") { return false; }
    if p.toks[p.sig[at + 1]].kind != TK.LPAREN { return false; }
    let after = parse_after_parens(p, at + 1);
    let k = p.toks[p.sig[after]].kind;
    if k == TK.VAR || (!top && k == TK.LET) { return true; }
    if !top || k != TK.IDENT && k != TK.STRUCT { return false; }
    if k == TK.STRUCT { return true; }
    let t = p.sig[after];
    return p.lx.text_is(t, "union") || p.lx.text_is(t, "packed") || p.lx.text_is(t, "align");
}

fn parse_align_attr(p: *Parser) *Ast {
    let n = ast_new(AK.AlignAttr, p.next());
    p.expect(TK.LPAREN, "`(` after `align`");
    n.a = parse_expr(p);
    p.expect(TK.RPAREN, "`)`");
    return p.finish(n);
}

fn parse_asm_operand(p: *Parser) *Ast {
    let o = ast_new(AK.AsmOperand, p.peek());
    if p.at(TK.IDENT) && p.kind_at(1) == TK.ASSIGN {
        o.name = p.next();
        p.next();
    }
    let k = p.peek();
    if p.at(TK.IN) || p.word_at(0, "out") || p.word_at(0, "inout") {
        p.next();
        o.flags |= AF_ASM_DIR;
        p.expect(TK.LPAREN, "`(` and `reg`, `freg` or a register name");
        p.expect(TK.IDENT, "`reg`, `freg` or a register name");
        p.expect(TK.RPAREN, "`)`");
        o.a = parse_expr(p);
    } else if p.at(TK.CONST) {
        p.next();
        o.flags |= AF_ASM_CONST;
        if o.name < 0 { p.error_at(k, "a `const` operand needs a name: `name = const value`"); }
        o.a = parse_expr(p);
    } else if o.name < 0 && p.word_at(0, "clobber") {
        p.next();
        o.flags |= AF_ASM_CLOBBER;
        p.expect(TK.LPAREN, "`(` after `clobber`");
        while p.more(TK.RPAREN) {
            let id = ast_new(AK.Ident, p.peek());
            id.name = p.expect(TK.IDENT, "a register name, `memory` or `flags`");
            ast_add(o, p.finish(id));
            if !p.list_comma(TK.RPAREN) { break; }
        }
        p.expect(TK.RPAREN, "`)`");
    } else if o.name < 0 && p.word_at(0, "nomem") {
        p.next();
    } else {
        p.error_expected("an asm operand (`in(...)`, `out(...)`, `inout(...)`, `name = const ...`, `clobber(...)` or `nomem`)");
    }
    return p.finish(o);
}

fn parse_asm(p: *Parser) *Ast {
    let s = ast_new(AK.Asm, p.next());
    s.name = p.expect(TK.IDENT, "an architecture after `asm` (`x86_64` or `aarch64`)");
    if p.accept(TK.LPAREN) {
        s.flags |= AF_ASM_ARGS;
        while p.more(TK.RPAREN) {
            ast_add(s, parse_asm_operand(p));
            if !p.list_comma(TK.RPAREN) { break; }
        }
        p.expect(TK.RPAREN, "`)`");
    }
    let text = ast_new(AK.AsmText, p.expect(TK.LBRACE, "`{` and the assembly text (string literals)"));
    while p.more(TK.RBRACE) {
        if !p.at(TK.STR) {
            p.error_expected("the assembly text as a string literal");
            break;
        }
        let str = ast_new(AK.Str, p.next());
        ast_add(text, p.finish(str));
    }
    p.expect(TK.RBRACE, "`}`");
    s.a = p.finish(text);
    return s;
}

fn parse_stmt(p: *Parser) *Ast {
    let t = p.peek();
    var s: *Ast = null;
    match p.toks[t].kind {
        TK.LET, TK.VAR => {
            p.next();
            if p.at(TK.LPAREN) { // let (a, b) = ...: the elements of a tuple
                s = ast_new(AK.LetTuple, t);
                if p.toks[t].kind == TK.VAR { s.flags |= AF_MUT; }
                ast_add(s, parse_tuple_pat(p));
                if p.accept(TK.COLON) { s.a = parse_type(p); }
                p.expect(TK.ASSIGN, "`=`: a destructuring `let` needs a value");
                s.b = parse_expr(p);
                p.expect(TK.SEMI, "`;`");
                return p.finish(s);
            }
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
            if p.at(TK.LPAREN) { ast_add(s, parse_tuple_pat(p)); } // for (a, b) in pairs
            else { s.name = p.expect(TK.IDENT, "a loop variable name"); }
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
                        ast_add(arm, parse_pattern_prec(p, 1));
                        if !p.accept(TK.COMMA) { break; }
                    }
                }
                if p.accept(TK.IF) { arm.b = parse_header_expr(p); } // a guard
                p.expect(TK.ARROW, "`=>`");
                arm.a = parse_block(p);
                p.finish(arm);
                if p.at(TK.COMMA) { p.toks[p.next()].flags |= TF_OPTIONAL; }
                ast_add(s, arm);
            }
            p.next();
        }
        TK.LBRACE => { return parse_block(p); }
        TK.FN => {
            if p.kind_at(1) == TK.IDENT { // a local function
                p.next();
                return parse_fn_literal(p, t);
            }
            return parse_simple(p);
        }
        else => {
            if p.word_at(0, "asm") && p.kind_at(1) == TK.IDENT { s = parse_asm(p); }
            else if parse_align_attr_at(p, p.pos, false) { // align(N) var x ...
                let al = parse_align_attr(p);
                let inner = parse_stmt(p);
                inner.c = al;
                inner.tok = al.tok;
                return inner;
            } else {
                return parse_simple(p);
            }
        }
    }
    return p.finish(s);
}

// ---------------------------------------------------------------- declarations

// `A + m.B` after `T:` (the traits a type parameter implements), as TypeName kids of `n`.
fn parse_bounds(p: *Parser, n: *Ast) {
    loop {
        let b = ast_new(AK.TypeName, p.peek());
        b.name = p.expect(TK.IDENT, "a trait name");
        if p.at(TK.DOT) && p.kind_at(1) == TK.IDENT { // m.Trait
            p.next();
            b.name = p.next();
            b.flags |= AF_QUALIFIED;
        }
        ast_add(n, p.finish(b));
        if p.failed || !p.accept(TK.PLUS) { break; }
    }
}

// `[A, B: Ord]` after the name of a generic: the type parameter names (and bounds).
fn parse_tparams(p: *Parser) *Ast {
    let n = ast_new(AK.TypeParams, p.next());
    loop {
        if p.at(TK.RBRACK) && n.nkids > 0 { break; }
        let id = ast_new(AK.Ident, p.peek());
        id.name = p.expect(TK.IDENT, "a type parameter name");
        if p.accept(TK.COLON) { parse_bounds(p, id); } // T: Eq + Hash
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
    if parse_low_decl_at(p, p.pos + 1) { return true; }
    if k == TK.IDENT && p.kind_at(2) == TK.IDENT &&
       (p.lx.text_is(p.sig[p.pos + 1], "trait") || p.lx.text_is(p.sig[p.pos + 1], "impl")) {
        return true; // priv trait (priv impl: an error)
    }
    return k == TK.IDENT && p.lx.text_is(p.sig[p.pos + 1], "type");
}

// `union Name`, `packed struct|union`, `align(N) ...` at sig index `at`
fn parse_low_decl_at(p: *Parser, at: i64) bool {
    if at + 1 >= p.nsig { return false; }
    let t = p.sig[at];
    let k1 = p.toks[p.sig[at + 1]].kind;
    if p.toks[t].kind != TK.IDENT { return false; }
    if p.lx.text_is(t, "union") && k1 == TK.IDENT { return true; }
    if p.lx.text_is(t, "packed") && (k1 == TK.STRUCT || (k1 == TK.IDENT && p.lx.text_is(p.sig[at + 1], "union"))) { return true; }
    return parse_align_attr_at(p, at, true);
}

// The fields of a struct or union, from `{` to `}`.
fn parse_struct_fields(p: *Parser, d: *Ast) {
    p.expect(TK.LBRACE, "`{`");
    while p.more(TK.RBRACE) {
        let field = ast_new(AK.StructField, p.peek());
        if p.word_at(0, "align") && p.kind_at(1) == TK.LPAREN { field.c = parse_align_attr(p); }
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

// `[align(N)] [packed] (struct | union) ...` or `align(N) var ...`
fn parse_low_decl(p: *Parser) *Ast {
    let first = p.peek();
    var al: *Ast = null;
    if p.word_at(0, "align") {
        al = parse_align_attr(p);
        if p.word_at(0, "align") { p.error_at(p.peek(), "`align` is given twice"); }
    }
    var flags = 0;
    if p.word_at(0, "packed") && (p.kind_at(1) == TK.STRUCT || p.word_at(1, "union")) {
        p.next();
        flags |= AF_PACKED;
    }
    var d: *Ast = null;
    if p.at(TK.VAR) && flags == 0 {
        let t = p.next();
        d = ast_new(AK.GlobalVar, t);
        d.name = p.expect(TK.IDENT, "a variable name");
        if p.accept(TK.COLON) { d.a = parse_type(p); }
        if p.accept(TK.ASSIGN) {
            d.b = parse_expr(p);
        } else if d.a == null {
            p.error_at(p.peek(), "global variable needs a type or an initializer");
        }
        p.expect(TK.SEMI, "`;`");
    } else if p.at(TK.STRUCT) || p.word_at(0, "union") {
        if !p.at(TK.STRUCT) { flags |= AF_UNION; }
        let t = p.next();
        d = ast_new(AK.Struct, t);
        if flags & AF_UNION != 0 { d.name = p.expect(TK.IDENT, "a union name"); } else { d.name = p.expect(TK.IDENT, "a struct name"); }
        if p.at(TK.LBRACK) { d.tp = parse_tparams(p); }
        parse_struct_fields(p, d);
    } else {
        if flags != 0 { p.error_expected("`struct` or `union` after `packed`"); }
        else { p.error_expected("`struct`, `union`, `packed` or `var` after `align(...)`"); }
        return ast_new(AK.Const, first);
    }
    d.flags |= flags as i32;
    d.c = al;
    d.tok = first;
    return p.finish(d);
}

fn parse_decl(p: *Parser) *Ast {
    if parse_is_priv(p) {
        let pt = p.next();
        if p.at(TK.IMPORT) {
            p.error_at(p.peek(), "`priv` is not allowed before `import`");
            return ast_new(AK.Const, pt);
        }
        if p.lx.text_is(p.peek(), "impl") {
            p.error_at(p.peek(), "`priv` is not allowed before `impl`");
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
            parse_struct_fields(p, d);
        }
        TK.ENUM => {
            p.next();
            d = ast_new(AK.Enum, t);
            d.name = p.expect(TK.IDENT, "an enum name");
            if p.at(TK.LBRACK) { d.tp = parse_tparams(p); } // enum Option[T]
            p.expect(TK.LBRACE, "`{`");
            while p.more(TK.RBRACE) {
                let member = ast_new(AK.EnumMember, p.peek());
                member.name = p.expect(TK.IDENT, "an enum member name");
                if p.accept(TK.LPAREN) { // a payload: V(A, B)
                    member.flags |= AF_TUPLE;
                    while p.more(TK.RPAREN) {
                        ast_add(member, parse_type(p));
                        if !p.list_comma(TK.RPAREN) { break; }
                    }
                    p.expect(TK.RPAREN, "`)`");
                } else if p.accept(TK.LBRACE) { // a payload with named fields: V { a: A, b: B }
                    member.flags |= AF_FIELDS;
                    while p.more(TK.RBRACE) {
                        let field = ast_new(AK.StructField, p.peek());
                        field.name = p.expect(TK.IDENT, "a field name");
                        p.expect(TK.COLON, "`:`");
                        field.a = parse_type(p);
                        ast_add(member, p.finish(field));
                        if !p.list_comma(TK.RBRACE) { break; }
                    }
                    p.expect(TK.RBRACE, "`}`");
                }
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
            if parse_low_decl_at(p, p.pos) { return parse_low_decl(p); } // union, packed, align(N)
            if p.toks[t].kind == TK.IDENT && p.kind_at(1) == TK.IDENT && p.lx.text_is(t, "trait") { return parse_trait(p); }
            if p.toks[t].kind == TK.IDENT && p.kind_at(1) == TK.IDENT && p.lx.text_is(t, "impl") { return parse_impl(p); }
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

// ---- trait

// A function inside `trait { }` (`;` instead of a body: a required one) or `impl { }`.
fn parse_item_fn(p: *Parser, in_trait: bool) *Ast {
    var what = "an `impl`";
    if in_trait { what = "a trait"; }
    if !p.at(TK.FN) {
        p.msg.clear();
        p.msg.puts("expected `fn` (");
        p.msg.puts(what);
        p.msg.puts(" holds functions only), found `");
        let t = &p.toks[p.peek()];
        p.msg.write(p.lx.src + t.start, t.len);
        p.msg.puts("`");
        p.error_at(p.peek(), p.msg.cstr());
        return ast_new(AK.Fn, p.peek());
    }
    let d = ast_new(AK.Fn, p.next());
    d.name = p.expect(TK.IDENT, "a function name");
    if p.at(TK.DOT) && !p.failed {
        p.msg.clear();
        p.msg.puts("a function in ");
        p.msg.puts(what);
        p.msg.puts(" is written without its type: `fn ");
        let t = &p.toks[d.name];
        p.msg.write(p.lx.src + t.start, t.len);
        p.msg.puts("(...)`");
        p.error_at(p.peek(), p.msg.cstr());
    }
    if p.at(TK.LBRACK) && !p.failed {
        p.msg.clear();
        p.msg.puts("a function in ");
        p.msg.puts(what);
        p.msg.puts(" cannot have type parameters of its own");
        p.error_at(p.peek(), p.msg.cstr());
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
    if in_trait && p.accept(TK.SEMI) { return p.finish(d); }
    d.b = parse_block(p);
    return p.finish(d);
}

fn parse_trait(p: *Parser) *Ast {
    let d = ast_new(AK.Trait, p.next());
    d.name = p.expect(TK.IDENT, "a trait name");
    if p.at(TK.LBRACK) && !p.failed { p.error_at(p.peek(), "a trait cannot have type parameters"); }
    p.expect(TK.LBRACE, "`{` after the trait name");
    while p.more(TK.RBRACE) {
        if p.at(TK.EOF) {
            p.msg.clear();
            p.msg.puts("unclosed `{` of trait `");
            let t = &p.toks[d.name];
            p.msg.write(p.lx.src + t.start, t.len);
            p.msg.puts("`");
            p.error_at(d.name, p.msg.cstr());
            break;
        }
        ast_add(d, parse_item_fn(p, true));
    }
    p.next();
    return p.finish(d);
}

fn parse_impl(p: *Parser) *Ast {
    let d = ast_new(AK.Impl, p.next());
    let tr = ast_new(AK.TypeName, p.peek());
    tr.name = p.expect(TK.IDENT, "a trait name after `impl`");
    if p.at(TK.DOT) && p.kind_at(1) == TK.IDENT { // impl m.Trait
        p.next();
        tr.name = p.next();
        tr.flags |= AF_QUALIFIED;
    }
    d.b = p.finish(tr);
    if p.at(TK.LBRACK) && !p.failed { p.error_at(p.peek(), "a trait cannot have type arguments"); }
    p.expect(TK.FOR, "`for` after the trait name");
    let k = p.kind();
    if !p.failed && (k == TK.STAR || k == TK.LBRACK || k == TK.FN || k == TK.LPAREN) {
        p.error_at(p.peek(), "an `impl` is for a named type: a struct, an enum with payloads, a generic type or a built-in type such as `i64`");
    }
    let ty = ast_new(AK.TypeName, p.peek());
    ty.name = p.expect(TK.IDENT, "a type name after `for`");
    if p.at(TK.DOT) && p.kind_at(1) == TK.IDENT { // impl Trait for m.Type
        p.next();
        ty.name = p.next();
        ty.flags |= AF_QUALIFIED;
    }
    d.a = p.finish(ty);
    if p.at(TK.LBRACK) { d.tp = parse_tparams(p); } // impl Eq for Pair[A: Eq, B]
    p.expect(TK.LBRACE, "`{`");
    while p.more(TK.RBRACE) {
        if p.at(TK.EOF) {
            p.msg.clear();
            p.msg.puts("unclosed `{` of `impl ");
            let a = &p.toks[tr.name];
            p.msg.write(p.lx.src + a.start, a.len);
            p.msg.puts(" for ");
            let b = &p.toks[ty.name];
            p.msg.write(p.lx.src + b.start, b.len);
            p.msg.puts("`");
            p.error_at(d.tok, p.msg.cstr());
            break;
        }
        ast_add(d, parse_item_fn(p, false));
    }
    p.next();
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
