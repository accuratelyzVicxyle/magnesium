// mgfmt/ast - the syntax tree built by mgfmt/parser.
//
// One node type serves types, expressions, statements and declarations; `kind`
// says which, and the table below says what the generic fields hold for each.
// Nodes refer to tokens by index into the lexer's token array, so every node
// knows exactly which stretch of the source it covers (`tok`..`end`).
//
// Names: AK (node kinds), AF_* (node flags), Ast, ast_*.
import "support";
import "lexer";

enum AK {
    // ---- types
    TypeName, // name: the identifier; AF_QUALIFIED: `mod.Name` (tok is `mod`, name is `Name`);
    //           kids: type arguments `Name[A, B]` (type nodes; in a struct literal's type, the
    //           items of the brackets as written: type or expression nodes)
    TypePtr, // a: pointee                                    *T
    TypeArray, // a: length expression, b: element type        [N]T
    TypeSlice, // a: element type                              []T
    TypeFn, // kids: TypeParam, a: return type or null         fn(A, B) R
    TypeParam, // a: type; name: parameter name or -1          x: A
    // ---- expressions
    Int,
    Float,
    Str,
    Char,
    Bool,
    Null,
    Undefined,
    Ident, // name: the identifier
    Paren, // a: inner expression                              (a)
    SizeOf, // a: type                                         sizeof(T)
    ArrayLit, // kids: elements                                [a, b]
    StructLit, // name: struct name, kids: FieldInit           P { x: 1 }
    //            a: instead of name, an expression spelling the type: `m.P { }` (Field), `P[T] { }` (Index)
    FieldInit, // name: field name, a: value
    Call, // a: callee, kids: arguments                        f(a, b)
    Index, // a: base, b: index (or lower bound, may be null)  a[i]
    //        b may be a type node: `f[[]u8]`. AF_TARGS: `f[A, B]`, kids: the items (type or expression nodes)
    //        with AF_RANGE (a slice): c: upper bound or null, name: the `..` token   a[lo..hi]
    Field, // a: base, name: field name                        a.name
    Unary, // name: operator token, a: operand                 -a
    Cast, // a: value, b: type                                 a as T
    Binary, // name: operator token, a: left, b: right         a + b
    Try, // a: operand, b: the value after `else` or null     try a else b
    Is, // a: value, b: pattern, name: the `is` token          a is P
    // ---- patterns (in `match` arms and after `is`: otherwise expressions read in pattern mode)
    FieldPat, // a: the variant (Ident, Field or Index), kids: PatField     V { f, g: p }
    PatField, // name: field name, a: its sub-pattern or null (`f` alone binds f)
    // ---- statements
    Block, // kids: statements                                 { ... }
    Let, // name: variable, a: type or null, b: initializer or null; AF_MUT for `var`
    Assign, // name: operator token (`=`, `+=`, ...), a: target, b: value
    ExprStmt, // a: expression
    If, // a: condition, b: then-block, c: null, an If (else if) or a Block (else)
    While, // a: condition, b: body
    For, // name: loop variable, a: first bound or the collection, b: second bound or null, c: body
    //      AF_INCLUSIVE when the bounds are joined by `..=`
    Loop, // a: body
    Break,
    Continue,
    Return, // a: value or null
    Defer, // a: the deferred statement (a Block or a simple statement); name: `defer` or `errdefer`
    Match, // a: matched value, kids: Arm
    Arm, // kids: patterns (none for the `else` arm), a: body, b: the guard after `if`, or null
    // ---- declarations
    Fn, // name: function name (the type name for a method), a: return type or null, b: body,
    //     kids: Param; AF_METHOD: `fn Type.name`; tp: TypeParams after the first name (a generic
    //     function, or the struct's for `fn S[T].m`), tp2: a method's own TypeParams `fn S.m[U]`
    Param, // name: parameter name, a: type
    Struct, // name: struct name, kids: StructField, tp: TypeParams (`struct S[T]`) or null
    StructField, // name: field name, a: type
    Enum, // name: enum name, kids: EnumMember, tp: TypeParams (`enum Option[T]`) or null
    EnumMember, // name: member name, a: value or null; a payload: AF_TUPLE `V(A, B)`, kids: types;
    //             AF_FIELDS `V { a: A }`, kids: StructField
    Const, // name, a: type or null, b: value
    GlobalVar, // name, a: type or null, b: initializer or null
    Import, // name: the string token; AF_ALIAS: `import "x" as m;` (m is the token name + 2)
    TypeAlias, // name, a: type, tp: TypeParams or null          type Name = T;
    TypeParams, // kids: Ident (the parameter names; a bound parameter `T: A + B` has the
    //             traits as kids, TypeName nodes)                [T, U: Ord]
    File, // kids: declarations
    // ---- low-level syntax
    AlignAttr, // a: the alignment                          align(16)  (the `c` of the Struct, StructField,
    //            GlobalVar or Let it is written in front of; such a node starts at the `align` token)
    Asm, // name: the architecture, kids: AsmOperand, a: AsmText; AF_ASM_ARGS when `( ... )` is written
    AsmOperand, // name: `name` of `name = ...`, or -1. AF_ASM_DIR: in|out|inout ( where ) a; AF_ASM_CONST:
    //             const a; AF_ASM_CLOBBER: clobber ( kids: Ident ); none of them: nomem
    AsmText, // kids: Str, the lines of assembly                { "rdtsc" }
    // ---- clos (tuples and closures). Also: `t.0` is a Field whose name is an Int token, and
    //      `for (a, b) in xs` is a For with name -1 and the tuple pattern (a Tuple) as its kids[0]
    TypeTuple, // kids: the element types                    (A, B)
    TypeClosure, // kids: the parameter types, a: result type or null     |A, B| R    || R
    Tuple, // kids: the elements (expressions; or patterns: names, `_`, nested tuples)    (a, b)
    Closure, // kids: Param (a: its type or null), a: the body: an expression, a Block, or an Assign
    //          (`|x| total += x`)                                |x, y: T| x + y
    FnLit, // kids: Param, a: result type or null, b: body (a Block)     fn(x: T) R { ... }
    LocalFn, // name: its name, kids: Param, a: result type or null, b: body    fn name(x: T) R { ... }
    LetTuple, // kids: the pattern (a Tuple), a: type or null, b: the value, c: AlignAttr or null;
    //           AF_MUT for `var`                                 let (a, b) = t;
    // ---- trait
    Trait, // name: the trait's name, kids: Fn (one without a body has b == null)   trait T { ... }
    Impl, // tok: `impl`; b: the trait (TypeName), a: the type (TypeName without kids), tp: the
    //       type's parameters (TypeParams) or null, kids: Fn                impl T for S[A] { ... }
    TypeDyn, // tok: `*`, name: the trait's name; AF_QUALIFIED: `*dyn m.Trait`       *dyn Trait
    TypeCond, // name: the type, kids: TypeName (the traits)                 `if T: A + B { ... }`
}

const AF_MUT = 1;
const AF_METHOD = 2;
const AF_RANGE = 4;
const AF_INCLUSIVE = 8;
const AF_OPENED = 16; // an If that mgfmt found it has to print with opened blocks (a note to itself)
const AF_QUALIFIED = 32; // TypeName `mod.Name`
const AF_TARGS = 64; // Index holding type arguments `f[A, B]` (kids)
const AF_ALIAS = 128; // Import `import "x" as m;`
const AF_PRIV = 256; // a declaration preceded by `priv` (its tok is the `priv` token)
const AF_TUPLE = 512; // EnumMember with a payload in parentheses: `V(A, B)`
const AF_FIELDS = 1024; // EnumMember with named payload fields: `V { a: A }`
const AF_UNION = 1 << 20; // Struct declared with `union`
const AF_PACKED = 1 << 21; // Struct declared `packed struct` / `packed union`
const AF_ASM_ARGS = 1 << 22; // Asm with an operand list `( ... )`
const AF_ASM_DIR = 1 << 23; // AsmOperand `in(...) x`, `out(...) x`, `inout(...) x`
const AF_ASM_CONST = 1 << 24; // AsmOperand `name = const x`
const AF_ASM_CLOBBER = 1 << 25; // AsmOperand `clobber(...)`

// The compiler refuses code nested deeper than this, and expression trees
// taller than this (MAX_NESTING in src/parse.c); so does the parser here.
const AST_MAX_NESTING = 1500;

struct Ast {
    kind: i32,
    flags: i32,
    tok: i64, // first token of the node
    end: i64, // last token of the node
    name: i64, // see the table above; -1 if unused
    depth: i64, // expressions: height of the tree under the node, counted as the compiler counts it
    a: *Ast,
    b: *Ast,
    c: *Ast,
    kids: **Ast,
    nkids: i64,
    kcap: i64,
    tp: *Ast, // declarations: type parameters (TypeParams) or null
    tp2: *Ast, // Fn: a method's own type parameters or null
}

// Is `n` a type node (as opposed to an expression)?
fn ast_is_type(n: *Ast) bool {
    return (n.kind >= AK.TypeName && n.kind <= AK.TypeParam) || n.kind == AK.TypeTuple || n.kind == AK.TypeClosure || n.kind == AK.TypeDyn;
}

fn ast_new(kind: i32, tok: i64) *Ast {
    let n: *Ast = arena_alloc(sizeof(Ast));
    n.kind = kind;
    n.tok = tok;
    n.end = tok;
    n.name = -1;
    return n;
}

fn ast_add(n: *Ast, kid: *Ast) {
    if n.nkids == n.kcap {
        var cap = n.kcap * 2;
        if cap == 0 { cap = 4; }
        let grown: **Ast = arena_alloc(cap * sizeof(*Ast));
        if n.nkids > 0 { mem_copy(grown as *u8, n.kids as *u8, n.nkids * sizeof(*Ast)); }
        n.kids = grown;
        n.kcap = cap;
    }
    n.kids[n.nkids] = kid;
    n.nkids += 1;
}

// Binding strength of a binary operator token, 0 if `kind` is not one.
// The same table as binprec() in src/parse.c.
fn ast_binary_prec(kind: i32) i64 {
    match kind {
        TK.OROR => { return 1; }
        TK.ANDAND => { return 2; }
        TK.EQ, TK.NE, TK.LT, TK.LE, TK.GT, TK.GE => { return 3; }
        TK.PIPE => { return 4; }
        TK.CARET => { return 5; }
        TK.AMP => { return 6; }
        TK.SHL, TK.SHR => { return 7; }
        TK.PLUS, TK.MINUS => { return 8; }
        TK.STAR, TK.SLASH, TK.PERCENT => { return 9; }
    }
    return 0;
}
