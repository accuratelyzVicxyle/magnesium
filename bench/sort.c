#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define N 3000000
#define HEAP_N 1200000

static void insertion_sort(int64_t *a, int64_t lo, int64_t hi) {
    for (int64_t i = lo + 1; i <= hi; i++) {
        int64_t v = a[i];
        int64_t j = i - 1;
        while (j >= lo && a[j] > v) {
            a[j + 1] = a[j];
            j--;
        }
        a[j + 1] = v;
    }
}

static void quick_sort(int64_t *a, int64_t lo, int64_t hi) {
    while (hi - lo > 12) {
        int64_t mid = lo + (hi - lo) / 2, t;
        if (a[mid] < a[lo]) { t = a[mid]; a[mid] = a[lo]; a[lo] = t; }
        if (a[hi] < a[lo]) { t = a[hi]; a[hi] = a[lo]; a[lo] = t; }
        if (a[hi] < a[mid]) { t = a[hi]; a[hi] = a[mid]; a[mid] = t; }
        int64_t pivot = a[mid];
        int64_t i = lo, j = hi;
        while (i <= j) {
            while (a[i] < pivot) i++;
            while (a[j] > pivot) j--;
            if (i <= j) {
                t = a[i];
                a[i] = a[j];
                a[j] = t;
                i++;
                j--;
            }
        }
        if (j - lo < hi - i) {
            quick_sort(a, lo, j);
            lo = i;
        } else {
            quick_sort(a, i, hi);
            hi = j;
        }
    }
    insertion_sort(a, lo, hi);
}

static void sift_down(int64_t *a, int64_t start, int64_t end) {
    int64_t root = start;
    for (;;) {
        int64_t child = 2 * root + 1;
        if (child > end) break;
        if (child + 1 <= end && a[child] < a[child + 1]) child++;
        if (a[root] >= a[child]) break;
        int64_t t = a[root];
        a[root] = a[child];
        a[child] = t;
        root = child;
    }
}

static void heap_sort(int64_t *a, int64_t n) {
    for (int64_t start = (n - 2) / 2; start >= 0; start--) sift_down(a, start, n - 1);
    for (int64_t end = n - 1; end > 0;) {
        int64_t t = a[end];
        a[end] = a[0];
        a[0] = t;
        end--;
        sift_down(a, 0, end);
    }
}

static void fill(int64_t *a, int64_t n, uint64_t x) {
    for (int64_t i = 0; i < n; i++) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        a[i] = (int64_t)(x >> 16);
    }
}

static uint64_t digest(const int64_t *a, int64_t n) {
    uint64_t h = 0;
    int sorted = 1;
    for (int64_t i = 0; i < n; i++) {
        h = h * 31 + (uint64_t)a[i];
        if (i > 0 && a[i - 1] > a[i]) sorted = 0;
    }
    if (!sorted) printf("NOT SORTED\n");
    return h;
}

int main(void) {
    int64_t *a = malloc(N * 8);
    int64_t *b = malloc(HEAP_N * 8);
    fill(a, N, 88172645463325252ULL);
    fill(b, HEAP_N, 2463534242ULL);
    quick_sort(a, 0, N - 1);
    heap_sort(b, HEAP_N);
    uint64_t da = digest(a, N), db = digest(b, HEAP_N);
    printf("%llu %llu\n", (unsigned long long)da, (unsigned long long)db);
    printf("%lld %lld %lld %lld\n", (long long)a[0], (long long)a[N / 2], (long long)a[N - 1], (long long)b[HEAP_N / 3]);
    free(a);
    free(b);
    return 0;
}
