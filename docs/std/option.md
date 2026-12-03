# std/option

```rust
import "std/option";
```

Optional values and results (`lib/std/option.mg`): two generic [enums with payloads](../language.md#enums-with-payloads), taken apart with [`match`](../language.md#match) and [`is`](../language.md#is-testing-a-pattern), whose failures [`try`](../language.md#try-passing-failures-on) passes on.

```rust
enum Option[T] { None, Some(T) }        // a T, or nothing
enum Result[T, E] { Ok(T), Err(E) }     // a T, or an error of type E
```

- Values are made with the variants: `Option.Some(3)` (an `Option[i64]`, inferred from the payload), `Option[u8].None`, `Result.Ok(x)` and `Result.Err(e)`. Without type arguments the variant takes them from the type that is expected: `let o: Option[u8] = Option.Some(7);`, or `return Option.None;` in a function that returns an `Option[...]`.
- The zero value of an `Option` is `None` (that is why `None` comes first), and of a `Result` it is `Ok` with a zero value.
- Layout: a one-byte tag (`None` 0 / `Some` 1, `Ok` 0 / `Err` 1), then the payload, aligned for it: `Option[u8]` is 2 bytes, `Option[i64]` and `Option[*T]` are 16, `Result[i64, *u8]` is 16.
- Being generic, every method below is compiled only for the instances it is called on.
- The module is not part of std/core, so programs that declare names such as `Option` or `Some` themselves are not affected. `try` works the same on your own enums of the same shape (two variants, `Some(T)` and `None`, or `Ok(T)` and `Err(E)`).

## Option[T]

| Method | Meaning |
| --- | --- |
| `o.is_some() bool` | there is a value |
| `o.is_none() bool` | there is none |
| `o.unwrap() T` | the value; panics with `panic: Option.unwrap: the value is None` when there is none (exit status 1) |
| `o.expect(msg: *u8) T` | the value; panics with `panic: <msg>` when there is none |
| `o.unwrap_or(default: T) T` | the value, or `default` |
| `o.map[U](f: \|T\| U) Option[U]` | `Some(f(value))`, or `None` |
| `o.and_then[U](f: \|T\| Option[U]) Option[U]` | `f(value)`, or `None` |
| `o.or(other: Option[T]) Option[T]` | `o` if it has a value, else `other` |
| `o.ok_or[E](err: E) Result[T, E]` | `Ok(value)`, or `Err(err)` |
| `o.get() *T` | (`self: *Option[T]`) a pointer to the value inside `o`, to change it in place; `null` for `None` |
| `o.take() Option[T]` | (`self: *Option[T]`) `o`'s value, leaving `None` in its place |

## Result[T, E]

| Method | Meaning |
| --- | --- |
| `r.is_ok() bool` | it is a value |
| `r.is_err() bool` | it is an error |
| `r.unwrap() T` | the value; panics with `panic: Result.unwrap: the value is an Err` |
| `r.expect(msg: *u8) T` | the value; panics with `panic: <msg>` when it is an error |
| `r.unwrap_err() E` | the error; panics with `panic: Result.unwrap_err: the value is Ok` |
| `r.unwrap_or(default: T) T` | the value, or `default` |
| `r.map[U](f: \|T\| U) Result[U, E]` | `Ok(f(value))`, or the same error |
| `r.map_err[F](f: \|E\| F) Result[T, F]` | the same value, or `Err(f(error))` |

`map`, `and_then` and `map_err` take [closures](../language.md#closures), so the function can use local variables (`o.map(\|x\| x + offset)`); a plain function works too, and the closure's parameter type comes from the option (`o.map(\|x\| x * 2)`).
| `r.ok() Option[T]` | `Some(value)`, or `None` |
| `r.err() Option[E]` | `Some(error)`, or `None` |

## Traits

Both types implement [std's traits](traits.md) through derived impls whenever their payload types do: `Eq` (`o == Option.Some(3)`), `Ord` (`None` is less than any `Some`, `Ok` less than any `Err`, then the payloads), `Hash` (so they can be [map](map.md) keys) and `Display` (`println(o)` prints `Some(3)`, `None`, `Ok(7)` or `Err("no")`). For example `Option[i64]` has all four, `Option[f64]` has `Eq`, `Ord` and `Display` but not `Hash`.

## try

`try x` on an `Option` gives the value inside a `Some`, and on `None` returns `None` from the function (which must return an `Option` of any type). On a `Result` it gives the value inside an `Ok`, and on `Err(e)` returns `Err(e)` (the function must return a `Result` with the same error type). `try x else v` returns `v` instead, from any function. In a function that returns an `Option`, `try` on a negative code, `false` or `null` returns `None`; in one that returns a `Result[T, E]` with a signed integer `E`, a negative code is returned as `Err(code)`. The complete rules are in the [language reference](../language.md#try-passing-failures-on).

```rust
import "std/option";
import "std/os";

// The value of a decimal digit, or an error message.
fn digit(c: u8) Result[i64, *u8] {
    if c < '0' || c > '9' { return Result.Err("not a digit"); }
    return Result.Ok((c - '0') as i64);
}

// The first `n` bytes of a file; `try` turns a negative errno into Err(errno).
fn head(path: *u8, buf: *u8, n: i64) Result[i64, i64] {
    let fd = try os_open_read(path);
    defer os_close(fd);
    let got = try os_read(fd, buf, n);
    return Result.Ok(got);
}

fn find(xs: []i64, want: i64) Option[i64] {
    for i in 0..xs.len {
        if xs[i] == want { return Option.Some(i); }
    }
    return Option.None;
}

fn twice(x: i64) i64 { return 2 * x; }

fn main() {
    let xs = [4, 8, 15, 16, 23, 42];
    let a = find(&xs, 15);
    println(a.unwrap(), " ", find(&xs, 7).unwrap_or(-1), " ", a.map(twice).unwrap());
    match digit('x') {
        Ok(v) => { println("digit ", v); }
        Err(msg) => { println("error: ", msg); }
    }
    var buf: [16]u8;
    let r = head("docs/std/option.md", &buf[0], 9);
    if r is Ok(n) { println("read ", n, " bytes: ", buf[0..n]); }
    println(head("/nonexistent", &buf[0], 9).unwrap_err() == -OS_ENOENT);
    var slot = Option.Some(5);
    let p = slot.get();
    *p += 1;
    println(slot.take().unwrap(), " ", slot.is_none());
}
```

```text
2 -1 4
error: not a digit
read 9 bytes: # std/opt
true
6 true
```
