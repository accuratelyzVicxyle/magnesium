// std/option: Option[T] and Result[T, E], and `try` on them.
import "std/option";

fn find(xs: []i64, want: i64) Option[i64] {
    for i in 0..xs.len {
        if xs[i] == want { return Option.Some(i); }
    }
    return Option.None;
}

fn double(x: i64) i64 { return x * 2; }

fn half(x: i64) Option[i64] {
    if x % 2 == 0 { return Option.Some(x / 2); }
    return Option.None;
}

// `try` on an Option: the value, or None returned at once
fn twice_index(xs: []i64, want: i64) Option[i64] {
    let i = try find(xs, want);
    return Option.Some(i * 2);
}

fn digit(c: u8) Result[i64, *u8] {
    if c < '0' || c > '9' { return Result.Err("not a digit"); }
    return Result.Ok((c - '0') as i64);
}

// `try` on a Result: the value, or the same Err returned at once (errdefer runs)
fn two_digits(s: *u8) Result[i64, *u8] {
    errdefer println("  (two_digits failed)");
    let a = try digit(s[0]);
    let b = try digit(s[1]);
    return Result.Ok(a * 10 + b);
}

// `try x else v`: v is returned on failure, whatever the function returns
fn digit_or_minus(c: u8) i64 {
    return try digit(c) else -1;
}

// a failed negative code, false or null turns into None, and a negative code into Err(code)
fn checked_fd(code: i64) Option[i64] {
    let fd = try code;
    return Option.Some(fd);
}

fn checked_code(code: i64) Result[i64, i64] {
    let fd = try code;
    return Result.Ok(fd + 100);
}

fn first_char(p: *u8) Option[u8] {
    let q = try p;
    return Option.Some(q[0]);
}

fn main() {
    let xs = [5, 7, 9, 11];
    let a = find(&xs, 9);
    let b = find(&xs, 4);
    println(a.is_some(), " ", a.is_none(), " ", b.is_none(), " ", a.unwrap(), " ", b.unwrap_or(-1));
    println(a.map(double).unwrap(), " ", a.and_then(half).is_some(), " ", find(&xs, 7).and_then(half).is_none());
    println(twice_index(&xs, 11).unwrap(), " ", twice_index(&xs, 3).is_none());
    println(b.or(Option.Some(77)).unwrap(), " ", a.or(Option.Some(77)).unwrap());
    let r = two_digits("42");
    let s = two_digits("4x");
    println(r.unwrap(), " ", r.is_ok(), " ", s.is_err(), " ", s.unwrap_err());
    println(r.ok().unwrap(), " ", s.ok().is_none(), " ", s.err().unwrap(), " ", r.err().is_none());
    println(digit_or_minus('7'), " ", digit_or_minus('z'));
    println(b.ok_or(-5).unwrap_err(), " ", a.ok_or(-5).unwrap());
    println(r.map(double).unwrap(), " ", s.map(double).is_err(), " ", s.unwrap_or(0));
    println(checked_fd(3).unwrap(), " ", checked_fd(-9).is_none());
    println(checked_code(3).unwrap(), " ", checked_code(-13).unwrap_err());
    println(first_char("hi").unwrap(), " ", first_char(null).is_none());
    var m = Option.Some(5);
    let p = m.get();
    *p = 6;                       // changes the value inside m
    let t = m.take();             // leaves None behind
    println(t.unwrap(), " ", m.is_none(), " ", m.get() == null);
    let v: Option[u8] = Option.Some(200);
    println(v.unwrap(), " ", sizeof(Option[u8]), " ", sizeof(Option[i64]), " ", sizeof(Result[i64, *u8]));
    println(b.expect("there is no 4 in the list"));
}
