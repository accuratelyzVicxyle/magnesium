// Imported with `as` by modules_open.mg, and plainly by modules/opener.mg: a plain import
// anywhere opens a file, so its names are then shared (and also reachable as `s.name`).

struct Square { side: i64 }
fn Square.area(self: *Square) i64 { return self.side * self.side; }
fn square_of(n: i64) Square { return Square { side: n }; }
