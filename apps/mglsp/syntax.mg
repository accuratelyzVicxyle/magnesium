// mglsp/syntax - a lexer and parser for Magnesium that never give up.
//
// An editor shows the server half-typed code all the time: an unclosed `{`,
// `p.` with no field name yet, a string without its closing quote. The
// formatter's lexer and parser (apps/mgfmt) stop at the first error, as the
// compiler does; these do not. They build the same tokens (mgfmt/lexer) and
// the same syntax tree (mgfmt/ast), skipping what they cannot make sense of,
// so that everything else in the file can still be found, hovered and
// completed. They report nothing: error messages come from the compiler.
//
// Recovery rules:
//   - a missing token is simply assumed (the node gets -1 or a null child);
//   - every loop that consumes nothing in one round skips one token, so the
//     parser always finishes;
//   - inside a block, a keyword that can only start a top-level declaration
//     (`fn`, `struct`, `enum`, `import`, `const`, or `var`/`type` in column 1)
//     closes all open blocks: the `}` was probably not typed yet;
//   - at top level, anything that does not start a declaration is skipped up
//     to the next one.
//
// Differences in the tree: a method `fn Type.name` keeps the method name's
// token in `c.name` (an Ident node), and a missing expression is an Ident
// node with `name` -1. Generics and modules (`fn f[T]`, `Vec[i64]`, `m.Name`,
// `import "x" as m;`, `priv`) build the same nodes as mgfmt's parser.
//
// Names: syn_*, SynParser.
import "../mgfmt/support";
import "../mgfmt/lexer";
import "../mgfmt/ast";

// ---------------------------------------------------------------- lexer

// Split the `len` bytes at `src` (NUL-terminated) into tokens. Never fails:
// an unterminated string or character literal ends at the end of its line,
// an unterminated block comment at the end of the file, and a byte that
// starts no token is skipped.
fn syn_lex(file: *u8, src: *u8, len: i64) *Lexer {
    let lx: *Lexer = arena_alloc(sizeof(Lexer));
    lx.file = file;
    lx.src = src;
    var p = 0;
    var line = 1;
    var line_start = 0;
    var nl = 0;
    loop {
        while p < len {
            let w = src[p];
            if w == '\n' {
                nl += 1;
                line += 1;
                p += 1;
                line_start = p;
            } else if w == ' ' || w == '\t' || w == '\r' || w == 0 {
                p += 1;
            } else {
                break;
            }
        }
        let start = p;
        let col = p - line_start + 1;
        if p >= len {
            lx.push(TK.EOF, len, 0, line, col, nl);
            break;
        }
        let c = src[p];
        let c1 = src[p + 1]; // NUL at the end
        if c == '/' && c1 == '/' {
            while p < len && src[p] != '\n' { p += 1; }
            var end = p;
            while end > start && (src[end - 1] == ' ' || src[end - 1] == '\t' || src[end - 1] == '\r') { end -= 1; }
            lx.push(TK.LINE_COMMENT, start, end - start, line, col, nl);
            nl = 0;
            continue;
        }
        if c == '/' && c1 == '*' {
            let first_line = line;
            p += 2;
            while p < len && !(src[p] == '*' && p + 1 < len && src[p + 1] == '/') {
                if src[p] == '\n' {
                    line += 1;
                    line_start = p + 1;
                }
                p += 1;
            }
            if p < len { p += 2; }
            lx.push(TK.BLOCK_COMMENT, start, p - start, first_line, col, nl);
            nl = 0;
            continue;
        }
        if lex_is_alpha(c) {
            while p < len && lex_is_alnum(src[p]) { p += 1; }
            lx.push(lex_keyword(src + start, p - start), start, p - start, line, col, nl);
            nl = 0;
            continue;
        }
        if lex_is_digit(c) {
            // as Lexer.number in mgfmt/lexer, but a bad suffix is part of the token instead of an error
            var kind = TK.INT;
            var v: u64 = 0;
            if c == '0' && (c1 == 'x' || c1 == 'X' || c1 == 'b' || c1 == 'B' || c1 == 'o' || c1 == 'O') {
                p += 2;
            } else if lx.after_dot() { // `t.0.1`: tuple element indexes (as in mgfmt/lexer)
                while p < len && lex_is_digit(src[p]) {
                    v = v * 10 + (src[p] - '0') as u64;
                    p += 1;
                }
            } else {
                while p < len && (lex_is_digit(src[p]) || src[p] == '_') {
                    if src[p] != '_' { v = v * 10 + (src[p] - '0') as u64; }
                    p += 1;
                }
                if p + 1 < len && src[p] == '.' && lex_is_digit(src[p + 1]) {
                    kind = TK.FLOAT;
                    p += 1;
                    while p < len && (lex_is_digit(src[p]) || src[p] == '_') { p += 1; }
                }
                if p + 1 < len && (src[p] == 'e' || src[p] == 'E') {
                    let sign = src[p + 1];
                    if lex_is_digit(sign) || ((sign == '+' || sign == '-') && p + 2 < len && lex_is_digit(src[p + 2])) {
                        kind = TK.FLOAT;
                        p += 2;
                        while p < len && lex_is_digit(src[p]) { p += 1; }
                    }
                }
            }
            while p < len && lex_is_alnum(src[p]) { p += 1; }
            let t = lx.push(kind, start, p - start, line, col, nl);
            t.ival = v;
            nl = 0;
            continue;
        }
        if c == '"' || c == '\'' {
            p += 1;
            while p < len && src[p] != c && src[p] != '\n' {
                if src[p] == '\\' && p + 1 < len && src[p + 1] != '\n' { p += 1; }
                p += 1;
            }
            if p < len && src[p] == c { p += 1; }
            var kind = TK.STR;
            if c == '\'' { kind = TK.CHAR; }
            lx.push(kind, start, p - start, line, col, nl);
            nl = 0;
            continue;
        }
        var plen = 0;
        let kind = lex_punct(src + p, &plen);
        if kind < 0 {
            p += 1; // a byte that starts no token
            continue;
        }
        p += plen;
        lx.push(kind, start, plen, line, col, nl);
        nl = 0;
    }
    return lx;
}

// ---------------------------------------------------------------- parser

struct SynParser {
    lx: *Lexer,
    toks: *Token,
    sig: *i64, // indexes of the tokens that are not comments; the last one is EOF
    nsig: i64,
    pos: i64,
    last: i64,
    no_struct_lit: bool,
    in_pattern: bool, // reading a pattern (see mgfmt/parser)
    in_closure_params: bool, // reading the parameters of a closure (type or literal): `|` ends them
    nesting: i64,
    errors: i64, // how many things had to be assumed or skipped
    dead: bool, // nested too deeply: the rest of the file is ignored
}

fn SynParser.peek(self: *SynParser) i64 { return self.sig[self.pos]; }

fn SynParser.kind(self: *SynParser) i32 { return self.toks[self.sig[self.pos]].kind; }

fn SynParser.kind_at(self: *SynParser, n: i64) i32 {
    var i = self.pos + n;
    if i >= self.nsig { i = self.nsig - 1; }
    return self.toks[self.sig[i]].kind;
}

fn SynParser.at(self: *SynParser, kind: i32) bool { return self.kind() == kind; }

fn SynParser.next(self: *SynParser) i64 {
    let t = self.sig[self.pos];
    if self.toks[t].kind != TK.EOF {
        self.pos += 1;
        self.last = t;
    }
    return t;
}

fn SynParser.accept(self: *SynParser, kind: i32) bool {
    if !self.at(kind) { return false; }
    self.next();
    return true;
}

// The token if it is there (consumed), else -1 (nothing consumed).
fn SynParser.expect(self: *SynParser, kind: i32) i64 {
    if !self.at(kind) {
        self.errors += 1;
        return -1;
    }
    return self.next();
}

fn SynParser.more(self: *SynParser, closer: i32) bool { return !self.at(closer) && !self.at(TK.EOF); }

fn SynParser.list_comma(self: *SynParser, closer: i32) bool {
    if !self.at(TK.COMMA) { return false; }
    let comma = self.next();
    if self.at(closer) { self.toks[comma].flags |= TF_OPTIONAL; }
    return true;
}

fn SynParser.finish(self: *SynParser, n: *Ast) *Ast {
    n.end = self.last;
    if n.end < n.tok { n.end = n.tok; }
    return n;
}

// Give up on the rest of the file (nested too deeply): from now on the parser
// sees only the end of the file.
fn SynParser.die(self: *SynParser) {
    self.dead = true;
    self.errors += 1;
    self.pos = self.nsig - 1;
}

fn SynParser.enter(self: *SynParser) {
    self.nesting += 1;
    if self.nesting > AST_MAX_NESTING { self.die(); }
}

fn SynParser.leave(self: *SynParser) { self.nesting -= 1; }

// `priv` before a declaration (contextual, as in mgfmt/parser).
fn SynParser.at_priv(self: *SynParser) bool {
    if self.kind() != TK.IDENT || !self.lx.text_is(self.peek(), "priv") { return false; }
    let k = self.kind_at(1);
    if k == TK.FN || k == TK.STRUCT || k == TK.ENUM || k == TK.CONST || k == TK.VAR || k == TK.IMPORT { return true; }
    if syn_low_decl_at(self, self.pos + 1) { return true; }
    if k == TK.IDENT && self.kind_at(2) == TK.IDENT && syn_trait_word(self, self.sig[self.pos + 1]) { return true; }
    return k == TK.IDENT && self.lx.text_is(self.sig[self.pos + 1], "type");
}

// ---- low-level syntax, as in mgfmt/parser: `asm`, `align(N)`, `union`, `packed` (contextual)

fn SynParser.word_at(self: *SynParser, n: i64, s: *u8) bool {
    var i = self.pos + n;
    if i >= self.nsig { i = self.nsig - 1; }
    return self.toks[self.sig[i]].kind == TK.IDENT && self.lx.text_is(self.sig[i], s);
}

fn syn_after_parens(p: *SynParser, i: i64) i64 {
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

fn syn_align_attr_at(p: *SynParser, at: i64, top: bool) bool {
    if at + 1 >= p.nsig || p.toks[p.sig[at]].kind != TK.IDENT || !p.lx.text_is(p.sig[at], "align") { return false; }
    if p.toks[p.sig[at + 1]].kind != TK.LPAREN { return false; }
    let after = syn_after_parens(p, at + 1);
    let k = p.toks[p.sig[after]].kind;
    if k == TK.VAR || (!top && k == TK.LET) { return true; }
    if !top || k != TK.IDENT && k != TK.STRUCT { return false; }
    if k == TK.STRUCT { return true; }
    let t = p.sig[after];
    return p.lx.text_is(t, "union") || p.lx.text_is(t, "packed") || p.lx.text_is(t, "align");
}

fn syn_low_decl_at(p: *SynParser, at: i64) bool {
    if at + 1 >= p.nsig { return false; }
    let t = p.sig[at];
    let k1 = p.toks[p.sig[at + 1]].kind;
    if p.toks[t].kind != TK.IDENT { return false; }
    if p.lx.text_is(t, "union") && k1 == TK.IDENT { return true; }
    if p.lx.text_is(t, "packed") && (k1 == TK.STRUCT || (k1 == TK.IDENT && p.lx.text_is(p.sig[at + 1], "union"))) { return true; }
    return syn_align_attr_at(p, at, true);
}

// `trait` or `impl` (contextual: at the start of a declaration, followed by a name).
fn syn_trait_word(p: *SynParser, t: i64) bool { return p.lx.text_is(t, "trait") || p.lx.text_is(t, "impl"); }

// True at a token that can only start a top-level declaration, which ends
// every open block.
fn SynParser.at_decl_start(self: *SynParser) bool {
    let t = &self.toks[self.peek()];
    if t.col == 1 && self.at_priv() { return true; }
    match t.kind {
        TK.FN => { return t.col == 1 && self.kind_at(1) == TK.IDENT; } // `fn(`: a type or literal; indented: a local function
        TK.STRUCT, TK.ENUM, TK.IMPORT, TK.CONST => { return true; }
        TK.VAR => { return t.col == 1; }
        TK.IDENT => {
            if t.col == 1 && syn_low_decl_at(self, self.pos) { return true; }
            if t.col == 1 && self.kind_at(1) == TK.IDENT && syn_trait_word(self, self.peek()) { return true; } // trait
            return t.col == 1 && self.lx.text_is(self.peek(), "type") && self.kind_at(1) == TK.IDENT;
        }
    }
    return false;
}

fn syn_type_start(p: *SynParser) bool {
    let k = p.kind();
    if k == TK.LPAREN { return true; } // (A, B)
    if k == TK.PIPE || k == TK.OROR { return !p.in_closure_params; } // |A| R
    return k == TK.IDENT || k == TK.STAR || k == TK.LBRACK || k == TK.FN;
}

fn syn_type(p: *SynParser) *Ast {
    p.enter();
    let n = syn_type_inner(p);
    p.leave();
    return n;
}

fn syn_type_inner(p: *SynParser) *Ast {
    let k0 = p.kind();
    if !syn_type_start(p) && k0 != TK.PIPE && k0 != TK.OROR {
        p.errors += 1;
        let missing = ast_new(AK.TypeName, p.peek()); // name -1: missing; covers no token
        missing.end = missing.tok - 1;
        return missing;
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
                while p.more(TK.RBRACK) && !p.at_decl_start() {
                    let before = p.pos;
                    ast_add(n, syn_type(p));
                    if p.pos == before { break; }
                    if !p.list_comma(TK.RBRACK) { break; }
                }
                if n.nkids == 0 { p.errors += 1; }
                p.expect(TK.RBRACK);
                p.in_closure_params = saved_cp;
            }
        }
        TK.LPAREN => { // (A, B, ...): a tuple
            n = ast_new(AK.TypeTuple, t);
            p.in_closure_params = false;
            while p.more(TK.RPAREN) && !p.at_decl_start() {
                let before = p.pos;
                ast_add(n, syn_type(p));
                if p.pos == before { break; }
                if !p.list_comma(TK.RPAREN) { break; }
            }
            if n.nkids < 2 { p.errors += 1; }
            p.expect(TK.RPAREN);
            p.in_closure_params = saved_cp;
        }
        TK.PIPE, TK.OROR => { // |A, B| R: a closure
            n = ast_new(AK.TypeClosure, t);
            if p.toks[t].kind == TK.PIPE {
                p.in_closure_params = true;
                while p.more(TK.PIPE) && !p.at_decl_start() {
                    let before = p.pos;
                    ast_add(n, syn_type(p));
                    if p.pos == before { break; }
                    if !p.list_comma(TK.PIPE) { break; }
                }
                p.expect(TK.PIPE);
                p.in_closure_params = saved_cp;
            }
            if syn_type_start(p) && !p.at_decl_start() { n.a = syn_type(p); }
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
            n.a = syn_type(p);
        }
        TK.LBRACK => {
            if p.accept(TK.RBRACK) {
                n = ast_new(AK.TypeSlice, t);
                n.a = syn_type(p);
            } else {
                n = ast_new(AK.TypeArray, t);
                let saved = p.no_struct_lit;
                p.no_struct_lit = false;
                p.in_closure_params = false;
                n.a = syn_expr(p);
                p.in_closure_params = saved_cp;
                p.no_struct_lit = saved;
                p.expect(TK.RBRACK);
                n.b = syn_type(p);
            }
        }
        else => {
            n = ast_new(AK.TypeFn, t);
            if p.expect(TK.LPAREN) >= 0 {
                p.in_closure_params = false;
                while p.more(TK.RPAREN) {
                    let before = p.pos;
                    let param = ast_new(AK.TypeParam, p.peek());
                    if p.at(TK.IDENT) && p.kind_at(1) == TK.COLON {
                        param.name = p.next();
                        p.next();
                    }
                    param.a = syn_type(p);
                    ast_add(n, p.finish(param));
                    if p.pos == before { break; }
                    if !p.list_comma(TK.RPAREN) { break; }
                }
                p.expect(TK.RPAREN);
            }
            p.in_closure_params = saved_cp; // `|f: fn()| ...`: that `|` ends the closure's parameters
            if syn_type_start(p) && !p.at_decl_start() { n.a = syn_type(p); }
        }
    }
    return p.finish(n);
}

fn syn_primary(p: *SynParser) *Ast {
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
            if p.expect(TK.LPAREN) >= 0 {
                n.a = syn_type(p);
                p.expect(TK.RPAREN);
            }
        }
        TK.LPAREN => {
            p.next();
            n = ast_new(AK.Paren, t);
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            n.a = syn_expr(p);
            if p.at(TK.COMMA) { // (a, b, ...): a tuple
                let tu = ast_new(AK.Tuple, t);
                ast_add(tu, n.a);
                while p.list_comma(TK.RPAREN) && p.more(TK.RPAREN) && !p.at_decl_start() {
                    let before = p.pos;
                    ast_add(tu, syn_expr(p));
                    if p.pos == before { break; }
                }
                if tu.nkids < 2 { p.errors += 1; }
                p.no_struct_lit = saved;
                p.expect(TK.RPAREN);
                return p.finish(tu);
            }
            p.no_struct_lit = saved;
            p.expect(TK.RPAREN);
        }
        TK.PIPE, TK.OROR => { return syn_closure(p); } // |x, y| body; || body
        TK.FN => {
            if p.kind_at(1) != TK.LPAREN {
                p.errors += 1;
                let missing = ast_new(AK.Ident, t); // name -1: a missing expression; covers no token
                missing.end = t - 1;
                return missing;
            }
            return syn_fn_literal(p, -1); // fn(x: T) R { ... }
        }
        TK.LBRACK => {
            p.next();
            n = ast_new(AK.ArrayLit, t);
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            while p.more(TK.RBRACK) && !p.at_decl_start() {
                let before = p.pos;
                ast_add(n, syn_expr(p));
                if p.pos == before { break; }
                if !p.list_comma(TK.RBRACK) { break; }
            }
            p.no_struct_lit = saved;
            p.expect(TK.RBRACK);
        }
        TK.IDENT => {
            p.next();
            if p.in_pattern && syn_field_pattern_ahead(p) { // V { f, g: p }
                let id = ast_new(AK.Ident, t);
                id.name = t;
                return syn_field_pattern(p, p.finish(id));
            }
            let k1 = p.kind_at(1);
            if p.at(TK.LBRACE) && (k1 == TK.RBRACE || (k1 == TK.IDENT && p.kind_at(2) == TK.COLON)) &&
               (!p.no_struct_lit || k1 == TK.IDENT) && !(p.no_struct_lit && k1 == TK.RBRACE) {
                // `Name { field: value, ... }`; in a header it is an error, but reading it as a literal is the better guess
                n = ast_new(AK.StructLit, t);
                n.name = t;
                p.next();
                let saved = p.no_struct_lit;
                p.no_struct_lit = false;
                while p.more(TK.RBRACE) && !p.at_decl_start() {
                    let before = p.pos;
                    let init = ast_new(AK.FieldInit, p.peek());
                    init.name = p.expect(TK.IDENT);
                    p.expect(TK.COLON);
                    init.a = syn_expr(p);
                    ast_add(n, p.finish(init));
                    if p.pos == before { break; }
                    if !p.list_comma(TK.RBRACE) { break; }
                }
                p.no_struct_lit = saved;
                p.expect(TK.RBRACE);
            } else {
                n = ast_new(AK.Ident, t);
                n.name = t;
            }
        }
        else => {
            p.errors += 1;
            let missing = ast_new(AK.Ident, t); // name -1: a missing expression; covers no token
            missing.end = t - 1;
            return missing;
        }
    }
    return p.finish(n);
}

// The index of the token in `sig` just after the bracket or parenthesis that closes the one at
// `start`, or -1.
fn syn_skip_brackets(p: *SynParser, start: i64) i64 {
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

// Inside `name[...]`, does the token at `sig[start]` begin something that can only be a type
// (`[]T`, `[N]T`, `fn(...)`, and those behind `*`)? The rule of mgfmt/parser and src/parse.c.
fn syn_type_only_at(p: *SynParser, start: i64) bool {
    var i = start;
    while p.toks[p.sig[i]].kind == TK.STAR { i += 1; }
    if i > start && p.toks[p.sig[i]].kind == TK.IDENT && p.lx.text_is(p.sig[i], "dyn") &&
       p.toks[p.sig[i + 1]].kind == TK.IDENT {
        return true; // *dyn Trait
    }
    let k0 = p.toks[p.sig[i]].kind;
    if k0 == TK.FN || k0 == TK.PIPE || k0 == TK.OROR { return true; }
    if k0 == TK.LPAREN { return syn_tuple_type_only_at(p, i); }
    if k0 != TK.LBRACK { return false; }
    if p.toks[p.sig[i + 1]].kind == TK.RBRACK { return true; }
    let j = syn_skip_brackets(p, i);
    if j < 0 { return false; }
    let k = p.toks[p.sig[j]].kind;
    return k == TK.IDENT || k == TK.STAR || k == TK.FN || (k == TK.LBRACK && syn_type_only_at(p, j));
}

// `(` at sig index `start`: a tuple with an element that can only be a type? (as in mgfmt/parser)
fn syn_tuple_type_only_at(p: *SynParser, start: i64) bool {
    if syn_type_only_at(p, start + 1) { return true; }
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
        if k == TK.COMMA && depth == 1 && syn_type_only_at(p, i + 1) { return true; }
        i += 1;
    }
    return false;
}

fn syn_index_item(p: *SynParser) *Ast {
    if syn_type_only_at(p, p.pos) { return syn_type(p); }
    return syn_expr(p);
}

// `Name[A] {`, `m.Name {`, `m.Name[A] {`: the type of a struct literal (like `Name {`).
fn syn_struct_lit_type(e: *Ast) bool {
    var b = e;
    if b.kind == AK.Index { b = b.a; }
    if b.kind == AK.Field { b = b.a; }
    return b.kind == AK.Ident && b.name >= 0;
}

fn syn_struct_lit_ahead(p: *SynParser) bool {
    let k1 = p.kind_at(1);
    return p.at(TK.LBRACE) && (k1 == TK.RBRACE || (k1 == TK.IDENT && p.kind_at(2) == TK.COLON));
}

// The fields of the struct literal `n`, from its `{`.
fn syn_struct_body(p: *SynParser, n: *Ast) *Ast {
    p.next();
    let saved = p.no_struct_lit;
    p.no_struct_lit = false;
    while p.more(TK.RBRACE) && !p.at_decl_start() {
        let before = p.pos;
        let init = ast_new(AK.FieldInit, p.peek());
        init.name = p.expect(TK.IDENT);
        p.expect(TK.COLON);
        init.a = syn_expr(p);
        ast_add(n, p.finish(init));
        if p.pos == before { break; }
        if !p.list_comma(TK.RBRACE) { break; }
    }
    p.no_struct_lit = saved;
    p.expect(TK.RBRACE);
    return p.finish(n);
}

// In a pattern, `{` after a variant starts a field pattern: `{ name,`, `{ name:`, `{ name }`.
fn syn_field_pattern_ahead(p: *SynParser) bool {
    if !p.at(TK.LBRACE) || p.kind_at(1) != TK.IDENT { return false; }
    let k = p.kind_at(2);
    return k == TK.COMMA || k == TK.COLON || k == TK.RBRACE;
}

// `head { f, g: p, ... }`, from its `{`.
fn syn_field_pattern(p: *SynParser, head: *Ast) *Ast {
    let n = ast_new(AK.FieldPat, head.tok);
    n.a = head;
    p.next();
    while p.more(TK.RBRACE) && !p.at_decl_start() {
        let before = p.pos;
        let field = ast_new(AK.PatField, p.peek());
        field.name = p.expect(TK.IDENT);
        if p.accept(TK.COLON) { field.a = syn_pattern(p); }
        ast_add(n, p.finish(field));
        if p.pos == before { break; }
        if !p.list_comma(TK.RBRACE) { break; }
    }
    p.expect(TK.RBRACE);
    return p.finish(n);
}

fn syn_postfix(p: *SynParser) *Ast {
    var e = syn_primary(p);
    if e.kind == AK.FieldPat { return e; } // nothing follows a field pattern
    var count = 0;
    loop {
        if p.dead { return e; }
        count += 1; // `a.b.c...` and `f()()()...` make tall trees too
        if count > AST_MAX_NESTING {
            p.die();
            return e;
        }
        if p.at(TK.LPAREN) {
            p.next();
            let call = ast_new(AK.Call, e.tok);
            call.a = e;
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            let type_first = e.kind == AK.Ident && e.name >= 0 && (p.lx.text_is(e.name, "alignof") || p.lx.text_is(e.name, "offsetof"));
            while p.more(TK.RPAREN) && !p.at_decl_start() {
                let before = p.pos;
                if p.in_pattern { ast_add(call, syn_pattern(p)); } else if type_first && call.nkids == 0 { ast_add(call, syn_index_item(p)); } else { ast_add(call, syn_expr(p)); }
                if p.pos == before { break; }
                if !p.list_comma(TK.RPAREN) { break; }
            }
            p.no_struct_lit = saved;
            p.expect(TK.RPAREN);
            e = p.finish(call);
        } else if p.at(TK.LBRACK) {
            p.next();
            let ix = ast_new(AK.Index, e.tok);
            ix.a = e;
            let saved = p.no_struct_lit;
            p.no_struct_lit = false;
            if !p.at(TK.DOTDOT) && !p.at(TK.DOTDOTEQ) { ix.b = syn_index_item(p); }
            if (p.at(TK.DOTDOT) || p.at(TK.DOTDOTEQ)) && (ix.b == null || !ast_is_type(ix.b)) {
                ix.flags |= AF_RANGE;
                ix.name = p.next();
                if !p.at(TK.RBRACK) { ix.c = syn_expr(p); }
            } else if ix.b != null && p.at(TK.COMMA) { // type arguments: f[A, B]
                ix.flags |= AF_TARGS;
                ast_add(ix, ix.b);
                while p.list_comma(TK.RBRACK) && p.more(TK.RBRACK) && !p.at_decl_start() {
                    let before = p.pos;
                    ast_add(ix, syn_index_item(p));
                    if p.pos == before { break; }
                }
            }
            p.no_struct_lit = saved;
            p.expect(TK.RBRACK);
            e = p.finish(ix);
            if p.in_pattern && syn_field_pattern_ahead(p) { return syn_field_pattern(p, e); }
            if syn_struct_lit_type(e) && syn_struct_lit_ahead(p) && (!p.no_struct_lit || p.kind_at(1) == TK.IDENT) &&
               !(p.no_struct_lit && p.kind_at(1) == TK.RBRACE) {
                let sl = ast_new(AK.StructLit, e.tok);
                sl.a = e;
                e = syn_struct_body(p, sl);
            }
        } else if p.at(TK.DOT) {
            p.next();
            let f = ast_new(AK.Field, e.tok);
            f.a = e;
            if p.at(TK.INT) { // t.0: an element of a tuple
                f.name = p.next();
                e = p.finish(f);
                continue;
            }
            f.name = p.expect(TK.IDENT);
            e = p.finish(f);
            if p.in_pattern && syn_field_pattern_ahead(p) { return syn_field_pattern(p, e); }
            if e.a.kind == AK.Ident && e.a.name >= 0 && f.name >= 0 && syn_struct_lit_ahead(p) && !p.no_struct_lit {
                let sl = ast_new(AK.StructLit, e.tok); // m.Name { ... }
                sl.a = e;
                e = syn_struct_body(p, sl);
            } else if e.a.kind != AK.Ident && syn_struct_lit_type(e.a) && f.name >= 0 && syn_struct_lit_ahead(p) &&
                      !p.no_struct_lit {
                let sl = ast_new(AK.StructLit, e.tok); // E[A].V { ... }, m.E.V { ... }: an enum's variant
                sl.a = e;
                e = syn_struct_body(p, sl);
            }
        } else {
            return e;
        }
    }
}

fn syn_unary(p: *SynParser) *Ast {
    let t = p.peek();
    match p.toks[t].kind {
        TK.MINUS, TK.BANG, TK.TILDE, TK.AMP, TK.STAR, TK.ANDAND => {
            p.next();
            let n = ast_new(AK.Unary, t);
            n.name = t;
            p.enter();
            n.a = syn_unary(p);
            p.leave();
            return p.finish(n);
        }
        // `try x` and `try x else value`
        TK.TRY => {
            p.next();
            let n = ast_new(AK.Try, t);
            p.enter();
            n.a = syn_unary(p);
            if p.accept(TK.ELSE) { n.b = syn_unary(p); }
            p.leave();
            return p.finish(n);
        }
    }
    return syn_postfix(p);
}

fn syn_cast(p: *SynParser) *Ast {
    var e = syn_unary(p);
    var count = 0;
    while p.at(TK.AS) && !p.dead {
        count += 1;
        if count > AST_MAX_NESTING { p.die(); }
        let n = ast_new(AK.Cast, e.tok);
        n.name = p.next();
        n.a = e;
        n.b = syn_type(p);
        e = p.finish(n);
    }
    return e;
}

fn syn_at_is(p: *SynParser) bool { return p.at(TK.IDENT) && p.lx.text_is(p.peek(), "is"); }

fn syn_binary(p: *SynParser, min_prec: i64) *Ast {
    p.enter();
    var lhs = syn_cast(p);
    var count = 0;
    loop {
        let op = p.peek();
        if syn_at_is(p) && min_prec <= 3 && !p.dead { // x is Pattern
            p.next();
            let n = ast_new(AK.Is, lhs.tok);
            n.name = op;
            n.a = lhs;
            n.b = syn_pattern(p);
            lhs = p.finish(n);
            count += 1;
            if count > AST_MAX_NESTING { p.die(); }
            continue;
        }
        let prec = ast_binary_prec(p.toks[op].kind);
        if prec == 0 || prec < min_prec || p.dead {
            p.leave();
            return lhs;
        }
        p.next();
        let rhs = syn_binary(p, prec + 1);
        let n = ast_new(AK.Binary, lhs.tok);
        n.name = op;
        n.a = lhs;
        n.b = rhs;
        lhs = p.finish(n);
        // a long chain `a + b + c + ...` makes a tall tree that later walks recurse into
        count += 1;
        if count > AST_MAX_NESTING { p.die(); }
    }
}

fn syn_expr(p: *SynParser) *Ast { return syn_binary(p, 1); }

// A pattern (in `match` arms and after `is`), read as in mgfmt/parser.
fn syn_pattern_prec(p: *SynParser, min_prec: i64) *Ast {
    let saved = p.no_struct_lit;
    let saved_pat = p.in_pattern;
    p.no_struct_lit = true;
    p.in_pattern = true;
    let e = syn_binary(p, min_prec);
    p.no_struct_lit = saved;
    p.in_pattern = saved_pat;
    return e;
}

fn syn_pattern(p: *SynParser) *Ast { return syn_pattern_prec(p, 4); }

fn syn_header_expr(p: *SynParser) *Ast {
    let saved = p.no_struct_lit;
    p.no_struct_lit = true;
    let e = syn_expr(p);
    p.no_struct_lit = saved;
    return e;
}

// `|x, y: T| body` (at the `|` or `||`), as in mgfmt/parser.
fn syn_closure(p: *SynParser) *Ast {
    let t = p.next();
    let n = ast_new(AK.Closure, t);
    if p.toks[t].kind == TK.PIPE {
        let saved = p.in_closure_params;
        p.in_closure_params = true;
        while p.more(TK.PIPE) && !p.at_decl_start() && !p.at(TK.LBRACE) {
            let before = p.pos;
            let param = ast_new(AK.Param, p.peek());
            param.name = p.expect(TK.IDENT);
            if p.accept(TK.COLON) { param.a = syn_type(p); }
            ast_add(n, p.finish(param));
            if p.pos == before { break; }
            if !p.list_comma(TK.PIPE) { break; }
        }
        p.in_closure_params = saved;
        p.expect(TK.PIPE);
    }
    p.enter();
    if p.at(TK.LBRACE) {
        let saved = p.no_struct_lit;
        p.no_struct_lit = false;
        n.a = syn_block(p);
        p.no_struct_lit = saved;
    } else {
        let body = syn_expr(p);
        let k = p.kind();
        if k == TK.ASSIGN || (k >= TK.PLUSEQ && k <= TK.SHREQ) { // an assignment is the body
            let s = ast_new(AK.Assign, body.tok);
            s.name = p.next();
            s.a = body;
            s.b = syn_expr(p);
            n.a = p.finish(s);
        } else {
            n.a = body;
        }
    }
    p.leave();
    return p.finish(n);
}

// `fn(x: T, ...) R { ... }` (at the `fn`), or a local function (`fn_tok`: its `fn`, already taken).
fn syn_fn_literal(p: *SynParser, fn_tok: i64) *Ast {
    var n: *Ast = null;
    if fn_tok < 0 {
        n = ast_new(AK.FnLit, p.next());
    } else {
        n = ast_new(AK.LocalFn, fn_tok);
        n.name = p.expect(TK.IDENT);
    }
    if p.expect(TK.LPAREN) >= 0 {
        while p.more(TK.RPAREN) && !p.at_decl_start() && !p.at(TK.LBRACE) {
            let before = p.pos;
            let param = ast_new(AK.Param, p.peek());
            param.name = p.expect(TK.IDENT);
            p.expect(TK.COLON);
            param.a = syn_type(p);
            ast_add(n, p.finish(param));
            if p.pos == before { break; }
            if !p.list_comma(TK.RPAREN) { break; }
        }
        p.expect(TK.RPAREN);
    }
    if syn_type_start(p) && !p.at_decl_start() { n.a = syn_type(p); }
    let saved = p.no_struct_lit;
    p.no_struct_lit = false;
    p.enter();
    n.b = syn_block(p);
    p.leave();
    p.no_struct_lit = saved;
    return p.finish(n);
}

// `(a, (b, _))` after `let`, `var` and `for`.
fn syn_tuple_pat(p: *SynParser) *Ast {
    let n = ast_new(AK.Tuple, p.peek());
    p.expect(TK.LPAREN);
    p.enter();
    while p.more(TK.RPAREN) && !p.at_decl_start() && !p.at(TK.ASSIGN) && !p.at(TK.IN) && !p.at(TK.LBRACE) {
        let before = p.pos;
        if p.at(TK.LPAREN) {
            ast_add(n, syn_tuple_pat(p));
        } else {
            let id = ast_new(AK.Ident, p.peek());
            id.name = p.expect(TK.IDENT);
            if id.name >= 0 { ast_add(n, p.finish(id)); }
        }
        if p.pos == before { break; }
        if !p.list_comma(TK.RPAREN) { break; }
    }
    p.leave();
    if n.nkids < 2 { p.errors += 1; }
    p.expect(TK.RPAREN);
    return p.finish(n);
}

// ---------------------------------------------------------------- statements

fn syn_block(p: *SynParser) *Ast {
    let b = ast_new(AK.Block, p.peek());
    if p.expect(TK.LBRACE) < 0 { // no block at all: parse nothing
        b.end = b.tok - 1;
        return b;
    }
    p.enter();
    while p.more(TK.RBRACE) {
        if p.at_decl_start() { break; } // the `}` is missing
        let before = p.pos;
        ast_add(b, syn_stmt(p));
        if p.pos == before {
            p.errors += 1;
            p.next(); // skip what no statement can start with
        }
    }
    p.leave();
    p.expect(TK.RBRACE);
    return p.finish(b);
}

fn syn_simple(p: *SynParser) *Ast {
    let first = p.peek();
    let e = syn_expr(p);
    let k = p.kind();
    var s: *Ast = null;
    if k == TK.ASSIGN || (k >= TK.PLUSEQ && k <= TK.SHREQ) {
        s = ast_new(AK.Assign, first);
        s.name = p.next();
        s.a = e;
        s.b = syn_expr(p);
    } else {
        s = ast_new(AK.ExprStmt, first);
        s.a = e;
    }
    p.expect(TK.SEMI);
    return p.finish(s);
}

fn syn_if(p: *SynParser) *Ast {
    let s = ast_new(AK.If, p.next());
    if p.at(TK.IDENT) && p.kind_at(1) == TK.COLON { // `if T: Trait`
        let c = ast_new(AK.TypeCond, p.peek());
        c.name = p.next();
        p.next();
        syn_bounds(p, c);
        s.a = p.finish(c);
    } else {
        s.a = syn_header_expr(p);
    }
    s.b = syn_block(p);
    if p.accept(TK.ELSE) {
        p.enter();
        if p.at(TK.IF) { s.c = syn_if(p); } else { s.c = syn_block(p); }
        p.leave();
    }
    return p.finish(s);
}

fn syn_align_attr(p: *SynParser) *Ast {
    let n = ast_new(AK.AlignAttr, p.next());
    p.expect(TK.LPAREN);
    n.a = syn_expr(p);
    p.expect(TK.RPAREN);
    return p.finish(n);
}

fn syn_asm_operand(p: *SynParser) *Ast {
    let o = ast_new(AK.AsmOperand, p.peek());
    if p.at(TK.IDENT) && p.kind_at(1) == TK.ASSIGN {
        o.name = p.next();
        p.next();
    }
    if p.at(TK.IN) || p.word_at(0, "out") || p.word_at(0, "inout") {
        p.next();
        o.flags |= AF_ASM_DIR;
        p.expect(TK.LPAREN);
        p.expect(TK.IDENT);
        p.expect(TK.RPAREN);
        o.a = syn_expr(p);
    } else if p.at(TK.CONST) {
        p.next();
        o.flags |= AF_ASM_CONST;
        if o.name < 0 { p.errors += 1; }
        o.a = syn_expr(p);
    } else if o.name < 0 && p.word_at(0, "clobber") {
        p.next();
        o.flags |= AF_ASM_CLOBBER;
        if p.expect(TK.LPAREN) >= 0 {
            while p.more(TK.RPAREN) && !p.at_decl_start() && !p.at(TK.LBRACE) {
                let before = p.pos;
                let id = ast_new(AK.Ident, p.peek());
                id.name = p.expect(TK.IDENT);
                if id.name >= 0 { ast_add(o, p.finish(id)); }
                if p.pos == before { break; }
                if !p.list_comma(TK.RPAREN) { break; }
            }
            p.expect(TK.RPAREN);
        }
    } else if o.name < 0 && p.word_at(0, "nomem") {
        p.next();
    } else {
        p.errors += 1;
    }
    return p.finish(o);
}

fn syn_asm(p: *SynParser) *Ast {
    let s = ast_new(AK.Asm, p.next());
    s.name = p.expect(TK.IDENT);
    if p.accept(TK.LPAREN) {
        s.flags |= AF_ASM_ARGS;
        while p.more(TK.RPAREN) && !p.at_decl_start() && !p.at(TK.LBRACE) {
            let before = p.pos;
            ast_add(s, syn_asm_operand(p));
            if p.pos == before {
                p.errors += 1;
                p.next();
                continue;
            }
            if !p.list_comma(TK.RPAREN) { break; }
        }
        p.expect(TK.RPAREN);
    }
    let text = ast_new(AK.AsmText, p.peek());
    if p.expect(TK.LBRACE) >= 0 {
        while p.at(TK.STR) {
            let str = ast_new(AK.Str, p.next());
            ast_add(text, p.finish(str));
        }
        p.expect(TK.RBRACE);
    }
    s.a = p.finish(text);
    return s;
}

fn syn_stmt(p: *SynParser) *Ast {
    let t = p.peek();
    var s: *Ast = null;
    match p.toks[t].kind {
        TK.LET, TK.VAR => {
            p.next();
            if p.at(TK.LPAREN) { // let (a, b) = ...
                s = ast_new(AK.LetTuple, t);
                if p.toks[t].kind == TK.VAR { s.flags |= AF_MUT; }
                ast_add(s, syn_tuple_pat(p));
                if p.accept(TK.COLON) { s.a = syn_type(p); }
                if p.expect(TK.ASSIGN) >= 0 { s.b = syn_expr(p); }
                p.expect(TK.SEMI);
                return p.finish(s);
            }
            s = ast_new(AK.Let, t);
            if p.toks[t].kind == TK.VAR { s.flags |= AF_MUT; }
            s.name = p.expect(TK.IDENT);
            if p.accept(TK.COLON) { s.a = syn_type(p); }
            if p.accept(TK.ASSIGN) { s.b = syn_expr(p); }
            p.expect(TK.SEMI);
        }
        TK.IF => { return syn_if(p); }
        TK.WHILE => {
            p.next();
            s = ast_new(AK.While, t);
            s.a = syn_header_expr(p);
            s.b = syn_block(p);
        }
        TK.FOR => {
            p.next();
            s = ast_new(AK.For, t);
            if p.at(TK.LPAREN) { ast_add(s, syn_tuple_pat(p)); } else { s.name = p.expect(TK.IDENT); } // for (a, b) in
            p.expect(TK.IN);
            s.a = syn_header_expr(p);
            if p.at(TK.DOTDOT) || p.at(TK.DOTDOTEQ) {
                if p.at(TK.DOTDOTEQ) { s.flags |= AF_INCLUSIVE; }
                p.next();
                s.b = syn_header_expr(p);
            }
            s.c = syn_block(p);
        }
        TK.LOOP => {
            p.next();
            s = ast_new(AK.Loop, t);
            s.a = syn_block(p);
        }
        TK.BREAK, TK.CONTINUE => {
            p.next();
            if p.toks[t].kind == TK.BREAK { s = ast_new(AK.Break, t); } else { s = ast_new(AK.Continue, t); }
            p.expect(TK.SEMI);
        }
        TK.RETURN => {
            p.next();
            s = ast_new(AK.Return, t);
            if !p.at(TK.SEMI) && !p.at(TK.RBRACE) { s.a = syn_expr(p); }
            p.expect(TK.SEMI);
        }
        TK.DEFER, TK.ERRDEFER => {
            p.next();
            s = ast_new(AK.Defer, t);
            s.name = t;
            if p.at(TK.LBRACE) { s.a = syn_block(p); } else { s.a = syn_simple(p); }
        }
        TK.MATCH => {
            p.next();
            s = ast_new(AK.Match, t);
            s.a = syn_header_expr(p);
            if p.expect(TK.LBRACE) >= 0 {
                p.enter();
                while p.more(TK.RBRACE) && !p.at_decl_start() {
                    let before = p.pos;
                    let arm = ast_new(AK.Arm, p.peek());
                    if !p.accept(TK.ELSE) {
                        loop {
                            let b2 = p.pos;
                            ast_add(arm, syn_pattern_prec(p, 1));
                            if p.pos == b2 || !p.accept(TK.COMMA) { break; }
                        }
                    }
                    if p.accept(TK.IF) { arm.b = syn_header_expr(p); } // a guard
                    p.expect(TK.ARROW);
                    arm.a = syn_block(p);
                    p.finish(arm);
                    if p.at(TK.COMMA) { p.toks[p.next()].flags |= TF_OPTIONAL; }
                    ast_add(s, arm);
                    if p.pos == before {
                        p.errors += 1;
                        p.next();
                    }
                }
                p.leave();
                p.expect(TK.RBRACE);
            }
        }
        TK.LBRACE => { return syn_block(p); }
        TK.FN => {
            if p.kind_at(1) == TK.IDENT { // a local function (one in column 1 ended the block: at_decl_start)
                p.next();
                return syn_fn_literal(p, t);
            }
            return syn_simple(p);
        }
        else => {
            if p.word_at(0, "asm") && p.kind_at(1) == TK.IDENT {
                s = syn_asm(p);
            } else if syn_align_attr_at(p, p.pos, false) {
                let al = syn_align_attr(p);
                let inner = syn_stmt(p);
                inner.c = al;
                inner.tok = al.tok;
                return inner;
            } else {
                return syn_simple(p);
            }
        }
    }
    return p.finish(s);
}

// ---------------------------------------------------------------- declarations

// `A + m.B` after `T:`: TypeName kids of `n` (as in mgfmt/parser).
fn syn_bounds(p: *SynParser, n: *Ast) {
    loop {
        let b = ast_new(AK.TypeName, p.peek());
        b.name = p.expect(TK.IDENT);
        if b.name < 0 { break; }
        if p.at(TK.DOT) && p.kind_at(1) == TK.IDENT {
            p.next();
            b.name = p.next();
            b.flags |= AF_QUALIFIED;
        }
        ast_add(n, p.finish(b));
        if !p.accept(TK.PLUS) { break; }
    }
}

// `[A, B: Ord]` after the name of a generic declaration.
fn syn_tparams(p: *SynParser) *Ast {
    let n = ast_new(AK.TypeParams, p.next());
    while p.more(TK.RBRACK) && !p.at_decl_start() && !p.at(TK.LPAREN) && !p.at(TK.LBRACE) {
        let before = p.pos;
        let id = ast_new(AK.Ident, p.peek());
        id.name = p.expect(TK.IDENT);
        if id.name >= 0 && p.accept(TK.COLON) { syn_bounds(p, id); } // T: Eq + Hash
        if id.name >= 0 { ast_add(n, p.finish(id)); }
        if p.pos == before { break; }
        if !p.list_comma(TK.RBRACK) { break; }
    }
    if n.nkids == 0 { p.errors += 1; }
    p.expect(TK.RBRACK);
    return p.finish(n);
}

fn syn_fn(p: *SynParser) *Ast {
    let d = ast_new(AK.Fn, p.next());
    d.name = p.expect(TK.IDENT);
    if p.at(TK.LBRACK) { d.tp = syn_tparams(p); } // fn f[T] / fn S[T].m
    if p.accept(TK.DOT) {
        d.flags |= AF_METHOD;
        let m = ast_new(AK.Ident, p.peek());
        m.name = p.expect(TK.IDENT);
        d.c = m;
        if p.at(TK.LBRACK) { d.tp2 = syn_tparams(p); } // its own: fn S[T].m[U]
    }
    if p.expect(TK.LPAREN) >= 0 {
        while p.more(TK.RPAREN) && !p.at_decl_start() && !p.at(TK.LBRACE) {
            let before = p.pos;
            let param = ast_new(AK.Param, p.peek());
            param.name = p.expect(TK.IDENT);
            p.expect(TK.COLON);
            param.a = syn_type(p);
            ast_add(d, p.finish(param));
            if p.pos == before { break; }
            if !p.list_comma(TK.RPAREN) { break; }
        }
        p.expect(TK.RPAREN);
    }
    if syn_type_start(p) && !p.at_decl_start() { d.a = syn_type(p); }
    d.b = syn_block(p);
    return p.finish(d);
}

// One top-level declaration, or null after skipping what is not one.
fn syn_decl(p: *SynParser) *Ast {
    if p.at_priv() {
        let pt = p.next();
        if p.at(TK.IMPORT) { p.errors += 1; } // `priv import` is an error; read the import anyway
        let d = syn_decl_inner(p);
        if d != null {
            d.flags |= AF_PRIV;
            d.tok = pt;
        }
        return d;
    }
    return syn_decl_inner(p);
}

fn syn_decl_inner(p: *SynParser) *Ast {
    let t = p.peek();
    var d: *Ast = null;
    match p.toks[t].kind {
        TK.IMPORT => {
            p.next();
            d = ast_new(AK.Import, t);
            d.name = p.expect(TK.STR);
            if p.accept(TK.AS) {
                d.flags |= AF_ALIAS;
                p.expect(TK.IDENT);
            }
            p.expect(TK.SEMI);
        }
        TK.FN => { return syn_fn(p); }
        TK.STRUCT => {
            p.next();
            d = ast_new(AK.Struct, t);
            d.name = p.expect(TK.IDENT);
            if p.at(TK.LBRACK) { d.tp = syn_tparams(p); }
            syn_struct_fields(p, d);
        }
        TK.ENUM => {
            p.next();
            d = ast_new(AK.Enum, t);
            d.name = p.expect(TK.IDENT);
            if p.at(TK.LBRACK) { d.tp = syn_tparams(p); } // enum Option[T]
            if p.expect(TK.LBRACE) >= 0 {
                while p.more(TK.RBRACE) && !p.at_decl_start() {
                    let before = p.pos;
                    let member = ast_new(AK.EnumMember, p.peek());
                    member.name = p.expect(TK.IDENT);
                    if p.accept(TK.LPAREN) { // V(A, B)
                        member.flags |= AF_TUPLE;
                        while p.more(TK.RPAREN) && !p.at_decl_start() {
                            let b2 = p.pos;
                            ast_add(member, syn_type(p));
                            if p.pos == b2 { break; }
                            if !p.list_comma(TK.RPAREN) { break; }
                        }
                        p.expect(TK.RPAREN);
                    } else if p.at(TK.LBRACE) { // V { a: A, b: B }
                        p.next();
                        member.flags |= AF_FIELDS;
                        while p.more(TK.RBRACE) && !p.at_decl_start() {
                            let b2 = p.pos;
                            let field = ast_new(AK.StructField, p.peek());
                            field.name = p.expect(TK.IDENT);
                            p.expect(TK.COLON);
                            field.a = syn_type(p);
                            ast_add(member, p.finish(field));
                            if p.pos == b2 { break; }
                            if !p.list_comma(TK.RBRACE) { break; }
                        }
                        p.expect(TK.RBRACE);
                    }
                    if p.accept(TK.ASSIGN) { member.a = syn_expr(p); }
                    ast_add(d, p.finish(member));
                    if p.pos == before { break; }
                    if !p.list_comma(TK.RBRACE) && !p.at(TK.IDENT) { break; }
                }
                p.expect(TK.RBRACE);
            }
        }
        TK.CONST => {
            p.next();
            d = ast_new(AK.Const, t);
            d.name = p.expect(TK.IDENT);
            if p.accept(TK.COLON) { d.a = syn_type(p); }
            if p.expect(TK.ASSIGN) >= 0 { d.b = syn_expr(p); }
            p.expect(TK.SEMI);
        }
        TK.VAR, TK.LET => {
            p.next();
            d = ast_new(AK.GlobalVar, t);
            d.name = p.expect(TK.IDENT);
            if p.accept(TK.COLON) { d.a = syn_type(p); }
            if p.accept(TK.ASSIGN) { d.b = syn_expr(p); }
            p.expect(TK.SEMI);
        }
        else => {
            if syn_low_decl_at(p, p.pos) { return syn_low_decl(p); }
            if p.toks[t].kind == TK.IDENT && p.kind_at(1) == TK.IDENT && syn_trait_word(p, t) { // trait
                if p.lx.text_is(t, "trait") { return syn_trait(p); }
                return syn_impl(p);
            }
            if p.toks[t].kind == TK.IDENT && p.lx.text_is(t, "type") && p.kind_at(1) == TK.IDENT {
                p.next();
                d = ast_new(AK.TypeAlias, t);
                d.name = p.next();
                if p.at(TK.LBRACK) { d.tp = syn_tparams(p); }
                p.expect(TK.ASSIGN);
                d.a = syn_type(p);
                p.expect(TK.SEMI);
            } else {
                // skip to the next declaration, over whole `{ ... }` groups
                p.errors += 1;
                var depth = 0;
                loop {
                    let k = p.kind();
                    if k == TK.EOF { break; }
                    if p.pos != 0 && p.sig[p.pos] != t && (depth == 0 || p.toks[p.peek()].col == 1) {
                        if k == TK.FN || k == TK.STRUCT || k == TK.ENUM || k == TK.IMPORT || k == TK.CONST ||
                           k == TK.VAR {
                            break;
                        }
                        if k == TK.IDENT && p.lx.text_is(p.peek(), "type") && p.kind_at(1) == TK.IDENT { break; }
                        if k == TK.IDENT && p.kind_at(1) == TK.IDENT && syn_trait_word(p, p.peek()) { break; } // trait
                        if p.at_priv() || syn_low_decl_at(p, p.pos) { break; }
                    }
                    if k == TK.LBRACE { depth += 1; }
                    if k == TK.RBRACE && depth > 0 { depth -= 1; }
                    p.next();
                }
                return null;
            }
        }
    }
    return p.finish(d);
}

fn syn_struct_fields(p: *SynParser, d: *Ast) {
    if p.expect(TK.LBRACE) < 0 { return; }
    while p.more(TK.RBRACE) && !p.at_decl_start() {
        let before = p.pos;
        let field = ast_new(AK.StructField, p.peek());
        if p.word_at(0, "align") && p.kind_at(1) == TK.LPAREN { field.c = syn_align_attr(p); }
        field.name = p.expect(TK.IDENT);
        p.expect(TK.COLON);
        field.a = syn_type(p);
        ast_add(d, p.finish(field));
        if p.at(TK.SEMI) {
            let semi = p.next();
            p.toks[semi].flags |= TF_FIELD_SEP;
        } else if !p.list_comma(TK.RBRACE) {
            if p.pos == before { break; }
            if !p.at(TK.IDENT) { break; } // a missing comma between two fields is assumed
        }
    }
    p.expect(TK.RBRACE);
}

// `[align(N)] [packed] (struct | union) ...` or `align(N) var ...`
fn syn_low_decl(p: *SynParser) *Ast {
    let first = p.peek();
    var al: *Ast = null;
    if p.word_at(0, "align") {
        al = syn_align_attr(p);
        if p.word_at(0, "align") { p.errors += 1; }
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
        d.name = p.expect(TK.IDENT);
        if p.accept(TK.COLON) { d.a = syn_type(p); }
        if p.accept(TK.ASSIGN) { d.b = syn_expr(p); }
        p.expect(TK.SEMI);
    } else if p.at(TK.STRUCT) || p.word_at(0, "union") {
        if !p.at(TK.STRUCT) { flags |= AF_UNION; }
        d = ast_new(AK.Struct, p.next());
        d.name = p.expect(TK.IDENT);
        if p.at(TK.LBRACK) { d.tp = syn_tparams(p); }
        syn_struct_fields(p, d);
    } else {
        p.errors += 1;
        return null;
    }
    d.flags |= flags as i32;
    d.c = al;
    d.tok = first;
    return p.finish(d);
}

// ---- trait

// A function in `trait { }` (`;` for a required one) or `impl { }` (as in mgfmt/parser).
fn syn_item_fn(p: *SynParser, in_trait: bool) *Ast {
    let d = ast_new(AK.Fn, p.next());
    d.name = p.expect(TK.IDENT);
    if p.expect(TK.LPAREN) >= 0 {
        while p.more(TK.RPAREN) && !p.at_decl_start() && !p.at(TK.LBRACE) {
            let before = p.pos;
            let param = ast_new(AK.Param, p.peek());
            param.name = p.expect(TK.IDENT);
            p.expect(TK.COLON);
            param.a = syn_type(p);
            ast_add(d, p.finish(param));
            if p.pos == before { break; }
            if !p.list_comma(TK.RPAREN) { break; }
        }
        p.expect(TK.RPAREN);
    }
    if syn_type_start(p) && !p.at_decl_start() { d.a = syn_type(p); }
    if in_trait && p.accept(TK.SEMI) { return p.finish(d); }
    d.b = syn_block(p);
    return p.finish(d);
}

// The functions of a trait or an impl, up to the `}`.
fn syn_items(p: *SynParser, d: *Ast, in_trait: bool) {
    if p.expect(TK.LBRACE) < 0 { return; }
    while p.more(TK.RBRACE) && (p.at(TK.FN) || !p.at_decl_start()) { // (a `fn` here is one of them)
        if !p.at(TK.FN) { // not a function: skip the token
            p.errors += 1;
            p.next();
            continue;
        }
        ast_add(d, syn_item_fn(p, in_trait));
    }
    p.expect(TK.RBRACE);
}

fn syn_trait(p: *SynParser) *Ast {
    let d = ast_new(AK.Trait, p.next());
    d.name = p.expect(TK.IDENT);
    syn_items(p, d, true);
    return p.finish(d);
}

fn syn_impl(p: *SynParser) *Ast {
    let d = ast_new(AK.Impl, p.next());
    let tr = ast_new(AK.TypeName, p.peek());
    tr.name = p.expect(TK.IDENT);
    if p.at(TK.DOT) && p.kind_at(1) == TK.IDENT {
        p.next();
        tr.name = p.next();
        tr.flags |= AF_QUALIFIED;
    }
    d.b = p.finish(tr);
    p.expect(TK.FOR);
    let ty = ast_new(AK.TypeName, p.peek());
    ty.name = p.expect(TK.IDENT);
    if ty.name >= 0 && p.at(TK.DOT) && p.kind_at(1) == TK.IDENT {
        p.next();
        ty.name = p.next();
        ty.flags |= AF_QUALIFIED;
    }
    d.a = p.finish(ty);
    if p.at(TK.LBRACK) { d.tp = syn_tparams(p); }
    syn_items(p, d, false);
    return p.finish(d);
}

// Parse a whole file. Always returns a File node; `errors` (if not null)
// receives the number of repairs that were needed.
fn syn_parse(lx: *Lexer, errors: *i64) *Ast {
    let p: *SynParser = arena_alloc(sizeof(SynParser));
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
    while !p.at(TK.EOF) {
        let before = p.pos;
        let d = syn_decl(p);
        if d != null { ast_add(file, d); }
        if p.pos == before { p.next(); }
    }
    if errors != null { *errors = p.errors; }
    file.end = lx.ntoks - 1;
    return file;
}
