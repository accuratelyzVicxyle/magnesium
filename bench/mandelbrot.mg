// Mandelbrot set membership count: branchy floating-point inner loop.
const SIZE = 1600;
const MAX_ITER = 200;

fn escapes(cr: f64, ci: f64) bool {
    var zr = 0.0;
    var zi = 0.0;
    for i in 0..MAX_ITER {
        let zr2 = zr * zr;
        let zi2 = zi * zi;
        if zr2 + zi2 > 4.0 { return true; }
        zi = 2.0 * zr * zi + ci;
        zr = zr2 - zi2 + cr;
    }
    return false;
}

fn main() {
    var inside = 0;
    for y in 0..SIZE {
        let ci = 2.0 * y as f64 / SIZE as f64 - 1.0;
        for x in 0..SIZE {
            let cr = 3.0 * x as f64 / SIZE as f64 - 2.0;
            if !escapes(cr, ci) { inside += 1; }
        }
    }
    println(inside);
}
