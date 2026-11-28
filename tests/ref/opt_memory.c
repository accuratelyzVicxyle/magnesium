// C reference for tests/cases/opt_memory.mg (build with -fwrapv -fno-strict-aliasing).
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { int64_t a; int32_t b; uint8_t c; uint16_t d; int64_t e; } Rec;
typedef struct Node { struct Node *next; int64_t val; } Node;

static Rec recs[8];
static int64_t words[16];
static uint8_t bytes[32];
static int64_t counter;
static int64_t *gptr;

static void show(const char *name, int64_t v) { printf("%s %lld\n", name, (long long)v); }

__attribute__((noinline)) static int64_t two_ptrs(Rec *p, Rec *q) {
    p->a = 10;
    q->a = 20;
    int64_t x = p->a;
    q->e = 7;
    p->e = p->e + x;
    return p->a * 1000 + q->e;
}

__attribute__((noinline)) static int64_t fields(int64_t i, int64_t j) {
    Rec *p = &recs[i], *q = &recs[j];
    p->a = 1;
    q->e = 2;
    p->a += q->e;
    q->a = 50;
    return p->a + q->e * 100;
}

__attribute__((noinline)) static int64_t views(int64_t k) {
    words[k] = 0x1122334455667788;
    uint8_t *b = (uint8_t *)&words[k];
    b[2] = 0xAA;
    int64_t lo = words[k];
    int32_t *h = (int32_t *)&words[k];
    h[1] = -2;
    uint16_t *w16 = (uint16_t *)&words[k];
    int64_t mid = w16[1];
    return (lo >> 8) + words[k] + mid;
}

__attribute__((noinline)) static int64_t narrow(int64_t v) {
    int64_t acc = 0;
    bytes[0] = (uint8_t)v;
    acc += bytes[0];
    int8_t *sb = (int8_t *)&bytes[0];
    acc = acc * 3 + sb[0];
    Rec *r = &recs[1];
    r->d = (uint16_t)v;
    acc = acc * 3 + r->d;
    r->b = (int32_t)v;
    acc = acc * 3 + r->b;
    uint32_t *ub = (uint32_t *)&r->b;
    acc = acc * 3 + ub[0];
    r->c = (uint8_t)(v >> 3);
    r->c += 200;
    acc = acc * 3 + r->c;
    return acc;
}

__attribute__((noinline)) static void bump(void) { counter += 1; words[3] += 5; }
__attribute__((noinline)) static void poke(int64_t *p) { *p = *p * 2 + 1; }

__attribute__((noinline)) static int64_t across_calls(void) {
    counter = 4;
    words[3] = 100;
    int64_t a = counter;
    bump();
    int64_t b = counter;
    int64_t local = 9;
    poke(&local);
    int64_t c = local;
    gptr = &words[3];
    poke(gptr);
    return a * 1000000 + b * 10000 + c * 100 + words[3];
}

__attribute__((noinline)) static int64_t loop_invariant(Rec *p, Rec *q, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) {
        s += p->a;
        q->a += 1;
        s += p->e;
    }
    return s;
}

__attribute__((noinline)) static int64_t guarded(Rec *p, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) {
        if (p != NULL) s += p->a;
        s += i;
    }
    return s;
}

__attribute__((noinline)) static int64_t zero_trip(Rec *p, int64_t n) {
    int64_t s = 5, i = 0;
    while (i < n) {
        s += p->e;
        i++;
    }
    return s;
}

__attribute__((noinline)) static int64_t chase(Node *head) {
    Node *p = head;
    int64_t s = 0;
    while (p != NULL) {
        s = s * 2 + p->val;
        p = p->next;
    }
    return s;
}

__attribute__((noinline)) static int64_t copies(void) {
    recs[2] = (Rec){1, 2, 3, 4, 5};
    int64_t x = recs[2].a;
    recs[3] = recs[2];
    recs[3].a = 77;
    recs[2] = recs[3];
    int64_t arr[4] = {1, 2, 3, 4};
    int64_t first = arr[0];
    memmove(&arr[0], &arr[2], 16);
    int64_t second = arr[0];
    memset(&arr[1], 1, 8);
    return x + recs[2].a * 10 + first * 1000 + second * 10000 + (arr[1] & 0xff) * 100000;
}

__attribute__((noinline)) static int64_t rmw(int64_t k, int64_t v) {
    bytes[k] = 250;
    bytes[k] += (uint8_t)v;
    bytes[k + 1] -= 3;
    bytes[k] ^= 0x0f;
    Rec *r = &recs[k];
    r->d = 65530;
    r->d += (uint16_t)v;
    r->b = 2147483647;
    r->b += (int32_t)v;
    r->a = 5;
    r->a -= v;
    r->a |= 0x100;
    r->e &= 0xff00;
    words[k] += words[k + 1];
    words[k] -= 1000000;
    return (int64_t)bytes[k] + (int64_t)bytes[k + 1] * 256 + (int64_t)r->d * 65536 + (int64_t)r->b + r->a * 3 + r->e + words[k];
}

__attribute__((noinline)) static int64_t edges(void) {
    int64_t acc = 0;
    int8_t *sb = (int8_t *)&bytes[8];
    Rec *r = &recs[5];
    for (int64_t round = 0; round < 4; round++) {
        bytes[8] = (uint8_t)(round * 85);
        r->d = (uint16_t)(round * 21845);
        r->b = (int32_t)round * 1431655765 - 2147483647;
        if (bytes[8] == 255) acc += 1;
        if (bytes[8] > 127) acc += 2;
        if (bytes[8] < 86) acc += 4;
        if (sb[0] < 0) acc += 8;
        if (sb[0] == -1) acc += 16;
        if (sb[0] >= 85) acc += 32;
        if (r->d >= 43690) acc += 64;
        if (r->d != 65535) acc += 128;
        if (r->b < 0) acc += 256;
        if (r->b > 1000000000) acc += 512;
        if (r->b == -2147483647) acc += 1024;
        if ((bytes[8] & 0x80) != 0) acc += 2048;
        if ((r->d & 0x8001) == 0) acc += 4096;
        acc = acc * 3;
    }
    return acc;
}

int main(void) {
    for (int64_t i = 0; i < 8; i++) recs[i] = (Rec){i * 3, (int32_t)(i * 7), (uint8_t)i, (uint16_t)(i * 100), i * 11};
    for (int64_t i = 0; i < 16; i++) words[i] = i * 1000 + 1;
    for (int64_t i = 0; i < 32; i++) bytes[i] = (uint8_t)(i * 9);

    show("two_ptrs same", two_ptrs(&recs[1], &recs[1]));
    show("two_ptrs diff", two_ptrs(&recs[1], &recs[2]));
    show("fields same", fields(4, 4));
    show("fields diff", fields(4, 6));
    show("views", views(5));
    show("narrow", narrow(0x12345));
    show("narrow neg", narrow(-3));
    show("across_calls", across_calls());
    recs[6].a = 3;
    recs[6].e = 4;
    show("loop same", loop_invariant(&recs[6], &recs[6], 5));
    recs[6].a = 3;
    show("loop diff", loop_invariant(&recs[6], &recs[7], 5));
    show("guarded null", guarded(NULL, 6));
    show("guarded", guarded(&recs[6], 6));
    show("zero_trip", zero_trip(NULL, 0));
    show("zero_trip 3", zero_trip(&recs[6], 3));
    Node n3 = {NULL, 3}, n2 = {&n3, 2}, n1 = {&n2, 1};
    show("chase", chase(&n1));
    show("chase null", chase(NULL));
    show("copies", copies());
    show("rmw", rmw(2, 9));
    show("rmw neg", rmw(3, -70000));
    show("edges", edges());
    show("counter", counter);
    return 0;
}
