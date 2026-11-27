#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define N 900

static void fill(double *m, double seed) {
    for (int64_t i = 0; i < N; i++)
        for (int64_t j = 0; j < N; j++)
            m[i * N + j] = seed * (double)((i * 7 + j * 13) % 100) / 100.0;
}

static void multiply(const double *a, const double *b, double *c) {
    for (int64_t i = 0; i < N; i++)
        for (int64_t k = 0; k < N; k++) {
            double aik = a[i * N + k];
            for (int64_t j = 0; j < N; j++) c[i * N + j] += aik * b[k * N + j];
        }
}

int main(void) {
    size_t bytes = (size_t)N * N * sizeof(double);
    double *a = malloc(bytes), *b = malloc(bytes), *c = calloc(1, bytes);
    fill(a, 1.0);
    fill(b, 2.0);
    multiply(a, b, c);
    double trace = 0.0;
    for (int64_t i = 0; i < N; i++) trace += c[i * N + i];
    printf("%.6f\n", trace);
    free(a);
    free(b);
    free(c);
    return 0;
}
