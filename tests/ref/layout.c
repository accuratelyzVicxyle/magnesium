// C reference for tests/cases/layout.mg: the same types, declared with C11 _Alignas and the
// GCC/clang attributes packed and aligned. tests/check_layout.sh builds it with clang and requires
// that it prints exactly tests/cases/layout.out.
#include <stdalign.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

union Bits { double f; uint64_t u; uint8_t b[8]; };
struct __attribute__((packed)) Header { uint8_t tag; uint32_t len; uint16_t crc; };
struct __attribute__((aligned(16))) Vec4 { float x, y, z, w; };
struct Mixed { uint8_t a; _Alignas(8) uint16_t b; };
struct __attribute__((packed)) P2 { uint8_t a; __attribute__((aligned(4))) uint32_t b; uint8_t c; };
struct __attribute__((packed, aligned(4))) P3 { uint8_t a; uint32_t b; };
struct __attribute__((packed)) P4 { uint8_t a; uint64_t b; uint16_t c; double d; };
union U2 { struct Header h; uint32_t w; int16_t s; };
struct Holder { uint8_t k; union U2 u; uint64_t z; };
struct InPacked { uint8_t a; struct Header h; uint8_t b; };
struct __attribute__((aligned(32))) Big { uint8_t a; };
union __attribute__((packed)) PU { uint8_t a; uint32_t b; };
union Pair_u8 { uint8_t a; uint32_t b[2]; };
union Pair_f64 { double a; uint32_t b[2]; };
struct Pad { uint8_t a; _Alignas(16) uint8_t b; uint8_t c; };

_Alignas(64) static uint8_t ring[256];
_Alignas(4096) static uint8_t page[16];
static struct Header headers[3];

static void show_field(const char *name, long off) { printf(" %s %ld", name, off); }

// Magnesium prints floats with up to 6 digits after the point, trailing zeros removed
static void pfloat(double d) {
    char buf[64];
    snprintf(buf, sizeof buf, "%.6f", d);
    char *e = buf + strlen(buf) - 1;
    while (*e == '0') *e-- = 0;
    if (*e == '.') *e = 0;
    fputs(buf, stdout);
}

int main(void) {
    printf("Bits size %zu align %zu", sizeof(union Bits), alignof(union Bits));
    show_field("f", offsetof(union Bits, f));
    show_field("u", offsetof(union Bits, u));
    show_field("b", offsetof(union Bits, b));
    printf("\n");
    printf("Header size %zu align %zu", sizeof(struct Header), alignof(struct Header));
    show_field("tag", offsetof(struct Header, tag));
    show_field("len", offsetof(struct Header, len));
    show_field("crc", offsetof(struct Header, crc));
    printf("\n");
    printf("Vec4 size %zu align %zu", sizeof(struct Vec4), alignof(struct Vec4));
    show_field("w", offsetof(struct Vec4, w));
    printf("\n");
    printf("Mixed size %zu align %zu", sizeof(struct Mixed), alignof(struct Mixed));
    show_field("b", offsetof(struct Mixed, b));
    printf("\n");
    printf("P2 size %zu align %zu", sizeof(struct P2), alignof(struct P2));
    show_field("b", offsetof(struct P2, b));
    show_field("c", offsetof(struct P2, c));
    printf("\n");
    printf("P3 size %zu align %zu", sizeof(struct P3), alignof(struct P3));
    show_field("b", offsetof(struct P3, b));
    printf("\n");
    printf("P4 size %zu align %zu", sizeof(struct P4), alignof(struct P4));
    show_field("b", offsetof(struct P4, b));
    show_field("c", offsetof(struct P4, c));
    show_field("d", offsetof(struct P4, d));
    printf("\n");
    printf("U2 size %zu align %zu", sizeof(union U2), alignof(union U2));
    printf("\n");
    printf("Holder size %zu align %zu", sizeof(struct Holder), alignof(struct Holder));
    show_field("u", offsetof(struct Holder, u));
    show_field("z", offsetof(struct Holder, z));
    printf("\n");
    printf("InPacked size %zu align %zu", sizeof(struct InPacked), alignof(struct InPacked));
    show_field("h", offsetof(struct InPacked, h));
    show_field("b", offsetof(struct InPacked, b));
    printf("\n");
    printf("Big size %zu align %zu", sizeof(struct Big), alignof(struct Big));
    printf("\n");
    printf("PU size %zu align %zu", sizeof(union PU), alignof(union PU));
    printf("\n");
    printf("Pair size %zu align %zu", sizeof(union Pair_u8), alignof(union Pair_u8));
    printf(" / %zu %zu", sizeof(union Pair_f64), alignof(union Pair_f64));
    printf("\n");
    printf("Pad size %zu align %zu", sizeof(struct Pad), alignof(struct Pad));
    show_field("b", offsetof(struct Pad, b));
    show_field("c", offsetof(struct Pad, c));
    printf("\n");
    printf("arrays: [3]Header %zu [2]P3 %zu [2]Mixed %zu\n", sizeof(struct Header[3]), sizeof(struct P3[2]),
           sizeof(struct Mixed[2]));

    union Bits bits = {.f = 1.5};
    printf("1.5 is %llx, low byte %u, high byte %u\n", (unsigned long long)bits.u, bits.b[0], bits.b[7]);
    bits.u = 0x4000000000000000ull;
    printf("0x4000000000000000 is ");
    pfloat(bits.f);
    printf("\n");
    union Bits zeroed = {.b = {1, 2, 3, 4, 5, 6, 7, 8}};
    printf("bytes 1..8 are %llx\n", (unsigned long long)zeroed.u);
    union U2 w;
    memset(&w, 0, sizeof w);
    w.s = -2;
    printf("i16 -2 in U2: w %x tag %u\n", w.w & 0xffff, w.h.tag);

    for (int i = 0; i < 3; i++) {
        headers[i].tag = (uint8_t)(i + 1);
        headers[i].len = 0x01020304u * (uint32_t)(i + 1);
        headers[i].crc = (uint16_t)(0xbeef + i);
    }
    uint64_t sum = 0;
    for (int i = 0; i < 3; i++) {
        struct Header *h = &headers[i];
        sum += (uint64_t)h->len + h->crc + h->tag;
        h->len += 1;
    }
    headers[1].len += 1000;
    printf("packed sum %llu len1 %u crc2 %x\n", (unsigned long long)sum, headers[1].len, headers[2].crc);
    struct P4 p4 = {1, 0x1122334455667788ull, 0x99aa, 2.5};
    p4.b += 1;
    p4.d *= 2.0;
    printf("P4 %llx %x ", (unsigned long long)p4.b, p4.c);
    pfloat(p4.d);
    printf("\n");
    uint8_t raw[32];
    memcpy(raw + 3, &p4, sizeof p4);
    struct P4 back;
    memcpy(&back, raw + 3, sizeof back);
    printf("copied to offset 3: %llx ", (unsigned long long)back.b);
    pfloat(back.d);
    printf("\n");

    printf("ring aligned to 64: %s, page to 4096: %s\n", (uintptr_t)ring % 64 == 0 ? "true" : "false",
           (uintptr_t)page % 4096 == 0 ? "true" : "false");
    _Alignas(16) uint8_t small[3];
    small[0] = 1;
    struct Vec4 v = {1, 2, 3, 4};
    printf("local aligned to 16: %s, Vec4 too: %s\n", (uintptr_t)small % 16 == 0 ? "true" : "false",
           (uintptr_t)&v % 16 == 0 ? "true" : "false");
    return 0;
}
