// Magnesium compiler - lexer.
#include "magnesium.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>

static const struct {
    const char *s;
    TokKind k;
} keywords[] = {
    {"fn", T_FN},
    {"let", T_LET},       {"var", T_VAR},             {"const", T_CONST},
    {"struct", T_STRUCT}, {"enum", T_ENUM},           {"if", T_IF},
    {"else", T_ELSE},     {"while", T_WHILE},         {"for", T_FOR},
    {"in", T_IN},         {"loop", T_LOOP},           {"break", T_BREAK},
    {"continue", T_CONTINUE}, {"return", T_RETURN},   {"defer", T_DEFER},
    {"as", T_AS},         {"sizeof", T_SIZEOF},       {"true", T_TRUE},
    {"false", T_FALSE},   {"null", T_NULL},           {"undefined", T_UNDEFINED},
    {"import", T_IMPORT},       {"match", T_MATCH},
    {"try", T_TRY},       {"errdefer", T_ERRDEFER},
};

static const struct {
    const char *s;
    TokKind k;
} puncts[] = {
    // longest first
    {"<<=", T_SHLEQ}, {">>=", T_SHREQ}, {"..=", T_DOTDOTEQ},
    {"..", T_DOTDOT}, {"=>", T_ARROW},  {"==", T_EQ},     {"!=", T_NE},     {"<=", T_LE},
    {">=", T_GE},     {"&&", T_ANDAND}, {"||", T_OROR},   {"<<", T_SHL},
    {">>", T_SHR},    {"+=", T_PLUSEQ}, {"-=", T_MINUSEQ}, {"*=", T_STAREQ},
    {"/=", T_SLASHEQ}, {"%=", T_PERCENTEQ}, {"&=", T_AMPEQ}, {"|=", T_PIPEEQ},
    {"^=", T_CARETEQ},
    {"(", T_LPAREN},  {")", T_RPAREN},  {"{", T_LBRACE},  {"}", T_RBRACE},
    {"[", T_LBRACK},  {"]", T_RBRACK},  {",", T_COMMA},   {";", T_SEMI},
    {":", T_COLON},   {".", T_DOT},     {"+", T_PLUS},    {"-", T_MINUS},
    {"*", T_STAR},    {"/", T_SLASH},   {"%", T_PERCENT}, {"&", T_AMP},
    {"|", T_PIPE},    {"^", T_CARET},   {"~", T_TILDE},   {"!", T_BANG},
    {"<", T_LT},      {">", T_GT},      {"=", T_ASSIGN},
};

const char *op_str(int tok) {
    for (size_t i = 0; i < sizeof puncts / sizeof *puncts; i++)
        if ((int)puncts[i].k == tok) return puncts[i].s;
    return "?";
}

static int hexval(int c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

// `*pp` points just past the backslash.
static int lex_escape(const char **pp, Loc loc) {
    const char *p = *pp;
    int c = *p++, r;
    switch (c) {
    case 'n': r = '\n'; break;
    case 't': r = '\t'; break;
    case 'r': r = '\r'; break;
    case '0': r = 0; break;
    case 'e': r = 27; break;
    case '\\': r = '\\'; break;
    case '"': r = '"'; break;
    case '\'': r = '\''; break;
    case 'x': {
        int h = hexval(p[0]), l = h < 0 ? -1 : hexval(p[1]);
        if (l < 0) {
            error_report(loc, "`\\x` escape needs two hex digits");
            r = 0;
            break;
        }
        r = h * 16 + l;
        p += 2;
        break;
    }
    default:
        error_report(loc, "unknown escape sequence `\\%c`", c);
        if (!c) p--; // never step over the end of the text
        r = c;
    }
    *pp = p;
    return r;
}

Token *lex(const char *file, const char *src) {
    Token *toks = NULL;
    int n = 0, cap = 0;
    const char *p = src, *line_start = src;
    int line = 1;

    for (;;) {
        // whitespace and comments
        for (;;) {
            if (*p == '\n') {
                line++;
                line_start = ++p;
            } else if (*p == ' ' || *p == '\t' || *p == '\r') {
                p++;
            } else if (p[0] == '/' && p[1] == '/') {
                while (*p && *p != '\n') p++;
            } else if (p[0] == '/' && p[1] == '*') {
                Loc cl = {file, line, (int)(p - line_start) + 1};
                p += 2;
                while (*p && !(p[0] == '*' && p[1] == '/')) {
                    if (*p == '\n') {
                        line++;
                        line_start = p + 1;
                    }
                    p++;
                }
                if (!*p) {
                    error_report(cl, "unterminated block comment");
                    break;
                }
                p += 2;
            } else {
                break;
            }
        }

        if (n + 1 >= cap) {
            cap = cap ? cap * 2 : 256;
            toks = realloc(toks, sizeof(Token) * (size_t)cap);
            if (!toks) fatal("out of memory");
        }
        Token t;
        memset(&t, 0, sizeof t);
        t.loc = (Loc){file, line, (int)(p - line_start) + 1};
        t.start = p;

        if (!*p) {
            t.kind = T_EOF;
            t.start = "end of file";
            t.len = 11;
            toks[n++] = t;
            break;
        }

        if (isalpha((unsigned char)*p) || *p == '_') {
            while (isalnum((unsigned char)*p) || *p == '_') p++;
            t.len = (int)(p - t.start);
            t.kind = T_IDENT;
            t.str = xstrndup(t.start, (size_t)t.len);
            for (size_t i = 0; i < sizeof keywords / sizeof *keywords; i++)
                if (strcmp(keywords[i].s, t.str) == 0) t.kind = keywords[i].k;
        } else if (isdigit((unsigned char)*p)) {
            int base = 10;
            bool too_large = false; // reported once per literal
            if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) base = 16;
            else if (p[0] == '0' && (p[1] == 'b' || p[1] == 'B')) base = 2;
            else if (p[0] == '0' && (p[1] == 'o' || p[1] == 'O')) base = 8;
            // after `.` a number is a tuple element index (`t.0.1`): plain decimal digits only
            bool index = n > 0 && toks[n - 1].kind == T_DOT && base == 10;
            if (index) {
                uint64_t v = 0;
                while (isdigit((unsigned char)*p)) {
                    if (v > (UINT64_MAX - 9) / 10 && !too_large) {
                        error_report(t.loc, "integer literal is too large");
                        too_large = true;
                    }
                    v = v * 10 + (uint64_t)(*p++ - '0');
                }
                t.kind = T_INT;
                t.ival = v;
            } else if (base != 10) {
                p += 2;
                uint64_t v = 0;
                int digits = 0;
                for (;; p++) {
                    if (*p == '_') continue;
                    int d = hexval(*p);
                    if (d < 0 || d >= base) break;
                    if (v > (UINT64_MAX - (uint64_t)d) / (uint64_t)base && !too_large) {
                        error_report(t.loc, "integer literal is too large");
                        too_large = true;
                    }
                    v = v * (uint64_t)base + (uint64_t)d;
                    digits++;
                }
                if (!digits && !too_large) error_report(t.loc, "malformed integer literal"), too_large = true;
                t.kind = T_INT;
                t.ival = v;
            } else {
                char buf[128];
                int bn = 0;
                bool is_float = false;
                while (isdigit((unsigned char)*p) || *p == '_') {
                    if (*p != '_' && bn < 120) buf[bn++] = *p;
                    p++;
                }
                if (p[0] == '.' && isdigit((unsigned char)p[1])) {
                    is_float = true;
                    buf[bn++] = *p++;
                    while (isdigit((unsigned char)*p) || *p == '_') {
                        if (*p != '_' && bn < 120) buf[bn++] = *p;
                        p++;
                    }
                }
                if ((*p == 'e' || *p == 'E') &&
                    (isdigit((unsigned char)p[1]) ||
                     ((p[1] == '+' || p[1] == '-') && isdigit((unsigned char)p[2])))) {
                    is_float = true;
                    buf[bn++] = *p++;
                    if (*p == '+' || *p == '-') buf[bn++] = *p++;
                    while (isdigit((unsigned char)*p)) {
                        if (bn < 120) buf[bn++] = *p;
                        p++;
                    }
                }
                buf[bn] = 0;
                if (is_float) {
                    t.kind = T_FLOAT;
                    t.fval = strtod(buf, NULL);
                } else {
                    uint64_t v = 0;
                    for (int i = 0; i < bn; i++) {
                        uint64_t d = (uint64_t)(buf[i] - '0');
                        if (v > (UINT64_MAX - d) / 10 && !too_large) {
                            error_report(t.loc, "integer literal is too large");
                            too_large = true;
                        }
                        v = v * 10 + d;
                    }
                    t.kind = T_INT;
                    t.ival = v;
                }
            }
            if (isalnum((unsigned char)*p) || *p == '_') {
                if (!too_large) error_report(t.loc, "invalid suffix on numeric literal");
                while (isalnum((unsigned char)*p) || *p == '_') p++;
            }
            t.len = (int)(p - t.start);
        } else if (*p == '"') {
            p++;
            StrBuf sb = {0};
            sb_puts(&sb, "");
            int len = 0;
            while (*p != '"') {
                if (!*p || *p == '\n') {
                    error_report(t.loc, "unterminated string literal");
                    break;
                }
                int c = (unsigned char)*p++;
                if (c == '\\') c = lex_escape(&p, t.loc);
                char tmp[2] = {(char)c, 0};
                if (c == 0) {
                    // keep embedded NULs: append manually
                    sb_puts(&sb, " ");
                    sb.s[sb.len - 1] = 0;
                } else {
                    sb_puts(&sb, tmp);
                }
                len++;
            }
            if (*p == '"') p++;
            t.kind = T_STR;
            t.str = sb.s;
            t.slen = len;
            t.len = (int)(p - t.start);
        } else if (*p == '\'') {
            p++;
            int c = 0;
            if (!*p || *p == '\n' || *p == '\'') {
                error_report(t.loc, "empty character literal");
                if (*p == '\'') p++;
            } else {
                c = (unsigned char)*p++;
                if (c == '\\') c = lex_escape(&p, t.loc);
                if (*p != '\'') {
                    error_report(t.loc, "unterminated character literal");
                    while (*p && *p != '\n' && *p != '\'' && *p != ';' && *p != ')') p++;
                }
                if (*p == '\'') p++;
            }
            t.kind = T_CHAR;
            t.ival = (uint64_t)(c & 0xff);
            t.len = (int)(p - t.start);
        } else {
            bool found = false;
            for (size_t i = 0; i < sizeof puncts / sizeof *puncts; i++) {
                size_t l = strlen(puncts[i].s);
                if (strncmp(p, puncts[i].s, l) == 0) {
                    t.kind = puncts[i].k;
                    t.len = (int)l;
                    p += l;
                    found = true;
                    break;
                }
            }
            if (!found) {
                error_report(t.loc, "unexpected character `%c`", *p);
                p++;
                while ((*p & 0xc0) == 0x80) p++; // the rest of a UTF-8 sequence
                continue;
            }
        }
        toks[n++] = t;
    }
    return toks;
}
