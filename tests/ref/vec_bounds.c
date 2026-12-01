// C reference for tests/cases/vec_bounds.mg (build with -fwrapv). Slices are (pointer, length)
// pairs; a failed check prints what the Magnesium runtime prints, and exits with status 1.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct { int64_t *p; int64_t n; } S64;
typedef struct { uint8_t *p; int64_t n; } S8;
static int64_t data[100], other[100];
static uint8_t bytes[64];

static int64_t chk(int64_t i, int64_t n) {
    if ((uint64_t)i >= (uint64_t)n) {
        fflush(stdout);
        fprintf(stderr, "panic: index %lld out of range for length %lld at vec_bounds.mg:%d\n", (long long)i, (long long)n, 13);
        exit(1);
    }
    return i;
}
static S64 sl(int64_t *a, int64_t lo, int64_t hi) { S64 s = {a + lo, hi - lo}; return s; }
static S8 sl8(uint8_t *a, int64_t lo, int64_t hi) { S8 s = {a + lo, hi - lo}; return s; }

static void add_into(S64 d, S64 a, S64 b, int64_t lo, int64_t hi) {
    for (int64_t i = lo; i < hi; i++) {
        int64_t x = a.p[chk(i, a.n)], y = b.p[chk(i, b.n)];
        d.p[chk(i, d.n)] = (int64_t)((uint64_t)x + (uint64_t)(y ^ 3));
    }
}
static void scale_incl(S64 d, int64_t k, int64_t lo, int64_t hi) {
    for (int64_t i = lo; i <= hi; i++) d.p[chk(i, d.n)] = (d.p[i] ^ k) - 1;
}
static void shift_while(S8 d, S8 a, int64_t n) {
    for (int64_t i = 0; i < n; i++) { uint8_t x = a.p[chk(i, a.n)]; d.p[chk(i, d.n)] = x ^ 85; }
}
static int64_t total(S64 xs) { int64_t s = 0; for (int64_t i = 0; i < xs.n; i++) s += xs.p[i]; return s; }
static void rows(S64 m, int64_t w, int64_t h) {
    for (int64_t r = 0; r < h; r++)
        for (int64_t c = 0; c < w; c++) m.p[chk(r * w + c, m.n)] = m.p[r * w + c] + r;
}
static void show(const char *label) {
    int64_t s = 0;
    for (int i = 0; i < 100; i++) s = (int64_t)((uint64_t)s * 31 + (uint64_t)data[i] + 7 * (uint64_t)other[i]);
    for (int i = 0; i < 64; i++) s = (int64_t)((uint64_t)s * 31 + bytes[i]);
    printf("%s %lld\n", label, (long long)s);
}

int main(void) {
    for (int64_t i = 0; i < 100; i++) { data[i] = i * i - 50; other[i] = 1000 - 3 * i; }
    for (int64_t i = 0; i < 64; i++) bytes[i] = (uint8_t)(i * 37);
    add_into(sl(data, 0, 100), sl(other, 0, 100), sl(data, 0, 100), 0, 100);
    show("add");
    add_into(sl(data, 10, 90), sl(other, 5, 100), sl(data, 0, 100), 3, 77);
    show("add offset");
    for (int64_t n = 0; n < 20; n++) add_into(sl(other, n, n + 30), sl(data, 0, n + 30), sl(other, 0, 40), n % 4, 30 - n);
    show("add short");
    scale_incl(sl(data, 1, 100), 3, 0, 98);
    scale_incl(sl(other, 0, 100), -2, 5, 5);
    show("incl");
    shift_while(sl8(bytes, 3, 64), sl8(bytes, 0, 40), 37);
    show("while");
    printf("%lld %lld %lld\n", (long long)total(sl(data, 0, 100)), (long long)total(sl(other, 17, 53)), (long long)total(sl(data, 0, 0)));
    rows(sl(other, 0, 100), 9, 11);
    show("rows");
    add_into(sl(data, 0, 100), sl(other, 0, 60), sl(data, 0, 100), 0, 100);
    show("not reached");
    return 0;
}
