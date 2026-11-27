// A Brainfuck interpreter:   magnesium run examples/brainfuck.mg [FILE]
// Without a file it runs a built-in program. Shows `match` and manual memory.
import "std/fs";

const TAPE = 30000;
const HELLO = "++++++++[>++++[>++>+++>+++>+<<<<-]>+>+>->>+[<]<-]>>.>---.+++++++..+++.>>.<-.<.+++.------.--------.>>+.>++.";

// For every bracket, the position of its partner. Null if they do not pair up.
fn match_brackets(code: *u8, n: i64) *i64 {
    let jump: *i64 = alloc(n * sizeof(i64) + 8);
    let stack: *i64 = alloc(n * sizeof(i64) + 8);
    defer free(stack);
    var depth = 0;
    for i in 0..n {
        match code[i] {
            '[' => {
                stack[depth] = i;
                depth += 1;
            }
            ']' => {
                if depth == 0 { free(jump); return null; }
                depth -= 1;
                jump[i] = stack[depth];
                jump[stack[depth]] = i;
            }
        }
    }
    if depth != 0 { free(jump); return null; }
    return jump;
}

fn run(code: *u8, n: i64) bool {
    let jump = match_brackets(code, n);
    if jump == null { return false; }
    defer free(jump);
    let tape: *u8 = alloc_zeroed(TAPE);
    defer free(tape);
    var ptr = 0;
    var pc = 0;
    while pc < n {
        match code[pc] {
            '>' => { ptr += 1; if ptr == TAPE { ptr = 0; } }
            '<' => { ptr -= 1; if ptr < 0 { ptr = TAPE - 1; } }
            '+' => { tape[ptr] += 1; }
            '-' => { tape[ptr] -= 1; }
            '.' => { print_char(tape[ptr]); }
            ',' => {
                let c = read_byte();
                if c >= 0 { tape[ptr] = c as u8; } else { tape[ptr] = 0; }
            }
            '[' => { if tape[ptr] == 0 { pc = jump[pc]; } }
            ']' => { if tape[ptr] != 0 { pc = jump[pc]; } }
        }
        pc += 1;
    }
    return true;
}

fn main(argc: i64, argv: **u8) i64 {
    var code: *u8 = HELLO;
    var n = strlen(HELLO);
    if argc > 1 {
        code = read_file(argv[1], &n);
        if code == null {
            eprint("brainfuck: cannot read file\n");
            return 1;
        }
    }
    if !run(code, n) {
        eprint("brainfuck: unbalanced brackets\n");
        return 1;
    }
    return 0;
}
