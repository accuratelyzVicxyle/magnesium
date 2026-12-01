// C reference for tests/cases/vec_maps.mg (build with -fwrapv -ffp-contract=off).
#include <stdint.h>
#include <stdio.h>

static uint64_t seed = 88172645463325252ull;
static uint64_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed; }
static uint64_t h = 1469598103934665603ull;
static void mix(void *pv, int64_t n) { uint8_t *p = pv; for (int64_t i = 0; i < n; i++) h = (h ^ p[i]) * 1099511628211ull; }

static double af64[64], bf64[64], cf64[64];
static float af32[64], bf32[64], cf32[64];
static int64_t ai64[64], bi64[64], ci64[64];
static int32_t ai32[64], bi32[64], ci32[64];
static uint32_t au32[64], cu32[64];
static int16_t ai16[64], bi16[64], ci16[64];
static uint16_t au16[64], cu16[64];
static int8_t ai8[64], ci8[64];
static uint8_t au8[64], bu8[64], cu8[64];

static void refill(void) {
    for (int i = 0; i < 64; i++) {
        af64[i] = ((double)(rnd() % 2001) - 1000.0) / 8.0;
        bf64[i] = ((double)(rnd() % 2001) - 1000.0) / 16.0;
        cf64[i] = 0.5;
        af32[i] = ((float)(rnd() % 2001) - 1000.0f) / 8.0f;
        bf32[i] = ((float)(rnd() % 2001) - 1000.0f) / 4.0f;
        cf32[i] = 0.25f;
        ai64[i] = (int64_t)rnd(); bi64[i] = (int64_t)rnd(); ci64[i] = 3;
        ai32[i] = (int32_t)rnd(); bi32[i] = (int32_t)rnd(); ci32[i] = 3;
        au32[i] = (uint32_t)rnd(); cu32[i] = 5;
        ai16[i] = (int16_t)rnd(); bi16[i] = (int16_t)rnd(); ci16[i] = 3;
        au16[i] = (uint16_t)rnd(); cu16[i] = 9;
        ai8[i] = (int8_t)rnd(); ci8[i] = 1;
        au8[i] = (uint8_t)rnd(); bu8[i] = (uint8_t)rnd(); cu8[i] = 2;
    }
}

static void mix_all(void) {
    mix(af64, 512); mix(bf64, 512); mix(cf64, 512);
    mix(af32, 256); mix(bf32, 256); mix(cf32, 256);
    mix(ai64, 512); mix(ci64, 512);
    mix(ai32, 256); mix(ci32, 256); mix(cu32, 256);
    mix(ai16, 128); mix(ci16, 128); mix(cu16, 128);
    mix(ci8, 64); mix(au8, 64); mix(cu8, 64);
}

#define NI __attribute__((noinline)) static void
NI add_f64(double *c, double *a, double *b, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = a[i] + b[i]; }
NI axpy_f64(double *y, double *x, double k, int64_t n) { for (int64_t i = 0; i < n; i++) y[i] = y[i] + k * x[i]; }
NI neg_f64(double *c, double *a, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = -a[i] / 3.0; }
NI poly_f32(float *c, float *a, float *b, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = (a[i] * 0.5f - b[i]) * a[i] / 4.0f; }
NI copy_f32(float *c, float *a, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = a[i]; }
NI ops_i64(int64_t *c, int64_t *a, int64_t *b, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = ((a[i] + b[i]) ^ (a[i] - 7)) | (int64_t)((uint64_t)b[i] << 3); }
NI fill_i64(int64_t *c, int64_t k, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = k; }
NI mul_i32(int32_t *c, int32_t *a, int32_t *b, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = (int32_t)((uint32_t)a[i] * (uint32_t)b[i] + (uint32_t)(a[i] >> 3) - (uint32_t)~b[i]); }
NI minmax_i32(int32_t *c, int32_t *a, int32_t *b, int64_t n) {
    for (int64_t i = 0; i < n; i++) { int32_t m = a[i]; if (b[i] < m) m = b[i]; if (m < -1000) m = -1000; c[i] = m; }
}
NI rot_u32(uint32_t *c, uint32_t *a, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = (a[i] >> 5) | (a[i] << 27); }
NI ops_i16(int16_t *c, int16_t *a, int16_t *b, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = (int16_t)(a[i] * b[i] - (a[i] >> 2) + (int16_t)((uint16_t)b[i] << 1)); }
NI max_i16(int16_t *c, int16_t *a, int16_t *b, int64_t n) { for (int64_t i = 0; i < n; i++) { int16_t m = a[i]; if (b[i] > m) m = b[i]; c[i] = m; } }
NI shr_u16(uint16_t *c, uint16_t *a, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = (uint16_t)((a[i] >> 3) ^ 4660); }
NI clamp_i8(int8_t *c, int8_t *a, int64_t n) { for (int64_t i = 0; i < n; i++) { int8_t m = a[i]; if (m > 50) m = 50; if (m < -20) m = -20; c[i] = m; } }
NI blend_u8(uint8_t *c, uint8_t *a, uint8_t *b, int64_t n) { for (int64_t i = 0; i < n; i++) { uint8_t m = a[i]; if (b[i] > m) m = b[i]; c[i] = (uint8_t)((uint8_t)(m - b[i]) ^ (uint8_t)(a[i] + 90)); } }
NI invert_u8(uint8_t *c, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = 255 - c[i]; }
NI fill_u8(uint8_t *c, int64_t n) { for (int64_t i = 0; i < n; i++) c[i] = 7; }

int main(void) {
    for (int64_t n = 0; n <= 40; n++) {
        for (int s = 0; s < 3; s++) {
            refill();
            add_f64(&cf64[s], &af64[s + 1], &bf64[0], n);
            axpy_f64(&bf64[s], &af64[0], 1.5, n);
            neg_f64(&af64[0], &bf64[s], n);
            poly_f32(&cf32[s], &af32[0], &bf32[s + 2], n);
            copy_f32(&bf32[1], &af32[s], n);
            ops_i64(&ci64[s], &ai64[0], &bi64[s], n);
            fill_i64(&ai64[s], -5, n);
            mul_i32(&ci32[s], &ai32[1], &bi32[s], n);
            minmax_i32(&ai32[s], &bi32[0], &ci32[s], n);
            rot_u32(&cu32[s], &au32[0], n);
            ops_i16(&ci16[s], &ai16[s], &bi16[0], n);
            max_i16(&ai16[0], &bi16[s], &ci16[1], n);
            shr_u16(&cu16[s], &au16[0], n);
            clamp_i8(&ci8[s], &ai8[0], n);
            blend_u8(&cu8[s], &au8[0], &bu8[s], n);
            invert_u8(&au8[s], n);
            fill_u8(&bu8[s], n);
            mix_all();
        }
        if (n % 10 == 0) printf("n = %lld: %llu\n", (long long)n, (unsigned long long)h);
    }
    for (int d = 0; d < 10; d++) {
        refill();
        add_f64(&af64[10 + d], &af64[10], &bf64[0], 37);
        add_f64(&bf64[10], &bf64[10 + d], &cf64[0], 37);
        copy_f32(&af32[10 + d], &af32[10], 33);
        copy_f32(&bf32[10], &bf32[10 + d], 33);
        mul_i32(&ai32[10 + d], &ai32[10], &bi32[0], 35);
        ops_i16(&ai16[10], &ai16[10 + d], &bi16[10 + d], 40);
        blend_u8(&au8[10 + d], &au8[10], &au8[11], 41);
        blend_u8(&bu8[10], &bu8[10 + d], &bu8[9 + d], 41);
        mix_all();
        printf("overlap %d: %llu\n", d, (unsigned long long)h);
    }
    return 0;
}
