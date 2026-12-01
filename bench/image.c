#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>

#define W 1024
#define H 1024
#define REPS 700

__attribute__((noinline)) static void lighten(uint8_t *d, const uint8_t *a, const uint8_t *b, int64_t n) {
    for (int64_t i = 0; i < n; i++) { uint8_t m = a[i]; if (b[i] > m) m = b[i]; d[i] = m; }
}
__attribute__((noinline)) static void darken_invert(uint8_t *d, const uint8_t *a, int64_t n) {
    for (int64_t i = 0; i < n; i++) { uint8_t m = (uint8_t)(255 - a[i]); if (d[i] < m) m = d[i]; d[i] = m; }
}
__attribute__((noinline)) static void clamp(uint8_t *d, uint8_t lo, uint8_t hi, int64_t n) {
    for (int64_t i = 0; i < n; i++) { uint8_t m = d[i]; if (m < lo) m = lo; if (m > hi) m = hi; d[i] = m; }
}
__attribute__((noinline)) static uint64_t checksum(const uint8_t *d, int64_t n) {
    uint64_t s = 0;
    for (int64_t i = 0; i < n; i++) s ^= d[i];
    return s;
}

int main(void) {
    int64_t n = W * H;
    uint8_t *a = malloc(n), *b = malloc(n), *c = malloc(n);
    for (int64_t i = 0; i < n; i++) {
        a[i] = (uint8_t)((i % W) * 255 / W);
        b[i] = (uint8_t)((i / W) * 3 % 256);
        c[i] = 0;
    }
    uint64_t sum = 0;
    for (int64_t r = 0; r < REPS; r++) {
        a[r] = (uint8_t)r;
        lighten(c, a, b, n);
        darken_invert(c, b, n);
        clamp(c, 16, 235, n);
        sum = sum * 31 + checksum(c, n);
    }
    printf("%llu\n", (unsigned long long)sum);
    free(a); free(b); free(c);
    return 0;
}
