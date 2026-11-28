#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define CAP 262144
#define KEYS 150000
#define LOOKUPS 6000000

typedef struct {
    uint64_t *keys;
    int64_t *vals;
    uint64_t mask;
    int64_t len;
} Table;

static uint64_t fnv1a(const uint8_t *p, int64_t n) {
    uint64_t h = 14695981039346656037ULL;
    for (int64_t i = 0; i < n; i++) h = (h ^ p[i]) * 1099511628211ULL;
    return h;
}

static uint64_t mix64(uint64_t h) {
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccdULL;
    h ^= h >> 33;
    h *= 0xc4ceb9fe1a85ec53ULL;
    h ^= h >> 33;
    return h;
}

static uint64_t hash_key(uint64_t key, int bytewise) {
    if (bytewise) {
        uint64_t k = key;
        return fnv1a((const uint8_t *)&k, 8);
    }
    return mix64(key);
}

static void put(Table *self, uint64_t key, int64_t val, int bytewise) {
    uint64_t i = hash_key(key, bytewise) & self->mask;
    while (self->keys[i] != 0) {
        if (self->keys[i] == key) {
            self->vals[i] += val;
            return;
        }
        i = (i + 1) & self->mask;
    }
    self->keys[i] = key;
    self->vals[i] = val;
    self->len++;
}

static int64_t get(Table *self, uint64_t key, int bytewise) {
    uint64_t i = hash_key(key, bytewise) & self->mask;
    while (self->keys[i] != 0) {
        if (self->keys[i] == key) return self->vals[i];
        i = (i + 1) & self->mask;
    }
    return -1;
}

static uint64_t next_key(uint64_t *state) {
    uint64_t x = *state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *state = x;
    return (x >> 20) | 1;
}

static int64_t run(int bytewise) {
    Table t;
    t.keys = calloc(CAP, 8);
    t.vals = calloc(CAP, 8);
    t.mask = CAP - 1;
    t.len = 0;
    uint64_t rng = 88172645463325252ULL;
    for (int64_t i = 0; i < KEYS; i++) put(&t, next_key(&rng) % 400000 + 1, i, bytewise);
    int64_t sum = 0, hits = 0;
    rng = 1234567;
    for (int64_t i = 0; i < LOOKUPS; i++) {
        int64_t v = get(&t, next_key(&rng) % 800000 + 1, bytewise);
        if (v >= 0) {
            hits++;
            sum += v & 0xffff;
        }
    }
    int64_t len = t.len;
    free(t.keys);
    free(t.vals);
    return sum + hits * 1000 + len;
}

int main(void) {
    printf("%lld\n", (long long)run(1));
    printf("%lld\n", (long long)run(0));
    return 0;
}
