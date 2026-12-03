# Roadmap

Where Magnesium is going, roughly in order. Nothing here is promised or scheduled; it is a
statement of direction, and a list of good places to help. If you want to work on something,
open an issue first so the design can be discussed.

## Recently shipped

**0.4.0:** enums with payloads and exhaustive `match` with nested patterns, `Option` and
`Result` with `try`; tuples, destructuring and closures; traits with bounds checked at the
definition, trait objects (`*dyn Trait`), operator overloading and derived `Eq`/`Ord`/`Hash`/
`Display`; inline assembly for x86-64 and ARM64, unions, packed structs, explicit alignment and
volatile accesses. **0.3.0:** the ARM64 back end, automatic vectorization, generics and modules,
formatted output and `try`, several errors per compile, the mglsp language server, the browser
playground and the Ribbon heap. The [changelog](CHANGELOG.md) has the details.

## Next

- **ARM64 on real hardware**: run the test suite on Apple silicon and on ARM Linux machines,
  including kernels with 16 KiB and 64 KiB pages; branch relaxation, so that a single function
  may be larger than 1 MiB of code.
- **The language server learns the new language**: hover, go to definition and completion
  through modules, generic instances, trait methods and closures (its parser already reads all
  of them).

## Language

- **`match` as an expression**, and `if` as an expression.
- **Generics**: inference from the expected type, generic methods called with explicit type
  arguments.
- **Traits**: generic traits and associated types (`Index` for `a[i]`, `Iterator[T]` for
  `for x in`), operators between different types (`Vec2 * f64`), format specs on `Display` values.
- **Closures and tuples**: by-reference captures for closures that provably do not escape;
  ordering and printing for tuples.
- **Modules**: moving lib/std to module-style imports with short names.
- **SIMD vector types** for the loops the automatic vectorizer must refuse (floating-point sums,
  mixed element sizes, data-dependent control flow): 16-byte values such as `f32x4` and `u8x16`,
  lane-wise operators, comparison masks and `select`, shuffles, and reductions in a stated order,
  so the programmer chooses any change in rounding. The vector IR they need already exists.
- **Compile-time memory safety**, beyond today's bounds checks and allocator hardening. This
  is a large design question, not a feature to bolt on.

## Performance

- **More loops vectorized**: integer sums into wider accumulators (`i32` added into `i64`),
  strided accesses such as struct fields, and clamps with two constant bounds.
- **Wider vectors**: AVX2 on x86-64, and SVE where ARM machines have it.

## Platforms

- **Calling C libraries**, for when a program needs something the standard library lacks.
- **Inline assembly**: AVX/VEX and SVE instructions, top-level `asm`, and unwind information for
  pushes and pops inside a block.
- Windows is not planned.

## Tooling

- **A package manager**, now that modules exist.
- **HTTPS** in `std/net`: TLS with certificate verification, all written in Magnesium.

## Long term

- **Self-hosting**: the compiler rewritten in Magnesium (the lexer and parser in
  `apps/mgfmt` are a first step).
- **Bootstrapping from a tiny, auditable seed**, so the whole toolchain can be rebuilt and
  checked from source without trusting a prebuilt compiler.
