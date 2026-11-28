// The Mandelbrot set as ASCII art:   magnesium run examples/mandelbrot.mg [WIDTH [HEIGHT [ITERATIONS]]]
//
// Each character is one point c of the complex plane; z -> z*z + c is iterated until |z|
// exceeds 2 or the iteration budget runs out. Points that escape quickly get light
// characters, slow ones dense characters, and points inside the set a '@'.

import "std/math";

const SHADES = " .,:;-=+*%#";      // 11 shades for escaping points

fn main(argc: i64, argv: **u8) i64 {
    var width = 78;
    var height = 29;
    var max_iter = 200;
    if argc > 1 { width = parse_int(argv[1]); }
    if argc > 2 { height = parse_int(argv[2]); } else if argc > 1 { height = width * 3 / 8; }
    if argc > 3 { max_iter = parse_int(argv[3]); }
    if width < 1 || height < 1 || max_iter < 1 {
        eprint("usage: mandelbrot [WIDTH [HEIGHT [ITERATIONS]]]\n");
        return 1;
    }
    // the view: real part -2.2 .. 1.0, imaginary part -1.2 .. 1.2
    let x0 = -2.2;
    let x1 = 1.0;
    let y0 = -1.2;
    let y1 = 1.2;
    let nshades = strlen(SHADES);
    for row in 0..height {
        let ci = y1 - (y1 - y0) * (row as f64 + 0.5) / height as f64;
        for col in 0..width {
            let cr = x0 + (x1 - x0) * (col as f64 + 0.5) / width as f64;
            var zr = 0.0;
            var zi = 0.0;
            var zr2 = 0.0;
            var zi2 = 0.0;
            var n = 0;
            while n < max_iter && zr2 + zi2 <= 4.0 {
                zi = 2.0 * zr * zi + ci;
                zr = zr2 - zi2 + cr;
                zr2 = zr * zr;
                zi2 = zi * zi;
                n += 1;
            }
            if n == max_iter {
                print_char('@');
            } else {
                // spread the escape counts logarithmically over the shades
                let shade = (nshades as f64 * ln(n as f64) / ln(max_iter as f64)) as i64;
                print_char(SHADES[min(shade, nshades - 1)]);
            }
        }
        print_char('\n');
    }
    return 0;
}
