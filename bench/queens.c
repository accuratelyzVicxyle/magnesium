#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#define SIZE 12

static bool cols[SIZE], diag_down[2 * SIZE], diag_up[2 * SIZE];
static int64_t placed[SIZE];
static int64_t first_sum;

static int64_t solve(int64_t row) {
    if (row == SIZE) {
        first_sum += placed[0] * 3 + placed[SIZE - 1];
        return 1;
    }
    int64_t count = 0;
    for (int64_t c = 0; c < SIZE; c++) {
        int64_t d = row - c + SIZE, u = row + c;
        if (!cols[c] && !diag_down[d] && !diag_up[u]) {
            cols[c] = true;
            diag_down[d] = true;
            diag_up[u] = true;
            placed[row] = c;
            count += solve(row + 1);
            cols[c] = false;
            diag_down[d] = false;
            diag_up[u] = false;
        }
    }
    return count;
}

int main(void) {
    int64_t total = 0;
    for (int round = 0; round < 12; round++) total += solve(0);
    printf("%lld %lld\n", (long long)total, (long long)first_sum);
    return 0;
}
