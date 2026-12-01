#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>

#define N 16384
#define REPS 120000

__attribute__((noinline)) static void shade(float *out, const float *x, const float *y, float gain, int64_t n) {
    for (int64_t i = 0; i < n; i++) out[i] = (x[i] * gain - y[i]) * (x[i] + 0.5f) / 4.0f;
}

int main(void) {
    float *x = malloc(N * sizeof(float)), *y = malloc(N * sizeof(float)), *o = malloc(N * sizeof(float));
    for (int64_t i = 0; i < N; i++) { x[i] = (float)(i % 101) / 101.0f; y[i] = (float)(i % 37) / 74.0f; }
    double s = 0.0;
    for (int64_t r = 0; r < REPS; r++) {
        shade(o, x, y, 1.0f + (float)(r % 3), N);
        s += (double)o[r % N];
    }
    printf("%.4f\n", s);
    free(x); free(y); free(o);
    return 0;
}
