// Slices: []T is a { ptr, len } pair that refers to memory owned by someone else.

struct Point { x: i64, y: i64 }
struct Rec { a: u8, b: i32, c: u16 }                     // 12 bytes
struct Wide { a: i64, b: i64, c: u8 }                    // 24 bytes: not a power of two
struct Buffer { name: []u8, data: []i32, used: i64 }
struct Table { rows: [3][]u8, count: i64 }

var g_nums: [6]i32 = [10, 20, 30, 40, 50, 60];
var g_all: []i32 = &g_nums;
var g_mid: []i32 = g_nums[2..5];
var g_name: []u8 = "global";
var g_empty: []u8;
var g_words: [3][]u8 = ["one", "two", "three"];
const GREETING: []u8 = "hi there";

fn sum(xs: []i64) i64 {
    var t = 0;
    for i in 0..xs.len { t += xs[i]; }
    return t;
}

fn sum32(xs: []i32) i64 {
    var t = 0;
    var i = 0;
    while i < xs.len {
        t += xs[i] as i64;
        i += 1;
    }
    return t;
}

fn first_half(xs: []i64) []i64 { return xs[..xs.len / 2]; }
fn second_half(xs: []i64) []i64 { return xs[xs.len / 2..]; }

fn fill(xs: []i64, start: i64) {
    for i in 0..xs.len { xs[i] = start + i; }
}

fn reverse(s: []u8) {
    var i = 0;
    var j = s.len - 1;
    while i < j {
        let t = s[i];
        s[i] = s[j];
        s[j] = t;
        i += 1;
        j -= 1;
    }
}

fn count_byte(s: []u8, c: u8) i64 {
    var n = 0;
    for i in 0..s.len {
        if s[i] == c { n += 1; }
    }
    return n;
}

fn bytes_equal(a: []u8, b: []u8) bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// advance a slice variable through its data
fn skip_spaces(s: []u8) []u8 {
    var r = s;
    while r.len > 0 && r[0] == ' ' { r = r[1..]; }
    return r;
}

fn word_count(text: []u8) i64 {
    var rest = skip_spaces(text);
    var n = 0;
    while rest.len > 0 {
        n += 1;
        while rest.len > 0 && rest[0] != ' ' { rest = rest[1..]; }
        rest = skip_spaces(rest);
    }
    return n;
}

fn longest(words: [][]u8) []u8 {
    var best = words[0];
    for i in 1..words.len {
        if words[i].len > best.len { best = words[i]; }
    }
    return best;
}

fn make_buffer(name: []u8, storage: []i32) Buffer {
    return Buffer { name: name, data: storage, used: 0 };
}

fn Buffer.push(self: *Buffer, v: i32) bool {
    if self.used == self.data.len { return false; }
    self.data[self.used] = v;
    self.used += 1;
    return true;
}

fn Buffer.items(self: *Buffer) []i32 { return self.data[..self.used]; }

// the slice variable itself is changed through a pointer
fn take_front(s: *[]i64, n: i64) []i64 {
    let front = (*s)[..n];
    *s = (*s)[n..];
    return front;
}

fn show(label: *u8, xs: []i64) {
    print(label, " [");
    for i in 0..xs.len {
        if i > 0 { print(", "); }
        print(xs[i]);
    }
    println("] len=", xs.len);
}

fn main() i64 {
    // ---- from arrays
    var a: [8]i64 = [1, 2, 3, 4, 5, 6, 7, 8];
    let whole: []i64 = &a;          // *[N]T converts to []T
    let mid = a[2..6];
    show("whole", whole);
    show("mid", mid);
    show("a[..3]", a[..3]);
    show("a[5..]", a[5..]);
    show("a[..]", a[..]);
    show("empty", a[4..4]);
    println(sum(whole), " ", sum(mid), " ", sum(&a), " ", sum(a[7..]), " ", sum(a[8..]));

    // ---- a slice shares the array's memory
    mid[0] = 30;
    a[3] = 40;
    println(a[2], " ", mid[1], " ", whole[2], " ", whole[3]);
    fill(a[4..], 100);
    show("filled", whole);

    // ---- slices of slices, bounds given by variables
    var lo = 1;
    var hi = 7;
    let inner = whole[lo..hi];
    let inner2 = inner[lo..hi - 3];
    show("inner", inner);
    show("inner2", inner2);
    show("halves", first_half(second_half(whole)));
    println(inner2.ptr == &a[2], " ", inner.ptr - whole.ptr, " ", inner2.len, " ", a.len);

    // ---- strings
    let s: []u8 = "hello, slices";      // a literal is a []u8 where one is wanted
    println(s, " (", s.len, " bytes)");
    println(s[7..], "|", s[..5], "|", s[3..9], "|", s[4..4], "|");
    println(count_byte(s, 'l'), " ", count_byte("mississippi", 's'), " ", count_byte("", 'x'));
    println(bytes_equal(s[..5], "hello"), " ", bytes_equal(s, "hello"), " ", bytes_equal("", s[2..2]));
    println(GREETING, " ", GREETING.len, " ", GREETING[3..]);
    var text: [16]u8;
    let cstr: *u8 = "reverse me";       // still a NUL-terminated *u8 here
    let n = strlen(cstr);
    mem_copy(&text, cstr, n);
    reverse(text[..n]);
    println(text[..n], " ", n);
    println(cstr[0..7], " ", cstr[8..n]); // slicing a raw pointer: no bounds known
    println(word_count("  the quick  brown fox "), " ", word_count(""), " ", word_count("x"));
    println("abc" as []u8, " ", ("abcdef" as []u8).len);

    // ---- element types of every size
    var bytes: [5]u8 = [1, 2, 3, 4, 5];
    var shorts: [5]i16 = [-1, -2, -3, -4, -5];
    var floats: [4]f64 = [0.5, 1.5, 2.5, 3.5];
    var f32s: [3]f32 = [1.25, 2.25, 3.25];
    var recs: [3]Rec = [Rec { a: 1, b: -100, c: 7 }, Rec { a: 2, b: -200, c: 8 }, Rec { a: 3, b: -300, c: 9 }];
    var wides: [3]Wide;
    let bs = bytes[1..4];
    let ss = shorts[1..];
    let fs = floats[..3];
    let f3: []f32 = &f32s;
    let rs = recs[1..];
    let ws: []Wide = &wides;
    for i in 0..ws.len { ws[i] = Wide { a: i * 10, b: i * 100, c: (i + 65) as u8 }; }
    println(bs[0], " ", bs[2], " ", ss[0], " ", ss[3], " ", fs[1] + fs[2], " ", f3[2]);
    println(rs[0].a, " ", rs[0].b, " ", rs[1].c, " ", rs.len, " ", ws[2].a, " ", ws[1].b, " ", wides[2].c);
    rs[1].b = 12345;
    ws[0] = ws[2];
    println(recs[2].b, " ", wides[0].a, " ", wides[0].b, " ", sizeof([]u8), " ", sizeof([]Wide));

    // ---- slices of structs, pointers into slices
    var pts: [4]Point = [Point { x: 1, y: 2 }, Point { x: 3, y: 4 }, Point { x: 5, y: 6 }, Point { x: 7, y: 8 }];
    let ps = pts[1..];
    let p1 = &ps[1];
    p1.x = 50;
    ps[2] = Point { x: 70, y: 80 };
    println(pts[2].x, " ", pts[3].x, " ", pts[3].y, " ", ps[0].y);

    // ---- slices inside structs, as arguments and results
    var storage: [4]i32;
    var buf = make_buffer("numbers", &storage);
    var pushed = 0;
    for v in 1..=6 {
        if buf.push((v * 11) as i32) { pushed += 1; }
    }
    let items = buf.items();
    println(buf.name, ": pushed ", pushed, " of 6, sum ", sum32(items), " last ", items[items.len - 1]);
    buf.data = buf.data[1..3];
    println(buf.data.len, " ", buf.data[0], " ", buf.data[1], " ", storage[2]);

    // ---- nested slices and arrays of slices
    var words: [4][]u8 = ["a", "list", "of", "strings"];
    let ws2: [][]u8 = &words;
    println(ws2.len, " ", ws2[3], " ", ws2[3].len, " ", ws2[1][3], " ", longest(ws2), " ", longest(ws2[..3]));
    words[0] = ws2[3][2..5];
    println(ws2[0], " ", words[0].len);
    var table = Table { count: 2 };
    table.rows[0] = "row zero";
    table.rows[1] = table.rows[0][4..];
    println(table.rows[0], "|", table.rows[1], "|", table.rows[2], "|", table.rows[2].len, " ", table.rows[1][0]);

    // ---- globals
    println(g_all.len, " ", g_all[5], " ", g_mid.len, " ", g_mid[0], " ", g_mid[2], " ", g_name, " ", g_empty.len);
    g_mid[1] = 44;
    g_all = g_all[1..];
    println(g_nums[3], " ", g_all[0], " ", g_all.len, " ", sum32(g_all), " ", sum32(g_nums[..2]));
    println(g_words[2], " ", g_words[1].len, " ", longest(&g_words));

    // ---- a zero slice, and a slice changed through a pointer
    var none: []i64;
    println(none.len, " ", none.ptr == null, " ", sum(none));
    var rest: []i64 = &a;
    let front = take_front(&rest, 3);
    show("front", front);
    show("rest", rest);
    rest = rest[1..];
    println(rest.len, " ", rest[0]);

    // ---- index expressions with every integer type
    let i8v: i8 = 3;
    let u8v: u8 = 4;
    let u64v: u64 = 5;
    let i32v: i32 = 6;
    println(whole[i8v], " ", whole[u8v], " ", whole[u64v], " ", whole[i32v], " ", whole[7]);
    return 0;
}
