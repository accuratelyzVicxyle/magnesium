// std/encode - hex and Base64 (RFC 4648) encoding and decoding.
//
// Encoders write NUL-terminated text into `dst` and return its length; size `dst`
// with hex_encoded_len / base64_encoded_len (plus 1 for the NUL).
// Decoders write raw bytes into `dst` and return how many, or -1 for invalid input.
// On error they store a position in `*err` (pass null if you do not need it): the
// index of the first invalid character, or, for a length or padding error, the index
// where the data characters end (the first '=', or `n`). `*err` is untouched on success.

const ENCODE_HEX_LOWER = "0123456789abcdef";
const ENCODE_HEX_UPPER = "0123456789ABCDEF";
const ENCODE_B64_STD = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const ENCODE_B64_URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

// Record the error position (if wanted) and return -1 (internal).
fn encode_fail(err: *i64, pos: i64) i64 {
    if err != null { *err = pos; }
    return -1;
}

// ---------------------------------------------------------------- hex

// Characters needed to hex-encode `n` bytes (not counting the NUL).
fn hex_encoded_len(n: i64) i64 { return n * 2; }

// Write `n` bytes as lower-case hex (2n characters plus a NUL). Returns 2n.
fn hex_encode(src: *u8, n: i64, dst: *u8) i64 {
    let d = ENCODE_HEX_LOWER;
    for i in 0..n {
        dst[2 * i] = d[src[i] >> 4];
        dst[2 * i + 1] = d[src[i] & 15];
    }
    dst[2 * n] = 0;
    return 2 * n;
}

// Like hex_encode, with upper-case digits.
fn hex_encode_upper(src: *u8, n: i64, dst: *u8) i64 {
    let d = ENCODE_HEX_UPPER;
    for i in 0..n {
        dst[2 * i] = d[src[i] >> 4];
        dst[2 * i + 1] = d[src[i] & 15];
    }
    dst[2 * n] = 0;
    return 2 * n;
}

// Value of a hex digit, or -1 (internal).
fn encode_hex_val(c: u8) i64 {
    if c >= '0' && c <= '9' { return (c - '0') as i64; }
    if c >= 'a' && c <= 'f' { return (c - 'a') as i64 + 10; }
    if c >= 'A' && c <= 'F' { return (c - 'A') as i64 + 10; }
    return -1;
}

// Decode `n` hex digits (either case) into n/2 bytes. -1 on an odd length or a non-hex character.
fn hex_decode(src: *u8, n: i64, dst: *u8, err: *i64) i64 {
    for i in 0..n {
        if encode_hex_val(src[i]) < 0 { return encode_fail(err, i); }
    }
    if n & 1 != 0 { return encode_fail(err, n); }
    for i in 0..n / 2 {
        dst[i] = (encode_hex_val(src[2 * i]) * 16 + encode_hex_val(src[2 * i + 1])) as u8;
    }
    return n / 2;
}

// ---------------------------------------------------------------- Base64

// Characters needed to Base64-encode `n` bytes with padding (not counting the NUL).
fn base64_encoded_len(n: i64) i64 { return (n + 2) / 3 * 4; }

// The most bytes that decoding `n` characters can produce (size the decoder's `dst` with it).
fn base64_decoded_max(n: i64) i64 { return (n + 3) / 4 * 3; }

// Base64-encode with the given alphabet, with or without padding (internal).
fn encode_b64(src: *u8, n: i64, dst: *u8, alpha: *u8, pad: bool) i64 {
    var o = 0;
    var i = 0;
    while i + 3 <= n {
        let v = (src[i] as u32 << 16) | (src[i + 1] as u32 << 8) | src[i + 2] as u32;
        dst[o] = alpha[(v >> 18) & 63];
        dst[o + 1] = alpha[(v >> 12) & 63];
        dst[o + 2] = alpha[(v >> 6) & 63];
        dst[o + 3] = alpha[v & 63];
        o += 4;
        i += 3;
    }
    let rest = n - i;
    if rest > 0 {
        var v = src[i] as u32 << 16;
        if rest == 2 { v |= src[i + 1] as u32 << 8; }
        dst[o] = alpha[(v >> 18) & 63];
        dst[o + 1] = alpha[(v >> 12) & 63];
        o += 2;
        if rest == 2 {
            dst[o] = alpha[(v >> 6) & 63];
            o += 1;
        } else if pad {
            dst[o] = '=';
            o += 1;
        }
        if pad {
            dst[o] = '=';
            o += 1;
        }
    }
    dst[o] = 0;
    return o;
}

// Encode `n` bytes as standard Base64 (A-Z a-z 0-9 + /) with = padding. Returns the length.
fn base64_encode(src: *u8, n: i64, dst: *u8) i64 {
    return encode_b64(src, n, dst, ENCODE_B64_STD, true);
}

// Encode `n` bytes as URL-safe Base64 (- and _ instead of + and /), without padding.
fn base64_url_encode(src: *u8, n: i64, dst: *u8) i64 {
    return encode_b64(src, n, dst, ENCODE_B64_URL, false);
}

// Value of a Base64 character in the standard or URL-safe alphabet, or -1 (internal).
fn encode_b64_val(c: u8, url: bool) i64 {
    if c >= 'A' && c <= 'Z' { return (c - 'A') as i64; }
    if c >= 'a' && c <= 'z' { return (c - 'a') as i64 + 26; }
    if c >= '0' && c <= '9' { return (c - '0') as i64 + 52; }
    if url {
        if c == '-' { return 62; }
        if c == '_' { return 63; }
    } else {
        if c == '+' { return 62; }
        if c == '/' { return 63; }
    }
    return -1;
}

// Base64 decoding shared by the standard and URL-safe forms (internal).
fn decode_b64(src: *u8, n_in: i64, dst: *u8, err: *i64, url: bool) i64 {
    // find the data length: strip up to two trailing '='
    var n = n_in;
    var pads = 0;
    while n > 0 && pads < 2 && src[n - 1] == '=' {
        n -= 1;
        pads += 1;
    }
    for i in 0..n {
        if encode_b64_val(src[i], url) < 0 { return encode_fail(err, i); }
    }
    if n % 4 == 1 { return encode_fail(err, n_in); }
    if pads > 0 {
        // padding must complete the last group of four exactly
        if n % 4 == 0 || n % 4 + pads != 4 { return encode_fail(err, n); }
    } else if !url && n % 4 != 0 {
        return encode_fail(err, n_in);
    }
    var o = 0;
    var i = 0;
    while i + 4 <= n {
        let v = (encode_b64_val(src[i], url) << 18) | (encode_b64_val(src[i + 1], url) << 12) |
                (encode_b64_val(src[i + 2], url) << 6) | encode_b64_val(src[i + 3], url);
        dst[o] = (v >> 16) as u8;
        dst[o + 1] = (v >> 8) as u8;
        dst[o + 2] = v as u8;
        o += 3;
        i += 4;
    }
    let rest = n - i;
    if rest >= 2 {
        var v = (encode_b64_val(src[i], url) << 18) | (encode_b64_val(src[i + 1], url) << 12);
        if rest == 3 { v |= encode_b64_val(src[i + 2], url) << 6; }
        dst[o] = (v >> 16) as u8;
        o += 1;
        if rest == 3 {
            dst[o] = (v >> 8) as u8;
            o += 1;
        }
    }
    return o;
}

// Decode standard Base64. The length must be a multiple of 4, with = padding only at
// the end; anything else (whitespace included) is an error. Unused low bits are ignored.
fn base64_decode(src: *u8, n: i64, dst: *u8, err: *i64) i64 {
    return decode_b64(src, n, dst, err, false);
}

// Decode URL-safe Base64 (- and _); the trailing = padding is optional.
fn base64_url_decode(src: *u8, n: i64, dst: *u8, err: *i64) i64 {
    return decode_b64(src, n, dst, err, true);
}
