// C reference for tests/cases/opt_branches.mg (build with -fwrapv).
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

static int64_t vals[12] = {0, 1, -1, 2, -2, 7, -7, 100, -100, 9223372036854775807LL, -9223372036854775807LL, 42};
static double fvals[6];
static int64_t hist[8];
static int8_t mem8[8];

static void show(const char *name, int64_t v) { printf("%s %lld\n", name, (long long)v); }

static int64_t imin(int64_t a, int64_t b) { return a < b ? a : b; }
static int64_t imax(int64_t a, int64_t b) { return a > b ? a : b; }
static int64_t iabs(int64_t x) { return x < 0 ? -x : x; }
static int64_t clamp(int64_t x, int64_t lo, int64_t hi) { return imin(imax(x, lo), hi); }
static int64_t sign(int64_t x) { return x > 0 ? 1 : x < 0 ? -1 : 0; }
static uint64_t umin(uint64_t a, uint64_t b) { return a < b ? a : b; }
static bool between(int64_t x) { return x > 3 && x < 10; }
static bool is_small(int64_t x) { return !(x < -5) && !(x > 5); }

static int64_t raise_to(int64_t a, int64_t b) {
    int64_t x = a;
    if (x < b) x = b;
    if (x < 0) x = -x;
    return x;
}

static int64_t swap_if(bool c, int64_t a, int64_t b) {
    int64_t x = a, y = b;
    if (c) x = y;
    else y = x;
    return x * 1000 + y;
}

static int64_t two_results(int64_t a, int64_t b) {
    int64_t lo = a, hi = b;
    if (b < a) {
        lo = b;
        hi = a;
    }
    return hi * 100000 + lo;
}

static int64_t nested(int64_t a, int64_t b, int64_t c) {
    if (a < b) return b < c ? 1 : 2;
    return 3;
}

static int64_t fsel(double a, double b) {
    int64_t r = 0;
    if (a > b) r += 1;
    if (a < b) r += 2;
    if (a >= b) r += 4;
    if (a <= b) r += 8;
    if (a == b) r += 16;
    if (a != b) r += 32;
    int64_t pick = 7;
    if (a > b) pick = 9;
    int64_t other = a <= b ? 5 : 6;
    return r * 100 + pick * 10 + other;
}

static int64_t bits(int64_t x) {
    int64_t r = 0;
    if ((x & 0x10) != 0) r += 1;
    if ((x & 0xff00) == 0) r += 2;
    if ((x & 0x10000000000LL) != 0) r += 4;
    if ((x & -8) == 0) r += 8;
    if ((x & 0x80000000LL) != 0) r += 16;
    if ((x & 3) == 3) r += 32;
    bool low = (x & 1) == 0;
    if (low) r += 64;
    return r;
}

static int64_t dense(int64_t x) {
    switch (x) {
    case 0: return 10;
    case 1: return 11;
    case 2: case 3: return 23;
    case 4: return 14;
    case 5: return 15;
    case 7: return 17;
    case 8: case 9: case 10: return 30;
    default: return -1;
    }
}

static int64_t negative(int64_t x) {
    switch (x) {
    case -3: return 1;
    case -2: return 2;
    case -1: return 3;
    case 0: return 4;
    case 1: return 5;
    case 2: return 6;
    case 3: return 7;
    }
    return 0;
}

static int64_t sparse(int64_t x) {
    switch (x) {
    case 1: return 1;
    case 100: return 2;
    case 10000: return 3;
    case 1000000: return 4;
    case -5: return 5;
    default: return 0;
    }
}

static int64_t letter(uint8_t c) {
    switch (c) {
    case 'a': case 'e': case 'i': case 'o': case 'u': return 1;
    case 'b': case 'c': case 'd': case 'f': case 'g': return 2;
    case 'x': case 'y': case 'z': return 3;
    case '0': case '1': case '2': case '3': case '4': case '5': case '6': case '7': case '8': case '9': return 4;
    case ' ': return 5;
    default: return 0;
    }
}

static int64_t widen(int64_t i) {
    int8_t s8 = mem8[i];
    int64_t a = (int64_t)(uint32_t)s8;
    int64_t b = (int64_t)(uint16_t)s8;
    int64_t c = (int64_t)(int16_t)s8;
    int64_t d = (int64_t)(int8_t)(uint8_t)s8;
    int64_t e = (int64_t)((uint64_t)(int64_t)s8 >> 60);
    int32_t s32 = (int32_t)((uint32_t)(int32_t)s8 * 16777216u);
    int64_t f = (int64_t)(uint32_t)s32;
    int64_t g = (int64_t)s32 + (int64_t)(uint8_t)s32;
    return a + b * 3 + c * 5 + d * 7 + e * 11 + f * 13 + g * 17;
}

int main(void) {
    fvals[0] = 0.0;
    fvals[1] = 1.5;
    fvals[2] = -1.5;
    fvals[3] = 1.5;
    fvals[4] = 0.0 / fvals[0];
    fvals[5] = 1.0e300;
    for (int64_t i = 0; i < 8; i++) mem8[i] = (int8_t)(i * 37 - 100);

    int64_t acc = 0;
    for (int64_t i = 0; i < 12; i++) {
        for (int64_t j = 0; j < 12; j++) {
            int64_t a = vals[i], b = vals[j];
            acc = acc * 31 + imin(a, b) + imax(a, b) * 3 + raise_to(a, b) * 5 + two_results(a & 0xffff, b & 0xffff);
            acc = acc * 31 + (int64_t)umin((uint64_t)a, (uint64_t)b) + swap_if(a < b, i, j) + nested(a, b, vals[(i + j) % 12]);
            if (between(a) || is_small(b)) acc += 1;
            if (between(a) && !is_small(b)) acc += 1000;
            hist[(sign(a) + sign(b) + 2) & 7] += 1;
        }
        acc = acc * 31 + iabs(vals[i]) + clamp(vals[i], -5, 50) + sign(vals[i]) + bits(vals[i]) + bits(vals[i] * 1099511627793LL);
    }
    show("select", acc);
    show("hist", hist[0] + hist[1] * 10 + hist[2] * 100 + hist[3] * 1000 + hist[4] * 10000);

    int64_t facc = 0;
    for (int i = 0; i < 6; i++)
        for (int j = 0; j < 6; j++) facc = facc * 7 + fsel(fvals[i], fvals[j]);
    show("fsel", facc);

    int64_t m = 0;
    for (int64_t x = -6; x < 14; x++) m = m * 13 + dense(x) + negative(x) * 3;
    show("match dense", m);
    show("match sparse", sparse(1) + sparse(100) * 10 + sparse(10000) * 100 + sparse(1000000) * 1000 + sparse(-5) * 10000 + sparse(2) + sparse(-4));
    show("match big", dense(1000000000000LL) + dense(-1000000000000LL) + negative(4294967296LL) + negative(-4294967295LL));
    const char *text = "a quick 42 zebra ate 7 figs!";
    int64_t cls = 0;
    for (int k = 0; text[k] != 0; k++) cls = cls * 6 + letter((uint8_t)text[k]);
    show("letters", cls);

    int64_t w = 0;
    for (int64_t i = 0; i < 8; i++) w = w * 3 + widen(i);
    show("widen", w);
    return 0;
}
