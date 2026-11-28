# std/encode

```rust
import "std/encode";
```

Hex and Base64 (RFC 4648) encoding and decoding (`lib/std/encode.mg`).

Encoders write NUL-terminated text into `dst` and return its length (without the NUL); size `dst` with `hex_encoded_len(n) + 1` or `base64_encoded_len(n) + 1`. Decoders write raw bytes into `dst` and return how many, or **-1** if the input is invalid. On an error they store a position in `*err` (pass null if you do not need it): the index of the first invalid character, or, for a length or padding error, the index where the data characters end (the first `=`, or `n`). On success `*err` is not touched. `dst` must not overlap `src`.

## Hex

| Function | Meaning |
| --- | --- |
| `hex_encoded_len(n: i64) i64` | characters for `n` bytes: `2n` |
| `hex_encode(src: *u8, n: i64, dst: *u8) i64` | `n` bytes as lower-case hex digits |
| `hex_encode_upper(src: *u8, n: i64, dst: *u8) i64` | the same with upper-case digits |
| `hex_decode(src: *u8, n: i64, dst: *u8, err: *i64) i64` | `n` hex digits (either case) into `n/2` bytes; -1 for a non-hex character (whitespace included) or an odd length |

## Base64

| Function | Meaning |
| --- | --- |
| `base64_encoded_len(n: i64) i64` | characters for `n` bytes with padding: `4 * ceil(n/3)` |
| `base64_decoded_max(n: i64) i64` | the most bytes `n` characters can decode to; size the decoder's `dst` with it |
| `base64_encode(src: *u8, n: i64, dst: *u8) i64` | standard alphabet (`A-Z a-z 0-9 + /`) with `=` padding |
| `base64_url_encode(src: *u8, n: i64, dst: *u8) i64` | URL- and filename-safe alphabet (`-` and `_` instead of `+` and `/`), without padding |
| `base64_decode(src: *u8, n: i64, dst: *u8, err: *i64) i64` | standard Base64, strictly: the length must be a multiple of 4 and `=` may only end the last group |
| `base64_url_decode(src: *u8, n: i64, dst: *u8, err: *i64) i64` | URL-safe Base64; the padding is optional, but if present must be correct |

Strict means anything outside the alphabet is an error, whitespace and line breaks included (strip them first if your input is wrapped), as are leading or inner padding, a group of one character, missing or extra padding. Like Python and most decoders, the unused low bits of the last character are not checked (`QR==` decodes to `A`, as `QQ==` does). That is the same acceptance rule as Python's `binascii.a2b_base64(data, strict_mode=True)`, against which the decoder was compared on 20,000 valid and corrupted inputs.

## Example

```rust
import "std/encode";

fn main() i64 {
    let msg = "Magnesium!";
    var text: [64]u8;
    var raw: [64]u8;
    var err: i64 = 0;

    let tl = base64_encode(msg, strlen(msg), &text[0]);
    println(&text[0], " (", tl, " chars)");
    let n = base64_decode(&text[0], tl, &raw[0], &err);
    print("decoded ", n, " bytes: ");
    print_bytes(&raw[0], n);
    println("");

    hex_encode(msg, 4, &text[0]);
    println("hex: ", &text[0]);
    println("bad hex: ", hex_decode("12zz", 4, &raw[0], &err), " at ", err);
    println("bad base64: ", base64_decode("TWFn=mVz", 8, &raw[0], &err), " at ", err);

    let url = base64_url_encode("\xfb\xff", 2, &text[0]);
    println("url-safe: ", &text[0], " -> ", base64_url_decode(&text[0], url, &raw[0], null), " bytes");
    return 0;
}
```

Output:

```
TWFnbmVzaXVtIQ== (16 chars)
decoded 10 bytes: Magnesium!
hex: 4d61676e
bad hex: -1 at 2
bad base64: -1 at 4
url-safe: -_8 -> 2 bytes
```

## Notes

- Names taken: `hex_encoded_len`, `hex_encode`, `hex_encode_upper`, `hex_decode`, `base64_encoded_len`, `base64_decoded_max`, `base64_encode`, `base64_url_encode`, `base64_decode`, `base64_url_decode`, and the internal `encode_fail`, `encode_hex_val`, `encode_b64`, `encode_b64_val`, `decode_b64` and `ENCODE_*` constants.
