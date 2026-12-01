// Magnesium compiler - diagnostics, memory, strings, hash map.
#include "magnesium.h"

#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const char *file, *src;
} Source;

static Source sources[512];
static int nsources;

void register_source(const char *file, const char *src) {
    if (nsources < 512) sources[nsources++] = (Source){file, src};
}

void fatal(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "magnesium: error: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
    exit(1);
}

static void print_context(Loc loc) {
    const char *src = NULL;
    for (int i = 0; i < nsources; i++)
        if (strcmp(sources[i].file, loc.file) == 0) src = sources[i].src;
    if (!src) return;
    const char *p = src;
    for (int line = 1; line < loc.line && *p; p++)
        if (*p == '\n') line++;
    const char *end = p;
    while (*end && *end != '\n') end++;
    fprintf(stderr, "%5d | %.*s\n      | ", loc.line, (int)(end - p), p);
    for (int i = 1; i < loc.col && p + i - 1 < end; i++)
        fputc(p[i - 1] == '\t' ? '\t' : ' ', stderr);
    fprintf(stderr, "^\n");
}

// ---------------------------------------------------------------- several errors per compile
//
// error_at prints the message and then continues at the innermost recovery point
// (g_recover, set with setjmp by the parser and the type checker), or exits when
// there is none. A message identical to an earlier one at the same position is
// not printed again (it follows from the first), and with g_err_same_line set
// (the parser) neither is a second error on the line of the previous one.

jmp_buf *g_recover;
int g_nerrors;
int g_max_errors = 20;
bool g_err_same_line;
static Map seen_errors;
static Loc last_err;
static char *pending_help;
const char *(*g_error_notes)(void);

void error_help(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    pending_help = xstrndup(buf, strlen(buf));
}

void errors_finish(void) {
    if (!g_nerrors) return;
    if (g_nerrors > 1) fprintf(stderr, "magnesium: %d errors\n", g_nerrors);
    exit(1);
}

static void continue_or_exit(void) {
    if (g_max_errors > 0 && g_nerrors >= g_max_errors) {
        if (g_nerrors > 1) fprintf(stderr, "magnesium: %d errors (stopped at the limit; see --max-errors)\n", g_nerrors);
        exit(1);
    }
}

// Print one diagnostic. Returns false if it was suppressed as a repeat.
static bool report(Loc loc, const char *fmt, va_list ap) {
    char msg[2048];
    vsnprintf(msg, sizeof msg, fmt, ap);
    char *help = pending_help;
    pending_help = NULL;
    char *key = sfmt("%s:%d:%d:%s", loc.file ? loc.file : "", loc.line, loc.col, msg);
    if (map_get(&seen_errors, key)) return false;
    map_put(&seen_errors, key, (void *)1);
    if (g_err_same_line && g_nerrors && last_err.file && loc.file && strcmp(last_err.file, loc.file) == 0 &&
        last_err.line == loc.line)
        return false;
    last_err = loc;
    fprintf(stderr, "%s:%d:%d: error: %s\n", loc.file, loc.line, loc.col, msg);
    print_context(loc);
    if (help) fprintf(stderr, "      = help: %s\n", help);
    const char *notes = g_error_notes ? g_error_notes() : NULL;
    if (notes) fputs(notes, stderr);
    g_nerrors++;
    return true;
}

void error_at(Loc loc, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    report(loc, fmt, ap);
    va_end(ap);
    continue_or_exit();
    if (!g_recover) errors_finish();
    longjmp(*g_recover, 1);
}

void error_report(Loc loc, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    report(loc, fmt, ap);
    va_end(ap);
    continue_or_exit();
}

void error_silent(void) {
    pending_help = NULL;
    if (!g_recover) errors_finish();
    if (!g_recover) exit(1);
    longjmp(*g_recover, 1);
}

void *xalloc(size_t n) {
    void *p = calloc(1, n ? n : 1);
    if (!p) fatal("out of memory");
    return p;
}

char *xstrndup(const char *s, size_t n) {
    char *p = xalloc(n + 1);
    memcpy(p, s, n);
    return p;
}

char *sfmt(const char *fmt, ...) {
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    char *p = xalloc((size_t)n + 1);
    vsnprintf(p, (size_t)n + 1, fmt, ap2);
    va_end(ap2);
    return p;
}

char *read_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    StrBuf sb = {0};
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) {
        if (sb.len + n + 1 > sb.cap) {
            sb.cap = (sb.len + n + 1) * 2;
            sb.s = realloc(sb.s, sb.cap);
            if (!sb.s) fatal("out of memory");
        }
        memcpy(sb.s + sb.len, buf, n);
        sb.len += n;
    }
    fclose(f);
    if (!sb.s) return xalloc(1);
    sb.s[sb.len] = 0;
    return sb.s;
}

static void sb_reserve(StrBuf *sb, size_t extra) {
    if (sb->len + extra + 1 <= sb->cap) return;
    sb->cap = (sb->len + extra + 1) * 2;
    if (sb->cap < 256) sb->cap = 256;
    sb->s = realloc(sb->s, sb->cap);
    if (!sb->s) fatal("out of memory");
}

void sb_puts(StrBuf *sb, const char *s) {
    size_t n = strlen(s);
    sb_reserve(sb, n);
    memcpy(sb->s + sb->len, s, n + 1);
    sb->len += n;
}

void sb_printf(StrBuf *sb, const char *fmt, ...) {
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    sb_reserve(sb, (size_t)n);
    vsnprintf(sb->s + sb->len, (size_t)n + 1, fmt, ap2);
    va_end(ap2);
    sb->len += (size_t)n;
}

static uint32_t hash_str(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; s++) h = (h ^ (unsigned char)*s) * 16777619u;
    return h;
}

void *map_get(Map *m, const char *key) {
    if (!m->cap) return NULL;
    for (uint32_t i = hash_str(key) & (uint32_t)(m->cap - 1);; i = (i + 1) & (uint32_t)(m->cap - 1)) {
        if (!m->keys[i]) return NULL;
        if (strcmp(m->keys[i], key) == 0) return m->vals[i];
    }
}

void map_put(Map *m, const char *key, void *val) {
    if ((m->n + 1) * 2 > m->cap) {
        Map old = *m;
        m->cap = old.cap ? old.cap * 2 : 64;
        m->keys = xalloc(sizeof(char *) * (size_t)m->cap);
        m->vals = xalloc(sizeof(void *) * (size_t)m->cap);
        m->n = 0;
        for (int i = 0; i < old.cap; i++)
            if (old.keys[i]) map_put(m, old.keys[i], old.vals[i]);
        free(old.keys);
        free(old.vals);
    }
    uint32_t i = hash_str(key) & (uint32_t)(m->cap - 1);
    while (m->keys[i]) {
        if (strcmp(m->keys[i], key) == 0) {
            m->vals[i] = val;
            return;
        }
        i = (i + 1) & (uint32_t)(m->cap - 1);
    }
    m->keys[i] = key;
    m->vals[i] = val;
    m->n++;
}
