# std/bits

```rust
import "std/bits";
```

Bit manipulation on unsigned integers: counting bits, finding the highest and lowest set bit, rotations, byte and bit reversal, powers of two and bit fields. Every function is a short, branch-free sequence of shifts, masks and at most one multiplication (no lookup tables, no loops), so it runs in constant time whatever the value. The compiler has no special instructions for these (`popcnt`, `lzcnt`, `bswap`), so the classic SWAR formulations are used instead.

Bit 0 is the least significant bit. Counts and bit positions are `i64`; values are `u64` unless the name ends in `32`, `16` or `8`. All names start with `bits_`.

```rust
import "std/bits";

fn main() {
    let x: u64 = 0b1011_0000;
    println(bits_popcount(x), " ", bits_ctz(x), " ", bits_clz(x), " ", bits_ilog2(x));   // 3 4 56 7
    print_hex(bits_bswap64(0x0102030405060708));       // 0x807060504030201
    println("");
    println(bits_next_pow2(1000), " ", bits_is_pow2(1024));          // 1024 true
    let flags = bits_insert(0, 5, 4, 3);              // put 0b101 into bits 4..6
    println(bits_extract(flags, 4, 3));                // 5
}
```

## Counting

| Function | Result |
| --- | --- |
| `bits_popcount(x: u64) i64` | the number of 1 bits (0..64) |
| `bits_parity(x: u64) i64` | 1 if the number of 1 bits is odd, else 0 |
| `bits_clz(x: u64) i64` | leading zeros: 0..64, and 64 for `x == 0` |
| `bits_ctz(x: u64) i64` | trailing zeros: 0..64, and 64 for `x == 0` |
| `bits_clz32(x: u32) i64`, `bits_ctz32(x: u32) i64` | the same for 32-bit values (32 for 0) |
| `bits_ilog2(x: u64) i64` | the index of the highest set bit, ⌊log2 x⌋; −1 for 0 |
| `bits_lowest(x: u64) u64` | the lowest set bit alone (`x & -x`); 0 for 0 |

## Rotation and reversal

| Function | Result |
| --- | --- |
| `bits_rotl(x: u64, n: i64) u64`, `bits_rotr(x, n)` | rotate left / right by `n` bits; any `n` works (only `n mod 64` counts, negative `n` rotates the other way) |
| `bits_rotl32(x: u32, n: i64) u32`, `bits_rotr32(x, n)` | 32-bit rotations (`n mod 32`) |
| `bits_bswap16(x: u16) u16`, `bits_bswap32(x: u32) u32`, `bits_bswap64(x: u64) u64` | reverse the byte order (convert between little- and big-endian) |
| `bits_reverse(x: u64) u64` | reverse the bit order: bit 0 becomes bit 63 |
| `bits_reverse32(x: u32) u32`, `bits_reverse8(x: u8) u8` | the same for 32 and 8 bits |

## Powers of two and fields

| Function | Result |
| --- | --- |
| `bits_is_pow2(x: u64) bool` | exactly one bit is set (false for 0) |
| `bits_next_pow2(x: u64) u64` | the smallest power of two ≥ `x`; 1 for 0 and 1; 0 when the answer would be 2^64 (`x > 2^63`) |
| `bits_mask(len: i64) u64` | the low `len` bits set (`len` 0..64; 64 gives all ones) |
| `bits_extract(x: u64, start: i64, len: i64) u64` | the `len`-bit field of `x` starting at bit `start`, moved down to bit 0 |
| `bits_insert(x: u64, value: u64, start: i64, len: i64) u64` | `x` with that field replaced by the low `len` bits of `value` (the other bits of `value` are ignored) |

For the field functions, `start` is 0..63 and `start + len` should not exceed 64; a field running past bit 63 is cut off there.

## How it is tested

`tests/cases/std_bits.mg` prints every function for seven fixed values (including 0 and all ones; checked against Python) and compares the fast versions with slow bit-by-bit loops on 20,000 pseudo-random values. During development every function was also checked against Python's arbitrary-precision integers on 25,000 values: 0, all ones, every power of two and its neighbours, 20,000 uniformly random 64-bit values and 5,000 random values of random bit length.
