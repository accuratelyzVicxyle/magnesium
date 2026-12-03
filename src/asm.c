// Magnesium compiler - inline assembly, the parts shared by both architectures.
//
// An `asm x86_64 (...) { "..." }` statement is checked by gen.c (operands, types, places) into
// an AsmBlock (magnesium.h). Its template is assembled by the compiler's own encoders:
// x64asm.c (NASM syntax, on top of x64.c) and a64asm.c (GNU syntax, on top of a64.c). This
// file has what they share: the tokenizer of a template line (with `{operand}` references
// resolved to registers or constants), labels, error positions inside the string literal, and
// the two entry points: asm_check() (front end: every line is assembled with stand-in registers
// into a scratch area, so mistakes are reported at their column whatever the target) and
// asm_emit() (back end: the real encoding, with the registers the allocator chose).
#include "asm.h"

#include <ctype.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------- positions and errors

Loc asm_loc(const AsmLine *ln, int col) {
    int off = ln->off + col; // offset in the decoded string
    Loc l = ln->loc;
    if (!ln->raw || ln->raw[0] != '"') return l;
    const char *p = ln->raw + 1;
    for (int i = 0; i < off && *p && *p != '"' && *p != '\n'; i++) {
        if (*p == '\\') p += p[1] == 'x' ? 4 : 2;
        else p++;
    }
    l.col += (int)(p - ln->raw);
    return l;
}

void asm_error(AsmCtx *cx, int col, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[600];
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    error_at(asm_loc(cx->line, col), "asm: %s", buf); // (a mistake in the text, not in Magnesium syntax)
}

// ---------------------------------------------------------------- tokens

static bool ident_start(int c) { return isalpha(c) || c == '_' || c == '.' || c == '$'; }
static bool ident_char(int c) { return isalnum(c) || c == '_' || c == '.' || c == '$'; }

// Split a line into tokens (comments dropped; `comment` is the comment marker of the syntax).
// `{op}` / `{op:mod}` becomes an AT_OP token, or AT_NUM for a constant operand.
void asm_tokenize(AsmCtx *cx, const char *comment) {
    const AsmLine *ln = cx->line;
    const char *s = ln->text;
    int n = ln->len, i = 0;
    cx->ntoks = 0;
    size_t clen = strlen(comment);
    while (i < n) {
        int c = (unsigned char)s[i];
        if (c == ' ' || c == '\t' || c == '\r') {
            i++;
            continue;
        }
        if ((size_t)(n - i) >= clen && memcmp(s + i, comment, clen) == 0) break;
        if (cx->ntoks >= ASM_MAX_TOKS - 1) asm_error(cx, i, "this line is too long");
        AsmTok *t = &cx->toks[cx->ntoks++];
        memset(t, 0, sizeof *t);
        t->col = i;
        if (c == '{' && i + 1 < n && s[i + 1] == '{') { // `{{`: a literal brace
            t->kind = AT_PUNCT, t->ch = '{';
            i += 2;
        } else if (c == '}' && i + 1 < n && s[i + 1] == '}') {
            t->kind = AT_PUNCT, t->ch = '}';
            i += 2;
        } else if (c == '{') {
            int j = i + 1;
            while (j < n && s[j] != '}' && s[j] != ':') j++;
            int name_end = j;
            char mod[8] = {0};
            if (j < n && s[j] == ':') {
                int k = j + 1, m = 0;
                while (k < n && s[k] != '}' && m < 7) mod[m++] = (char)tolower((unsigned char)s[k++]);
                j = k;
            }
            if (j >= n || s[j] != '}') asm_error(cx, i, "unclosed `{` (write `{{` for a literal brace)");
            const char *name = s + i + 1;
            int nl = name_end - (i + 1);
            while (nl > 0 && name[0] == ' ') name++, nl--;
            while (nl > 0 && name[nl - 1] == ' ') nl--;
            int idx = -1;
            if (nl > 0 && isdigit((unsigned char)name[0])) {
                int v = 0, k = 0;
                for (; k < nl && isdigit((unsigned char)name[k]); k++) v = v * 10 + (name[k] - '0');
                if (k == nl && v < cx->nnumbered) idx = cx->numbered[v];
                else if (k == nl) asm_error(cx, i + 1, "there is no operand number %d (the block has %d)", v, cx->nnumbered);
            } else {
                for (int k = 0; k < cx->ab->nops && idx < 0; k++) {
                    const char *on = cx->ab->ops[k].name;
                    if (on && (int)strlen(on) == nl && memcmp(on, name, (size_t)nl) == 0) idx = k;
                }
            }
            if (idx < 0) asm_error(cx, i + 1, "unknown operand `%.*s` in the asm text", nl, name);
            const AsmOp *op = &cx->ab->ops[idx];
            if (op->dir == AD_CONST) {
                if (mod[0]) asm_error(cx, name_end, "a constant operand takes no modifier");
                t->kind = AT_NUM;
                t->num = (uint64_t)op->cval;
                t->neg_ok = true;
            } else {
                t->kind = AT_OP;
                t->op = idx;
                if (strlen(mod) > 1) asm_error(cx, name_end + 1, "unknown register modifier `%s`", mod);
                t->mod = mod[0];
            }
            i = j + 1;
        } else if (isdigit(c)) {
            int j = i;
            uint64_t v = 0;
            bool over = false;
            if (c == '0' && i + 1 < n && (s[i + 1] == 'x' || s[i + 1] == 'X')) {
                j = i + 2;
                if (j >= n || !isxdigit((unsigned char)s[j])) asm_error(cx, i, "bad hexadecimal number");
                for (; j < n && (isxdigit((unsigned char)s[j]) || s[j] == '_'); j++) {
                    if (s[j] == '_') continue;
                    int d = isdigit((unsigned char)s[j]) ? s[j] - '0' : tolower((unsigned char)s[j]) - 'a' + 10;
                    if (v >> 60) over = true;
                    v = v * 16 + (uint64_t)d;
                }
            } else if (c == '0' && i + 1 < n && (s[i + 1] == 'b' || s[i + 1] == 'B') && i + 2 < n &&
                       (s[i + 2] == '0' || s[i + 2] == '1')) {
                for (j = i + 2; j < n && (s[j] == '0' || s[j] == '1' || s[j] == '_'); j++) {
                    if (s[j] == '_') continue;
                    if (v >> 63) over = true;
                    v = v * 2 + (uint64_t)(s[j] - '0');
                }
            } else {
                for (; j < n && (isdigit((unsigned char)s[j]) || s[j] == '_'); j++) {
                    if (s[j] == '_') continue;
                    uint64_t nv = v * 10 + (uint64_t)(s[j] - '0');
                    if (v > UINT64_MAX / 10 || nv < v * 10) over = true;
                    v = nv;
                }
                if (j + 1 < n && ((s[j] == '.' && isdigit((unsigned char)s[j + 1])) || s[j] == 'e' || s[j] == 'E')) {
                    char buf[64];
                    int k = j + 1;
                    while (k < n && (isdigit((unsigned char)s[k]) || s[k] == '.' || s[k] == 'e' || s[k] == 'E' ||
                                     ((s[k] == '-' || s[k] == '+') && (s[k - 1] == 'e' || s[k - 1] == 'E'))))
                        k++;
                    if (k - i >= (int)sizeof buf) asm_error(cx, i, "number too long");
                    memcpy(buf, s + i, (size_t)(k - i));
                    buf[k - i] = 0;
                    char *end;
                    t->fval = strtod(buf, &end);
                    if (*end) asm_error(cx, i, "bad number `%s`", buf);
                    t->kind = AT_FLT;
                    i = k;
                    continue;
                }
            }
            if (j < n && ident_char((unsigned char)s[j])) asm_error(cx, i, "bad number `%.*s`", j - i + 1, s + i);
            if (over) asm_error(cx, i, "number too large");
            t->kind = AT_NUM;
            t->num = v;
            i = j;
        } else if (ident_start(c)) {
            int j = i;
            while (j < n && ident_char((unsigned char)s[j])) j++;
            if (j - i >= (int)sizeof t->text) asm_error(cx, i, "name too long");
            t->kind = AT_IDENT;
            for (int k = 0; k < j - i; k++) t->text[k] = (char)tolower((unsigned char)s[i + k]);
            memcpy(t->orig, s + i, (size_t)(j - i));
            i = j;
        } else if (strchr("[]:,+-*#!", c)) {
            t->kind = AT_PUNCT;
            t->ch = c;
            i++;
        } else {
            asm_error(cx, i, "unexpected character `%c` in the asm text", c);
        }
    }
    AsmTok *e = &cx->toks[cx->ntoks];
    memset(e, 0, sizeof *e);
    e->kind = AT_END;
    e->col = i < n ? i : n;
    cx->pos = 0;
}

AsmTok *asm_peek(AsmCtx *cx) { return &cx->toks[cx->pos]; }
AsmTok *asm_next(AsmCtx *cx) {
    AsmTok *t = &cx->toks[cx->pos];
    if (t->kind != AT_END) cx->pos++;
    return t;
}
bool asm_punct(AsmCtx *cx, int ch) {
    AsmTok *t = asm_peek(cx);
    if (t->kind != AT_PUNCT || t->ch != ch) return false;
    cx->pos++;
    return true;
}
void asm_expect(AsmCtx *cx, int ch) {
    AsmTok *t = asm_peek(cx);
    if (t->kind != AT_PUNCT || t->ch != ch) asm_error(cx, t->col, "expected `%c`%s", ch, asm_found(t));
    cx->pos++;
}

const char *asm_found(const AsmTok *t) {
    switch (t->kind) {
    case AT_END: return " at the end of the line";
    case AT_IDENT: return sfmt(", found `%s`", t->orig);
    case AT_NUM: return sfmt(", found the number %llu", (unsigned long long)t->num);
    case AT_OP: return ", found an operand";
    default: return sfmt(", found `%c`", t->ch);
    }
}

// ---------------------------------------------------------------- labels

// The labels defined in the block (`name:` at the start of a line), with their lines.
static void collect_labels(AsmCtx *cx, const char *comment) {
    cx->nlabels = 0;
    for (int l = 0; l < cx->ab->nlines; l++) {
        cx->line = &cx->ab->lines[l];
        asm_tokenize(cx, comment);
        if (cx->ntoks >= 2 && cx->toks[0].kind == AT_IDENT && cx->toks[1].kind == AT_PUNCT && cx->toks[1].ch == ':') {
            for (int k = 0; k < cx->nlabels; k++)
                if (strcmp(cx->labels[k].name, cx->toks[0].text) == 0)
                    asm_error(cx, cx->toks[0].col, "label `%s` is defined twice in this asm block", cx->toks[0].orig);
            AsmLabel lb = {xstrndup(cx->toks[0].text, strlen(cx->toks[0].text)), l, -1};
            PUSH(cx->labels, cx->nlabels, lb);
        }
    }
}

int asm_label_ref(AsmCtx *cx, const AsmTok *t) {
    if (t->kind != AT_IDENT) return -1;
    for (int k = 0; k < cx->nlabels; k++)
        if (strcmp(cx->labels[k].name, t->text) == 0) return k;
    return -1;
}

// ---------------------------------------------------------------- the two entry points

// One line: `[label:] [instruction]`.
static void do_line(AsmCtx *cx, int l, const AsmArchOps *a) {
    cx->line = &cx->ab->lines[l];
    asm_tokenize(cx, a->comment);
    if (cx->ntoks >= 2 && cx->toks[0].kind == AT_IDENT && cx->toks[1].kind == AT_PUNCT && cx->toks[1].ch == ':') {
        if (cx->emit) {
            for (int k = 0; k < cx->nlabels; k++)
                if (cx->labels[k].line == l) T->bind_label(cx->labels[k].target);
        }
        cx->pos = 2;
    }
    if (asm_peek(cx)->kind == AT_END) return;
    if (cx->emit) note_line(cx->line->loc.file, cx->line->loc.line);
    a->line(cx);
}

static const AsmArchOps *arch_ops(int arch) { return arch == ARCH_AARCH64 ? &asm_a64_ops : &asm_x64_ops; }

void asm_check(AsmBlock *ab) {
    const AsmArchOps *a = arch_ops(ab->arch);
    AsmCtx cx = {0};
    cx.ab = ab;
    cx.emit = false;
    for (int i = 0; i < ab->nops; i++) PUSH(cx.numbered, cx.nnumbered, i);
    // stand-in registers: distinct, and none of the block's fixed registers
    cx.opreg = xalloc(sizeof(int) * (size_t)(ab->nops + 1));
    uint64_t used = ab->fixed_mask;
    for (int i = 0; i < ab->nops; i++) {
        AsmOp *op = &ab->ops[i];
        if (op->dir == AD_CONST) cx.opreg[i] = -1;
        else if (op->fixed != AK_CLASS) cx.opreg[i] = op->fixed;
        else {
            int r = a->standin(op->cls, used);
            if (r < 0) error_at(op->loc, "too many register operands in this asm block");
            used |= (uint64_t)1 << (r + (op->cls == CLS_FP ? 32 : 0));
            cx.opreg[i] = r;
        }
    }
    collect_labels(&cx, a->comment);
    int saved_len = g_code_len, saved_relocs = g_ncrelocs;
    bool saved_listing = g_listing;
    g_listing = false;
    for (int l = 0; l < ab->nlines; l++) {
        jmp_buf jb, *saved = g_recover;
        g_recover = &jb;
        if (setjmp(jb) == 0) {
            do_line(&cx, l, a);
            g_recover = saved;
        } else {
            g_recover = saved;
            g_code_len = saved_len, g_ncrelocs = saved_relocs, g_listing = saved_listing;
            error_silent();
        }
        g_code_len = saved_len, g_ncrelocs = saved_relocs;
    }
    g_listing = saved_listing;
}

void asm_emit(const AsmBlock *ab, const int *opreg) {
    const AsmArchOps *a = arch_ops(ab->arch);
    AsmCtx cx = {0};
    cx.ab = (AsmBlock *)ab;
    cx.emit = true;
    cx.opreg = (int *)opreg;
    for (int i = 0; i < ab->nops; i++) PUSH(cx.numbered, cx.nnumbered, i);
    collect_labels(&cx, a->comment);
    for (int k = 0; k < cx.nlabels; k++) cx.labels[k].target = T->new_label();
    for (int l = 0; l < ab->nlines; l++) do_line(&cx, l, a);
}

// ---------------------------------------------------------------- registers (for gen.c)

bool asm_register(int arch, const char *name, int *cls, int *reg) {
    return arch_ops(arch)->reg_name(name, cls, reg);
}

const char *asm_reg_reserved(int arch, int cls, int reg) { return arch_ops(arch)->reserved(cls, reg); }

const char *asm_reg_str(int arch, int cls, int reg) { return arch_ops(arch)->reg_str(cls, reg); }
