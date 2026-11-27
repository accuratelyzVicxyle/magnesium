// Sieve of Eratosthenes: tight loops over a large byte array.
const N = 100_000_000;

fn main() {
    let sieve: *u8 = sys_mmap(N + 1); // fresh pages from the kernel are zero
    var i = 2;
    while i * i <= N {
        if sieve[i] == 0 {
            var j = i * i;
            while j <= N {
                sieve[j] = 1;
                j += i;
            }
        }
        i += 1;
    }
    var count = 0;
    for k in 2..N + 1 {
        if sieve[k] == 0 { count += 1; }
    }
    println(count);
}
