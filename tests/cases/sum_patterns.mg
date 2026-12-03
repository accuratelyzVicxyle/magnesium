// Patterns: nested variants, constants inside a payload, several patterns per arm, guards,
// `_`, and `is` in `if` and `while` conditions.
import "std/option";

enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }
enum Token { Num(i64), Op(u8), Paren { open: bool }, End }
enum Color { Red, Green, Blue } // a plain enum: its members are constants

fn kind(o: Option[Shape]) *u8 {
    match o {
        Some(Shape.Circle(r)) if r > 1.0 => { return "big circle"; }
        Some(Shape.Circle(_)) => { return "small circle"; }
        Some(Shape.Rect { w, h }) if w == h => { return "square"; }
        Some(Shape.Rect { w: _, h: _ }) => { return "rect"; }
        Some(Shape.Empty), None => { return "nothing"; }
    }
}

fn weight(t: Token) i64 {
    match t {
        Token.Num(n) if n < 0 => { return -n; }
        Token.Num(n) => { return n; }
        Token.Op('+'), Token.Op('-') => { return 1; }
        Token.Op(_) => { return 2; }
        Token.Paren { open: true } => { return 10; }
        Token.Paren { open: false } => { return 11; }
        Token.End => { return 0; }
    }
}

fn hue(o: Option[Color]) *u8 {
    match o {
        Some(Color.Red) => { return "red"; }
        Some(c) if c == Color.Blue => { return "blue"; }
        Some(_) => { return "another color"; }
        None => { return "no color"; }
    }
}

// several patterns that bind the same names
fn width(s: Shape) f64 {
    match s {
        Shape.Circle(x), Shape.Rect { w: x, h: _ } => { return x; }
        Shape.Empty => { return 0.0; }
    }
}

fn next_token(text: *u8, pos: *i64) Option[Token] {
    let c = text[*pos];
    if c == 0 { return Option.None; }
    *pos += 1;
    if c >= '0' && c <= '9' { return Option.Some(Token.Num((c - '0') as i64)); }
    if c == '(' || c == ')' { return Option.Some(Token.Paren { open: c == '(' }); }
    return Option.Some(Token.Op(c));
}

fn main() {
    println(kind(Option.Some(Shape.Circle(2.0))), ", ", kind(Option.Some(Shape.Circle(0.5))), ", ",
            kind(Option.Some(Shape.Rect { w: 2.0, h: 2.0 })), ", ", kind(Option.Some(Shape.Rect { w: 1.0, h: 2.0 })),
            ", ", kind(Option.Some(Shape.Empty)), ", ", kind(Option.None));
    println(weight(Token.Num(-4)), " ", weight(Token.Num(5)), " ", weight(Token.Op('+')), " ", weight(Token.Op('*')),
            " ", weight(Token.Paren { open: true }), " ", weight(Token.Paren { open: false }), " ", weight(Token.End));
    println(hue(Option.Some(Color.Red)), ", ", hue(Option.Some(Color.Blue)), ", ", hue(Option.Some(Color.Green)), ", ",
            hue(Option[Color].None));
    println(width(Shape.Circle(1.5)), " ", width(Shape.Rect { w: 4.0, h: 1.0 }), " ", width(Shape.Empty));
    // `while ... is` binds the payload for the body
    var pos = 0;
    var total = 0;
    while next_token("1+(2*3)", &pos) is Some(t) {
        total += weight(t);
    }
    println("total ", total, " after ", pos, " characters");
    // `is` with a test of the payload, and in a plain boolean expression
    let o = Option.Some(Shape.Rect { w: 3.0, h: 3.0 });
    if o is Some(Shape.Rect { w, h }) && w == h { println("a square of side ", w); }
    let flags = [o is Some(Shape.Rect { w: _, h: _ }), o is None, o is Some(Shape.Circle(_))];
    println(flags[0], " ", flags[1], " ", flags[2]);
    // `match` on integers: guards and `_`
    for i in 0..5 {
        match i {
            0 => { print("zero "); }
            1, 3 if i > 2 => { print("three "); }
            1, 3 => { print("one "); }
            _ if i % 2 == 0 => { print("even "); }
            _ => { print("other "); }
        }
    }
    println();
}
