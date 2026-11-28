// std/path: basename, dirname, extension, stem, join, clean.
import "std/path";

var out: [64]u8;

fn base(p: *u8) { path_basename(p, &out[0], 64); println("basename(\"", p, "\") = \"", &out[0], "\""); }
fn dir(p: *u8) { path_dirname(p, &out[0], 64); println("dirname(\"", p, "\") = \"", &out[0], "\""); }
fn ext(p: *u8) { println("extension(\"", p, "\") = \"", path_extension(p), "\""); }
fn stem(p: *u8) { path_stem(p, &out[0], 64); println("stem(\"", p, "\") = \"", &out[0], "\""); }
fn join(a: *u8, b: *u8) { path_join(a, b, &out[0], 64); println("join(\"", a, "\", \"", b, "\") = \"", &out[0], "\""); }
fn clean(p: *u8) { path_clean(p, &out[0], 64); println("clean(\"", p, "\") = \"", &out[0], "\""); }
fn local(p: *u8) { println("is_local(\"", p, "\") = ", path_is_local(p)); }

fn main() i64 {
    base("/usr/lib/libc.so"); base("/usr/lib/"); base("lib"); base("/"); base("//"); base(""); base("a//b//");
    dir("/usr/lib/libc.so"); dir("/usr/lib/"); dir("/usr"); dir("usr"); dir("/"); dir(""); dir("a/b//c"); dir("a//b/"); dir("//x");
    ext("archive.tar.gz"); ext("a/b.c/Makefile"); ext(".bashrc"); ext("dir/.hidden.txt"); ext("name."); ext("dir.d/"); ext("");
    stem("src/main.mg"); stem(".profile"); stem("a.b.c"); stem("/");
    join("a", "b"); join("a/", "b"); join("", "b"); join("a", ""); join("/usr", "/etc"); join("/", "x"); join("a/b", "../c");
    clean("a//b/./c/.."); clean("/../x"); clean("../a/../.."); clean(""); clean("."); clean("./"); clean("/"); clean("//a//"); clean("a/../.."); clean("/a/b/../../.."); clean("abc/./def/");
    local("index.html"); local("a/../b"); local("../etc/passwd"); local("a/../../b"); local("/etc"); local(""); local("..x"); local(".");

    // results that do not fit
    var small: [4]u8;
    println("too small: ", path_basename("/x/abcd", &small[0], 4), " ", path_join("ab", "cd", &small[0], 4), " ",
            path_clean("abcd", &small[0], 4), " ", path_clean("abc", &small[0], 4), " \"", &small[0], "\"");
    println("exact fit: ", path_join("a", "b", &small[0], 4), " \"", &small[0], "\"");
    return 0;
}
