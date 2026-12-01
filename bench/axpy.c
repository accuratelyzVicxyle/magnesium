#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>

#define N 4000
#define REPS 480000

__attribute__((noinline)) static void axpy(double *y, double *x, double a, int64_t n) {
    for (int64_t i = 0; i < n; i++) y[i] = y[i] + a * x[i];
}

static double if_odd(int64_t r) { return r % 2 == 1 ? -0.5 : 0.5000001; }

int main(void) {
    double *x = malloc(N * sizeof(double)), *y = malloc(N * sizeof(double));
    for (int64_t i = 0; i < N; i++) { x[i] = (double)(i % 17) * 0.25; y[i] = (double)(i % 5); }
    for (int64_t r = 0; r < REPS; r++) axpy(y, x, if_odd(r), N);
    double s = 0.0;
    for (int64_t i = 0; i < N; i++) s += y[i];
    printf("%.3f\n", s);
    free(x); free(y);
    return 0;
}
