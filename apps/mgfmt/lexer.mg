// mgfmt/lexer - a Magnesium lexer written in Magnesium.
//
// It accepts exactly what the compiler's lexer (src/lex.c) accepts and reports
// the same errors, but it throws nothing away: comments come out as tokens of
// their own, and every token records how many line breaks precede it, so a
// tool can rebuild the layout of the source.
//
// Names: TK (token kinds), TF_* (token flags), Token, Lexer, lex_*.
import "support";

enum TK {
    EOF,
    IDENT,
    INT,
    FLOAT,
    STR,
    CHAR,
    // keywords
    FN,
    LET,
    VAR,
    CONST,
    STRUCT,
    ENUM,
    IF,
    ELSE,
    WHILE,
    FOR,
    IN,
    LOOP,
    BREAK,
    CONTINUE,
    RETURN,
    DEFER,
    AS,
    SIZEOF,
    TRUE,
    FALSE,
    NULL,
    UNDEFINED,
    IMPORT,
    MATCH,
    TRY,
    ERRDEFER,
    // punctuation
    LPAREN,
    RPAREN,
    LBRACE,
    RBRACE,
    LBRACK,
    RBRACK,
    COMMA,
    SEMI,
    COLON,
    DOT,
    DOTDOT,
    DOTDOTEQ,
    ARROW,
    // binary and unary operators
    PLUS,
    MINUS,
    STAR,
    SLASH,
    PERCENT,
    AMP,
    PIPE,
    CARET,
    SHL,
    SHR,
    TILDE,
    BANG,
    EQ,
    NE,
    LT,
    LE,
    GT,
    GE,
    ANDAND,
    OROR,
    // assignment operators; PLUSEQ..SHREQ are in the same order as PLUS..SHR
    ASSIGN,
    PLUSEQ,
    MINUSEQ,
    STAREQ,
    SLASHEQ,
    PERCENTEQ,
    AMPEQ,
    PIPEEQ,
    CARETEQ,
    SHLEQ,
    SHREQ,
    // comments: never seen by the parser
    LINE_COMMENT,
    BLOCK_COMMENT,
}

// Token flags, set by the parser.
const TF_OPTIONAL = 1; // a comma the grammar lets you leave out: a trailing one, or one after a match arm
const TF_FIELD_SEP = 2; // a `;` that separates struct fields, which means the same as `,`

struct Token {
    kind: i32,
    flags: i32,
    start: i64, // byte offset of the first character in the source
    len: i64, // length in bytes; a line comment excludes trailing blanks
    line: i64, // 1-based
    col: i64, // 1-based, in bytes
    nl_before: i64, // line breaks between the previous token or comment and this one
    ival: u64, // value of an INT or CHAR token
}

struct Lexer {
    file: *u8,
    src: *u8, // NUL-terminated
    toks: *Token, // ends with one EOF token
    ntoks: i64,
    cap: i64,
    failed: bool, // an error was reported; `toks` is incomplete
    msg: ByteBuf,
}

const LEX_NKW = 26;

var lex_kw_names: [LEX_NKW]*u8 = [
    "fn", "let", "var", "const", "struct", "enum", "if", "else", "while", "for", "in", "loop",
    "break", "continue", "return", "defer", "as", "sizeof", "true", "false", "null", "undefined",
    "import", "match", "try", "errdefer",
];

var lex_kw_kinds: [LEX_NKW]i32 = [
    TK.FN, TK.LET, TK.VAR, TK.CONST, TK.STRUCT, TK.ENUM, TK.IF, TK.ELSE, TK.WHILE, TK.FOR, TK.IN,
    TK.LOOP, TK.BREAK, TK.CONTINUE, TK.RETURN, TK.DEFER, TK.AS, TK.SIZEOF, TK.TRUE, TK.FALSE,
    TK.NULL, TK.UNDEFINED, TK.IMPORT, TK.MATCH, TK.TRY, TK.ERRDEFER,
];

fn lex_is_digit(c: u8) bool { return c >= '0' && c <= '9'; }

fn lex_is_alpha(c: u8) bool { return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '_'; }

fn lex_is_alnum(c: u8) bool { return lex_is_alpha(c) || lex_is_digit(c); }

fn lex_hexval(c: u8) i64 {
    if c >= '0' && c <= '9' { return (c - '0') as i64; }
    if c >= 'a' && c <= 'f' { return (c - 'a') as i64 + 10; }
    if c >= 'A' && c <= 'F' { return (c - 'A') as i64 + 10; }
    return -1;
}

fn lex_is_comment(kind: i32) bool { return kind == TK.LINE_COMMENT || kind == TK.BLOCK_COMMENT; }

// The keyword spelled by the `len` bytes at `s`, or TK.IDENT.
fn lex_keyword(s: *u8, len: i64) i32 {
    for i in 0..LEX_NKW {
        let k = lex_kw_names[i];
        if strlen(k) == len && mem_eq(k, s, len) { return lex_kw_kinds[i]; }
    }
    return TK.IDENT;
}

// The punctuation token that starts at `s`, longest match first; its length goes
// to `len`. Returns -1 if `s` does not start with one.
fn lex_punct(s: *u8, len: *i64) i32 {
    let c = s[0];
    let d = s[1];
    var e: u8 = 0;
    if d != 0 { e = s[2]; }
    *len = 3;
    if c == '<' && d == '<' && e == '=' { return TK.SHLEQ; }
    if c == '>' && d == '>' && e == '=' { return TK.SHREQ; }
    if c == '.' && d == '.' && e == '=' { return TK.DOTDOTEQ; }
    *len = 2;
    if d == '=' {
        match c {
            '=' => { return TK.EQ; }
            '!' => { return TK.NE; }
            '<' => { return TK.LE; }
            '>' => { return TK.GE; }
            '+' => { return TK.PLUSEQ; }
            '-' => { return TK.MINUSEQ; }
            '*' => { return TK.STAREQ; }
            '/' => { return TK.SLASHEQ; }
            '%' => { return TK.PERCENTEQ; }
            '&' => { return TK.AMPEQ; }
            '|' => { return TK.PIPEEQ; }
            '^' => { return TK.CARETEQ; }
        }
    }
    if c == '.' && d == '.' { return TK.DOTDOT; }
    if c == '=' && d == '>' { return TK.ARROW; }
    if c == '&' && d == '&' { return TK.ANDAND; }
    if c == '|' && d == '|' { return TK.OROR; }
    if c == '<' && d == '<' { return TK.SHL; }
    if c == '>' && d == '>' { return TK.SHR; }
    *len = 1;
    match c {
        '(' => { return TK.LPAREN; }
        ')' => { return TK.RPAREN; }
        '{' => { return TK.LBRACE; }
        '}' => { return TK.RBRACE; }
        '[' => { return TK.LBRACK; }
        ']' => { return TK.RBRACK; }
        ',' => { return TK.COMMA; }
        ';' => { return TK.SEMI; }
        ':' => { return TK.COLON; }
        '.' => { return TK.DOT; }
        '+' => { return TK.PLUS; }
        '-' => { return TK.MINUS; }
        '*' => { return TK.STAR; }
        '/' => { return TK.SLASH; }
        '%' => { return TK.PERCENT; }
        '&' => { return TK.AMP; }
        '|' => { return TK.PIPE; }
        '^' => { return TK.CARET; }
        '~' => { return TK.TILDE; }
        '!' => { return TK.BANG; }
        '<' => { return TK.LT; }
        '>' => { return TK.GT; }
        '=' => { return TK.ASSIGN; }
    }
    return -1;
}

fn Lexer.push(self: *Lexer, kind: i32, start: i64, len: i64, line: i64, col: i64, nl: i64) *Token {
    if self.ntoks == self.cap {
        var cap = self.cap * 2;
        if cap == 0 { cap = 512; }
        let grown: *Token = arena_alloc(cap * sizeof(Token));
        if self.ntoks > 0 { mem_copy(grown as *u8, self.toks as *u8, self.ntoks * sizeof(Token)); }
        self.toks = grown;
        self.cap = cap;
    }
    let t = &self.toks[self.ntoks];
    self.ntoks += 1;
    t.kind = kind;
    t.flags = 0;
    t.start = start;
    t.len = len;
    t.line = line;
    t.col = col;
    t.nl_before = nl;
    t.ival = 0;
    return t;
}

fn Lexer.error(self: *Lexer, line: i64, col: i64, msg: *u8) {
    if self.failed { return; }
    self.failed = true;
    diag_error_at(self.file, self.src, line, col, msg);
}

// Decode the escape sequence that follows the backslash at `src[at - 1]`. The
// byte it stands for goes to `out`; the result is the position after the
// sequence, or -1 once an error has been reported at line:col.
fn Lexer.escape(self: *Lexer, at: i64, line: i64, col: i64, out: *i64) i64 {
    let c = self.src[at];
    var p = at + 1;
    match c {
        'n' => { *out = 10; }
        't' => { *out = 9; }
        'r' => { *out = 13; }
        '0' => { *out = 0; }
        'e' => { *out = 27; }
        '\\' => { *out = 92; }
        '"' => { *out = 34; }
        '\'' => { *out = 39; }
        'x' => {
            let h = lex_hexval(self.src[p]);
            var l = -1;
            if h >= 0 { l = lex_hexval(self.src[p + 1]); }
            if l < 0 {
                self.error(line, col, "`\\x` escape needs two hex digits");
                return -1;
            }
            *out = h * 16 + l;
            p += 2;
        }
        else => {
            self.msg.clear();
            self.msg.puts("unknown escape sequence `\\");
            if c != 0 { self.msg.put(c); }
            self.msg.put('`');
            self.error(line, col, self.msg.cstr());
            return -1;
        }
    }
    return p;
}

// Is the last token that is not a comment a `.`? (Then a number is a tuple element index.)
fn Lexer.after_dot(self: *Lexer) bool {
    var i = self.ntoks - 1;
    while i >= 0 && lex_is_comment(self.toks[i].kind) { i -= 1; }
    return i >= 0 && self.toks[i].kind == TK.DOT;
}

// Scan the number that starts at `start`; returns the position after it, or -1
// after reporting an error.
fn Lexer.number(self: *Lexer, start: i64, line: i64, col: i64, nl: i64) i64 {
    let src = self.src;
    var p = start;
    var base: u64 = 10;
    if src[p] == '0' {
        let x = src[p + 1];
        if x == 'x' || x == 'X' { base = 16; }
        else if x == 'b' || x == 'B' { base = 2; }
        else if x == 'o' || x == 'O' { base = 8; }
    }
    let max: u64 = 0xffff_ffff_ffff_ffff;
    var kind = TK.INT;
    var v: u64 = 0;
    if base != 10 {
        p += 2;
        var digits = 0;
        loop {
            if src[p] == '_' {
                p += 1;
                continue;
            }
            let d = lex_hexval(src[p]);
            if d < 0 || d as u64 >= base { break; }
            if v > (max - d as u64) / base {
                self.error(line, col, "integer literal is too large");
                return -1;
            }
            v = v * base + d as u64;
            digits += 1;
            p += 1;
        }
        if digits == 0 {
            self.error(line, col, "malformed integer literal");
            return -1;
        }
    } else if self.after_dot() { // `t.0.1`: tuple element indexes, plain decimal digits (as in src/lex.c)
        while lex_is_digit(src[p]) {
            let d = (src[p] - '0') as u64;
            if v > (max - d) / 10 {
                self.error(line, col, "integer literal is too large");
                return -1;
            }
            v = v * 10 + d;
            p += 1;
        }
    } else {
        while lex_is_digit(src[p]) || src[p] == '_' { p += 1; }
        let int_end = p;
        if src[p] == '.' && lex_is_digit(src[p + 1]) {
            kind = TK.FLOAT;
            p += 1;
            while lex_is_digit(src[p]) || src[p] == '_' { p += 1; }
        }
        if src[p] == 'e' || src[p] == 'E' {
            let s = src[p + 1];
            if lex_is_digit(s) || ((s == '+' || s == '-') && lex_is_digit(src[p + 2])) {
                kind = TK.FLOAT;
                p += 2;
                while lex_is_digit(src[p]) { p += 1; }
            }
        }
        if kind == TK.INT {
            for i in start..int_end {
                if src[i] == '_' { continue; }
                let d = (src[i] - '0') as u64;
                if v > (max - d) / 10 {
                    self.error(line, col, "integer literal is too large");
                    return -1;
                }
                v = v * 10 + d;
            }
        }
    }
    if lex_is_alnum(src[p]) {
        self.error(line, col, "invalid suffix on numeric literal");
        return -1;
    }
    let t = self.push(kind, start, p - start, line, col, nl);
    t.ival = v;
    return p;
}

// Split `src` (NUL-terminated) into tokens. On a lexical error the message is
// printed and `failed` is set.
fn lex_source(file: *u8, src: *u8) *Lexer {
    let lx: *Lexer = arena_alloc(sizeof(Lexer));
    lx.file = file;
    lx.src = src;
    var p = 0;
    var line = 1;
    var line_start = 0;
    loop {
        var nl = 0;
        loop {
            let w = src[p];
            if w == '\n' {
                nl += 1;
                line += 1;
                p += 1;
                line_start = p;
            } else if w == ' ' || w == '\t' || w == '\r' {
                p += 1;
            } else {
                break;
            }
        }
        let c = src[p];
        let start = p;
        let col = p - line_start + 1;
        if c == 0 {
            lx.push(TK.EOF, start, 0, line, col, nl);
            break;
        }
        if c == '/' && src[p + 1] == '/' {
            while src[p] != 0 && src[p] != '\n' { p += 1; }
            var end = p;
            while end > start && (src[end - 1] == ' ' || src[end - 1] == '\t' || src[end - 1] == '\r') { end -= 1; }
            lx.push(TK.LINE_COMMENT, start, end - start, line, col, nl);
            continue;
        }
        if c == '/' && src[p + 1] == '*' {
            let first_line = line;
            p += 2;
            while src[p] != 0 && !(src[p] == '*' && src[p + 1] == '/') {
                if src[p] == '\n' {
                    line += 1;
                    line_start = p + 1;
                }
                p += 1;
            }
            if src[p] == 0 {
                lx.error(first_line, col, "unterminated block comment");
                break;
            }
            p += 2;
            lx.push(TK.BLOCK_COMMENT, start, p - start, first_line, col, nl);
            continue;
        }
        if lex_is_alpha(c) {
            while lex_is_alnum(src[p]) { p += 1; }
            lx.push(lex_keyword(src + start, p - start), start, p - start, line, col, nl);
            continue;
        }
        if lex_is_digit(c) {
            p = lx.number(start, line, col, nl);
            if p < 0 { break; }
            continue;
        }
        if c == '"' {
            p += 1;
            while src[p] != '"' {
                if src[p] == 0 || src[p] == '\n' {
                    lx.error(line, col, "unterminated string literal");
                    break;
                }
                p += 1;
                if src[p - 1] == '\\' {
                    var value = 0;
                    p = lx.escape(p, line, col, &value);
                    if p < 0 { break; }
                }
            }
            if lx.failed { break; }
            p += 1;
            lx.push(TK.STR, start, p - start, line, col, nl);
            continue;
        }
        if c == '\'' {
            p += 1;
            if src[p] == 0 || src[p] == '\n' || src[p] == '\'' {
                lx.error(line, col, "empty character literal");
                break;
            }
            var value = src[p] as i64;
            p += 1;
            if value == '\\' {
                p = lx.escape(p, line, col, &value);
                if p < 0 { break; }
            }
            if src[p] != '\'' {
                lx.error(line, col, "unterminated character literal");
                break;
            }
            p += 1;
            let t = lx.push(TK.CHAR, start, p - start, line, col, nl);
            t.ival = (value & 255) as u64;
            continue;
        }
        var plen = 0;
        let kind = lex_punct(src + p, &plen);
        if kind < 0 {
            lx.msg.clear();
            lx.msg.puts("unexpected character `");
            lx.msg.put(c);
            lx.msg.put('`');
            lx.error(line, col, lx.msg.cstr());
            break;
        }
        p += plen;
        lx.push(kind, start, plen, line, col, nl);
    }
    return lx;
}

// Append the bytes a string literal token stands for (escapes decoded, quotes
// removed) to `out`.
fn Lexer.string_value(self: *Lexer, tok: i64, out: *ByteBuf) {
    let t = &self.toks[tok];
    var p = t.start + 1;
    let end = t.start + t.len - 1;
    while p < end {
        var value = self.src[p] as i64;
        p += 1;
        if value == '\\' { p = self.escape(p, t.line, t.col, &value); }
        out.put(value as u8);
    }
}

// True if token `tok` is spelled exactly like the NUL-terminated string `s`.
fn Lexer.text_is(self: *Lexer, tok: i64, s: *u8) bool {
    let t = &self.toks[tok];
    return strlen(s) == t.len && mem_eq(self.src + t.start, s, t.len);
}
