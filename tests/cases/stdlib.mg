// std/fs, std/sort and std/rand.
import "std/fs";
import "std/sort";
import "std/rand";

struct Person { age: i32, id: i32 }

fn younger(a: *void, b: *void) bool {
    return (a as *Person).age < (b as *Person).age;
}

fn main() i64 {
    // random numbers are reproducible
    var rng = Rng.new(42);
    var again = Rng.new(42);
    var same = true;
    for i in 0..100 {
        if rng.next() != again.next() { same = false; }
    }
    var other = Rng.new(43);
    println("deterministic: ", same, ", seeds differ: ", rng.next() != other.next());
    var lo = 1.0;
    var hi = 0.0;
    var buckets: [10]i64;
    for i in 0..100000 {
        let f = rng.float();
        if f < lo { lo = f; }
        if f > hi { hi = f; }
        buckets[rng.below(10)] += 1;
    }
    var even = true;
    for i in 0..10 {
        if buckets[i] < 9000 || buckets[i] > 11000 { even = false; }
    }
    println("floats in range: ", lo >= 0.0 && hi < 1.0, ", spread: ", hi - lo > 0.99, ", buckets even: ", even);

    // sorting: 50,000 random numbers, plus the awkward shapes
    let n = 50000;
    let xs: *i64 = alloc(n * sizeof(i64));
    defer free(xs);
    var sum = 0;
    for i in 0..n {
        xs[i] = rng.below(1000000) as i64 - 500000;
        sum += xs[i];
    }
    sort_i64(xs, n);
    var ordered = true;
    var sum2 = xs[0];
    for i in 1..n {
        if xs[i - 1] > xs[i] { ordered = false; }
        sum2 += xs[i];
    }
    println("sorted: ", ordered, ", same contents: ", sum == sum2);
    var shapes: [12]i64 = [5, 5, 5, 5, 9, 8, 7, 6, 1, 2, 3, 4];
    sort_i64(&shapes, 12);
    for i in 0..12 { print(shapes[i], " "); }
    println("");
    for i in 0..n { xs[i] = n - i; } // descending input
    sort_i64(xs, n);
    println(xs[0], " ", xs[n / 2], " ", xs[n - 1]);
    sort_i64(xs, 0);
    sort_i64(xs, 1);

    var people: [5]Person = [Person { age: 41, id: 1 }, Person { age: 19, id: 2 }, Person { age: 33, id: 3 },
                             Person { age: 19, id: 4 }, Person { age: 7, id: 5 }];
    sort_by(&people, 5, sizeof(Person), younger);
    for i in 0..5 { print(people[i].age, ":", people[i].id, " "); }
    println("");

    // files: write, read back, compare
    let path = "/tmp/magnesium-stdlib-test.tmp";
    let size = 20000;
    let data: *u8 = alloc(size);
    defer free(data);
    for i in 0..size { data[i] = (i * 7 + i / 256) as u8; }
    println("written: ", write_file(path, data, size));
    var len = 0;
    let back = read_file(path, &len);
    println("read back: ", back != null, ", length ", len, ", identical: ", back != null && mem_eq(back, data, size));
    free(back);
    println("replaced: ", write_file(path, "short", 5));
    let small = read_file(path, &len);
    println(small, " ", len);
    free(small);
    println("missing file: ", read_file("/no/such/dir/file", &len) == null);
    return 0;
}
