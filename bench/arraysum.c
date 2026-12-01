#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>

#define N 8192
#define REPS 500000

__attribute__((noinline)) static int64_t total(const int64_t *xs, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += xs[i];
    return s;
}

int main(void) {
    int64_t *a = malloc(N * sizeof(int64_t));
    for (int64_t i = 0; i < N; i++) a[i] = (i * 2654435761LL) % 1000003 - 500000;
    int64_t acc = 0;
    for (int64_t r = 0; r < REPS; r++) {
        a[(r * 7) % N] += r;
        acc ^= total(a, N) + r;
    }
    printf("%lld\n", (long long)acc);
    free(a);
    return 0;
}
