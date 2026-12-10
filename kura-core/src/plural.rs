/// `n` and `noun`, with an `s` unless `n` is 1: "1 image", "2 images".
pub fn plural(n: u64, noun: &str) -> String {
    if n == 1 { format!("1 {noun}") } else { format!("{n} {noun}s") }
}
