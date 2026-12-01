// C reference for tests/cases/vec_reduce.mg (build with -fwrapv -ffp-contract=off).
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static uint64_t seed = 2463534242ull;
static uint64_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed; }
static uint64_t h = 1469598103934665603ull;
static void mixv(uint64_t v) { h = (h ^ v) * 1099511628211ull; }

static int64_t a64[64], b64[64];
static int32_t a32[64], b32[64], c32[64];
static int16_t a16[64];
static uint16_t u16s[64];
static uint8_t a8[64];
static int8_t s8[64];
static double f64s[64];
static uint64_t u64s[64];

static void refill(void) {
    for (int i = 0; i < 64; i++) {
        a64[i] = (int64_t)rnd(); b64[i] = (int64_t)(rnd() % 1000) - 500;
        a32[i] = (int32_t)rnd(); b32[i] = (int32_t)rnd(); c32[i] = 0;
        a16[i] = (int16_t)rnd(); u16s[i] = (uint16_t)rnd();
        a8[i] = (uint8_t)rnd(); s8[i] = (int8_t)rnd();
        f64s[i] = ((double)(rnd() % 2001) - 1000.0) / 3.0;
        u64s[i] = rnd();
    }
}

#define NI __attribute__((noinline)) static
NI int64_t sum_i64(int64_t *x, int64_t n) { uint64_t s = 0; for (int64_t i = 0; i < n; i++) s += (uint64_t)x[i]; return (int64_t)s; }
NI int64_t diff_i64(int64_t *a, int64_t *b, int64_t n) { uint64_t s = 77; for (int64_t i = 0; i < n; i++) s -= (uint64_t)a[i] - (uint64_t)b[i]; return (int64_t)s; }
NI int32_t sum_i32(int32_t *a, int64_t n) { uint32_t s = 5; for (int64_t i = 0; i < n; i++) s += (uint32_t)a[i]; return (int32_t)s; }
NI int32_t dot_i32(int32_t *a, int32_t *b, int64_t n) { uint32_t s = 0; for (int64_t i = 0; i < n; i++) s += (uint32_t)a[i] * (uint32_t)b[i]; return (int32_t)s; }
NI uint8_t sum_u8(uint8_t *a, int64_t n) { uint8_t s = 0; for (int64_t i = 0; i < n; i++) s += a[i]; return s; }
NI uint64_t xor_u64(uint64_t *a, int64_t n) { uint64_t s = 1; for (int64_t i = 0; i < n; i++) s ^= a[i]; return s; }
NI uint16_t or_u16(uint16_t *a, int64_t n) { uint16_t s = 0; for (int64_t i = 0; i < n; i++) s |= a[i]; return s; }
NI int32_t and_i32(int32_t *a, int64_t n) { int32_t s = -1; for (int64_t i = 0; i < n; i++) s &= a[i] | 65536; return s; }
NI int64_t xor_i8_wide(int8_t *a, int64_t n) { int64_t s = 0; for (int64_t i = 0; i < n; i++) s ^= (int64_t)a[i]; return s; }
NI int32_t min_i32(int32_t *a, int64_t n) { int32_t m = 2147483647; for (int64_t i = 0; i < n; i++) if (a[i] < m) m = a[i]; return m; }
NI uint8_t max_u8(uint8_t *a, int64_t n) { uint8_t m = 3; for (int64_t i = 0; i < n; i++) if (a[i] > m) m = a[i]; return m; }
NI int16_t min_i16(int16_t *a, int64_t n) { int16_t m = 0; for (int64_t i = 0; i < n; i++) if (a[i] <= m) m = a[i]; return m; }
NI int8_t max_i8(int8_t *a, int64_t n) { int8_t m = -128; for (int64_t i = 0; i < n; i++) if (a[i] > m) m = a[i]; return m; }
NI int64_t max_i64(int64_t *a, int64_t n) { int64_t m = 0; for (int64_t i = 0; i < n; i++) if (a[i] > m) m = a[i]; return m; }
NI int32_t map_and_sum(int32_t *c, int32_t *a, int64_t n) { uint32_t s = 0; for (int64_t i = 0; i < n; i++) { c[i] = (int32_t)((uint32_t)a[i] + 1); s += (uint32_t)a[i]; } return (int32_t)s; }
NI double sum_f64(double *a, int64_t n) { double s = 0.0; for (int64_t i = 0; i < n; i++) s += a[i]; return s; }
NI int64_t sum_i32_wide(int32_t *a, int64_t n) { int64_t s = 0; for (int64_t i = 0; i < n; i++) s += a[i]; return s; }

int main(void) {
    for (int64_t n = 0; n <= 40; n++) {
        for (int o = 0; o < 3; o++) {
            refill();
            mixv((uint64_t)sum_i64(&a64[o], n));
            mixv((uint64_t)diff_i64(&a64[o], &b64[0], n));
            mixv((uint64_t)(int64_t)sum_i32(&a32[o], n));
            mixv((uint64_t)(int64_t)dot_i32(&a32[0], &b32[o], n));
            mixv((uint64_t)sum_u8(&a8[o], n));
            mixv(xor_u64(&u64s[o], n));
            mixv((uint64_t)or_u16(&u16s[o], n));
            mixv((uint64_t)(int64_t)and_i32(&b32[o], n));
            mixv((uint64_t)xor_i8_wide(&s8[o], n));
            mixv((uint64_t)(int64_t)min_i32(&a32[o], n));
            mixv((uint64_t)max_u8(&a8[o], n));
            mixv((uint64_t)(int64_t)min_i16(&a16[o], n));
            mixv((uint64_t)(int64_t)max_i8(&s8[o], n));
            mixv((uint64_t)max_i64(&b64[o], n));
            mixv((uint64_t)(int64_t)map_and_sum(&c32[o], &a32[0], n));
            for (int i = 0; i < 64; i++) mixv((uint64_t)(int64_t)c32[i]);
            double f = sum_f64(&f64s[o], n);
            uint64_t fb; memcpy(&fb, &f, 8); mixv(fb);
            mixv((uint64_t)sum_i32_wide(&a32[o], n));
        }
        if (n % 8 == 0) printf("n = %lld: %llu\n", (long long)n, (unsigned long long)h);
    }
    printf("%llu\n", (unsigned long long)h);
    printf("%d %d %d %d\n", dot_i32(&a32[0], &b32[0], 40), min_i16(&a16[0], 40), max_u8(&a8[0], 40), sum_u8(&a8[0], 40));
    return 0;
}
