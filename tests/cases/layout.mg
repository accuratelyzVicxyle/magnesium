// Unions, packed structs and explicit alignment. The layouts are C's: tests/check_layout.sh
// compiles tests/ref/layout.c (the same types with __attribute__((packed)), _Alignas and
// __attribute__((aligned))) with clang and requires exactly this program's output.

union Bits { f: f64, u: u64, b: [8]u8 }
packed struct Header { tag: u8, len: u32, crc: u16 }
align(16) struct Vec4 { x: f32, y: f32, z: f32, w: f32 }
struct Mixed { a: u8, align(8) b: u16 }
packed struct P2 { a: u8, align(4) b: u32, c: u8 }
align(4) packed struct P3 { a: u8, b: u32 }
packed struct P4 { a: u8, b: u64, c: u16, d: f64 }
union U2 { h: Header, w: u32, s: i16 }
struct Holder { k: u8, u: U2, z: u64 }
struct InPacked { a: u8, h: Header, b: u8 }
align(32) struct Big { a: u8 }
packed union PU { a: u8, b: u32 }
union Pair[T] { a: T, b: [2]u32 }
struct Pad { a: u8, align(16) b: u8, c: u8 }

align(64) var ring: [256]u8;
align(4096) var page: [16]u8;
var headers: [3]Header;

fn show_field(name: *u8, off: i64) {
    printf(" {} {}", name, off);
}

fn main() {
    printf("Bits size {} align {}", sizeof(Bits), alignof(Bits));
    show_field("f", offsetof(Bits, f));
    show_field("u", offsetof(Bits, u));
    show_field("b", offsetof(Bits, b));
    println("");
    printf("Header size {} align {}", sizeof(Header), alignof(Header));
    show_field("tag", offsetof(Header, tag));
    show_field("len", offsetof(Header, len));
    show_field("crc", offsetof(Header, crc));
    println("");
    printf("Vec4 size {} align {}", sizeof(Vec4), alignof(Vec4));
    show_field("w", offsetof(Vec4, w));
    println("");
    printf("Mixed size {} align {}", sizeof(Mixed), alignof(Mixed));
    show_field("b", offsetof(Mixed, b));
    println("");
    printf("P2 size {} align {}", sizeof(P2), alignof(P2));
    show_field("b", offsetof(P2, b));
    show_field("c", offsetof(P2, c));
    println("");
    printf("P3 size {} align {}", sizeof(P3), alignof(P3));
    show_field("b", offsetof(P3, b));
    println("");
    printf("P4 size {} align {}", sizeof(P4), alignof(P4));
    show_field("b", offsetof(P4, b));
    show_field("c", offsetof(P4, c));
    show_field("d", offsetof(P4, d));
    println("");
    printf("U2 size {} align {}", sizeof(U2), alignof(U2));
    println("");
    printf("Holder size {} align {}", sizeof(Holder), alignof(Holder));
    show_field("u", offsetof(Holder, u));
    show_field("z", offsetof(Holder, z));
    println("");
    printf("InPacked size {} align {}", sizeof(InPacked), alignof(InPacked));
    show_field("h", offsetof(InPacked, h));
    show_field("b", offsetof(InPacked, b));
    println("");
    printf("Big size {} align {}", sizeof(Big), alignof(Big));
    println("");
    printf("PU size {} align {}", sizeof(PU), alignof(PU));
    println("");
    printf("Pair size {} align {}", sizeof(Pair[u8]), alignof(Pair[u8]));
    printf(" / {} {}", sizeof(Pair[f64]), alignof(Pair[f64]));
    println("");
    printf("Pad size {} align {}", sizeof(Pad), alignof(Pad));
    show_field("b", offsetof(Pad, b));
    show_field("c", offsetof(Pad, c));
    println("");
    printf("arrays: [3]Header {} [2]P3 {} [2]Mixed {}\n", sizeof([3]Header), sizeof([2]P3), sizeof([2]Mixed));

    // a union reinterprets its bytes
    var bits = Bits { f: 1.5 };
    printf("1.5 is {:x}, low byte {}, high byte {}\n", bits.u, bits.b[0], bits.b[7]);
    bits.u = 0x4000000000000000;
    println("0x4000000000000000 is ", bits.f);
    let zeroed = Bits { b: [1, 2, 3, 4, 5, 6, 7, 8] };
    printf("bytes 1..8 are {:x}\n", zeroed.u);
    var w = U2 { s: -2 };
    printf("i16 -2 in U2: w {:x} tag {}\n", w.w & 0xffff, w.h.tag);

    // packed fields at odd addresses, also through pointers and in arrays
    for i in 0..3 {
        headers[i] = Header { tag: (i + 1) as u8, len: 0x01020304 * (i + 1) as u32, crc: 0xbeef + i as u16 };
    }
    var sum: u64 = 0;
    for i in 0..3 {
        let h = &headers[i];
        sum += h.len as u64 + h.crc as u64 + h.tag as u64;
        h.len += 1;
    }
    let lp = &headers[1].len;
    *lp = *lp + 1000;
    printf("packed sum {} len1 {} crc2 {:x}\n", sum, headers[1].len, headers[2].crc);
    var p4 = P4 { a: 1, b: 0x1122334455667788, c: 0x99aa, d: 2.5 };
    p4.b += 1;
    p4.d *= 2.0;
    printf("P4 {:x} {:x} {}\n", p4.b, p4.c, p4.d);
    var raw: [32]u8;
    let at3 = &raw[3] as *P4;
    *at3 = p4;
    printf("copied to offset 3: {:x} {}\n", (*at3).b, (*at3).d);

    // aligned objects
    println("ring aligned to 64: ", (&ring[0] as u64) % 64 == 0, ", page to 4096: ", (&page[0] as u64) % 4096 == 0);
    align(16) var small: [3]u8;
    small[0] = 1;
    let v = Vec4 { x: 1.0, y: 2.0, z: 3.0, w: 4.0 };
    let vp = &v;
    println("local aligned to 16: ", (&small[0] as u64) % 16 == 0, ", Vec4 too: ", (vp as u64) % 16 == 0);
}
