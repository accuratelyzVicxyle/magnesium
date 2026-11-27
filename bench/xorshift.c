#include <stdint.h>
#include <stdio.h>

int main(void) {
    uint64_t x = 88172645463325252ull, sum = 0;
    for (int64_t i = 0; i < 1000000000; i++) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        sum += x & 0xff;
    }
    printf("%llu\n", (unsigned long long)sum);
    return 0;
}
