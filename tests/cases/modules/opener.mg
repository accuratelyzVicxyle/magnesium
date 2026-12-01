import "shapes"; // opens shapes.mg for the whole program

fn opener_area(n: i64) i64 {
    var s = square_of(n);
    return s.area();
}
