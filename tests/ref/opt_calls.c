// C reference for tests/cases/opt_calls.mg (build with -fwrapv).
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

typedef struct { int64_t a, b; } Pair;

static int64_t trace;

static void show(const char *name, int64_t v) { printf("%s %lld\n", name, (long long)v); }

static int64_t opaque(int64_t x, int64_t depth) {
    if (depth > 0) return opaque(x, depth - 1);
    trace = trace * 3 + x;
    return x * 3 + 1;
}

static double fopaque(double x, int64_t depth) {
    if (depth > 0) return fopaque(x, depth - 1);
    return x * 0.5 + 1.0;
}

static int64_t early(int64_t n, int64_t a, int64_t b, int64_t c) {
    if (n < 0) return a - b;
    if (n == 0) return c;
    int64_t x = opaque(n, 1);
    int64_t y = opaque(a + x, 0);
    return x + y * b + c + n * a;
}

static int64_t many(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h, double x, double y) {
    if (a == 0) return g * 10 + h;
    int64_t t = opaque(g - h, 0);
    return a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6 + g * 7 + h * 8 + t + (int64_t)(x * y);
}

static double fmany(double a, double b, double c, double d, double e, double f, double g, double h, double i, double j, int64_t k) {
    if (k == 0) return i - j;
    double t = fopaque(a + j, 1);
    return a + b * 2.0 + c * 3.0 + d * 4.0 + e * 5.0 + f * 6.0 + g * 7.0 + h * 8.0 + i * 9.0 + j * 10.0 + t;
}

static int64_t pressure(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f) {
    int64_t p = a * 3 + 1, q = b * 5 + 2, r = c * 7 + 3, s = d * 11 + 4, t = e * 13 + 5, u = f * 17 + 6;
    int64_t v = a ^ f, w = b ^ e;
    int64_t k1 = opaque(p + q, 0);
    int64_t k2 = opaque(r + s + k1, 1);
    int64_t k3 = opaque(t + u + k2, 0);
    return p + q * 2 + r * 3 + s * 4 + t * 5 + u * 6 + v * 7 + w * 8 + k1 + k2 + k3 + a + b + c + d + e + f;
}

static double fpressure(double x, double y) {
    double a = x * y, b = x - y;
    double c = fopaque(a, 1);
    double d = fopaque(b + c, 0);
    return a * 2.0 + b * 3.0 + c * 5.0 + d * 7.0 + x + y;
}

static bool is_odd(int64_t n);
static bool is_even(int64_t n) { return n == 0 ? true : is_odd(n - 1); }
static bool is_odd(int64_t n) { return n == 0 ? false : is_even(n - 1); }

static int64_t sum_to(int64_t n, int64_t acc) { return n == 0 ? acc : sum_to(n - 1, acc + n); }

static int64_t sum4(const int64_t *p) { return opaque(p[0] + p[1] + p[2] + p[3], 0); }

static int64_t tail_local(int64_t n) {
    int64_t buf[4] = {n, n * 2, n * 3, n * 4};
    return sum4(buf);
}

static int64_t twice(int64_t x) { return opaque(x, 0) * 2; }
static int64_t via_pointer(int64_t (*f)(int64_t), int64_t x) { return f(x + 1); }

static Pair make(int64_t a, int64_t b) { return (Pair){a + b, a - b}; }
static Pair flip(Pair p) { return (Pair){p.b, p.a}; }
static int64_t pair_sum(const Pair *p) { return opaque(p->a * 10 + p->b, 0); }

static int64_t pairs(int64_t x) {
    Pair p = make(x, 3);
    Pair q = flip(p);
    p.a += pair_sum(&q);
    return p.a * 100 + p.b + q.a;
}

static int64_t constants(int64_t n) {
    uint64_t s = 0;
    for (int64_t i = 0; i < n; i++) {
        s = (s ^ 0x9e3779b97f4a7c15ULL) * 0xff51afd7ed558ccdULL;
        s += (uint64_t)opaque(i, 0);
        s ^= 0x9e3779b97f4a7c15ULL >> 3;
    }
    return (int64_t)(s >> 8);
}

static int64_t ackermann(int64_t m, int64_t n) {
    if (m == 0) return n + 1;
    if (n == 0) return ackermann(m - 1, 1);
    return ackermann(m - 1, ackermann(m, n - 1));
}

static int64_t hanoi(int64_t n, int64_t from, int64_t to, int64_t via) {
    if (n == 0) return 0;
    int64_t a = hanoi(n - 1, from, via, to);
    trace = trace * 5 + from * 3 + to;
    return a + 1 + hanoi(n - 1, via, to, from);
}

int main(void) {
    show("early neg", early(-1, 10, 3, 5));
    show("early zero", early(0, 10, 3, 5));
    show("early", early(4, 10, 3, 5));
    show("many fast", many(0, 2, 3, 4, 5, 6, 7, 8, 1.5, 2.5));
    show("many", many(1, 2, 3, 4, 5, 6, 7, 8, 1.5, 2.5));
    show("fmany fast", (int64_t)(fmany(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.5, 10.25, 0) * 100.0));
    show("fmany", (int64_t)(fmany(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.5, 10.25, 1) * 100.0));
    show("pressure", pressure(1, 2, 3, 4, 5, 6));
    show("pressure 2", pressure(-7, 11, -13, 17, -19, 23));
    show("fpressure", (int64_t)(fpressure(3.5, -1.25) * 1000.0));
    int64_t parity = 0;
    if (is_even(10000)) parity += 1;
    if (is_odd(7777)) parity += 2;
    if (is_even(3)) parity += 4;
    show("parity", parity);
    show("sum_to", sum_to(20000, 0));
    show("tail_local", tail_local(7));
    show("via_pointer", via_pointer(twice, 20));
    show("pairs", pairs(9));
    show("constants", constants(50));
    show("ackermann", ackermann(2, 3));
    show("hanoi", hanoi(10, 1, 3, 2));
    show("trace", trace);
    return 0;
}
