// The std functions that take callbacks take closures: Option.map / and_then, Result.map /
// map_err, Vec[T].sort, sort_slice. Plain functions still work (they convert to closures).
import "std/option";
import "std/vec";
import "std/sort";

struct Person { name: *u8, age: i64 }

fn less_i64(a: i64, b: i64) bool { return a < b; }
fn if_even(x: i64) Option[i64] { if x % 2 == 0 { return Option.Some(x); } return Option.None; }
fn pick(c: bool, a: bool, b: bool) bool { if c { return a; } return b; }

fn main() {
    let opt = Option.Some(21);
    let offset = 100;
    println(opt.map(|x| x * 2).unwrap(), " ", opt.map(|x| x + offset).unwrap(), " ",
            opt.map(|x| x as f64 / 2.0).unwrap());
    let none: Option[i64] = Option.None;
    println(none.map(|x| x + offset).is_none(), " ", opt.and_then(if_even).is_none(), " ",
            opt.and_then(|x| if_even(x + 1)).unwrap());
    let o = Option.Some(Person { name: "ann", age: 31 });
    let years = 2;
    let older = o.map(|p| Person { name: p.name, age: p.age + years });
    if older is Some(p) { println(p.name, " ", p.age); }

    let r: Result[i64, *u8] = Result.Ok(5);
    let factor = 3;
    let e: Result[i64, i64] = Result.Err(7);
    println(r.map(|x| x * factor).unwrap(), " ", e.map_err(|c| c + factor).unwrap_err(), " ",
            e.map(|x| x + 1).is_err());

    var v = Vec[i64].new();
    for x in [5, 3, 9, 1, 7] { v.push(x); }
    v.sort(|a, b| a > b);
    for x in v.items() { print(x, " "); }
    v.sort(less_i64);
    for x in v.items() { print(x, " "); }
    println();

    var people = Vec[Person].new();
    people.push(Person { name: "ann", age: 31 });
    people.push(Person { name: "bob", age: 25 });
    people.push(Person { name: "cy", age: 40 });
    people.push(Person { name: "dee", age: 25 });
    let oldest_first = true;
    people.sort(|a, b| pick(oldest_first, a.age > b.age, a.age < b.age));
    for p in people.items() { print(p.name, " "); } // stable: bob before dee
    println();

    var xs = [4, 2, 8, 6];
    sort_slice(xs[..], |a, b| a < b);
    for x in xs { print(x, " "); }
    var words = ["pear", "fig", "banana", "kiwi"];
    sort_slice(words[..], |a, b| str_len(a) < str_len(b));
    for w in words { print(w, " "); }
    println();

    var pairs = Vec[(i64, *u8)].new();
    pairs.push((3, "c"));
    pairs.push((1, "a"));
    pairs.push((2, "b"));
    pairs.sort(|p, q| p.0 < q.0);
    for (n, s) in pairs.items() { print(n, s, " "); }
    println();
}

fn str_len(s: *u8) i64 {
    var n = 0;
    while s[n] != 0 { n += 1; }
    return n;
}
