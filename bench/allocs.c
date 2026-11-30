// Allocation: the same mix as allocs.mg, with the C library's malloc, realloc and free.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define SLOTS 8192
#define STEPS 6000000

static uint64_t rng = 0x2545f4914f6cdd1dull;

static uint64_t next(void) {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

static int64_t pick_size(void) {
    int64_t r = (int64_t)(next() % 100);
    int64_t x = (int64_t)(next() >> 20);
    if (r < 60) return 8 + x % 57;
    if (r < 85) return 64 + x % 449;
    if (r < 97) return 512 + x % 3585;
    return 4096 + x % 61441;
}

int main(void) {
    static uint8_t *ptrs[SLOTS];
    static int64_t sizes[SLOTS];
    uint64_t sum = 0;
    for (int64_t step = 0; step < STEPS; step++) {
        int64_t i = (int64_t)((next() >> 7) % SLOTS);
        uint8_t *p = ptrs[i];
        if (p) {
            int64_t n = sizes[i];
            sum += (uint64_t)p[0] + (uint64_t)p[n - 1] * 3;
            if (next() % 8 == 0) {
                int64_t m = n + n / 2 + 1;
                uint8_t *q = realloc(p, (size_t)m);
                if (q[0] != (uint8_t)(i & 255)) sum += 1000000;
                q[m - 1] = (uint8_t)(m & 255);
                ptrs[i] = q;
                sizes[i] = m;
                continue;
            }
            free(p);
            ptrs[i] = NULL;
        } else {
            int64_t n = pick_size();
            uint8_t *q = malloc((size_t)n);
            q[0] = (uint8_t)(i & 255);
            q[n - 1] = (uint8_t)(n & 255);
            ptrs[i] = q;
            sizes[i] = n;
        }
    }
    int64_t live = 0;
    for (int64_t i = 0; i < SLOTS; i++)
        if (ptrs[i]) {
            live++;
            free(ptrs[i]);
        }
    printf("%llu %lld\n", (unsigned long long)sum, (long long)live);
    return 0;
}
