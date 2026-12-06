//! `rex-duo-helper`: the command line, and the background run on macOS and Linux. Everything
//! is in the library (src/lib.rs); Windows's background run is src/bin/rex-duo-helperw.rs.

fn main() {
    beacon::main();
}
