#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>

#define N 4096
#define REPS 500000

__attribute__((noinline)) static int32_t dot(const int32_t *a, const int32_t *b, int64_t n) {
    uint32_t s = 0;
    for (int64_t i = 0; i < n; i++) s += (uint32_t)a[i] * (uint32_t)b[i];
    return (int32_t)s;
}

int main(void) {
    int32_t *a = malloc(N * sizeof(int32_t)), *b = malloc(N * sizeof(int32_t));
    uint32_t seed = 12345;
    for (int64_t i = 0; i < N; i++) {
        seed = seed * 1103515245u + 12345u;
        a[i] = (int32_t)(seed >> 16) - 16384;
        seed = seed * 1103515245u + 12345u;
        b[i] = (int32_t)(seed >> 16) - 16384;
    }
    int64_t total = 0;
    for (int64_t r = 0; r < REPS; r++) {
        a[r % N] += 1;
        total += dot(a, b, N);
    }
    printf("%lld\n", (long long)total);
    free(a); free(b);
    return 0;
}
