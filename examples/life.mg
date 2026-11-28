// Conway's Game of Life:   magnesium run examples/life.mg [GENERATIONS [EVERY]]
//
// Starts from Bill Gosper's glider gun next to an R-pentomino on a 64 x 32 board whose
// edges wrap around (a torus). Prints the board at generation 0, every EVERY generations
// and at the end, with the population of each frame. Deterministic: the same arguments
// always print the same frames.

const W = 64;
const H = 32;

struct Board { cells: [H][W]u8 }

// Bill Gosper's glider gun (36 x 9) and the R-pentomino; 'O' is a live cell.
var GUN: [9]*u8 = [
    "........................O",
    "......................O.O",
    "............OO......OO............OO",
    "...........O...O....OO............OO",
    "OO........O.....O...OO",
    "OO........O...O.OO....O.O",
    "..........O.....O.......O",
    "...........O...O",
    "............OO",
];
var RPENTOMINO: [3]*u8 = [".OO", "OO.", ".O."];

// Place a pattern of `n` rows with its top left corner at (x0, y0).
fn Board.place(self: *Board, rows: **u8, n: i64, x0: i64, y0: i64) {
    for r in 0..n {
        let row = rows[r];
        var i = 0;
        while row[i] != 0 {
            if row[i] == 'O' { self.cells[(y0 + r) % H][(x0 + i) % W] = 1; }
            i += 1;
        }
    }
}

fn Board.population(self: *Board) i64 {
    var n = 0;
    for y in 0..H {
        for x in 0..W { n += self.cells[y][x] as i64; }
    }
    return n;
}

// One generation from `src` into `dst`: born with 3 neighbours, survives with 2 or 3.
fn step(src: *Board, dst: *Board) {
    for y in 0..H {
        let up = (y + H - 1) % H;
        let down = (y + 1) % H;
        for x in 0..W {
            let left = (x + W - 1) % W;
            let right = (x + 1) % W;
            let n = src.cells[up][left] + src.cells[up][x] + src.cells[up][right]
                  + src.cells[y][left] + src.cells[y][right]
                  + src.cells[down][left] + src.cells[down][x] + src.cells[down][right];
            if n == 3 || (n == 2 && src.cells[y][x] == 1) { dst.cells[y][x] = 1; } else { dst.cells[y][x] = 0; }
        }
    }
}

fn show(b: *Board, gen: i64) {
    println("generation ", gen, ", population ", b.population());
    print_char('+');
    for x in 0..W { print_char('-'); }
    println("+");
    for y in 0..H {
        print_char('|');
        for x in 0..W {
            if b.cells[y][x] == 1 { print_char('#'); } else { print_char(' '); }
        }
        println("|");
    }
    print_char('+');
    for x in 0..W { print_char('-'); }
    println("+");
}

fn main(argc: i64, argv: **u8) i64 {
    var gens = 100;
    var every = 50;
    if argc > 1 { gens = parse_int(argv[1]); }
    if argc > 2 { every = parse_int(argv[2]); }
    if gens < 0 || every < 1 {
        eprint("usage: life [GENERATIONS [EVERY]]\n");
        return 1;
    }
    var a: Board;
    var b: Board;
    a.place(&GUN, 9, 1, 1);
    a.place(&RPENTOMINO, 3, 46, 20);
    var cur = &a;
    var nxt = &b;
    show(cur, 0);
    for g in 1..gens + 1 {
        step(cur, nxt);
        let t = cur;
        cur = nxt;
        nxt = t;
        if g % every == 0 || g == gens { show(cur, g); }
    }
    return 0;
}
