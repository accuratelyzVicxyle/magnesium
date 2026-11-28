// std/bits: every function on fixed values (checked against Python), then against slow
// bit-by-bit reference implementations on 20000 pseudo-random values.
import "std/bits";
import "std/rand";

fn naive_popcount(x: u64) i64 {
    var n = 0;
    for i in 0..64 { if (x >> i as u64) & 1 == 1 { n += 1; } }
    return n;
}

fn naive_clz(x: u64) i64 {
    var n = 0;
    var i = 63;
    while i >= 0 && (x >> i as u64) & 1 == 0 { n += 1; i -= 1; }
    return n;
}

fn naive_ctz(x: u64) i64 {
    var n = 0;
    while n < 64 && (x >> n as u64) & 1 == 0 { n += 1; }
    return n;
}

fn naive_reverse(x: u64, width: i64) u64 {
    var r: u64 = 0;
    for i in 0..width { r = (r << 1) | ((x >> i as u64) & 1); }
    return r;
}

fn naive_rotl(x: u64, n: i64) u64 {
    var v = x;
    for i in 0..(n & 63) { v = (v << 1) | (v >> 63); }
    return v;
}

fn naive_bswap(x: u64, bytes: i64) u64 {
    var r: u64 = 0;
    for i in 0..bytes { r = (r << 8) | ((x >> (i * 8) as u64) & 0xff); }
    return r;
}

fn hex(label: *u8, v: u64) {
    print(label);
    print_hex(v);
    print(" ");
}

fn show(x: u64) {
    hex("x=", x);
    print("pop=", bits_popcount(x), " par=", bits_parity(x), " clz=", bits_clz(x), " ctz=", bits_ctz(x),
          " log2=", bits_ilog2(x), " pow2=", bits_is_pow2(x), " ");
    hex("next=", bits_next_pow2(x));
    hex("rev=", bits_reverse(x));
    hex("bswap=", bits_bswap64(x));
    hex("rotl13=", bits_rotl(x, 13));
    hex("rotr13=", bits_rotr(x, 13));
    hex("ext(8,12)=", bits_extract(x, 8, 12));
    hex("ins(56,8,0xab)=", bits_insert(x, 0xab, 56, 8));
    println("");
}

fn main() i64 {
    show(0);
    show(0xffffffffffffffff);
    show(1);
    show(0x8000000000000000);
    show(0x0123456789abcdef);
    show(0x00f0000000000000);
    show(1000000);

    println("bswap16(0x1234)=", bits_bswap16(0x1234) as i64, " bswap32(0x12345678)=", bits_bswap32(0x12345678) as i64,
            " rev8(0x01)=", bits_reverse8(0x01) as i64, " rev32(1)=", bits_reverse32(1) as i64);
    println("clz32(1)=", bits_clz32(1), " clz32(0)=", bits_clz32(0), " ctz32(0)=", bits_ctz32(0),
            " ctz32(0x80000000)=", bits_ctz32(0x80000000));
    println("rotl32(0x80000001,1)=", bits_rotl32(0x80000001, 1) as i64, " rotr32(1,1)=", bits_rotr32(1, 1) as i64,
            " rotl(x,64)==x: ", bits_rotl(0x1234, 64) == 0x1234, " rotl(1,-1)=", bits_rotl(1, -1) == 0x8000000000000000);
    println("next_pow2: ", bits_next_pow2(0), " ", bits_next_pow2(1), " ", bits_next_pow2(3), " ", bits_next_pow2(1024), " ",
            bits_next_pow2(1025), " ", bits_next_pow2(0x8000000000000001));
    hex("mask(0)=", bits_mask(0));
    hex("mask(5)=", bits_mask(5));
    hex("mask(64)=", bits_mask(64));
    hex("extract(all)=", bits_extract(0xdeadbeefcafef00d, 0, 64));
    hex("insert(all)=", bits_insert(0, 0xdeadbeefcafef00d, 0, 64));
    println("lowest(0b10100)=", bits_lowest(20) as i64, " lowest(0)=", bits_lowest(0) as i64);

    // random values compared with the slow reference versions
    var rng = Rng.new(2024);
    var bad = 0;
    var checksum: u64 = 0;
    for i in 0..20000 {
        var x = rng.next();
        if i % 4 == 1 { x >>= (rng.below(64)); }           // also short values
        if i % 4 == 2 { x = 1 << rng.below(64); }           // and single bits
        let n = (rng.below(200) as i64) - 100;
        let start = rng.below(64) as i64;
        let len = rng.below((65 - start) as u64) as i64;
        let w = (x & 0xffffffff) as u32;
        if bits_popcount(x) != naive_popcount(x) { bad += 1; }
        if bits_parity(x) != naive_popcount(x) & 1 { bad += 1; }
        if bits_clz(x) != naive_clz(x) { bad += 1; }
        if bits_ctz(x) != naive_ctz(x) { bad += 1; }
        if bits_clz32(w) != naive_clz(w as u64) - 32 { bad += 1; }
        if bits_reverse(x) != naive_reverse(x, 64) { bad += 1; }
        if bits_reverse32(w) as u64 != naive_reverse(x, 32) { bad += 1; }
        if bits_bswap64(x) != naive_bswap(x, 8) { bad += 1; }
        if bits_bswap32(w) as u64 != naive_bswap(x, 4) { bad += 1; }
        if bits_bswap16((x & 0xffff) as u16) as u64 != naive_bswap(x, 2) { bad += 1; }
        if bits_rotl(x, n) != naive_rotl(x, n) { bad += 1; }
        if bits_rotr(bits_rotl(x, n), n) != x { bad += 1; }
        if bits_rotl32(w, n) as u64 != (naive_rotl((x & 0xffffffff) * 0x100000001, n & 31) & 0xffffffff) { bad += 1; }
        if bits_rotr32(bits_rotl32(w, n), n) != w { bad += 1; }
        if bits_is_pow2(x) != (naive_popcount(x) == 1) { bad += 1; }
        let np = bits_next_pow2(x);
        if x > 0 && x <= 0x8000000000000000 && (!bits_is_pow2(np) || np < x || (np > 1 && np / 2 >= x)) { bad += 1; }
        let field = bits_extract(x, start, len);
        if bits_insert(x, field, start, len) != x { bad += 1; }
        if bits_extract(bits_insert(x, ~field, start, len), start, len) != (~field & bits_mask(len)) { bad += 1; }
        checksum = bits_rotl(checksum, 5) ^ (bits_reverse(x) + bits_bswap64(x) + bits_popcount(x) as u64 + field);
    }
    print("random checks: ", bad, " failures, checksum ");
    print_hex(checksum);
    println("");
    return 0;
}
