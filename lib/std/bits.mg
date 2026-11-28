// std/bits - bit manipulation on unsigned integers.
//
// Everything is branch-free shifts, masks and multiplies (no lookup tables), so each
// function is a handful of instructions and runs in constant time.
// Bit 0 is the least significant bit. Counts and positions are i64.

// Number of 1 bits (SWAR: sum bits in pairs, nibbles, bytes, then add the bytes with a multiply).
fn bits_popcount(x: u64) i64 {
    var v = x - ((x >> 1) & 0x5555555555555555);
    v = (v & 0x3333333333333333) + ((v >> 2) & 0x3333333333333333);
    v = (v + (v >> 4)) & 0x0f0f0f0f0f0f0f0f;
    return ((v * 0x0101010101010101) >> 56) as i64;
}

// 1 if the number of 1 bits is odd, else 0.
fn bits_parity(x: u64) i64 {
    var v = x ^ (x >> 32);
    v ^= v >> 16;
    v ^= v >> 8;
    v ^= v >> 4;
    // the low nibble indexes the 16-bit parity table 0x6996
    return ((0x6996 >> (v & 15)) & 1) as i64;
}

// Count leading zeros: 0..64 (64 for x == 0).
fn bits_clz(x: u64) i64 {
    var v = x;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    v |= v >> 32;
    return 64 - bits_popcount(v);
}

// Count trailing zeros: 0..64 (64 for x == 0).
fn bits_ctz(x: u64) i64 {
    return bits_popcount((x & (0 - x)) - 1);
}

fn bits_clz32(x: u32) i64 { return bits_clz(x as u64) - 32; }
fn bits_ctz32(x: u32) i64 {
    let c = bits_ctz(x as u64);
    if c > 32 { return 32; }
    return c;
}

// Index of the highest set bit (floor(log2(x))), or -1 for x == 0.
fn bits_ilog2(x: u64) i64 { return 63 - bits_clz(x); }

// The lowest set bit alone (0 for x == 0).
fn bits_lowest(x: u64) u64 { return x & (0 - x); }

// Rotate by n bits (any n; only n mod width counts).
fn bits_rotl(x: u64, n: i64) u64 {
    let s = (n & 63) as u64;
    return (x << s) | (x >> ((64 - s) & 63));
}
fn bits_rotr(x: u64, n: i64) u64 {
    let s = (n & 63) as u64;
    return (x >> s) | (x << ((64 - s) & 63));
}
fn bits_rotl32(x: u32, n: i64) u32 {
    let v = x as u64;
    let s = (n & 31) as u64;
    return (((v << s) | (v >> ((32 - s) & 31))) & 0xffffffff) as u32;
}
fn bits_rotr32(x: u32, n: i64) u32 {
    let v = x as u64;
    let s = (n & 31) as u64;
    return (((v >> s) | (v << ((32 - s) & 31))) & 0xffffffff) as u32;
}

// Reverse the byte order (endianness swap).
fn bits_bswap16(x: u16) u16 {
    let v = x as u64;
    return (((v >> 8) | (v << 8)) & 0xffff) as u16;
}
fn bits_bswap32(x: u32) u32 {
    let v = x as u64;
    return (((v >> 24) & 0xff) | ((v >> 8) & 0xff00) | ((v << 8) & 0xff0000) | ((v << 24) & 0xff000000)) as u32;
}
fn bits_bswap64(x: u64) u64 {
    var v = ((x >> 8) & 0x00ff00ff00ff00ff) | ((x & 0x00ff00ff00ff00ff) << 8);
    v = ((v >> 16) & 0x0000ffff0000ffff) | ((v & 0x0000ffff0000ffff) << 16);
    return (v >> 32) | (v << 32);
}

// Reverse the bit order: bit 0 becomes bit 63 (or 31, or 7).
fn bits_reverse(x: u64) u64 {
    var v = ((x >> 1) & 0x5555555555555555) | ((x & 0x5555555555555555) << 1);
    v = ((v >> 2) & 0x3333333333333333) | ((v & 0x3333333333333333) << 2);
    v = ((v >> 4) & 0x0f0f0f0f0f0f0f0f) | ((v & 0x0f0f0f0f0f0f0f0f) << 4);
    return bits_bswap64(v);
}
fn bits_reverse32(x: u32) u32 { return (bits_reverse(x as u64) >> 32) as u32; }
fn bits_reverse8(x: u8) u8 { return (bits_reverse(x as u64) >> 56) as u8; }

// True if x is a power of two (exactly one bit set); false for 0.
fn bits_is_pow2(x: u64) bool { return x != 0 && x & (x - 1) == 0; }

// The smallest power of two >= x. bits_next_pow2(0) = 1; 0 if the answer is above 2^63.
fn bits_next_pow2(x: u64) u64 {
    if x <= 1 { return 1; }
    var v = x - 1;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    v |= v >> 32;
    return v + 1;
}

// A mask of the low `len` bits (len 0..64).
fn bits_mask(len: i64) u64 {
    if len >= 64 { return 0xffffffffffffffff; }
    if len <= 0 { return 0; }
    return (1 << len as u64) - 1;
}

// The `len`-bit field of x that starts at bit `start` (start 0..63, len 0..64-start).
fn bits_extract(x: u64, start: i64, len: i64) u64 {
    return (x >> (start & 63) as u64) & bits_mask(len);
}

// x with its `len`-bit field at bit `start` replaced by the low `len` bits of `value`.
fn bits_insert(x: u64, value: u64, start: i64, len: i64) u64 {
    let s = (start & 63) as u64;
    let m = bits_mask(len) << s;
    return (x & ~m) | ((value << s) & m);
}
