// C reference for tests/cases/vec_misc.mg (build with -fwrapv -ffp-contract=off -lm).
#include <math.h>
#include <stdint.h>
#include <stdio.h>

static uint64_t h = 1469598103934665603ull;
static void mix(void *pv, int64_t n) { uint8_t *p = pv; for (int64_t i = 0; i < n; i++) h = (h ^ p[i]) * 1099511628211ull; }

static int32_t m[16][80], out[80];
static double fa[80];
static float fb[80];
static uint8_t px[80];
static uint32_t wide[80];
typedef struct { int64_t x, y; } P;
static P pts[40];

#define U(x) ((uint32_t)(x))
__attribute__((noinline)) static void pressure(int32_t *o, int64_t n, int32_t k) {
    for (int64_t i = 0; i < n; i++) {
        int32_t a[16];
        for (int j = 0; j < 16; j++) a[j] = m[j][i];
        uint32_t s = 0;
        for (int j = 0; j < 16; j++) s += U(a[j]);
        o[i] = (int32_t)((U(a[0]) * U(a[15]) + U(a[1]) * U(a[14])) ^ (U(a[2]) * U(a[13]) - U(a[3]) * U(a[12])) ^
                         (U(a[4]) * U(a[11]) + U(a[5]) * U(a[10])) ^ (U(a[6]) * U(a[9]) - U(a[7]) * U(a[8])) ^ (s * U(k)));
    }
}
__attribute__((noinline)) static void roots(double *a, float *b, int64_t n) {
    for (int64_t i = 0; i < n; i++) a[i] = sqrt(a[i] * a[i] + 1.0) / 3.0;
    for (int64_t i = 0; i < n; i++) b[i] = sqrtf(b[i] * 0.5f + 2.0f) - b[i] / 7.0f;
}
__attribute__((noinline)) static void clamp(uint8_t *p, int64_t n, uint8_t lo, uint8_t hi) {
    for (int64_t i = 0; i < n; i++) { uint8_t v = p[i]; if (v < lo) v = lo; if (v > hi) v = hi; p[i] = v; }
}
__attribute__((noinline)) static void cap(uint32_t *p, uint8_t *q, int64_t n, uint32_t top) {
    for (int64_t i = 0; i < n; i++) { uint32_t v = q[i]; if (v > top) v = top; p[i] = v; }
}
__attribute__((noinline)) static void grid(int32_t *g, int64_t w, int64_t hgt) {
    for (int64_t r = 0; r < hgt; r++)
        for (int64_t c = 0; c < w; c++) g[r * w + c] = (int32_t)(U(g[r * w + c]) * 3 + U(r));
}
__attribute__((noinline)) static void shift_x(int64_t n, int64_t d) { for (int64_t i = 0; i < n; i++) pts[i].x += d; }
static int64_t lane64[40];
__attribute__((noinline)) static void stale(int64_t n) {
    int64_t *w = &pts[0].x; // (Magnesium: undefined; only read once w has been set)
    for (int64_t r = 0; r < 3; r++) {
        int64_t *p = w + 2;
        w = &pts[0].x + r * 8;
        if (r > 0) for (int64_t i = 0; i < n; i++) lane64[i] = p[i] + 1;
    }
}

int main(void) {
    for (int r = 0; r < 16; r++) for (int c = 0; c < 80; c++) m[r][c] = r * 1000 + c * 37 - 9000;
    for (int i = 0; i < 80; i++) { fa[i] = (double)i - 40.5; fb[i] = (float)i * 0.75f; px[i] = (uint8_t)(i * 13); }
    for (int i = 0; i < 40; i++) { pts[i].x = i; pts[i].y = -i; }
    int64_t ns[] = {0, 1, 3, 4, 5, 8, 15, 33, 80};
    for (int j = 0; j < 9; j++) { pressure(&out[0], ns[j], 7); mix(out, 320); }
    printf("pressure %llu\n", (unsigned long long)h);
    roots(&fa[1], &fb[2], 75);
    mix(fa, 640); mix(fb, 320);
    printf("roots %llu\n", (unsigned long long)h);
    clamp(px, 80, 40, 200);
    mix(px, 80);
    cap(wide, px, 80, 100); mix(wide, 320);
    cap(wide, px, 80, 1000); mix(wide, 320);
    cap(wide, px, 80, 4294967295u); mix(wide, 320);
    printf("clamp %llu\n", (unsigned long long)h);
    grid(&m[0][0], 37, 30);
    mix(m, 16 * 80 * 4);
    printf("grid %llu\n", (unsigned long long)h);
    shift_x(40, 5);
    mix(pts, 640);
    printf("struct %llu\n", (unsigned long long)h);
    stale(20);
    mix(lane64, 320);
    printf("stale %llu\n", (unsigned long long)h);
    return 0;
}
