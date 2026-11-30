# Roadmap

Where Magnesium is going, roughly in order. Nothing here is promised or scheduled; it is a
statement of direction, and a list of good places to help. If you want to work on something,
open an issue first so the design can be discussed.

## In progress

- **Ribbon, a hardened heap allocator**: hundreds of size classes, about a dozen kinds of bin
  with distinct jobs, out-of-line metadata, double-free and overflow detection, quarantine,
  guard pages, and inspection tools (`heap_stats`, `heap_check`, `heap_dump`).

## Next

- **A browser playground**: write Magnesium in a web page and see the machine code and the
  executable's layout instantly, with shareable links.
- **DNS and an `mgcurl` example**, so programs can reach hosts by name.
- **String formatting**: `fmt("x = {}, y = {}", x, y)` into a `StrBuf` or straight to output.
- **More than one error per compile**, and suggestions for typos.

## Language

- **Generics**, so containers like `Vec` can be typed without `*void`.
- **Error handling**: a way to return a value or an error and propagate it in one step,
  in the spirit of Zig's `try` or Rust's `?`.
- **Modules with private names**, replacing today's single global namespace.
- **Tagged unions** (sum types) and exhaustive `match` on them.
- **SIMD vector types** (`v4f32` and friends) for code that wants explicit data parallelism.
- **Compile-time memory safety**, beyond today's bounds checks and allocator hardening. This
  is a large design question, not a feature to bolt on.

## Platforms

- **ARM64**: a second backend, for Apple Silicon Macs and ARM Linux. The largest single item
  for reach.
- **Calling C libraries**, for when a program needs something the standard library lacks.
- Windows is not planned.

## Tooling

- **A language server** (completion, go to definition, inline errors) for VS Code and others.
- **A package manager**, once modules exist.
- **HTTPS** in `std/net`: TLS with certificate verification, all written in Magnesium.

## Long term

- **Self-hosting**: the compiler rewritten in Magnesium (the lexer and parser in
  `apps/mgfmt` are a first step).
- **Bootstrapping from a tiny, auditable seed**, so the whole toolchain can be rebuilt and
  checked from source without trusting a prebuilt compiler.
