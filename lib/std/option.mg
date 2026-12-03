// std/option - optional values and results: Option[T] and Result[T, E].
//
//     import "std/option";
//
// Option[T] is a value of type T or nothing; Result[T, E] is a value of type T or an error
// of type E. Both are enums with payloads, so they are taken apart with `match` or `is`,
// and `try` passes their failures on:
//
//     fn first_even(xs: []i64) Option[i64] { ... return Option.None; }
//     fn half_of_first_even(xs: []i64) Option[i64] {
//         let x = try first_even(xs);      // returns None when first_even does
//         return Option.Some(x / 2);
//     }
//
// The variants come first in the zero value: a zeroed Option is None, a zeroed Result is
// Ok with a zeroed value.
//
// Names: Option, Result (and their methods).

enum Option[T] {
    None,
    Some(T),
}

enum Result[T, E] {
    Ok(T),
    Err(E),
}

// ---------------------------------------------------------------- Option

// Is there a value?
fn Option[T].is_some(self: Option[T]) bool { return self is Some(_); }

// Is there none?
fn Option[T].is_none(self: Option[T]) bool { return self is None; }

// The value; panics when there is none.
fn Option[T].unwrap(self: Option[T]) T {
    match self {
        Some(v) => { return v; }
        None => { panic("Option.unwrap: the value is None"); }
    }
    var never: T; // not reached: panic does not return
    return never;
}

// The value; panics with `msg` when there is none.
fn Option[T].expect(self: Option[T], msg: *u8) T {
    match self {
        Some(v) => { return v; }
        None => { panic(msg); }
    }
    var never: T; // not reached: panic does not return
    return never;
}

// The value, or `default` when there is none.
fn Option[T].unwrap_or(self: Option[T], default: T) T {
    if self is Some(v) { return v; }
    return default;
}

// f(value) when there is a value, else None.
fn Option[T].map[U](self: Option[T], f: |T| U) Option[U] {
    if self is Some(v) { return Option[U].Some(f(v)); }
    return Option[U].None;
}

// f(value), which may itself be None, when there is a value; else None.
fn Option[T].and_then[U](self: Option[T], f: |T| Option[U]) Option[U] {
    if self is Some(v) { return f(v); }
    return Option[U].None;
}

// This option if it has a value, else `other`.
fn Option[T].or(self: Option[T], other: Option[T]) Option[T] {
    if self is Some(_) { return self; }
    return other;
}

// Ok(value), or Err(err) when there is no value.
fn Option[T].ok_or[E](self: Option[T], err: E) Result[T, E] {
    if self is Some(v) { return Result[T, E].Ok(v); }
    return Result[T, E].Err(err);
}

// A pointer to the value inside the option (so it can be changed in place), or null.
fn Option[T].get(self: *Option[T]) *T {
    if self is Some(p) { return p; }
    return null;
}

// The option's value, leaving None in its place.
fn Option[T].take(self: *Option[T]) Option[T] {
    let old = *self;
    *self = Option[T].None;
    return old;
}

// ---------------------------------------------------------------- Result

// Is it a value?
fn Result[T, E].is_ok(self: Result[T, E]) bool { return self is Ok(_); }

// Is it an error?
fn Result[T, E].is_err(self: Result[T, E]) bool { return self is Err(_); }

// The value; panics when it is an error.
fn Result[T, E].unwrap(self: Result[T, E]) T {
    match self {
        Ok(v) => { return v; }
        Err(_) => { panic("Result.unwrap: the value is an Err"); }
    }
    var never: T; // not reached: panic does not return
    return never;
}

// The value; panics with `msg` when it is an error.
fn Result[T, E].expect(self: Result[T, E], msg: *u8) T {
    match self {
        Ok(v) => { return v; }
        Err(_) => { panic(msg); }
    }
    var never: T; // not reached: panic does not return
    return never;
}

// The error; panics when it is a value.
fn Result[T, E].unwrap_err(self: Result[T, E]) E {
    match self {
        Err(e) => { return e; }
        Ok(_) => { panic("Result.unwrap_err: the value is Ok"); }
    }
    var never: E; // not reached: panic does not return
    return never;
}

// The value, or `default` when it is an error.
fn Result[T, E].unwrap_or(self: Result[T, E], default: T) T {
    if self is Ok(v) { return v; }
    return default;
}

// Ok(f(value)), or the same error.
fn Result[T, E].map[U](self: Result[T, E], f: |T| U) Result[U, E] {
    match self {
        Ok(v) => { return Result[U, E].Ok(f(v)); }
        Err(e) => { return Result[U, E].Err(e); }
    }
}

// The same value, or Err(f(error)).
fn Result[T, E].map_err[F](self: Result[T, E], f: |E| F) Result[T, F] {
    match self {
        Ok(v) => { return Result[T, F].Ok(v); }
        Err(e) => { return Result[T, F].Err(f(e)); }
    }
}

// Some(value), or None when it is an error.
fn Result[T, E].ok(self: Result[T, E]) Option[T] {
    if self is Ok(v) { return Option[T].Some(v); }
    return Option[T].None;
}

// Some(error), or None when it is a value.
fn Result[T, E].err(self: Result[T, E]) Option[E] {
    if self is Err(e) { return Option[E].Some(e); }
    return Option[E].None;
}

// ---------------------------------------------------------------- traits
//
// Options and results compare (`==`; `<` puts None before any Some, Ok before any Err), hash
// and print (`Some(3)`, `None`, `Err(-2)`) when their payload types do.

impl Eq for Option[T: Eq] {}
impl Ord for Option[T: Ord] {}
impl Hash for Option[T: Hash] {}
impl Display for Option[T: Display] {}

impl Eq for Result[T: Eq, E: Eq] {}
impl Ord for Result[T: Ord, E: Ord] {}
impl Hash for Result[T: Hash, E: Hash] {}
impl Display for Result[T: Display, E: Display] {}
