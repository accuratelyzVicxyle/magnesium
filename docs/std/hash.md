# std/hash

```rust
import "std/hash";
```

Checksums and hash functions (`lib/std/hash.mg`):

| Algorithm | Output | Use |
| --- | --- | --- |
| FNV-1a 64 | `u64` | fast non-cryptographic hashing (hash tables, fingerprints) |
| CRC-32 (IEEE 802.3, reflected, polynomial 0xEDB88320) | `u32` | error detection; the CRC of zlib, gzip, PNG and zip |
| SHA-256 (FIPS 180-4) | 32 bytes | cryptographic hash |
| MD5 (RFC 1321) | 16 bytes | legacy checksums; broken for security, do not use it to protect anything |

Digests are written as raw bytes into a caller buffer; `hex_encode` from std/encode turns them into the usual text form. Every function works on any byte data, NUL bytes included, and on any length, including 0.

## Functions

| Function | Meaning |
| --- | --- |
| `hash_fnv1a64(p: *u8, n: i64) u64` | FNV-1a hash of `n` bytes |
| `hash_fnv1a64_str(s: *u8) u64` | FNV-1a hash of a C string, without its NUL |
| `hash_crc32(p: *u8, n: i64) u32` | CRC-32 of `n` bytes |
| `hash_crc32_update(crc: u32, p: *u8, n: i64) u32` | continue a CRC over more bytes: start with 0 and pass each result back in; the same as Python's `zlib.crc32(data, crc)` |
| `hash_sha256(p: *u8, n: i64, out: *u8)` | SHA-256 of `n` bytes into `out` (32 bytes) |
| `hash_md5(p: *u8, n: i64, out: *u8)` | MD5 of `n` bytes into `out` (16 bytes) |

`SHA256_DIGEST_LEN` (32) and `MD5_DIGEST_LEN` (16) name the digest sizes.

## Streaming

For data that arrives in pieces, or files too large to hold in memory, keep a state and feed it. The pieces can have any sizes; the digest only depends on the bytes.

| Function | Meaning |
| --- | --- |
| `Sha256.new() Sha256` | a fresh state (a struct of about 120 bytes; keep it in a local) |
| `s.init()` | reset to a fresh state, to hash another message |
| `s.update(p: *u8, n: i64)` | feed `n` more bytes |
| `s.final(out: *u8)` | finish and write the 32-byte digest; call `init` before reusing the state |
| `s.block(p: *u8)` | (internal) process one 64-byte block |
| `Md5.new() Md5`, `m.init()`, `m.update(p, n)`, `m.final(out)` | the same for MD5 (16-byte digest) |

## Example

```rust
import "std/hash";
import "std/encode";

fn main() i64 {
    var digest: [32]u8;
    var text: [65]u8;

    hash_sha256("abc", 3, &digest[0]);
    hex_encode(&digest[0], 32, &text[0]);
    println("sha256(abc) = ", &text[0]);

    // the same, fed in pieces
    var s = Sha256.new();
    s.update("a", 1);
    s.update("bc", 2);
    s.final(&digest[0]);
    hex_encode(&digest[0], 32, &text[0]);
    println("streamed    = ", &text[0]);

    hash_md5("abc", 3, &digest[0]);
    hex_encode(&digest[0], 16, &text[0]);
    println("md5(abc)    = ", &text[0]);

    print("crc32(123456789) = ");
    print_hex(hash_crc32("123456789", 9) as u64);
    print(", fnv1a64(a) = ");
    print_hex(hash_fnv1a64_str("a"));
    println("");
    return 0;
}
```

Output:

```
sha256(abc) = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
streamed    = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
md5(abc)    = 900150983cd24fb0d6963f7d28e17f72
crc32(123456789) = 0xcbf43926, fnv1a64(a) = 0xaf63dc4c8601ec8c
```

`examples/sha256sum.mg` is a complete `shasum -a 256` replacement built on `Sha256` (it reads files in 64 KiB pieces).

## Checked against

SHA-256 and MD5 match `shasum -a 256` and `md5` (macOS) and `sha256sum` (Alpine Linux) on empty input, 1 byte, every length around the padding boundaries (55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129 bytes), 64 KiB +/- 1 and a 7 MiB random file, both one-shot and fed in uneven pieces; plus the FIPS 180-4 and RFC 1321 test vectors and one million `a`. CRC-32 matches Python's `zlib.crc32` and FNV-1a a reference implementation on the same inputs. SHA-256 runs at about 40 MB/s on the x86-64 Mac used for testing (a 7 MiB file in 0.17 s).

## Notes

- Names taken: `hash_fnv1a64`, `hash_fnv1a64_str`, `hash_crc32`, `hash_crc32_update`, `hash_sha256`, `hash_md5`, `Sha256`, `Md5` and their methods, `hash_rotr32`, `hash_rotl32`, the tables `hash_crc_table`, `hash_sha256_k`, `hash_md5_k`, `hash_md5_s`, and the two `*_DIGEST_LEN` constants.
