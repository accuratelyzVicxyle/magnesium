# Roadmap

Where Magnesium is going, roughly in order. Nothing here is promised or scheduled; it is a
statement of direction, and a list of good places to help. If you want to work on something,
open an issue first so the design can be discussed.

## Recently shipped (0.3.0)

An ARM64 back end, automatic vectorization (SSE2 and NEON), generics, modules with private
names, compile-time-checked formatting, `try` and `errdefer`, several errors per compile with
suggestions, the mglsp language server, the browser playground, the Ribbon heap, and DNS with
`mgcurl`. The [changelog](CHANGELOG.md) has the details.

## Next

- **ARM64 on real hardware**: run the test suite on Apple silicon and on ARM Linux machines,
  including kernels with 16 KiB and 64 KiB pages; branch relaxation, so that a single function
  may be larger than 1 MiB of code.
- **The language server learns generics and modules**: hover, go to definition and completion
  through `m.x` and generic instances (its parser already reads them).

## Language

- **Generics**: done (`Vec[T]`, `Map[K, V]`). Next: constraints on type parameters, inference from
  the expected type, generic methods called with explicit type arguments.
- **Richer error values**: `try` passes on negative codes, `false` and `null`; with tagged
  unions, a function could return a value *or* a typed error.
- **Modules with private names**: done (`import "x" as m;`, `priv`). Next: moving lib/std to
  module-style imports with short names.
- **Tagged unions** (sum types) and exhaustive `match` on them.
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
- Windows is not planned.

## Tooling

- **A package manager**, now that modules exist.
- **HTTPS** in `std/net`: TLS with certificate verification, all written in Magnesium.

## Long term

- **Self-hosting**: the compiler rewritten in Magnesium (the lexer and parser in
  `apps/mgfmt` are a first step).
- **Bootstrapping from a tiny, auditable seed**, so the whole toolchain can be rebuilt and
  checked from source without trusting a prebuilt compiler.
