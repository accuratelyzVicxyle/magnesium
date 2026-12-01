// C reference for tests/cases/vec_alias.mg (build with -fwrapv).
#include <stdint.h>
#include <stdio.h>

static int32_t buf[128];
static uint8_t bb[128];
static uint64_t h = 1469598103934665603ull;
static void reset(void) { for (int64_t i = 0; i < 128; i++) { buf[i] = (int32_t)(i * 7919 % 1000) - 500; bb[i] = (uint8_t)(i * 31 + 5); } }
static void mix(void) { for (int i = 0; i < 128; i++) { h = (h ^ (uint64_t)(int64_t)buf[i]) * 1099511628211ull; h = (h ^ bb[i]) * 1099511628211ull; } }

#define NI __attribute__((noinline)) static void
NI behind1(int32_t *p, int64_t n) { for (int64_t i = 0; i < n; i++) p[i + 1] = p[i] + 3; }
NI behind3(int32_t *p, int64_t n) { for (int64_t i = 0; i < n; i++) p[i + 3] = (int32_t)((uint32_t)p[i] * 2); }
NI behind4(int32_t *p, int64_t n) { for (int64_t i = 0; i < n; i++) p[i + 4] = p[i] - 1; }
NI behind8(int32_t *p, int64_t n) { for (int64_t i = 0; i < n; i++) p[i + 8] = p[i] ^ 5; }
NI ahead1(int32_t *p, int64_t n) { for (int64_t i = 0; i < n; i++) p[i] = p[i + 1] + 3; }
NI ahead5(int32_t *p, int64_t n) { for (int64_t i = 0; i < n; i++) p[i] = p[i + 5] - p[i]; }
NI bytes_behind(uint8_t *p, int64_t n) { for (int64_t i = 1; i < n; i++) p[i] = (uint8_t)(p[i - 1] + 1); }
NI bytes_behind16(uint8_t *p, int64_t n) { for (int64_t i = 16; i < n; i++) p[i] = p[i - 16] ^ p[i]; }
NI two_stores(int32_t *p, int64_t n) { for (int64_t i = 0; i < n; i++) { p[i] = 1; p[i + 2] = 2; } }
NI load_first(int32_t *d, int32_t *a, int64_t n) { for (int64_t i = 0; i < n; i++) d[i] = (int32_t)((uint32_t)a[i] * 3 + 1); }
NI store_first(int32_t *d, int32_t *a, int32_t *b, int64_t n) { for (int64_t i = 0; i < n; i++) { d[i] = b[i] + 1; a[i] = a[i] - d[i]; } }
NI store_twice(uint8_t *d, uint8_t *e, int64_t n) { for (int64_t i = 0; i < n; i++) { d[i] = 9; e[i] = (uint8_t)(d[i] + 1); } }

int main(void) {
    reset(); behind1(&buf[2], 70); mix();
    reset(); behind3(&buf[2], 70); mix();
    reset(); behind4(&buf[2], 70); mix();
    reset(); behind8(&buf[2], 70); mix();
    reset(); ahead1(&buf[2], 70); mix();
    reset(); ahead5(&buf[2], 70); mix();
    reset(); bytes_behind(&bb[3], 90); mix();
    reset(); bytes_behind16(&bb[3], 90); mix();
    reset(); two_stores(&buf[1], 71); mix();
    printf("constant distances: %llu\n", (unsigned long long)h);
    for (int d = -20; d <= 20; d++) {
        reset(); load_first(&buf[40], &buf[40 + d], 37); mix();
        reset(); store_first(&buf[40], &buf[40 + d], &buf[30], 41); mix();
        reset(); store_first(&buf[40], &buf[50], &buf[40 + d], 41); mix();
        reset(); store_twice(&bb[40], &bb[40 + d], 45); mix();
        if (d % 5 == 0) printf("distance %d: %llu\n", d, (unsigned long long)h);
    }
    return 0;
}
