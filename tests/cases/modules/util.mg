// Imported with a plain `import`: its public names are shared, as always.

priv fn helper(x: i64) i64 { return x + 1000; } // a second private `helper`: no clash
fn util_value(x: i64) i64 { return helper(x); }
