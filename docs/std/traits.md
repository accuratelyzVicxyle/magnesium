# std's traits

```rust
// part of std/core: no import needed
trait Eq { fn eq(self: *Self, other: *Self) bool; }
trait Ord { fn less(self: *Self, other: *Self) bool; }
trait Hash { fn hash(self: *Self) u64; }
trait Display { fn fmt(self: *Self, out: *FmtOut); }
trait Add { fn add(self: Self, other: Self) Self; }      // also Sub, Mul, Div, Rem
trait Neg { fn neg(self: Self) Self; }
trait Scalar {}
```

The traits at the end of `lib/std/core.mg`, which is part of every program. The compiler gives them a meaning (see [Traits](../language.md#traits) in the language reference): operators on structs and enums with payloads call them, `print`, `println` and `{}` call `Display`, `std/map` hashes keys with `Hash`, and the built-in types implement them already. Traits have a namespace of their own, so these names take nothing away from programs: a program may still declare a struct or a function called `Hash` or `Display`.

| Trait | Function | What uses it | Built-in types that implement it |
| --- | --- | --- | --- |
| `Eq` | `eq(self: *Self, other: *Self) bool` | `==`, `!=`; `std/map`'s keys | integers, floats, `bool`, pointers, functions |
| `Ord` | `less(self: *Self, other: *Self) bool` (a strict order) | `<`, `<=`, `>`, `>=`; `sort_ord` | integers, floats, pointers, functions |
| `Hash` | `hash(self: *Self) u64` | `std/map`'s keys | integers, `bool`, pointers, functions |
| `Display` | `fmt(self: *Self, out: *FmtOut)` | `print`, `println`, `{}` in `printf` and `format` | integers, floats, `bool`, text (`*u8`, `*[N]u8`, `[]u8`), pointers, functions |
| `Add` `Sub` `Mul` `Div` | `add(self: Self, other: Self) Self`, ... | `+` `-` `*` `/` and `+=` ... | integers, floats |
| `Rem` | `rem(self: Self, other: Self) Self` | `%`, `%=` | integers |
| `Neg` | `neg(self: Self) Self` | `-x` | integers, floats |
| `Scalar` | (none) | `if T: Scalar` in generic code | integers, floats, `bool`, pointers, functions (only the compiler implements it) |

What the built-in implementations do is what the operators do: `i64.less` is `<`, `f64.eq` is IEEE `==` (so a NaN is not equal to itself), a pointer's `hash` hashes its address. An integer's (or `bool`'s, a pointer's) `hash` is MurmurHash3's 64-bit finalizer of the value widened to 64 bits, the same mixing `std/map` uses. Their methods exist as soon as something calls them as methods (`x.hash()`, `a.less(&b)`), takes them as values or puts them in a vtable; their names in the executable are `i64.hash`, `f64.less` and so on.

## Implementing them

`Eq`, `Ord`, `Hash` and `Display` can be **derived**: an impl that leaves the function out gets one written by the compiler, field by field (for an enum with payloads: the tag, then the payload of the variant).

| Trait | Derived function |
| --- | --- |
| `Eq` | every field equal (`==`); an enum: the same variant and equal payloads |
| `Ord` | the first field that differs decides (`<`); an enum: the variant declared first is the smaller one, then the payloads |
| `Hash` | the fields' hashes combined with boost's `hash_combine` (64-bit constant); an enum starts from its tag's hash |
| `Display` | `Point { x: 1, y: 2 }`, `Circle(2)`, `Rect { w: 1, h: 2 }`, `Empty`; `*u8` and `[]u8` fields in quotes, arrays and slices as `[1, 2]` |

Each field's type must implement the trait (an array's element type); otherwise the impl is an error naming the field. A derived `Eq`/`Hash` compares and hashes pointer fields by address, and a `[]u8` field has no `Eq` or `Hash`: write those functions yourself when a field needs another meaning. Hashes must agree with `Eq`: values that are equal must have equal hashes, which the derived pair does.

```rust
import "std/map";

struct Point { x: i64, y: i64 }
impl Eq for Point {}
impl Hash for Point {}
impl Display for Point {}

struct Celsius { deg: f64 }
impl Display for Celsius {
    fn fmt(self: *Celsius, out: *FmtOut) { format(out, "{:.1} °C", self.deg); }
}

fn main() {
    var seen: Map[Point, Celsius];
    defer seen.free();
    seen.put(Point { x: 1, y: 2 }, Celsius { deg: 21.5 });
    seen.put(Point { x: 3, y: 4 }, Celsius { deg: -3.25 });
    printfln("{} -> {}", Point { x: 3, y: 4 }, seen.get_or(Point { x: 3, y: 4 }, Celsius { deg: 0.0 }));
    println(seen.has(Point { x: 1, y: 2 }), " ", seen.has(Point { x: 2, y: 1 }));
}
```

```text
Point { x: 3, y: 4 } -> -3.3 °C
true false
```

`Display.fmt` writes into a [`FmtOut`](core.md), usually with `format(out, "...", ...)`; that works for `print`, `println`, `printf` (to standard output) and `format` into a buffer, a `StrBuf` or a `FmtOut` of your own alike. A format spec (`{:>8}`) on a value printed through `Display` is an error: the value's `fmt` decides its text.

## In the standard library

| Module | Implements |
| --- | --- |
| [std/option](option.md) | `Eq`, `Ord`, `Hash`, `Display` for `Option[T]` and `Result[T, E]` whose payload types have them (derived: `None` before `Some`, `Ok` before `Err`) |
| [std/vec](vec.md) | `Display` for `Vec[T]` with `T: Display` (`[1, 2, 3]`); `v.sort_ord()` for `T: Ord` |
| [std/sort](sort.md) | `sort_ord(xs)`: a stable sort of a slice whose elements implement `Ord` |
| [std/map](map.md) | `Map[K, V]` takes keys that implement `Eq` and `Hash` (as well as every scalar type) |
