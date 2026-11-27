#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#define SIZE 1600
#define MAX_ITER 200

static bool escapes(double cr, double ci) {
    double zr = 0.0, zi = 0.0;
    for (int64_t i = 0; i < MAX_ITER; i++) {
        double zr2 = zr * zr, zi2 = zi * zi;
        if (zr2 + zi2 > 4.0) return true;
        zi = 2.0 * zr * zi + ci;
        zr = zr2 - zi2 + cr;
    }
    return false;
}

int main(void) {
    int64_t inside = 0;
    for (int64_t y = 0; y < SIZE; y++) {
        double ci = 2.0 * (double)y / (double)SIZE - 1.0;
        for (int64_t x = 0; x < SIZE; x++) {
            double cr = 3.0 * (double)x / (double)SIZE - 2.0;
            if (!escapes(cr, ci)) inside++;
        }
    }
    printf("%lld\n", (long long)inside);
    return 0;
}
