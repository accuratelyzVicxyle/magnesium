// parsecmp - checks that mglsp's tolerant lexer and parser (apps/mglsp/syntax)
// agree with mgfmt's (apps/mgfmt), which follow the compiler's, on every file
// that mgfmt accepts: the same tokens, and the same tree node for node (kind,
// flags, first and last token, name, children).
//
//     parsecmp FILE...    prints one line per file: "same", "skipped" (mgfmt
//                         rejects it) or the first difference; exit status 1
//                         if any file differs
import "std/fs";
import "../../apps/mgfmt/support";
import "../../apps/mgfmt/lexer";
import "../../apps/mgfmt/ast";
import "../../apps/mgfmt/parser";
import "../../apps/mglsp/syntax";

var pc_where: ByteBuf;

fn pc_fail(a: *Ast, what: *u8) bool {
    pc_where.clear();
    pc_where.puts(what);
    pc_where.puts(" at node kind ");
    pc_where.put_int(a.kind as i64);
    pc_where.puts(" token ");
    pc_where.put_int(a.tok);
    return false;
}

fn pc_same(a: *Ast, b: *Ast, top: bool) bool {
    if a == null || b == null {
        if a == b { return true; }
        if a == null { return pc_fail(b, "a child only mglsp has"); }
        return pc_fail(a, "a child only mgfmt has");
    }
    if a.kind != b.kind { return pc_fail(a, "different kinds"); }
    if a.flags != b.flags { return pc_fail(a, "different flags"); }
    if a.tok != b.tok { return pc_fail(a, "different first token"); }
    if !top && a.end != b.end { return pc_fail(a, "different last token"); }
    if a.name != b.name { return pc_fail(a, "different name"); }
    if a.nkids != b.nkids { return pc_fail(a, "different number of children"); }
    if !pc_same(a.a, b.a, false) || !pc_same(a.b, b.b, false) { return false; }
    if !pc_same(a.tp, b.tp, false) || !pc_same(a.tp2, b.tp2, false) { return false; }
    // mglsp keeps the method name of `fn Type.name` in `c`; mgfmt finds it at name + 2, or
    // after the struct's type parameters (`fn Type[T].name`)
    if a.kind == AK.Fn && a.flags & AF_METHOD != 0 {
        var at = a.name + 2;
        if a.tp != null { at = a.tp.end + 2; }
        if b.c == null || b.c.name != at { return pc_fail(a, "method name"); }
    } else if !pc_same(a.c, b.c, false) {
        return false;
    }
    for i in 0..a.nkids {
        if !pc_same(a.kids[i], b.kids[i], false) { return false; }
    }
    return true;
}

fn main(argc: i64, argv: **u8) i64 {
    var status = 0;
    for i in 1..argc {
        let path = argv[i];
        var len = 0;
        let src = read_file(path, &len);
        if src == null || strlen(src) != len {
            println(path, ": skipped");
            continue;
        }
        let lx = lex_source(path, src);
        var ast: *Ast = null;
        if !lx.failed { ast = parse_file(lx); }
        if ast == null {
            println(path, ": skipped");
        } else {
            let lx2 = syn_lex(path, src, len);
            var errors = 0;
            let ast2 = syn_parse(lx2, &errors);
            var ok = true;
            if lx.ntoks != lx2.ntoks {
                ok = false;
                println(path, ": different number of tokens");
            }
            var t = 0;
            while ok && t < lx.ntoks {
                let x = &lx.toks[t];
                let y = &lx2.toks[t];
                if x.kind != y.kind || x.start != y.start || x.len != y.len || x.line != y.line || x.col != y.col ||
                   x.nl_before != y.nl_before {
                    ok = false;
                    println(path, ": token ", t, " differs");
                }
                t += 1;
            }
            if ok && errors != 0 {
                ok = false;
                println(path, ": mglsp's parser needed ", errors, " repairs in a file without errors");
            }
            if ok && !pc_same(ast, ast2, true) {
                ok = false;
                println(path, ": ", pc_where.cstr());
            }
            if ok { println(path, ": same"); } else { status = 1; }
        }
        lx.msg.release();
        free(src);
        arena_reset();
    }
    return status;
}
