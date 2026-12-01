# std/str

```rust
import "std/str";
```

C-string helpers that std/core does not have (`strlen`, `str_eq`, `mem_eq` and `parse_int` are in core), number parsing and formatting, splitting without allocation, and `StrBuf`, a growable string builder (`lib/std/str.mg`).

Strings are NUL-terminated `*u8`. Functions that write into a caller's buffer take its capacity and never write past it. Character tests work on ASCII only.

## Characters

| Function | Meaning |
| --- | --- |
| `char_is_digit(c: u8) bool` | `'0'`..`'9'` |
| `char_is_alpha(c: u8) bool` | `'a'`..`'z'` or `'A'`..`'Z'` |
| `char_is_alnum(c: u8) bool` | a letter or a digit |
| `char_is_space(c: u8) bool` | space, `\t`, `\n`, `\v`, `\f` or `\r` |
| `char_is_upper(c: u8) bool` / `char_is_lower(c: u8) bool` | an upper-case / lower-case letter |
| `char_upper(c: u8) u8` / `char_lower(c: u8) u8` | the other case of a letter; other bytes unchanged |
| `char_hex_value(c: u8) i64` | value of a hex digit (`0-9a-fA-F`), or -1 |

## Copying, comparing, searching

| Function | Meaning |
| --- | --- |
| `str_copy(dst: *u8, cap: i64, src: *u8) i64` | copy `src` into `dst` (`cap` bytes), truncating so the result is NUL-terminated; returns `strlen(src)`, so a result `>= cap` means it was cut (like BSD `strlcpy`) |
| `str_concat(dst: *u8, cap: i64, src: *u8) i64` | append `src` to the string in `dst`, truncating; returns the length the full result would have (like `strlcat`) |
| `str_dup(s: *u8) *u8` | a heap copy of `s`; the caller frees it |
| `str_dup_n(p: *u8, n: i64) *u8` | a heap copy of `n` bytes at `p`, NUL-terminated |
| `str_cmp(a: *u8, b: *u8) i64` | -1, 0 or 1: byte-wise (unsigned) order, a prefix sorts first |
| `str_cmp_n(a: *u8, b: *u8, n: i64) i64` | like `str_cmp`, looking at no more than `n` bytes |
| `str_eq_nocase(a: *u8, b: *u8) bool` | equal, ignoring ASCII case |
| `str_starts_with(s: *u8, prefix: *u8) bool` | `s` begins with `prefix` (always true for `""`) |
| `str_ends_with(s: *u8, suffix: *u8) bool` | `s` ends with `suffix` |
| `str_find_char(s: *u8, c: u8) i64` | index of the first `c`, or -1 |
| `str_rfind_char(s: *u8, c: u8) i64` | index of the last `c`, or -1 |
| `str_find(s: *u8, needle: *u8) i64` | index of the first occurrence of `needle`, or -1; `""` is found at 0 |
| `str_count_char(s: *u8, c: u8) i64` | how many times `c` occurs |

## Changing in place

| Function | Meaning |
| --- | --- |
| `str_upper(s: *u8) *u8` / `str_lower(s: *u8) *u8` | convert ASCII letters in place; return `s` |
| `str_trim_start(s: *u8) *u8` | pointer past the leading whitespace (`s` is not modified) |
| `str_trim_end(s: *u8) *u8` | write a NUL over the trailing whitespace; returns `s` |
| `str_trim(s: *u8) *u8` | both: trims the end in place and returns a pointer past the leading whitespace |

## Views and splitting

`StrView { ptr: *u8, len: i64 }` is a piece of a string that is not NUL-terminated. `StrSplit` walks a string and hands out views into it, without allocating or changing it.

| Function | Meaning |
| --- | --- |
| `StrView.of(s: *u8) StrView` | a view of all of `s` |
| `view.eq(s: *u8) bool` | the view holds exactly the bytes of `s` |
| `view.dup() *u8` | a heap C-string copy of the view; the caller frees it |
| `view.copy_to(buf: *u8, cap: i64) i64` | copy into `buf` as a C string, truncating; returns `view.len` |
| `StrSplit.new(s: *u8, sep: u8) StrSplit` | split on every `sep`, keeping empty pieces: `"a,,b"` gives `a`, `""`, `b`; `""` gives one empty piece (like Python's `s.split(sep)`) |
| `StrSplit.words(s: *u8) StrSplit` | split on runs of whitespace, skipping empty pieces: `" a  b "` gives `a`, `b` (like Python's `s.split()`) |
| `split.next(out: *StrView) bool` | store the next piece in `*out`; false when there are no more |

## Parsing numbers

Each parser reads from the start of `s` (leading whitespace is not skipped), stores the value through `out`, and returns the number of bytes consumed: **0** if there is no number there and **-1** if it does not fit; in both cases `*out` is left unchanged. Check `n == strlen(s)` to require that the whole string is a number.

| Function | Meaning |
| --- | --- |
| `str_parse_u64(s: *u8, out: *u64) i64` | decimal digits, no sign; up to 18446744073709551615 |
| `str_parse_i64(s: *u8, out: *i64) i64` | optional `+` or `-`, then decimal digits; -9223372036854775808 to 9223372036854775807 |
| `str_parse_hex(s: *u8, out: *u64) i64` | hex digits in either case, with an optional `0x`/`0X` prefix (`"0x"` alone parses as `0`, consuming 1 byte, like `strtoul`) |
| `str_parse_f64(s: *u8, out: *f64) i64` | `[+-]digits[.digits][(e\|E)[+-]digits]`, `.5` and `5.` included, or `inf`, `infinity`, `nan` (any case). An `e` without digits after it is not consumed |

`str_parse_f64` is **correctly rounded** (to nearest, ties to even) for inputs of any length: it computes with double-double arithmetic (about 106 bits) and, in the rare case that the input lies within 1e-10 of an ulp of halfway between two doubles, settles the rounding exactly with big-integer arithmetic. Overflow gives `inf` and underflow `0` (or the nearest subnormal), as in C's `strtod` and Python's `float()`.

## Formatting numbers

Each formatter writes a NUL-terminated string into `buf` and returns its length (without the NUL). `STR_INT_CAP` (24) bytes are always enough for the integer formatters and `STR_FIXED_CAP` (352) for the float ones.

| Function | Meaning |
| --- | --- |
| `str_fmt_i64(buf: *u8, v: i64) i64` | decimal, `-` when negative |
| `str_fmt_u64(buf: *u8, v: u64) i64` | decimal |
| `str_fmt_hex(buf: *u8, v: u64, min_digits: i64) i64` | lower-case hex without a prefix, zero-padded to at least `min_digits` (at most 16) |
| `str_fmt_fixed(buf: *u8, x: f64, digits: i64) i64` | exactly `digits` (0 to 40) decimals, like C's `%.*f`: the exact decimal value of the double, rounded half to even, never in scientific notation (`1e300` prints all 301 digits). `nan`, `inf`, `-inf`; `-0.0` keeps its sign |
| `str_fmt_float(buf: *u8, x: f64) i64` | up to 6 decimals with trailing zeros dropped: `2`, `0.5`, `3.141593`. Unlike `print_float`, never scientific; a negative value that rounds to zero prints `0` |

`str_fmt_fixed` therefore matches Python's `'%.*f' % (digits, x)` exactly, which `print_fixed` in core does not promise (it rounds through floating point, and switches to `e` notation above 2^64).

## StrBuf

`StrBuf { data: *u8, count: i64, cap: i64 }` is a growable string that is always NUL-terminated. A zero `StrBuf` (`var b: StrBuf;` or `StrBuf.new()`) is empty and allocates on the first append. The storage may move when it grows, so pointers from `str()` are valid only until the next change.

| Function | Meaning |
| --- | --- |
| `StrBuf.new() StrBuf` | an empty builder |
| `b.len() i64` | bytes in the buffer, not counting the NUL |
| `b.reserve(extra: i64)` | make room for `extra` more bytes |
| `b.append_str(s: *u8)` | append a C string |
| `b.append_bytes(p: *u8, n: i64)` | append `n` bytes |
| `b.append_char(c: u8)` | append one byte |
| `b.append_int(v: i64)` / `b.append_uint(v: u64)` | append in decimal |
| `b.append_hex(v: u64, min_digits: i64)` | append in hex (see `str_fmt_hex`) |
| `b.append_fixed(x: f64, digits: i64)` | append with exactly `digits` decimals (see `str_fmt_fixed`) |
| `b.append_float(x: f64)` | append with up to 6 decimals (see `str_fmt_float`) |
| `b.str() *u8` | the contents as a C string; `""` when nothing was ever appended |
| `b.truncate(n: i64)` | shorten to `n` bytes |
| `b.clear()` | empty the buffer, keeping its memory |
| `b.take() *u8` | hand the heap string to the caller, who frees it; the builder is left empty |
| `b.free()` | release the memory; the builder is empty and reusable |

The built-in `format(&b, "...", args)` appends formatted text to a `StrBuf` and returns the number of bytes appended (see [Formatted output](../language.md#formatted-output)); it goes through `str_fmt_to_strbuf(out: *FmtOut, p: *u8, n: i64)`, the `FmtOut` sink this module provides. `format(&b, "{:08x}", v)` does what `b.append_hex(v, 8)` does, with width, alignment and the other specs on top.

## Example

```rust
import "std/str";

fn main() i64 {
    // split "name=value" pairs and sum the values
    var pairs = StrSplit.new("apples=3,pears=12,plums=x,figs=7", ',');
    var pair: StrView;
    var total = 0;
    while pairs.next(&pair) {
        var item: [64]u8;
        pair.copy_to(&item[0], 64);
        let eq = str_find_char(&item[0], '=');
        var n: i64 = 0;
        let text = &item[0] + eq + 1;
        if eq < 0 || str_parse_i64(text, &n) != strlen(text) {
            println("skipping ", &item[0]);
            continue;
        }
        total += n;
    }

    var b = StrBuf.new();
    defer b.free();
    b.append_str("total ");
    b.append_int(total);
    b.append_str(", average ");
    b.append_fixed(total as f64 / 3.0, 2);
    b.append_str(", in hex 0x");
    b.append_hex(total as u64, 4);
    println(b.str());   // total 22, average 7.33, in hex 0x0016

    var x = 0.0;
    str_parse_f64("2.5e-3", &x);
    var buf: [STR_FIXED_CAP]u8;
    str_fmt_fixed(&buf[0], x, 6);
    println(&buf[0]);   // 0.002500
    return 0;
}
```

Output:

```
skipping plums=x
total 22, average 7.33, in hex 0x0016
0.002500
```

## Notes

- All names start with `str_`, `char_`, `StrView`, `StrSplit` or `StrBuf`, and `STR_` for constants. Internal helpers (`str_dd_*`, `str_scale10`, `str_parse_exact`, `str_cmp_mid`, `StrBig`, `str_f64_bits`, `str_f64_from_bits`, `str_pow2`, `str_starts_nocase`) are public like every name, so those names are taken too. `str_f64_bits(x) u64` and `str_f64_from_bits(b) f64` reinterpret a double's bits and are safe to use.
- `println(&buf)` on a local array prints its address (the type is `*[N]u8`); write `&buf[0]`, or keep a `let p: *u8 = &buf;`.
