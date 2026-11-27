#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>

#define N 100000000

int main(void) {
    uint8_t *sieve = calloc(1, N + 1);
    for (int64_t i = 2; i * i <= N; i++) {
        if (sieve[i] == 0) {
            for (int64_t j = i * i; j <= N; j += i) sieve[j] = 1;
        }
    }
    int64_t count = 0;
    for (int64_t k = 2; k < N + 1; k++) {
        if (sieve[k] == 0) count++;
    }
    printf("%lld\n", (long long)count);
    free(sieve);
    return 0;
}
