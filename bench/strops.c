#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SIZE 4000000
#define ROUNDS 16

static int64_t hist[256];

static void fill_text(uint8_t *buf, int64_t n) {
    uint64_t seed = 12345;
    int64_t i = 0;
    while (i < n) {
        seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
        int64_t len = (int64_t)((seed >> 33) % 9) + 1;
        int64_t k = 0;
        while (k < len && i < n) {
            seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
            buf[i] = (uint8_t)((seed >> 40) % 26) + 'a';
            i++;
            k++;
        }
        if (i < n) {
            if ((seed >> 20) % 11 == 0) buf[i] = '\n';
            else buf[i] = ' ';
            i++;
        }
    }
    buf[n] = 0;
}

static int64_t count_words(const uint8_t *s) {
    int64_t words = 0;
    int in_word = 0;
    for (int64_t i = 0; s[i] != 0; i++) {
        uint8_t c = s[i];
        if (c == ' ' || c == '\n' || c == '\t') {
            in_word = 0;
        } else if (!in_word) {
            in_word = 1;
            words++;
        }
    }
    return words;
}

static int64_t count_lines(const uint8_t *s, int64_t n) {
    int64_t lines = 0;
    for (int64_t i = 0; i < n; i++)
        if (s[i] == '\n') lines++;
    return lines;
}

static void histogram(const uint8_t *s, int64_t n) {
    for (int64_t i = 0; i < n; i++) hist[s[i]]++;
}

static void swap_case(uint8_t *s, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        uint8_t c = s[i];
        if (c >= 'a' && c <= 'z') s[i] = (uint8_t)(c - 32);
        else if (c >= 'A' && c <= 'Z') s[i] = (uint8_t)(c + 32);
    }
}

static int64_t count_matches(const uint8_t *s, int64_t n, const char *pat) {
    int64_t m = (int64_t)strlen(pat);
    int64_t found = 0;
    for (int64_t i = 0; i + m <= n; i++) {
        int64_t k = 0;
        while (k < m && s[i + k] == (uint8_t)pat[k]) k++;
        if (k == m) found++;
    }
    return found;
}

static uint64_t checksum(const uint8_t *s, int64_t n) {
    uint64_t h = 14695981039346656037ULL;
    for (int64_t i = 0; i < n; i++) h = (h ^ s[i]) * 1099511628211ULL;
    return h;
}

int main(void) {
    uint8_t *buf = malloc(SIZE + 1);
    fill_text(buf, SIZE);
    int64_t words = 0, lines = 0, matches = 0;
    uint64_t h = 0;
    for (int r = 0; r < ROUNDS; r++) {
        words += count_words(buf);
        lines += count_lines(buf, SIZE);
        histogram(buf, SIZE);
        matches += count_matches(buf, SIZE, "the") + count_matches(buf, SIZE, "QU");
        h ^= checksum(buf, SIZE);
        swap_case(buf, SIZE);
    }
    printf("%lld %lld %lld %llu\n", (long long)words, (long long)lines, (long long)matches, (unsigned long long)h);
    printf("%lld %lld %lld\n", (long long)hist['a'], (long long)hist['Z'], (long long)hist[' ']);
    free(buf);
    return 0;
}
