// std with traits: Map with keys of a type of the program (Eq + Hash), sort_ord and
// Vec.sort_ord (Ord), Vec's Display, Option and Result compared, hashed and printed.
import "std/map";
import "std/vec";
import "std/sort";
import "std/option";

struct Pt { x: i64, y: i64 }
impl Eq for Pt {}
impl Hash for Pt {}
impl Ord for Pt {}
impl Display for Pt {}

enum Suit { Hearts, Spades, Clubs(u8) }
impl Eq for Suit {}
impl Hash for Suit {}
impl Display for Suit {}

struct Name { first: []u8 }
impl Eq for Name {
    fn eq(self: *Name, o: *Name) bool {
        if self.first.len != o.first.len { return false; }
        for i in 0..self.first.len { if self.first[i] != o.first[i] { return false; } }
        return true;
    }
}
impl Hash for Name {
    fn hash(self: *Name) u64 {
        var h: u64 = 1469598103934665603;
        for c in self.first { h = (h ^ c as u64) * 1099511628211; }
        return h;
    }
}
fn main() {
    var grid: Map[Pt, i64];
    defer grid.free();
    for i in 0..200 { grid.put(Pt { x: i % 20, y: i / 20 }, i); }
    println(grid.len(), " ", grid.get_or(Pt { x: 3, y: 4 }, -1), " ", grid.get_or(Pt { x: 30, y: 4 }, -1), " ", grid.has(Pt { x: 19, y: 9 }));
    *grid.entry(Pt { x: 1, y: 1 }) += 1000;
    println(grid.get_or(Pt { x: 1, y: 1 }, -1), " ", grid.remove(Pt { x: 1, y: 1 }), " ", grid.remove(Pt { x: 1, y: 1 }), " ", grid.len());

    var suits: Map[Suit, i64];
    defer suits.free();
    suits.put(Suit.Hearts, 1);
    suits.put(Suit.Clubs(3), 2);
    suits.put(Suit.Clubs(4), 3);
    *suits.entry(Suit.Clubs(3)) += 10;
    println(suits.len(), " ", suits.get_or(Suit.Clubs(3), 0), " ", suits.get_or(Suit.Spades, 0));

    var names: Map[Name, i64];
    defer names.free();
    names.put(Name { first: "ada" }, 1815);
    names.put(Name { first: "grace" }, 1906);
    println(names.get_or(Name { first: "grace" }, 0), " ", names.get_or(Name { first: "alan" }, 0));

    var pts = [Pt { x: 2, y: 1 }, Pt { x: 1, y: 9 }, Pt { x: 2, y: 0 }, Pt { x: 1, y: 2 }];
    sort_ord(&pts);
    for p in pts { print(p, " "); }
    println("");
    var nums = [5.5, -1.0, 3.25];
    sort_ord(&nums);
    println(nums[0], " ", nums[1], " ", nums[2]);

    var v: Vec[Pt];
    defer v.free();
    v.push(Pt { x: 3, y: 3 });
    v.push(Pt { x: 0, y: 1 });
    v.push(Pt { x: 3, y: 0 });
    v.sort_ord();
    println(v);
    var w: Vec[i64];
    defer w.free();
    for x in [9, 2, 7] { w.push(x); }
    w.sort_ord();
    println(w, " ", w.len());

    let some = Option.Some(Pt { x: 1, y: 2 });
    let none: Option[Pt] = Option.None;
    println(some, " ", none, " ", some == Option.Some(Pt { x: 1, y: 2 }), " ", some == none, " ", none < some,
            " ", some.hash() == Option.Some(Pt { x: 1, y: 2 }).hash());
    let ok: Result[i64, *u8] = Result.Ok(3);
    let bad: Result[i64, *u8] = Result.Err("no");
    println(ok, " ", bad, " ", ok == Result[i64, *u8].Ok(3), " ", ok < bad);
}
