// std/path - lexical operations on '/'-separated paths. Nothing here touches
// the file system.
//
// Functions that produce a path write it, NUL-terminated, into a caller
// buffer `out` of `cap` bytes (the NUL included) and return its length, or
// -1 if it does not fit (`out` then holds an empty string when cap > 0).
// `out` must not overlap the input.

fn path_is_absolute(path: *u8) bool { return path[0] == '/'; }

// Copy n bytes of `src` into out as a string; -1 if it does not fit.
fn path_put(out: *u8, cap: i64, src: *u8, n: i64) i64 {
    if n + 1 > cap {
        if cap > 0 { out[0] = 0; }
        return -1;
    }
    mem_copy(out, src, n);
    out[n] = 0;
    return n;
}

// The last element of `path`, ignoring trailing slashes (POSIX basename):
// "/usr/lib/" -> "lib", "a.txt" -> "a.txt", "/" -> "/", "" -> ".".
fn path_basename(path: *u8, out: *u8, cap: i64) i64 {
    var end = strlen(path);
    if end == 0 { return path_put(out, cap, ".", 1); }
    while end > 1 && path[end - 1] == '/' { end -= 1; }
    if end == 1 && path[0] == '/' { return path_put(out, cap, "/", 1); }
    var start = end;
    while start > 0 && path[start - 1] != '/' { start -= 1; }
    return path_put(out, cap, path + start, end - start);
}

// Everything before the last element (POSIX dirname):
// "/usr/lib" -> "/usr", "/usr/" -> "/", "a/b//c" -> "a/b", "file" -> ".", "/" -> "/".
fn path_dirname(path: *u8, out: *u8, cap: i64) i64 {
    var end = strlen(path);
    while end > 1 && path[end - 1] == '/' { end -= 1; }     // trailing slashes
    while end > 0 && path[end - 1] != '/' { end -= 1; }     // the last element
    if end == 0 { return path_put(out, cap, ".", 1); }
    while end > 1 && path[end - 1] == '/' { end -= 1; }     // the slashes before it
    return path_put(out, cap, path, end);
}

// The extension of the last element, dot included, as a pointer into `path`:
// "a/b.tar.gz" -> ".gz", "Makefile" -> "", ".bashrc" -> "", "dir.d/x" -> "".
// A path ending in '/' has no extension.
fn path_extension(path: *u8) *u8 {
    let n = strlen(path);
    var i = n;
    while i > 0 && path[i - 1] != '/' {
        i -= 1;
        if path[i] == '.' {
            if i == 0 || path[i - 1] == '/' { break; } // a leading dot names a hidden file
            return path + i;
        }
    }
    return path + n;
}

// The last element without its extension: "src/main.mg" -> "main",
// ".profile" -> ".profile".
fn path_stem(path: *u8, out: *u8, cap: i64) i64 {
    let n = path_basename(path, out, cap);
    if n <= 0 { return n; }
    let ext = path_extension(out);
    let len = ext - out;
    if len > 0 && ext[0] == '.' {
        out[len] = 0;
        return len;
    }
    return n;
}

// Join two paths with exactly one '/' between them: ("a", "b") -> "a/b",
// ("a/", "b") -> "a/b", ("", "b") -> "b", ("a", "") -> "a". If `b` is absolute
// the result is `b`. No other cleaning is done (see path_clean).
fn path_join(a: *u8, b: *u8, out: *u8, cap: i64) i64 {
    let la = strlen(a);
    let lb = strlen(b);
    if b[0] == '/' || la == 0 { return path_put(out, cap, b, lb); }
    if lb == 0 { return path_put(out, cap, a, la); }
    var slash = 1;
    if a[la - 1] == '/' { slash = 0; }
    let total = la + slash + lb;
    if total + 1 > cap {
        if cap > 0 { out[0] = 0; }
        return -1;
    }
    mem_copy(out, a, la);
    if slash == 1 { out[la] = '/'; }
    mem_copy(out + la + slash, b, lb);
    out[total] = 0;
    return total;
}

// The shortest equivalent path, worked out from the text alone: repeated
// slashes become one, "." elements go, "x/.." pairs cancel, ".." at the root
// stays at the root, and a trailing slash is dropped. An empty result is ".".
// "a//b/./c/.." -> "a/b", "/../x" -> "/x", "../a/../.." -> "../..".
// (Symbolic links can make the result name a different file than the input.)
fn path_clean(path: *u8, out: *u8, cap: i64) i64 {
    let n = strlen(path);
    if cap < 2 {
        if cap > 0 { out[0] = 0; }
        return -1;
    }
    let rooted = path[0] == '/';
    var w = 0;        // bytes written
    var dotdot = 0;   // where ".." can no longer be cancelled
    var r = 0;
    if rooted {
        out[0] = '/';
        w = 1;
        dotdot = 1;
        r = 1;
    }
    while r < n {
        if path[r] == '/' {
            r += 1;
        } else if path[r] == '.' && (r + 1 == n || path[r + 1] == '/') {
            r += 1;
        } else if path[r] == '.' && path[r + 1] == '.' && (r + 2 == n || path[r + 2] == '/') {
            r += 2;
            if w > dotdot {
                w -= 1;
                while w > dotdot && out[w] != '/' { w -= 1; }
            } else if !rooted {
                if w + 3 >= cap { out[0] = 0; return -1; }
                if w > 0 { out[w] = '/'; w += 1; }
                out[w] = '.';
                out[w + 1] = '.';
                w += 2;
                dotdot = w;
            }
        } else {
            if rooted && w != 1 || !rooted && w != 0 {
                if w + 1 >= cap { out[0] = 0; return -1; }
                out[w] = '/';
                w += 1;
            }
            while r < n && path[r] != '/' {
                if w + 1 >= cap { out[0] = 0; return -1; }
                out[w] = path[r];
                w += 1;
                r += 1;
            }
        }
    }
    if w == 0 {
        out[0] = '.';
        w = 1;
    }
    out[w] = 0;
    return w;
}

// Does the cleaned `path` stay inside its starting point? False for absolute
// paths and for relative paths that climb out with "..". Useful for refusing
// "../../etc/passwd" in a file server.
fn path_is_local(path: *u8) bool {
    if path[0] == '/' || path[0] == 0 { return false; }
    let n = strlen(path);
    let buf: *u8 = alloc(n + 2);
    defer free(buf);
    let len = path_clean(path, buf, n + 2);
    if len < 0 { return false; }
    if len >= 2 && buf[0] == '.' && buf[1] == '.' && (len == 2 || buf[2] == '/') { return false; }
    return true;
}
