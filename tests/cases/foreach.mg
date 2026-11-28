// `for x in collection`, and inclusive ranges `a..=b`.

struct Item { name: []u8, qty: i64, price: f64 }

var g_primes: [5]i64 = [2, 3, 5, 7, 11];
var g_cleanups: i64;

fn total(xs: []i64) i64 {
    var t = 0;
    for x in xs { t += x; }
    return t;
}

fn max_of(xs: []f64) f64 {
    var m = xs[0];
    for x in xs {
        if x > m { m = x; }
    }
    return m;
}

fn find(xs: []i32, want: i32) i64 {
    var i = 0;
    for x in xs {
        if x == want { return i; }
        i += 1;
    }
    return -1;
}

fn count_range(a: i64, b: i64) i64 {
    var n = 0;
    for i in a..=b { n += 1; }
    return n;
}

fn make() [4]i64 { return [9, 8, 7, 6]; }

fn main() i64 {
    // ---- arrays, by value
    var a: [5]i64 = [10, 20, 30, 40, 50];
    for x in a { print(x, " "); }
    println();
    var sum = 0;
    for x in a { sum += x; }
    println(sum, " ", total(&a), " ", total(a[1..4]), " ", total(a[5..]));

    // x is a copy: changing the array through x is impossible, but the body may change the array
    var i = 0;
    for x in a {
        a[i] = x * 2;
        i += 1;
    }
    for x in a { print(x, " "); }
    println();

    // ---- other element types
    var bytes: [4]u8 = ['m', 'g', '!', '\n'];
    for b in bytes { print_char(b); }
    var fl: [4]f64 = [1.5, -2.0, 9.25, 3.0];
    println(max_of(&fl), " ", max_of(fl[..2]));
    var flags: [3]bool = [true, false, true];
    for f in flags { print(f, " "); }
    println();
    var i32s: [6]i32 = [5, -4, 3, -2, 1, 0];
    println(find(&i32s, -2), " ", find(&i32s, 7), " ", find(i32s[4..], 0));

    // ---- structs are copied into the loop variable
    var items: [3]Item = [
        Item { name: "bolt", qty: 100, price: 0.25 },
        Item { name: "nut", qty: 250, price: 0.1 },
        Item { name: "gear", qty: 3, price: 12.5 },
    ];
    var worth = 0.0;
    for it in items {
        println(it.name, ": ", it.qty, " x ", it.price);
        worth += it.qty as f64 * it.price;
    }
    println(worth);
    for it in items[1..] {
        let p = &it;          // the address of the copy
        p.qty = 0;
    }
    println(items[1].qty, " ", items[2].qty);

    // ---- slices of slices
    var names: [3][]u8 = ["ada", "grace", "linus"];
    for name in names {
        var vowels = 0;
        for c in name {
            match c {
                'a', 'e', 'i', 'o', 'u' => { vowels += 1; }
                else => { }
            }
        }
        print(name, "=", vowels, " ");
    }
    println();

    // ---- break, continue, defer
    for x in g_primes {
        if x == 3 { continue; }
        if x == 11 { break; }
        defer g_cleanups += 1;
        print(x, " ");
    }
    println("cleanups=", g_cleanups);

    // ---- nested loops over the same array
    var pairs = 0;
    for x in g_primes {
        for y in g_primes {
            if x < y && (x + y) % 2 == 0 { pairs += 1; }
        }
    }
    println(pairs);

    // ---- the collection is evaluated once; a slice variable can change in the body
    var view = a[..];
    var seen = 0;
    for x in view {
        view = view[..1];
        seen += 1;
    }
    println(seen, " ", view.len);

    // ---- pointer to array, array temporaries, empty collections
    let pa = &a;
    var t2 = 0;
    for x in pa { t2 += x; }
    for x in make() { t2 += x; }
    var empty: [0]i64;
    for x in empty { t2 += 1000; }
    var none: []i64;
    for x in none { t2 += 1000; }
    println(t2);

    // ---- inclusive ranges
    for k in 1..=5 { print(k, " "); }
    println();
    for k in 3..=3 { print(k, " "); }
    for k in 4..=3 { print("never "); }
    println();
    println(count_range(0, 9), " ", count_range(5, 5), " ", count_range(6, 5), " ", count_range(-3, 3));

    // the end may be the largest value of the type
    var n = 0;
    let top: u8 = 255;
    for b in 250..=top { n += 1; }
    for b in 0..=top { n += 1; }
    let i8max: i8 = 127;
    for c in 120..=i8max { n += 1; }
    let big: i64 = 9223372036854775807;
    for v in big - 2..=big { n += 1; }
    let ubig: u64 = 18446744073709551615;
    for v in ubig - 1..=ubig { n += 1; }
    println(n);

    var evens = 0;
    for k in 0..=20 {
        if k % 2 == 1 { continue; }
        if k > 12 { break; }
        evens += k;
    }
    println(evens);
    var lo = 2;
    var hi = 4;
    for k in lo..=hi {
        hi = 100;     // the bounds were fixed when the loop started
        print(k, " ");
    }
    println();
    for k in 0..3 { print(k, " "); } // the half-open range still excludes its end
    println();
    return 0;
}
