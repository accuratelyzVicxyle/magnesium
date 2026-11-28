#include <stdint.h>
#include <stdio.h>

#define N 60000000

typedef struct { int64_t x, y; } V2;

static int64_t imin(int64_t a, int64_t b) { return a < b ? a : b; }
static int64_t imax(int64_t a, int64_t b) { return a > b ? a : b; }
static int64_t clamp(int64_t x, int64_t lo, int64_t hi) { return imin(imax(x, lo), hi); }
static int64_t iabs(int64_t x) { return x < 0 ? -x : x; }
static int64_t sq(int64_t x) { return x * x; }
static int is_even(int64_t x) { return (x & 1) == 0; }
static int64_t low_bits(uint64_t x, uint64_t n) { return (int64_t)(x & ((1ULL << n) - 1)); }

static uint64_t rng_next(uint64_t x) {
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return x;
}

static int64_t dot(const V2 *self, const V2 *o) { return self->x * o->x + self->y * o->y; }

static void add_scaled(V2 *self, const V2 *o, int64_t k) {
    self->x = clamp(self->x + o->x * k, -1000, 1000);
    self->y = clamp(self->y + o->y * k, -1000, 1000);
}

static int64_t manhattan(const V2 *self) { return iabs(self->x) + iabs(self->y); }

int main(void) {
    uint64_t rng = 88172645463325252ULL;
    V2 v = {3, -7}, w = {-2, 5};
    int64_t acc = 0;
    for (int64_t i = 0; i < N; i++) {
        rng = rng_next(rng);
        int64_t a = low_bits(rng, 10) - 512;
        int64_t b = low_bits(rng >> 10, 10) - 512;
        acc += clamp(a * 3, -700, 700) + iabs(b) - imin(a, b);
        if (is_even(a)) add_scaled(&v, &w, 1);
        else add_scaled(&w, &v, -1);
        acc += dot(&v, &w) & 0xff;
        acc += sq(imax(a, b) & 15) + manhattan(&v);
    }
    printf("%lld %lld %lld %lld %lld\n", (long long)acc, (long long)v.x, (long long)v.y, (long long)w.x, (long long)w.y);
    return 0;
}
