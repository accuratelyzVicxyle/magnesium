// mgfmt/format - prints a parsed file in the standard Magnesium style.
//
// The formatter walks the syntax tree and, next to it, the token array. The
// tree says how the tokens are structured; the tokens themselves are taken
// from the array one after the other with `fmt_tok`, which insists that the
// next token is the one the tree calls for. So no token can be lost, invented
// or reordered without the formatter noticing, and because comments sit in
// the same array, each one is picked up on the way to the token it precedes.
//
// What comes out is a layout document (mgfmt/doc); breaking it into lines of
// at most FMT_WIDTH columns is the printer's job. The style rules are listed
// in docs/mgfmt.md.
//
// Names: Fmt, fmt_*, FMT_*.
import "support";
import "lexer";
import "ast";
import "parser";
import "doc";

const FMT_WIDTH = 120;

// How to lay out a `{ ... }` block of statements.
const FMT_BLOCK_AUTO = 0; // on one line if it was written on one line and fits
const FMT_BLOCK_JOINED = 1; // on one line if it was written so and the whole statement it ends fits on that line
const FMT_BLOCK_OPEN = 2; // always one statement per line

struct Fmt {
    toks: *Token,
    src: *u8,
    width_before: *i64, // for each token: the bytes of code (not comments, not blanks) in front of it
    pos: i64, // the next token or comment to print
    no_blank: i64, // a token that never gets an empty line before it: the first thing in a block
    depth: i64, // how many levels deep the statement being printed is indented
    in_chain: bool, // printing an operand of a binary operator chain
    last: i64, // the token printed last
    trail: bool, // the token printed last is followed by a comment that runs to the end of its line
    parens: bool, // debugging aid: parenthesize every operator expression
    failed: bool, // the tree and the tokens disagree; `bad_tok` says where
    bad_tok: i64,
    hang_only: bool, // the next fmt_list may not become a block (`|a, b|`: a comma before a closing `|`
                     // could not be told from one before an opening `|`, so it never gets a trailing one)
}

// ---------------------------------------------------------------- tokens and comments

// Index of the next token that is not a comment.
fn Fmt.peek(self: *Fmt) i64 {
    var i = self.pos;
    while lex_is_comment(self.toks[i].kind) { i += 1; }
    return i;
}

fn Fmt.peek_kind(self: *Fmt) i32 { return self.toks[self.peek()].kind; }

// Is there an empty line to keep before token or comment `i`?
fn Fmt.blank(self: *Fmt, i: i64) bool { return self.toks[i].nl_before >= 2 && i != self.no_blank; }

fn Fmt.comment(self: *Fmt, i: i64) *Doc {
    let t = &self.toks[i];
    if doc_has_newline(self.src + t.start, t.len) { return doc_verbatim(self.src + t.start, t.len); }
    return doc_text(self.src + t.start, t.len);
}

// The comments in front of the next token: each on a line of its own if it was
// written that way, otherwise inline. With `closer`, the next token is a closing
// bracket that the caller puts on a new line itself.
fn fmt_lead(f: *Fmt, closer: bool) *Doc {
    if !lex_is_comment(f.toks[f.pos].kind) { return null; }
    let d = doc_list();
    while lex_is_comment(f.toks[f.pos].kind) {
        let i = f.pos;
        let own_line = f.toks[i].nl_before > 0 || i == 0;
        f.pos += 1;
        let next = &f.toks[f.pos];
        let glued = next.nl_before == 0 && next.kind != TK.EOF; // more follows on the same line
        // an inline comment gets a space on either side, except `(/* here */` and `/* here */)`
        let k = next.kind;
        let before = f.toks[f.last].kind;
        if own_line {
            doc_add(d, doc_hard(f.blank(i)));
        } else if before != TK.LPAREN && before != TK.LBRACK {
            doc_add(d, doc_pad());
        }
        doc_add(d, f.comment(i));
        if glued {
            if k != TK.RPAREN && k != TK.RBRACK && k != TK.COMMA && k != TK.SEMI { doc_add(d, doc_pad()); }
        } else if !closer || lex_is_comment(k) {
            doc_add(d, doc_hard(f.blank(f.pos)));
        }
    }
    return d;
}

// The comments between the token just taken and the end of its line; they
// stay on that line. Null if there are none. Sets `f.trail`.
fn fmt_trailing(f: *Fmt) *Doc {
    f.trail = false;
    var j = f.pos;
    while lex_is_comment(f.toks[j].kind) && f.toks[j].nl_before == 0 { j += 1; }
    if j == f.pos || (f.toks[j].nl_before == 0 && f.toks[j].kind != TK.EOF) { return null; }
    let d = doc_list();
    // Two or more blanks before the comment mean the author chose its column.
    let c = &f.toks[f.pos];
    let prev = &f.toks[f.last];
    let gap = c.col - (prev.col + prev.len);
    var col = -1;
    if gap >= 2 {
        var line_start = c.start;
        while line_start > 0 && f.src[line_start - 1] != '\n' { line_start -= 1; }
        col = doc_text_width(f.src + line_start, c.start - line_start);
    }
    while f.pos < j {
        let t = &f.toks[f.pos];
        doc_add(d, doc_suffix(f.src + t.start, t.len, col, gap));
        f.pos += 1;
    }
    f.trail = true;
    return d;
}

// Block comments that sit between the token just printed and more code on the
// same source line. Called where that code is about to start a new line: the
// comments stay behind as trailing comments. Null if there are none.
fn fmt_rest_of_line(f: *Fmt) *Doc {
    if f.pos == 0 || !lex_is_comment(f.toks[f.pos].kind) || f.toks[f.pos].nl_before > 0 { return null; }
    let d = doc_list();
    while lex_is_comment(f.toks[f.pos].kind) && f.toks[f.pos].nl_before == 0 {
        let t = &f.toks[f.pos];
        doc_add(d, doc_suffix(f.src + t.start, t.len, -1, 1));
        f.pos += 1;
    }
    return d;
}

// End the line in `d`: whatever comes next starts a new one. With `keep_blank`
// an empty line in the source at this point is kept.
fn fmt_break(f: *Fmt, d: *Doc, keep_blank: bool) {
    doc_add(d, fmt_rest_of_line(f));
    doc_add(d, doc_hard(keep_blank && f.blank(f.pos)));
}

// Take the next token, which must be of `kind`, and return it with the comments
// in front of it. `text` replaces the token's own spelling; "" prints nothing.
// The comments after it on its line are left for `fmt_trailing`.
fn fmt_tok_bare(f: *Fmt, kind: i32, text: *u8) *Doc {
    let lead = fmt_lead(f, false);
    let t = &f.toks[f.pos];
    f.trail = false;
    if f.failed || t.kind != kind {
        if !f.failed {
            f.failed = true;
            f.bad_tok = f.pos;
        }
        return doc_list();
    }
    f.last = f.pos;
    f.pos += 1;
    var body: *Doc = null;
    if text == null { body = doc_text(f.src + t.start, t.len); } else { body = doc_lit(text); }
    if lead == null { return body; }
    doc_add(lead, body);
    return lead;
}

// The next token with all the comments that belong to it.
fn fmt_tok_as(f: *Fmt, kind: i32, text: *u8) *Doc {
    let body = fmt_tok_bare(f, kind, text);
    if f.failed { return body; }
    let trailing = fmt_trailing(f);
    if trailing == null { return body; }
    let d = doc_list();
    doc_add(d, body);
    doc_add(d, trailing);
    return d;
}

fn fmt_tok(f: *Fmt, kind: i32) *Doc { return fmt_tok_as(f, kind, null); }

// Does the node start and end on the same source line?
fn fmt_on_one_line(f: *Fmt, n: *Ast) bool { return f.toks[n.tok].line == f.toks[n.end].line; }

// ---------------------------------------------------------------- lists
//
// Everything written as `open item, item, ... close` goes through here:
// arguments, parameters, array and struct literals, struct fields, enum
// members. The author chooses the shape and the formatter keeps it:
//
//   - If the first item follows the opening bracket on the same line, the
//     list hangs: continuation lines are aligned with the first item.
//   - If the first item starts on a new line, the list is a block: items are
//     indented one level, the closing bracket gets its own line, and the last
//     item gets a trailing comma.
//
// Either way the rows are the author's: a line break between two items is
// kept. Only if a row runs past the line width is the whole list refilled, as
// many items per line as fit.

fn fmt_list(f: *Fmt, n: *Ast, open: i32, close: i32, pad: bool, item: fn(*Fmt, *Ast) *Doc) *Doc {
    let d = doc_list();
    let open_line = f.toks[f.peek()].line;
    doc_add(d, fmt_tok(f, open));
    if n.nkids == 0 {
        if lex_is_comment(f.toks[f.pos].kind) && f.toks[f.pos].nl_before > 0 {
            f.no_blank = f.pos;
            doc_add(d, doc_indent(fmt_lead(f, true)));
            doc_add(d, doc_hard_closing());
        } else if pad {
            doc_add(d, doc_pad()); // empty braces are written `{ }`
        }
        doc_add(d, fmt_tok(f, close));
        return d;
    }
    let block = f.toks[f.peek()].line > open_line && !f.hang_only;
    f.hang_only = false;
    if block { f.no_blank = f.pos; }
    let fill = doc_fill();
    var sep_line = open_line;
    var sep_comment = false; // the separator is followed by a comment that ends its line
    let in_chain = f.in_chain;
    f.in_chain = false;
    for k in 0..n.nkids {
        if k > 0 {
            let keep_blank = block && f.blank(f.pos);
            if sep_comment || keep_blank {
                doc_add(fill, doc_hard(keep_blank));
            } else if f.toks[f.peek()].line > sep_line {
                doc_add(fill, doc_row());
            } else {
                doc_add(fill, doc_line());
            }
        }
        let it = doc_list();
        doc_add(it, item(f, n.kids[k]));
        let sep = f.peek();
        let sk = f.toks[sep].kind;
        if sk == TK.COMMA || (sk == TK.SEMI && n.kind == AK.Struct) {
            sep_line = f.toks[sep].line;
            if k == n.nkids - 1 && !block {
                doc_add(it, fmt_tok_as(f, sk, "")); // a trailing comma is only kept in block lists
            } else {
                doc_add(it, fmt_tok_as(f, sk, ","));
            }
            sep_comment = f.trail;
        } else if block {
            doc_add_lit(it, ",");
        }
        doc_add(fill, it);
    }
    f.in_chain = in_chain;
    if block {
        let inner = doc_list();
        doc_add(inner, doc_hard(false));
        doc_add(inner, fill);
        doc_add(inner, fmt_rest_of_line(f));
        doc_add(inner, fmt_lead(f, true));
        doc_add(d, doc_indent(inner));
        doc_add(d, doc_hard_closing());
        doc_add(d, fmt_tok(f, close));
        return doc_base(d);
    }
    // the closing bracket is part of the hanging region: a comment line in front of it lines up with the items
    if pad { doc_add(d, doc_pad()); }
    let rest = doc_list();
    doc_add(rest, fill);
    doc_add(rest, fmt_lead(f, false));
    if pad { doc_add(rest, doc_pad()); }
    doc_add(rest, fmt_tok(f, close));
    doc_add(d, doc_align(rest));
    return d;
}

// ---------------------------------------------------------------- types

fn fmt_type_param(f: *Fmt, n: *Ast) *Doc {
    if n.name < 0 { return fmt_type(f, n.a); }
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.IDENT));
    doc_add(d, fmt_tok(f, TK.COLON));
    doc_add_lit(d, " ");
    doc_add(d, fmt_type(f, n.a));
    return d;
}

// A type argument: a type, or an expression that spells one (`f[i64]`, `Vec[*T]`).
fn fmt_targ(f: *Fmt, n: *Ast) *Doc {
    if ast_is_type(n) { return fmt_type(f, n); }
    return fmt_expr(f, n);
}

fn fmt_type(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    match n.kind {
        AK.TypeName => {
            doc_add(d, fmt_tok(f, TK.IDENT));
            if n.flags & AF_QUALIFIED != 0 {
                doc_add(d, fmt_tok(f, TK.DOT));
                doc_add(d, fmt_tok(f, TK.IDENT));
            }
            if n.nkids > 0 { doc_add(d, fmt_list(f, n, TK.LBRACK, TK.RBRACK, false, fmt_targ)); }
        }
        AK.TypePtr => {
            doc_add(d, fmt_tok(f, TK.STAR));
            doc_add(d, fmt_type(f, n.a));
        }
        AK.TypeSlice => {
            doc_add(d, fmt_tok(f, TK.LBRACK));
            doc_add(d, fmt_tok(f, TK.RBRACK));
            doc_add(d, fmt_type(f, n.a));
        }
        AK.TypeArray => {
            doc_add(d, fmt_tok(f, TK.LBRACK));
            doc_add(d, fmt_expr(f, n.a));
            doc_add(d, fmt_tok(f, TK.RBRACK));
            doc_add(d, fmt_type(f, n.b));
        }
        AK.TypeFn => {
            doc_add(d, fmt_tok(f, TK.FN));
            doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_type_param));
            if n.a != null {
                doc_add_lit(d, " ");
                doc_add(d, fmt_type(f, n.a));
            }
        }
        AK.TypeTuple => { doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_type)); }
        AK.TypeClosure => {
            doc_add(d, fmt_pipes(f, n, fmt_type));
            if n.a != null {
                doc_add_lit(d, " ");
                doc_add(d, fmt_type(f, n.a));
            }
        }
        AK.TypeDyn => { // *dyn Trait
            doc_add(d, fmt_tok(f, TK.STAR));
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            if n.flags & AF_QUALIFIED != 0 {
                doc_add(d, fmt_tok(f, TK.DOT));
                doc_add(d, fmt_tok(f, TK.IDENT));
            }
        }
        else => { f.failed = true; }
    }
    return d;
}

// The parameter list of a closure or closure type: `|a, b|`, `||`, or `| |` (kept apart: `||` would be
// one token).
fn fmt_pipes(f: *Fmt, n: *Ast, item: fn(*Fmt, *Ast) *Doc) *Doc {
    if f.peek_kind() == TK.OROR { return fmt_tok(f, TK.OROR); }
    if n.nkids > 0 {
        f.hang_only = true;
        return fmt_list(f, n, TK.PIPE, TK.PIPE, false, item);
    }
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.PIPE));
    doc_add_lit(d, " ");
    doc_add(d, fmt_tok(f, TK.PIPE));
    return d;
}

// A parameter of a closure literal: `x` or `x: T`.
fn fmt_closure_param(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.IDENT));
    if n.a != null {
        doc_add(d, fmt_tok(f, TK.COLON));
        doc_add_lit(d, " ");
        doc_add(d, fmt_type(f, n.a));
    }
    return d;
}

// `A + m.B`: the traits of a bound (the kids of `n`).
fn fmt_bounds(f: *Fmt, d: *Doc, n: *Ast) {
    for k in 0..n.nkids {
        if k > 0 {
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.PLUS));
            doc_add_lit(d, " ");
        }
        doc_add(d, fmt_type(f, n.kids[k]));
    }
}

// A type parameter, with its bounds: `T`, `T: Eq + Hash`.
fn fmt_tparam(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.IDENT));
    if n.nkids > 0 {
        doc_add(d, fmt_tok(f, TK.COLON));
        doc_add_lit(d, " ");
        fmt_bounds(f, d, n);
    }
    return d;
}

// The condition of `if T: Trait { ... }`.
fn fmt_type_cond(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.IDENT));
    doc_add(d, fmt_tok(f, TK.COLON));
    doc_add_lit(d, " ");
    fmt_bounds(f, d, n);
    return d;
}

// ---------------------------------------------------------------- expressions

// `f` or `f: pattern` in a field pattern `V { f, g: p }`.
fn fmt_pat_field(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.IDENT));
    if n.a != null {
        doc_add(d, fmt_tok(f, TK.COLON));
        doc_add_lit(d, " ");
        doc_add(d, fmt_expr(f, n.a));
    }
    return d;
}

fn fmt_field_init(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.IDENT));
    doc_add(d, fmt_tok(f, TK.COLON));
    doc_add_lit(d, " ");
    doc_add(d, fmt_expr(f, n.a));
    return d;
}

// `a + b + c` is one chain of operands. Where it breaks, it breaks after an
// operator, and the following lines start under the first operand of the
// whole expression. Like a list, a chain keeps the line breaks it was written
// with unless a line is too long. The operands go into `fill`, each with the operator that follows
// it; the last one is returned so that the caller can add to it.
fn fmt_binary_chain(f: *Fmt, n: *Ast, prec: i64, fill: *Doc) *Doc {
    var left: *Doc = null;
    if !f.parens && n.a.kind == AK.Binary && ast_binary_prec(f.toks[n.a.name].kind) == prec {
        left = fmt_binary_chain(f, n.a, prec, fill);
    } else {
        left = doc_list();
        doc_add(left, fmt_expr(f, n.a));
    }
    let left_line = f.toks[f.last].line;
    doc_add_lit(left, " ");
    doc_add(left, fmt_tok(f, f.toks[n.name].kind));
    doc_add(fill, left);
    if f.trail {
        doc_add(fill, doc_hard(false));
    } else if f.toks[f.peek()].line > left_line {
        doc_add(fill, doc_row());
    } else {
        doc_add(fill, doc_line());
    }
    let right = doc_list();
    doc_add(right, fmt_expr(f, n.b));
    return right;
}

// An expression. Comments in front of it are kept out of its own layout, so
// that a comment line above an expression does not force the expression apart.
fn fmt_expr(f: *Fmt, n: *Ast) *Doc {
    let lead = fmt_lead(f, false);
    let body = fmt_expr_body(f, n);
    if lead == null { return body; }
    doc_add(lead, body);
    return lead;
}

fn fmt_expr_body(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    let wrap = f.parens &&
               (n.kind == AK.Unary || n.kind == AK.Cast || n.kind == AK.Binary || n.kind == AK.Try || n.kind == AK.Is);
    if wrap { doc_add_lit(d, "("); }
    match n.kind {
        AK.Int, AK.Float, AK.Str, AK.Char, AK.Bool, AK.Null, AK.Undefined, AK.Ident => {
            doc_add(d, fmt_tok(f, f.toks[n.tok].kind));
        }
        AK.Paren => {
            doc_add(d, fmt_tok(f, TK.LPAREN));
            doc_add(d, fmt_expr(f, n.a));
            doc_add(d, fmt_tok(f, TK.RPAREN));
        }
        AK.SizeOf => {
            doc_add(d, fmt_tok(f, TK.SIZEOF));
            doc_add(d, fmt_tok(f, TK.LPAREN));
            doc_add(d, fmt_type(f, n.a));
            doc_add(d, fmt_tok(f, TK.RPAREN));
        }
        AK.ArrayLit => { doc_add(d, fmt_list(f, n, TK.LBRACK, TK.RBRACK, false, fmt_expr)); }
        AK.StructLit => {
            if n.a != null { doc_add(d, fmt_expr(f, n.a)); } else { doc_add(d, fmt_tok(f, TK.IDENT)); }
            doc_add_lit(d, " ");
            doc_add(d, fmt_list(f, n, TK.LBRACE, TK.RBRACE, true, fmt_field_init));
        }
        AK.Call => {
            doc_add(d, fmt_expr(f, n.a));
            doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_targ)); // (alignof([4]u8): a type)
        }
        AK.Index => {
            doc_add(d, fmt_expr(f, n.a));
            if n.flags & AF_TARGS != 0 {
                doc_add(d, fmt_list(f, n, TK.LBRACK, TK.RBRACK, false, fmt_targ));
                if wrap { doc_add_lit(d, ")"); }
                return d;
            }
            doc_add(d, fmt_tok(f, TK.LBRACK));
            if n.b != null { doc_add(d, fmt_targ(f, n.b)); }
            if n.flags & AF_RANGE != 0 {
                doc_add(d, fmt_tok(f, f.toks[n.name].kind));
                if n.c != null { doc_add(d, fmt_expr(f, n.c)); }
            }
            doc_add(d, fmt_tok(f, TK.RBRACK));
        }
        AK.Field => {
            doc_add(d, fmt_expr(f, n.a));
            doc_add(d, fmt_tok(f, TK.DOT));
            doc_add(d, fmt_tok(f, f.toks[n.name].kind)); // a name, or the number of a tuple element
        }
        AK.Unary => {
            let op = f.toks[n.name].kind;
            doc_add(d, fmt_tok(f, op));
            // `& &x` must not turn into the single token `&&`, and `- -x` should not look like `--x`
            let k = f.peek_kind();
            if (op == TK.AMP && (k == TK.AMP || k == TK.ANDAND)) || (op == TK.MINUS && k == TK.MINUS) {
                doc_add_lit(d, " ");
            }
            doc_add(d, fmt_expr(f, n.a));
        }
        AK.Try => {
            doc_add(d, fmt_tok(f, TK.TRY));
            doc_add_lit(d, " ");
            doc_add(d, fmt_expr(f, n.a));
            if n.b != null {
                doc_add_lit(d, " ");
                doc_add(d, fmt_tok(f, TK.ELSE));
                doc_add_lit(d, " ");
                doc_add(d, fmt_expr(f, n.b));
            }
        }
        AK.Is => {
            doc_add(d, fmt_expr(f, n.a));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_expr(f, n.b));
        }
        AK.FieldPat => {
            doc_add(d, fmt_expr(f, n.a));
            doc_add_lit(d, " ");
            doc_add(d, fmt_list(f, n, TK.LBRACE, TK.RBRACE, true, fmt_pat_field));
        }
        AK.Cast => {
            doc_add(d, fmt_expr(f, n.a));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.AS));
            doc_add_lit(d, " ");
            doc_add(d, fmt_type(f, n.b));
        }
        AK.Binary => {
            let nested = f.in_chain;
            f.in_chain = true;
            let chain = doc_fill();
            doc_add(chain, fmt_binary_chain(f, n, ast_binary_prec(f.toks[n.name].kind), chain));
            f.in_chain = nested;
            if nested { doc_add(d, chain); } else { doc_add(d, doc_align(chain)); }
        }
        AK.Tuple => { doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_expr)); }
        AK.Closure => {
            doc_add(d, fmt_pipes(f, n, fmt_closure_param));
            let body = n.a;
            if body.kind == AK.Block {
                doc_add_lit(d, " ");
                doc_add(d, doc_base(fmt_block(f, body, FMT_BLOCK_AUTO))); // its lines start where the statement's do
            } else {
                // an expression body stays on the line of the `|...|` unless the author started it on the next
                let e = doc_list();
                if f.toks[f.peek()].line > f.toks[f.last].line && !f.trail {
                    doc_add(e, doc_hard(false));
                } else if f.trail {
                    doc_add(e, doc_hard(false));
                } else {
                    doc_add_lit(e, " ");
                }
                if body.kind == AK.Assign { // |x| total += x
                    doc_add(e, fmt_expr(f, body.a));
                    doc_add_lit(e, " ");
                    doc_add(e, fmt_tok(f, f.toks[body.name].kind));
                    doc_add_lit(e, " ");
                    doc_add(e, fmt_expr(f, body.b));
                } else {
                    doc_add(e, fmt_expr(f, body));
                }
                doc_add(d, doc_indent(e));
            }
        }
        AK.FnLit => {
            doc_add(d, fmt_tok(f, TK.FN));
            doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_param));
            if n.a != null {
                doc_add_lit(d, " ");
                doc_add(d, fmt_type(f, n.a));
            }
            doc_add_lit(d, " ");
            doc_add(d, doc_base(fmt_block(f, n.b, FMT_BLOCK_AUTO)));
        }
        else => { f.failed = true; }
    }
    if wrap { doc_add_lit(d, ")"); }
    return d;
}

// ---------------------------------------------------------------- statements

// `{ ... }`. A block keeps the shape it was written in: on one line if its
// braces were on one line, otherwise a statement per line. A one-line block
// only stays so if it fits, together with the header (`fn ...`, `while ...`,
// `pattern =>`) that it belongs to: with FMT_BLOCK_JOINED the caller wraps
// header and block in one group.
fn fmt_block(f: *Fmt, n: *Ast, mode: i64) *Doc {
    let lead = fmt_lead(f, false);
    let body = fmt_block_body(f, n, mode);
    if lead == null { return body; }
    doc_add(lead, body);
    return lead;
}

fn fmt_block_body(f: *Fmt, n: *Ast, mode: i64) *Doc {
    let d = doc_list();
    let one_line = mode != FMT_BLOCK_OPEN && fmt_on_one_line(f, n);
    doc_add(d, fmt_tok(f, TK.LBRACE));
    if n.nkids == 0 && !f.trail && f.toks[f.pos].kind == TK.RBRACE {
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.RBRACE));
        return d;
    }
    let inner = doc_list();
    f.depth += 1;
    if one_line {
        for k in 0..n.nkids {
            doc_add(inner, doc_line());
            doc_add(inner, fmt_stmt(f, n.kids[k]));
        }
        // comments before the `}` count as one more thing in the block
        while lex_is_comment(f.toks[f.pos].kind) {
            doc_add(inner, doc_line());
            doc_add(inner, f.comment(f.pos));
            f.pos += 1;
        }
        f.depth -= 1;
        doc_add(d, doc_indent(inner));
        doc_add(d, doc_line());
        doc_add(d, fmt_tok(f, TK.RBRACE));
        if mode == FMT_BLOCK_AUTO { return doc_group(d); }
        return d;
    }
    doc_add(d, fmt_rest_of_line(f));
    f.no_blank = f.pos;
    for k in 0..n.nkids {
        fmt_break(f, inner, k > 0);
        doc_add(inner, fmt_stmt(f, n.kids[k]));
    }
    doc_add(inner, fmt_rest_of_line(f));
    doc_add(inner, fmt_lead(f, true));
    f.depth -= 1;
    let close = fmt_tok_bare(f, TK.RBRACE, null);
    let trailing = fmt_trailing(f);
    if n.nkids > 0 && fmt_on_one_line(f, n) {
        // `{ stmt; } // why` written on one line and opened up here: the
        // comment stays with the statement
        doc_add(inner, trailing);
        doc_add(d, doc_indent(inner));
        doc_add(d, doc_hard_closing());
        doc_add(d, close);
        return d;
    }
    doc_add(d, doc_indent(inner));
    doc_add(d, doc_hard_closing());
    doc_add(d, close);
    doc_add(d, trailing);
    return d;
}

// `align(N) ` in front of a declaration, if it has one (`attr`: the AlignAttr in its `c`).
fn fmt_align_attr(f: *Fmt, d: *Doc, attr: *Ast) {
    if attr == null { return; }
    doc_add(d, fmt_tok(f, TK.IDENT));
    doc_add(d, fmt_tok(f, TK.LPAREN));
    doc_add(d, fmt_expr(f, attr.a));
    doc_add(d, fmt_tok(f, TK.RPAREN));
    doc_add_lit(d, " ");
}

fn fmt_asm_operand(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    if n.name >= 0 {
        doc_add(d, fmt_tok(f, TK.IDENT));
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.ASSIGN));
        doc_add_lit(d, " ");
    }
    if n.flags & AF_ASM_DIR != 0 {
        doc_add(d, fmt_tok(f, f.toks[f.peek()].kind)); // `in` (a keyword), `out`, `inout`
        doc_add(d, fmt_tok(f, TK.LPAREN));
        doc_add(d, fmt_tok(f, TK.IDENT));
        doc_add(d, fmt_tok(f, TK.RPAREN));
        doc_add_lit(d, " ");
        doc_add(d, fmt_expr(f, n.a));
    } else if n.flags & AF_ASM_CONST != 0 {
        doc_add(d, fmt_tok(f, TK.CONST));
        doc_add_lit(d, " ");
        doc_add(d, fmt_expr(f, n.a));
    } else if n.flags & AF_ASM_CLOBBER != 0 {
        doc_add(d, fmt_tok(f, TK.IDENT));
        doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_expr));
    } else {
        doc_add(d, fmt_tok(f, TK.IDENT)); // nomem
    }
    return d;
}

// The text of an asm block: `{ "rdtsc" }` on one line if it was written so and fits, else one
// string per line.
fn fmt_asm_text(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    let one_line = fmt_on_one_line(f, n);
    doc_add(d, fmt_tok(f, TK.LBRACE));
    if n.nkids == 0 && !f.trail && f.toks[f.pos].kind == TK.RBRACE {
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.RBRACE));
        return d;
    }
    let inner = doc_list();
    f.depth += 1;
    if one_line {
        for k in 0..n.nkids {
            doc_add(inner, doc_line());
            doc_add(inner, fmt_tok(f, TK.STR));
        }
        while lex_is_comment(f.toks[f.pos].kind) {
            doc_add(inner, doc_line());
            doc_add(inner, f.comment(f.pos));
            f.pos += 1;
        }
        f.depth -= 1;
        doc_add(d, doc_indent(inner));
        doc_add(d, doc_line());
        doc_add(d, fmt_tok(f, TK.RBRACE));
        return doc_group(d);
    }
    doc_add(d, fmt_rest_of_line(f));
    f.no_blank = f.pos;
    for k in 0..n.nkids {
        fmt_break(f, inner, k > 0);
        doc_add(inner, fmt_tok(f, TK.STR));
    }
    doc_add(inner, fmt_rest_of_line(f));
    doc_add(inner, fmt_lead(f, true));
    f.depth -= 1;
    doc_add(d, doc_indent(inner));
    doc_add(d, doc_hard_closing());
    doc_add(d, fmt_tok(f, TK.RBRACE));
    return d;
}

// `let`, `var` and `const`, in a function or at top level.
fn fmt_binding(f: *Fmt, n: *Ast, keyword: i32) *Doc {
    let d = doc_list();
    fmt_align_attr(f, d, n.c);
    doc_add(d, fmt_tok(f, keyword));
    doc_add_lit(d, " ");
    doc_add(d, fmt_tok(f, TK.IDENT));
    if n.a != null {
        doc_add(d, fmt_tok(f, TK.COLON));
        doc_add_lit(d, " ");
        doc_add(d, fmt_type(f, n.a));
    }
    if n.b != null {
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.ASSIGN));
        doc_add_lit(d, " ");
        doc_add(d, fmt_expr(f, n.b));
    }
    doc_add(d, fmt_tok(f, TK.SEMI));
    return d;
}

// Build an if/else chain. With FMT_BLOCK_OPEN it is one piece: `} else {`.
// With FMT_BLOCK_JOINED every arm (`if c { }`, `else if c { }`, `else { }`)
// is a group of its own and the arms are separated by `sep_hard` line breaks
// or by soft ones; `fits` is cleared if an arm is too long for one line.
fn fmt_if_build(f: *Fmt, n: *Ast, mode: i64, sep_hard: bool, fits: *bool) *Doc {
    let d = doc_list();
    var arm = doc_list();
    var cur = n;
    loop {
        doc_add(arm, fmt_tok(f, TK.IF));
        doc_add_lit(arm, " ");
        if cur.a.kind == AK.TypeCond { doc_add(arm, fmt_type_cond(f, cur.a)); } else { doc_add(arm, fmt_expr(f, cur.a)); }
        doc_add_lit(arm, " ");
        doc_add(arm, fmt_block(f, cur.b, mode));
        if cur.c == null { break; }
        if mode == FMT_BLOCK_OPEN {
            doc_add_lit(arm, " ");
        } else {
            let w = doc_flat_width(arm);
            if w < 0 || f.depth * DOC_INDENT + w > FMT_WIDTH { *fits = false; }
            doc_add(d, doc_group(arm));
            if sep_hard { doc_add(d, doc_hard(false)); } else { doc_add(d, doc_line()); }
            doc_add(d, fmt_lead(f, false));
            arm = doc_list();
        }
        doc_add(arm, fmt_tok(f, TK.ELSE));
        doc_add_lit(arm, " ");
        if cur.c.kind == AK.If {
            cur = cur.c;
            continue;
        }
        doc_add(arm, fmt_block(f, cur.c, mode));
        break;
    }
    if mode == FMT_BLOCK_OPEN { return arm; }
    let w = doc_flat_width(arm);
    if w < 0 || f.depth * DOC_INDENT + w > FMT_WIDTH { *fits = false; }
    doc_add(d, doc_group(arm));
    return d;
}

// Can the arm that starts at token `first` and ends with `block` go on one
// line? Not if the block was written over several lines, and not if its code
// alone, without a single blank, is wider than a line. (This rules out the
// outer levels of deeply nested code without building anything.)
fn fmt_arm_may_fit(f: *Fmt, first: i64, block: *Ast) bool {
    if !fmt_on_one_line(f, block) { return false; }
    let code = f.width_before[block.end] + f.toks[block.end].len - f.width_before[first];
    return f.depth * DOC_INDENT + code <= FMT_WIDTH;
}

// An if/else chain has three shapes:
//
//     if a { x; } else { y; }        all on one line, if it was written so and fits
//
//     if a { x; }                    one line per arm, if every block was written
//     else if b { y; }               on one line and every arm fits
//     else { z; }
//
//     if a {                         otherwise
//         x;
//     } else {
//         y;
//     }
//
// Finding out that the blocks must be opened costs a second build of the
// chain. The finding is noted on the node, so that a chain nested in another
// chain is not built twice each time the outer one is.
fn fmt_if(f: *Fmt, n: *Ast) *Doc {
    var cur = n;
    while n.flags & AF_OPENED == 0 {
        if !fmt_arm_may_fit(f, cur.tok, cur.b) { n.flags |= AF_OPENED; }
        if cur.c == null { break; }
        if cur.c.kind == AK.If {
            cur = cur.c;
            continue;
        }
        if !fmt_arm_may_fit(f, cur.c.tok, cur.c) { n.flags |= AF_OPENED; }
        break;
    }
    var fits = true;
    if n.flags & AF_OPENED == 0 {
        let saved = *f;
        let d = fmt_if_build(f, n, FMT_BLOCK_JOINED, !fmt_on_one_line(f, n), &fits);
        if fits { return doc_group(d); }
        *f = saved; // an arm is too long: start over and open the blocks
        n.flags |= AF_OPENED;
    }
    return fmt_if_build(f, n, FMT_BLOCK_OPEN, false, &fits);
}

fn fmt_arm(f: *Fmt, n: *Ast) *Doc {
    let lead = fmt_lead(f, false);
    let d = doc_list();
    if n.nkids == 0 {
        doc_add(d, fmt_tok(f, TK.ELSE));
    } else {
        let pats = doc_fill();
        var sep_comment = false;
        var sep_line = 0;
        for k in 0..n.nkids {
            if k > 0 {
                if sep_comment {
                    doc_add(pats, doc_hard(false));
                } else if f.toks[f.peek()].line > sep_line {
                    doc_add(pats, doc_row());
                } else {
                    doc_add(pats, doc_line());
                }
            }
            let it = doc_list();
            doc_add(it, fmt_expr(f, n.kids[k]));
            if k < n.nkids - 1 {
                sep_line = f.toks[f.peek()].line;
                doc_add(it, fmt_tok(f, TK.COMMA));
                sep_comment = f.trail;
            }
            doc_add(pats, it);
        }
        doc_add(d, doc_align(pats));
    }
    if n.b != null { // a guard
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.IF));
        doc_add_lit(d, " ");
        doc_add(d, fmt_expr(f, n.b));
    }
    doc_add_lit(d, " ");
    doc_add(d, fmt_tok(f, TK.ARROW));
    doc_add_lit(d, " ");
    doc_add(d, fmt_block(f, n.a, FMT_BLOCK_JOINED));
    let arm = doc_list();
    doc_add(arm, lead);
    doc_add(arm, doc_group(d));
    if f.peek_kind() == TK.COMMA { doc_add(arm, fmt_tok_as(f, TK.COMMA, "")); } // not needed after a block
    return arm;
}

fn fmt_match(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.MATCH));
    doc_add_lit(d, " ");
    doc_add(d, fmt_expr(f, n.a));
    doc_add_lit(d, " ");
    doc_add(d, fmt_tok(f, TK.LBRACE));
    if n.nkids == 0 && !f.trail && f.toks[f.pos].kind == TK.RBRACE {
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.RBRACE));
        return d;
    }
    doc_add(d, fmt_rest_of_line(f));
    f.no_blank = f.pos;
    let inner = doc_list();
    f.depth += 1;
    for k in 0..n.nkids {
        fmt_break(f, inner, k > 0);
        doc_add(inner, fmt_arm(f, n.kids[k]));
    }
    f.depth -= 1;
    doc_add(inner, fmt_rest_of_line(f));
    doc_add(inner, fmt_lead(f, true));
    doc_add(d, doc_indent(inner));
    doc_add(d, doc_hard_closing());
    doc_add(d, fmt_tok(f, TK.RBRACE));
    return d;
}

// A statement, with the comments above it.
fn fmt_stmt(f: *Fmt, n: *Ast) *Doc {
    let lead = fmt_lead(f, false);
    let body = fmt_stmt_body(f, n);
    if lead == null { return body; }
    doc_add(lead, body);
    return lead;
}

fn fmt_stmt_body(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    match n.kind {
        AK.Block => { return fmt_block(f, n, FMT_BLOCK_AUTO); }
        AK.Let => {
            if n.flags & AF_MUT != 0 { return fmt_binding(f, n, TK.VAR); }
            return fmt_binding(f, n, TK.LET);
        }
        AK.LetTuple => { // let (a, b) = t;
            fmt_align_attr(f, d, n.c);
            if n.flags & AF_MUT != 0 { doc_add(d, fmt_tok(f, TK.VAR)); } else { doc_add(d, fmt_tok(f, TK.LET)); }
            doc_add_lit(d, " ");
            doc_add(d, fmt_expr(f, n.kids[0]));
            if n.a != null {
                doc_add(d, fmt_tok(f, TK.COLON));
                doc_add_lit(d, " ");
                doc_add(d, fmt_type(f, n.a));
            }
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.ASSIGN));
            doc_add_lit(d, " ");
            doc_add(d, fmt_expr(f, n.b));
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        AK.LocalFn => { // fn name(...) R { ... }
            doc_add(d, fmt_tok(f, TK.FN));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_param));
            if n.a != null {
                doc_add_lit(d, " ");
                doc_add(d, fmt_type(f, n.a));
            }
            doc_add_lit(d, " ");
            doc_add(d, fmt_block(f, n.b, FMT_BLOCK_JOINED));
            return doc_group(d);
        }
        AK.Asm => {
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            if n.flags & AF_ASM_ARGS != 0 {
                doc_add_lit(d, " ");
                doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_asm_operand));
            }
            doc_add_lit(d, " ");
            doc_add(d, fmt_asm_text(f, n.a));
        }
        AK.Assign => {
            doc_add(d, fmt_expr(f, n.a));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, f.toks[n.name].kind));
            doc_add_lit(d, " ");
            doc_add(d, fmt_expr(f, n.b));
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        AK.ExprStmt => {
            doc_add(d, fmt_expr(f, n.a));
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        AK.If => { return fmt_if(f, n); }
        AK.While => {
            doc_add(d, fmt_tok(f, TK.WHILE));
            doc_add_lit(d, " ");
            doc_add(d, fmt_expr(f, n.a));
            doc_add_lit(d, " ");
            doc_add(d, fmt_block(f, n.b, FMT_BLOCK_JOINED));
            return doc_group(d);
        }
        AK.For => {
            doc_add(d, fmt_tok(f, TK.FOR));
            doc_add_lit(d, " ");
            if n.name < 0 { doc_add(d, fmt_expr(f, n.kids[0])); } else { doc_add(d, fmt_tok(f, TK.IDENT)); } // for (a, b) in
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IN));
            doc_add_lit(d, " ");
            doc_add(d, fmt_expr(f, n.a));
            if n.b != null {
                if n.flags & AF_INCLUSIVE != 0 { doc_add(d, fmt_tok(f, TK.DOTDOTEQ)); }
                else { doc_add(d, fmt_tok(f, TK.DOTDOT)); }
                doc_add(d, fmt_expr(f, n.b));
            }
            doc_add_lit(d, " ");
            doc_add(d, fmt_block(f, n.c, FMT_BLOCK_JOINED));
            return doc_group(d);
        }
        AK.Loop => {
            doc_add(d, fmt_tok(f, TK.LOOP));
            doc_add_lit(d, " ");
            doc_add(d, fmt_block(f, n.a, FMT_BLOCK_AUTO));
        }
        AK.Break => {
            doc_add(d, fmt_tok(f, TK.BREAK));
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        AK.Continue => {
            doc_add(d, fmt_tok(f, TK.CONTINUE));
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        AK.Return => {
            doc_add(d, fmt_tok(f, TK.RETURN));
            if n.a != null {
                doc_add_lit(d, " ");
                doc_add(d, fmt_expr(f, n.a));
            }
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        AK.Defer => {
            doc_add(d, fmt_tok(f, f.toks[n.name].kind));
            doc_add_lit(d, " ");
            doc_add(d, fmt_stmt(f, n.a));
        }
        AK.Match => { return fmt_match(f, n); }
        else => { f.failed = true; }
    }
    return d;
}

// ---------------------------------------------------------------- declarations

fn fmt_param(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    if n.kind == AK.StructField { fmt_align_attr(f, d, n.c); }
    doc_add(d, fmt_tok(f, TK.IDENT));
    doc_add(d, fmt_tok(f, TK.COLON));
    doc_add_lit(d, " ");
    doc_add(d, fmt_type(f, n.a));
    return d;
}

fn fmt_enum_member(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    doc_add(d, fmt_tok(f, TK.IDENT));
    if n.flags & AF_TUPLE != 0 { doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_type)); }
    if n.flags & AF_FIELDS != 0 {
        doc_add_lit(d, " ");
        doc_add(d, fmt_list(f, n, TK.LBRACE, TK.RBRACE, true, fmt_param));
    }
    if n.a != null {
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.ASSIGN));
        doc_add_lit(d, " ");
        doc_add(d, fmt_expr(f, n.a));
    }
    return d;
}

// `[T, U: Ord]` of a generic declaration, if it has one.
fn fmt_tparams(f: *Fmt, d: *Doc, tp: *Ast) {
    if tp != null { doc_add(d, fmt_list(f, tp, TK.LBRACK, TK.RBRACK, false, fmt_tparam)); }
}

// The `{ fn ...; fn ... { ... } }` of a trait or an impl: one function per line, or all on one
// line if the declaration was written so and fits (as a block of statements).
fn fmt_items(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    let one_line = fmt_on_one_line(f, n);
    doc_add(d, fmt_tok(f, TK.LBRACE));
    if n.nkids == 0 && !f.trail && f.toks[f.pos].kind == TK.RBRACE {
        doc_add_lit(d, " ");
        doc_add(d, fmt_tok(f, TK.RBRACE));
        return d;
    }
    let inner = doc_list();
    f.depth += 1;
    if one_line {
        for k in 0..n.nkids {
            doc_add(inner, doc_line());
            doc_add(inner, fmt_decl(f, n.kids[k]));
        }
        while lex_is_comment(f.toks[f.pos].kind) {
            doc_add(inner, doc_line());
            doc_add(inner, f.comment(f.pos));
            f.pos += 1;
        }
        f.depth -= 1;
        doc_add(d, doc_indent(inner));
        doc_add(d, doc_line());
        doc_add(d, fmt_tok(f, TK.RBRACE));
        return d;
    }
    doc_add(d, fmt_rest_of_line(f));
    f.no_blank = f.pos;
    for k in 0..n.nkids {
        fmt_break(f, inner, k > 0);
        doc_add(inner, fmt_lead(f, false));
        doc_add(inner, fmt_decl(f, n.kids[k]));
    }
    doc_add(inner, fmt_rest_of_line(f));
    doc_add(inner, fmt_lead(f, true));
    f.depth -= 1;
    doc_add(d, doc_indent(inner));
    doc_add(d, doc_hard_closing());
    doc_add(d, fmt_tok(f, TK.RBRACE));
    return d;
}

fn fmt_decl(f: *Fmt, n: *Ast) *Doc {
    if n.flags & AF_PRIV != 0 {
        let pd = doc_list();
        doc_add(pd, fmt_tok(f, TK.IDENT));
        doc_add_lit(pd, " ");
        doc_add(pd, fmt_decl_inner(f, n));
        return pd;
    }
    return fmt_decl_inner(f, n);
}

fn fmt_decl_inner(f: *Fmt, n: *Ast) *Doc {
    let d = doc_list();
    match n.kind {
        AK.Import => {
            doc_add(d, fmt_tok(f, TK.IMPORT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.STR));
            if n.flags & AF_ALIAS != 0 {
                doc_add_lit(d, " ");
                doc_add(d, fmt_tok(f, TK.AS));
                doc_add_lit(d, " ");
                doc_add(d, fmt_tok(f, TK.IDENT));
            }
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        AK.Fn => {
            doc_add(d, fmt_tok(f, TK.FN));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            fmt_tparams(f, d, n.tp);
            if n.flags & AF_METHOD != 0 {
                doc_add(d, fmt_tok(f, TK.DOT));
                doc_add(d, fmt_tok(f, TK.IDENT));
                fmt_tparams(f, d, n.tp2);
            }
            doc_add(d, fmt_list(f, n, TK.LPAREN, TK.RPAREN, false, fmt_param));
            if n.a != null {
                doc_add_lit(d, " ");
                doc_add(d, fmt_type(f, n.a));
            }
            if n.b == null { // a required function of a trait
                doc_add(d, fmt_tok(f, TK.SEMI));
                return doc_group(d);
            }
            doc_add_lit(d, " ");
            doc_add(d, fmt_block(f, n.b, FMT_BLOCK_JOINED));
            return doc_group(d);
        }
        AK.Trait => {
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_items(f, n));
            return doc_group(d);
        }
        AK.Impl => {
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_type(f, n.b));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.FOR));
            doc_add_lit(d, " ");
            doc_add(d, fmt_type(f, n.a));
            fmt_tparams(f, d, n.tp);
            doc_add_lit(d, " ");
            doc_add(d, fmt_items(f, n));
            return doc_group(d);
        }
        AK.Struct => {
            fmt_align_attr(f, d, n.c);
            if n.flags & AF_PACKED != 0 {
                doc_add(d, fmt_tok(f, TK.IDENT));
                doc_add_lit(d, " ");
            }
            if n.flags & AF_UNION != 0 { doc_add(d, fmt_tok(f, TK.IDENT)); } else { doc_add(d, fmt_tok(f, TK.STRUCT)); }
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            fmt_tparams(f, d, n.tp);
            doc_add_lit(d, " ");
            doc_add(d, fmt_list(f, n, TK.LBRACE, TK.RBRACE, true, fmt_param));
        }
        AK.Enum => {
            doc_add(d, fmt_tok(f, TK.ENUM));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            fmt_tparams(f, d, n.tp);
            doc_add_lit(d, " ");
            doc_add(d, fmt_list(f, n, TK.LBRACE, TK.RBRACE, true, fmt_enum_member));
        }
        AK.Const => { return fmt_binding(f, n, TK.CONST); }
        AK.GlobalVar => { return fmt_binding(f, n, TK.VAR); }
        AK.TypeAlias => {
            doc_add(d, fmt_tok(f, TK.IDENT));
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.IDENT));
            fmt_tparams(f, d, n.tp);
            doc_add_lit(d, " ");
            doc_add(d, fmt_tok(f, TK.ASSIGN));
            doc_add_lit(d, " ");
            doc_add(d, fmt_type(f, n.a));
            doc_add(d, fmt_tok(f, TK.SEMI));
        }
        else => { f.failed = true; }
    }
    return d;
}

// Top level: empty lines between declarations are the author's, one at most.
fn fmt_file(f: *Fmt, file: *Ast) *Doc {
    let d = doc_list();
    for k in 0..file.nkids {
        if k > 0 { fmt_break(f, d, true); }
        doc_add(d, fmt_lead(f, false));
        doc_add(d, fmt_decl(f, file.kids[k]));
    }
    doc_add(d, fmt_rest_of_line(f));
    doc_add(d, fmt_lead(f, true));
    if f.toks[f.pos].kind != TK.EOF && !f.failed {
        f.failed = true;
        f.bad_tok = f.pos;
    }
    return d;
}

// Format the file `ast` (parsed from `lx`) into `pr.out`. With `parens`, every
// unary, binary and cast expression is wrapped in parentheses, which shows how
// the parser grouped the operators. Returns false on an internal error; the
// output must then not be used.
fn fmt_format(lx: *Lexer, ast: *Ast, pr: *DocPrinter, parens: bool) bool {
    let f: *Fmt = arena_alloc(sizeof(Fmt));
    f.toks = lx.toks;
    f.src = lx.src;
    f.no_blank = -1;
    f.width_before = arena_alloc(lx.ntoks * sizeof(i64));
    var code = 0;
    for i in 0..lx.ntoks {
        f.width_before[i] = code;
        if !lex_is_comment(lx.toks[i].kind) { code += lx.toks[i].len; }
    }
    f.parens = parens;
    let root = fmt_file(f, ast);
    if f.failed {
        let t = &lx.toks[f.bad_tok];
        diag_error_at(lx.file, lx.src, t.line, t.col,
                      "internal error in mgfmt: the syntax tree does not match the tokens here");
        return false;
    }
    pr.print(root, FMT_WIDTH);
    return true;
}

// ---------------------------------------------------------------- self-check

fn fmt_hash(p: *u8, len: i64) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..len {
        h = (h ^ p[i] as u64) * 0x100000001b3;
    }
    return h;
}

// Index of the first token at or after `i` that carries meaning: not a
// comment, not an optional comma.
fn fmt_next_real(lx: *Lexer, start: i64) i64 {
    var i = start;
    while lex_is_comment(lx.toks[i].kind) || lx.toks[i].flags & TF_OPTIONAL != 0 { i += 1; }
    return i;
}

// Do two token streams (both parsed, so that optional commas are marked) spell
// the same program with the same comments? This is what formatting must
// preserve; mgfmt checks it before it lets any output out.
fn fmt_same_program(a: *Lexer, b: *Lexer) bool {
    var i = fmt_next_real(a, 0);
    var j = fmt_next_real(b, 0);
    loop {
        let x = &a.toks[i];
        let y = &b.toks[j];
        var xk = x.kind;
        var yk = y.kind;
        if x.flags & TF_FIELD_SEP != 0 { xk = TK.COMMA; }
        if y.flags & TF_FIELD_SEP != 0 { yk = TK.COMMA; }
        if xk != yk { return false; }
        if xk == TK.EOF { break; }
        if xk != TK.COMMA && (x.len != y.len || !mem_eq(a.src + x.start, b.src + y.start, x.len)) { return false; }
        i = fmt_next_real(a, i + 1);
        j = fmt_next_real(b, j + 1);
    }
    // the comments, as a multiset
    var count = 0;
    var sum: u64 = 0;
    for k in 0..a.ntoks {
        if lex_is_comment(a.toks[k].kind) {
            count += 1;
            sum += fmt_hash(a.src + a.toks[k].start, a.toks[k].len);
        }
    }
    for k in 0..b.ntoks {
        if lex_is_comment(b.toks[k].kind) {
            count -= 1;
            sum -= fmt_hash(b.src + b.toks[k].start, b.toks[k].len);
        }
    }
    return count == 0 && sum == 0;
}
