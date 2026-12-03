// Layout of tuples: exactly a C struct of the elements in order. The expected numbers were
// checked against the C equivalents (clang), e.g. (u8, i64, u16) is
//   struct { uint8_t _0; int64_t _1; uint16_t _2; }    // size 24, align 8, offsets 0 8 16
struct Inner { a: u8, b: f32 }
enum Shape { Circle(f64), Empty }

fn off(base: *void, field: *void) i64 { return field as i64 - base as i64; }

fn main() {
    var a: (u8, i64, u16);
    println("(u8, i64, u16) ", sizeof((u8, i64, u16)), " ", off(&a, &a.0), " ", off(&a, &a.1), " ", off(&a, &a.2));
    var b: (u8, u8, u8);
    println("(u8, u8, u8) ", sizeof((u8, u8, u8)), " ", off(&b, &b.1), " ", off(&b, &b.2));
    var c: (i16, f32, u8, f64);
    println("(i16, f32, u8, f64) ", sizeof((i16, f32, u8, f64)), " ", off(&c, &c.1), " ", off(&c, &c.2), " ",
            off(&c, &c.3));
    var d: (bool, Inner, *u8);
    println("(bool, Inner, *u8) ", sizeof((bool, Inner, *u8)), " ", off(&d, &d.1), " ", off(&d, &d.1.b), " ",
            off(&d, &d.2));
    var e: ((u8, u32), (u8, u16), u8);
    println("((u8, u32), (u8, u16), u8) ", sizeof(((u8, u32), (u8, u16), u8)), " ", off(&e, &e.0.1), " ", off(&e, &e.1),
            " ", off(&e, &e.1.1), " ", off(&e, &e.2));
    var f: ([3]u8, i32, []u8);
    println("([3]u8, i32, []u8) ", sizeof(([3]u8, i32, []u8)), " ", off(&f, &f.1), " ", off(&f, &f.2));
    var g: (u8, Shape);
    println("(u8, Shape) ", sizeof((u8, Shape)), " ", off(&g, &g.1));
    var h: [3](i32, u8);
    println("[3](i32, u8) ", sizeof([3](i32, u8)), " ", off(&h, &h[1]), " ", off(&h, &h[2].1));
    println("|i64| i64 ", sizeof(|i64| i64), " fn(i64) i64 ", sizeof(fn(i64) i64));
    var k: (u8, |i64| i64);
    println("(u8, |i64| i64) ", sizeof((u8, |i64| i64)), " ", off(&k, &k.1));
}
