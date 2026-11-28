// C reference for tests/cases/opt_loops.mg (build with -fwrapv).
#include <stdint.h>
#include <stdio.h>

typedef struct { int64_t x, y; int32_t w, tag; } P;

static int64_t grid[64];
static P pts[10];
static uint8_t text[16];
static int64_t bound;

static void show(const char *name, int64_t v) { printf("%s %lld\n", name, (long long)v); }

__attribute__((noinline)) static int64_t div_loop(int64_t n, int64_t x, int64_t d) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += x / d + i;
    return s;
}

__attribute__((noinline)) static int64_t rem_loop(int64_t n, int64_t x, int64_t d) {
    int64_t s = 1, i = 0;
    while (i < n) {
        s = s * 3 + x % d;
        i++;
    }
    return s;
}

__attribute__((noinline)) static int64_t iv_steps(int64_t n) {
    int64_t s = 0, i = 0;
    while (i < n) {
        s += i * 24;
        if (i % 3 == 0) i += 2;
        else i += 1;
        s ^= i * 7;
    }
    return s * 100 + i;
}

__attribute__((noinline)) static int64_t countdown(int64_t n) {
    int64_t i = n, s = 0;
    while (i >= 0) {
        s += pts[i % 10].x + i * 56;
        i -= 3;
    }
    return s * 10 + i;
}

__attribute__((noinline)) static int64_t matrix(int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++)
        for (int64_t j = 0; j < n; j++) {
            grid[i * 8 + j] = grid[j * 8 + i] + i - j;
            s += grid[i * 8 + j] * (j + 1);
        }
    return s;
}

__attribute__((noinline)) static int64_t traverse(int64_t n, int64_t limit) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) {
        P *p = &pts[i];
        if (p->w < 0) continue;
        s += p->x * 2 + p->y;
        p->y += 1;
        if (s > limit) break;
    }
    return s;
}

__attribute__((noinline)) static int64_t moving_bound(void) {
    bound = 10;
    int64_t i = 0, s = 0;
    while (i < bound) {
        s += i;
        if (i == 4) bound = 7;
        i++;
    }
    return s * 100 + bound;
}

__attribute__((noinline)) static int64_t narrow_counter(void) {
    uint8_t c = 250;
    int64_t s = 0, k = 0;
    while (c != 4) {
        s += (int64_t)c * 3;
        c++;
        k++;
    }
    int32_t d = 2147483646;
    int64_t t = 0;
    for (int q = 0; q < 4; q++) {
        d = (int32_t)((uint32_t)d + 1);
        t += (int64_t)d >> 28;
    }
    return s * 1000 + k * 100 + t;
}

__attribute__((noinline)) static int64_t invariants(int64_t a, int64_t b, int64_t n) {
    int64_t s = 0, k = a;
    for (int64_t i = 0; i < n; i++) {
        int64_t inv = k * b + (a << 3);
        for (int64_t j = 0; j < 3; j++) s += inv + j * (a & 7);
        k++;
    }
    return s;
}

__attribute__((noinline)) static int64_t bytes_scan(const uint8_t *p, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s = s * 31 + (int64_t)p[i] + (int64_t)p[n - 1 - i] * 2;
    return s;
}

__attribute__((noinline)) static int64_t iv_alias(int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) {
        grid[i] = i * 9;
        s += grid[i / 2];
    }
    return s;
}

__attribute__((noinline)) static int64_t find(const int64_t *p, int64_t n, int64_t key) {
    int64_t i = 0;
    for (;;) {
        if (i >= n) return -1;
        if (p[i] == key) break;
        i++;
    }
    return i;
}

__attribute__((noinline)) static int64_t two_counters(int64_t n) {
    int64_t i = 0, off = 3, s = 0;
    while (i < n) {
        s += grid[(off + i * 5) % 64];
        off += i;
        i++;
    }
    return s + off * 1000 + i;
}

__attribute__((noinline)) static int64_t search2d(int64_t key) {
    int64_t found = -1;
    for (int64_t i = 0; i < 8; i++) {
        int64_t j = 0;
        while (j < 8 && grid[i * 8 + j] != key) j++;
        if (j < 8) {
            found = i * 100 + j;
            break;
        }
    }
    return found;
}

int main(void) {
    for (int64_t i = 0; i < 64; i++) grid[i] = (i * 37) % 23 - 5;
    for (int64_t i = 0; i < 10; i++) pts[i] = (P){i * 5 - 7, 100 - i, (int32_t)(i % 4) - 1, (int32_t)i};
    for (int64_t i = 0; i < 16; i++) text[i] = (uint8_t)(i * 17 + 3);

    show("div_loop zero", div_loop(0, 5, 0));
    show("div_loop", div_loop(4, 100, 7));
    show("rem_loop zero", rem_loop(0, 5, 0));
    show("rem_loop", rem_loop(5, 100, 7));
    show("iv_steps", iv_steps(20));
    show("iv_steps 0", iv_steps(0));
    show("countdown", countdown(17));
    show("countdown 0", countdown(0));
    show("matrix", matrix(8));
    show("traverse", traverse(10, 1000000));
    show("traverse limit", traverse(10, 150));
    show("traverse none", traverse(0, 0));
    show("moving_bound", moving_bound());
    show("narrow_counter", narrow_counter());
    show("invariants", invariants(5, 3, 4));
    show("invariants 0", invariants(5, 3, 0));
    show("bytes_scan", bytes_scan(&text[0], 16));
    show("bytes_scan 1", bytes_scan(&text[3], 1));
    show("iv_alias", iv_alias(20));
    show("find", find(&grid[0], 64, grid[41]));
    show("find none", find(&grid[0], 64, 12345));
    show("find empty", find(&grid[0], 0, 0));
    show("two_counters", two_counters(9));
    show("search2d", search2d(grid[30]));
    show("search2d none", search2d(-999));
    int64_t total = 0;
    for (int64_t i = 0; i < 64; i++) total = total * 7 + grid[i];
    for (int64_t i = 0; i < 10; i++) total = total * 7 + pts[i].y;
    show("total", total);
    return 0;
}
