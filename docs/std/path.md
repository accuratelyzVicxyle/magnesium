# std/path

```rust
import "std/path";
```

Lexical operations on `/`-separated paths. Nothing here touches the file system, and the results are the same on macOS and Linux.

Functions that produce a path write it, NUL-terminated, into a caller buffer `out` of `cap` bytes (the NUL included) and return its length, or **-1** if it does not fit (then `out` holds an empty string when `cap > 0`). `out` must not overlap the input.

```rust
var buf: [256]u8;
path_join("/usr/local", "lib", &buf[0], 256);   // "/usr/local/lib"
path_basename("/usr/lib/", &buf[0], 256);        // "lib"
println(path_extension("archive.tar.gz"));       // ".gz"
```

## Functions

| Function | Meaning |
| --- | --- |
| `path_is_absolute(path) bool` | starts with `/` |
| `path_basename(path, out, cap) i64` | the last element, ignoring trailing slashes (POSIX `basename`) |
| `path_dirname(path, out, cap) i64` | everything before the last element (POSIX `dirname`) |
| `path_extension(path) *u8` | the last element's extension, dot included, as a pointer into `path`; `""` if none |
| `path_stem(path, out, cap) i64` | the last element without its extension |
| `path_join(a, b, out, cap) i64` | `a` and `b` with one `/` between them; `b` if it is absolute |
| `path_clean(path, out, cap) i64` | the shortest equivalent path, worked out from the text |
| `path_is_local(path) bool` | relative, and stays inside its starting point once cleaned |

## Examples of each

| Call | Result |
| --- | --- |
| `path_basename` of `/usr/lib/libc.so`, `/usr/lib/`, `lib`, `/`, `""` | `libc.so`, `lib`, `lib`, `/`, `.` |
| `path_dirname` of `/usr/lib/libc.so`, `/usr/lib/`, `/usr`, `usr`, `/`, `a/b//c` | `/usr/lib`, `/usr`, `/`, `.`, `/`, `a/b` |
| `path_extension` of `archive.tar.gz`, `Makefile`, `.bashrc`, `dir/.hidden.txt`, `dir.d/`, `name.` | `.gz`, `""`, `""`, `.txt`, `""`, `.` |
| `path_stem` of `src/main.mg`, `.profile`, `a.b.c` | `main`, `.profile`, `a.b` |
| `path_join` of (`a`,`b`), (`a/`,`b`), (`""`,`b`), (`a`,`""`), (`/usr`,`/etc`) | `a/b`, `a/b`, `b`, `a`, `/etc` |
| `path_clean` of `a//b/./c/..`, `/../x`, `../a/../..`, `""`, `//a//`, `abc/./def/` | `a/b`, `/x`, `../..`, `.`, `/a`, `abc/def` |
| `path_is_local` of `index.html`, `a/../b`, `../etc/passwd`, `a/../../b`, `/etc`, `""` | true, true, false, false, false, false |

`path_clean` follows the rules of Go's `filepath.Clean`: repeated slashes become one, `.` elements are removed, each `x/..` pair cancels, `..` at the root stays at the root, a trailing slash is dropped, and an empty result becomes `.`. Because it only looks at the text, a cleaned path can name a different file than the original when symbolic links are involved.

`path_is_local` is meant for checking untrusted relative paths, such as the path of an HTTP request (see `examples/httpd.mg`). It allocates a temporary buffer the size of the path.
