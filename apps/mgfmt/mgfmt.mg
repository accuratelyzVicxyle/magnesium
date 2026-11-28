// mgfmt - the Magnesium source code formatter.
//
//     mgfmt FILE...           print the formatted source on stdout
//     mgfmt -w FILE...        rewrite the files in place
//     mgfmt --check FILE...   list the files that are not formatted; exit status 1 if there are any
//     mgfmt                   format stdin to stdout
//
// Build it with:  magnesium build apps/mgfmt/mgfmt.mg -o mgfmt
//
// The style is fixed (see docs/mgfmt.md). Formatting never changes what a
// program means: before any output leaves, mgfmt reads its own result back,
// checks that it has the same tokens and the same comments as the input, and
// formats it again to make sure that nothing would change a second time.
import "std/fs";
import "support";
import "lexer";
import "ast";
import "parser";
import "doc";
import "format";

const MGFMT_PRINT = 0;
const MGFMT_WRITE = 1;
const MGFMT_CHECK = 2;
const MGFMT_PARENS = 3; // --parens: print with every operator expression parenthesized (to test the parser)
const MGFMT_ONCE = 4; // --once: print after a single formatting pass (to test that one pass is enough)

const MGFMT_MAX_PASSES = 4;

// Exit statuses.
const MGFMT_OK = 0;
const MGFMT_UNFORMATTED = 1; // --check found a file that would change
const MGFMT_ERROR = 2; // syntax error, unreadable file, ...

var mgfmt_usage_text: [8]*u8 = [
    "mgfmt - the Magnesium source code formatter\n\n",
    "usage:\n",
    "  mgfmt FILE...           print the formatted source on stdout\n",
    "  mgfmt -w FILE...        rewrite the files in place\n",
    "  mgfmt --check FILE...   list the files that are not formatted (exit status 1 if any)\n",
    "  mgfmt                   format stdin to stdout\n\n",
    "The style is fixed; docs/mgfmt.md describes it.\n",
    "exit status: 0 = fine, 1 = --check found unformatted files, 2 = error\n",
];

fn mgfmt_usage(to_stderr: bool) {
    for i in 0..8 {
        if to_stderr { eprint(mgfmt_usage_text[i]); } else { print(mgfmt_usage_text[i]); }
    }
}

// Format `src` (the `len` bytes of the file called `path`) into `pr.out`.
fn mgfmt_source(path: *u8, src: *u8, len: i64, mode: i64, pr: *DocPrinter) bool {
    if strlen(src) != len {
        diag_error("mgfmt", path, ": the file contains a NUL byte");
        return false;
    }
    let lx = lex_source(path, src);
    if lx.failed { return false; }
    let ast = parse_file(lx);
    if ast == null { return false; }
    if !fmt_format(lx, ast, pr, mode == MGFMT_PARENS) { return false; }
    if mode == MGFMT_PARENS { return true; }
    if pr.out.len == len && mem_eq(pr.out.data, src, len) { return true; } // already formatted
    // Read the result back: it must be the same program, and formatting it
    // again must not change it. Should a second pass still move something,
    // its result is taken instead, and checked in the same way.
    var prev: ByteBuf;
    var ok = false;
    for pass in 0..MGFMT_MAX_PASSES {
        prev.clear();
        prev.write(pr.out.data, pr.out.len);
        let lx2 = lex_source(path, prev.cstr());
        var ast2: *Ast = null;
        if !lx2.failed { ast2 = parse_file(lx2); }
        if ast2 == null || !fmt_same_program(lx, lx2) {
            diag_error("mgfmt", path,
                       ": internal error: formatting would have changed the program; nothing was written");
            break;
        }
        if mode == MGFMT_ONCE {
            ok = true;
            break;
        }
        if !fmt_format(lx2, ast2, pr, false) { break; }
        if pr.out.len == prev.len && mem_eq(pr.out.data, prev.data, prev.len) {
            ok = true;
            break;
        }
        if pass == MGFMT_MAX_PASSES - 1 {
            diag_error("mgfmt", path, ": internal error: the formatting does not settle; nothing was written");
        }
    }
    prev.release();
    return ok;
}

fn mgfmt_file(path: *u8, mode: i64) i64 {
    var len = 0;
    var src: *u8 = null;
    if path == null { src = read_fd(STDIN, &len); } else { src = read_file(path, &len); }
    var name = path;
    if name == null { name = "<stdin>"; }
    if src == null {
        diag_error("mgfmt", "cannot read ", name);
        return MGFMT_ERROR;
    }
    var pr: DocPrinter;
    var status = MGFMT_OK;
    if !mgfmt_source(name, src, len, mode, &pr) {
        status = MGFMT_ERROR;
    } else if mode == MGFMT_PRINT || mode == MGFMT_PARENS || mode == MGFMT_ONCE || path == null {
        print_bytes(pr.out.data, pr.out.len);
    } else if pr.out.len != len || !mem_eq(pr.out.data, src, len) {
        if mode == MGFMT_CHECK {
            println(path);
            status = MGFMT_UNFORMATTED;
        } else if !write_file(path, pr.out.data, pr.out.len) {
            diag_error("mgfmt", "cannot write ", path);
            status = MGFMT_ERROR;
        }
    }
    pr.release();
    free(src);
    arena_reset();
    return status;
}

fn main(argc: i64, argv: **u8) i64 {
    var mode = MGFMT_PRINT;
    var first = 1;
    while first < argc && argv[first][0] == '-' && argv[first][1] != 0 {
        let a = argv[first];
        first += 1;
        if str_eq(a, "-w") || str_eq(a, "--write") {
            mode = MGFMT_WRITE;
        } else if str_eq(a, "--check") {
            mode = MGFMT_CHECK;
        } else if str_eq(a, "--parens") {
            mode = MGFMT_PARENS;
        } else if str_eq(a, "--once") {
            mode = MGFMT_ONCE;
        } else if str_eq(a, "-h") || str_eq(a, "--help") {
            mgfmt_usage(false);
            return MGFMT_OK;
        } else if str_eq(a, "--") {
            break;
        } else {
            diag_error("mgfmt", "unknown option ", a);
            mgfmt_usage(true);
            return MGFMT_ERROR;
        }
    }
    if first >= argc {
        if mode == MGFMT_WRITE || mode == MGFMT_CHECK {
            diag_error("mgfmt", "-w and --check need at least one file", null);
            return MGFMT_ERROR;
        }
        return mgfmt_file(null, mode);
    }
    var status = MGFMT_OK;
    for i in first..argc {
        var path = argv[i];
        if str_eq(path, "-") { path = null; }
        let s = mgfmt_file(path, mode);
        if s > status { status = s; }
    }
    return status;
}
