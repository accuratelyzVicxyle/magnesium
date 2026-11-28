#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define MIN_DEPTH 4
#define MAX_DEPTH 20

typedef struct Node { struct Node *left, *right; int64_t val; } Node;

static Node *arena;
static int64_t arena_used;

static Node *node_new(Node *left, Node *right, int64_t val) {
    Node *n = arena + arena_used;
    arena_used++;
    n->left = left;
    n->right = right;
    n->val = val;
    return n;
}

static Node *build(int64_t depth, int64_t val) {
    if (depth == 0) return node_new(NULL, NULL, val);
    Node *l = build(depth - 1, 2 * val);
    Node *r = build(depth - 1, 2 * val + 1);
    return node_new(l, r, val);
}

static int64_t check(const Node *n) {
    if (n->left == NULL) return n->val & 7;
    int64_t l = check(n->left);
    return (n->val & 7) + l - check(n->right);
}

static int64_t height(const Node *n) {
    if (n == NULL) return 0;
    int64_t l = height(n->left);
    int64_t r = height(n->right);
    return l > r ? l + 1 : r + 1;
}

static void mirror(Node *n) {
    if (n == NULL) return;
    Node *t = n->left;
    n->left = n->right;
    n->right = t;
    mirror(n->left);
    mirror(n->right);
}

int main(void) {
    arena = malloc(((2 << MAX_DEPTH) + 8) * sizeof(Node));
    int64_t total = 0;
    for (int64_t depth = MIN_DEPTH; depth <= MAX_DEPTH; depth += 4) {
        int64_t iterations = (int64_t)1 << (MAX_DEPTH - depth + MIN_DEPTH - 1);
        int64_t sum = 0;
        for (int64_t i = 0; i < iterations; i++) {
            arena_used = 0;
            Node *t = build(depth, i);
            sum += check(t);
            if ((i & 15) == 0) {
                mirror(t);
                sum += check(t) + height(t);
            }
        }
        printf("%lld trees of depth %lld check: %lld\n", (long long)iterations, (long long)depth, (long long)sum);
        total += sum;
    }
    printf("%lld\n", (long long)total);
    free(arena);
    return 0;
}
