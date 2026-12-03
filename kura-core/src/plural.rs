/// `n` and `noun`, with an `s` unless `n` is 1: "1 image", "2 images".
pub fn plural(n: u64, noun: &str) -> String {
    if n == 1 { format!("1 {noun}") } else { format!("{n} {noun}s") }
}

#[cfg(test)]
mod tests {
    use super::plural;

    #[test]
    fn only_one_is_singular() {
        assert_eq!(["image", "edit"].map(|noun| plural(1, noun)), ["1 image", "1 edit"]);
        assert_eq!([0, 2, 3].map(|n| plural(n, "edit")), ["0 edits", "2 edits", "3 edits"]);
    }
}
