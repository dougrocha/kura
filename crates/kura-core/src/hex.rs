//! Lowercase hex encoding, and decoding that takes either case.

use std::fmt;

const DIGITS: &[u8; 16] = b"0123456789abcdef";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidHex;

impl fmt::Display for InvalidHex {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("not hex of the expected length")
    }
}

impl std::error::Error for InvalidHex {}

pub fn encode(bytes: impl AsRef<[u8]>) -> String {
    let bytes = bytes.as_ref();
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(DIGITS[usize::from(b >> 4)] as char);
        out.push(DIGITS[usize::from(b & 0xf)] as char);
    }
    out
}

pub fn decode(text: impl AsRef<[u8]>) -> Result<Vec<u8>, InvalidHex> {
    let text = text.as_ref();
    if text.len() % 2 != 0 {
        return Err(InvalidHex);
    }
    let mut out = vec![0; text.len() / 2];
    decode_to_slice(text, &mut out)?;
    Ok(out)
}

/// Fills `out` exactly: the text must be twice as long as `out`.
pub fn decode_to_slice(text: impl AsRef<[u8]>, out: &mut [u8]) -> Result<(), InvalidHex> {
    let text = text.as_ref();
    if text.len() != out.len() * 2 {
        return Err(InvalidHex);
    }
    for (byte, pair) in out.iter_mut().zip(text.as_chunks::<2>().0) {
        *byte = nibble(pair[0])? << 4 | nibble(pair[1])?;
    }
    Ok(())
}

fn nibble(digit: u8) -> Result<u8, InvalidHex> {
    match digit {
        b'0'..=b'9' => Ok(digit - b'0'),
        b'a'..=b'f' => Ok(digit - b'a' + 10),
        b'A'..=b'F' => Ok(digit - b'A' + 10),
        _ => Err(InvalidHex),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_lowercase_two_digits_per_byte() {
        assert_eq!(encode([]), "");
        assert_eq!(encode(b"kura"), "6b757261");
        assert_eq!(encode([0x00, 0x0f, 0xf0, 0xff]), "000ff0ff");
    }

    #[test]
    fn every_byte_round_trips_and_matches_the_formatter() {
        let all: Vec<u8> = (0..=255).collect();
        let text = encode(&all);
        let expected: String = all.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(text, expected);
        assert_eq!(decode(&text).unwrap(), all);
        assert_eq!(decode(text.to_uppercase()).unwrap(), all);
    }

    #[test]
    fn decodes_either_case() {
        assert_eq!(decode("DeadBEEF").unwrap(), [0xde, 0xad, 0xbe, 0xef]);
    }

    #[test]
    fn refuses_odd_length_and_non_digits() {
        assert_eq!(decode("abc"), Err(InvalidHex));
        for bad in ["zz", "0g", "g0", " 0", "0x", "-1", "é0"] {
            assert_eq!(decode(bad), Err(InvalidHex), "{bad:?}");
        }
    }

    #[test]
    fn decode_to_slice_needs_the_exact_length() {
        let mut out = [0; 2];
        assert_eq!(decode_to_slice("abcd", &mut out), Ok(()));
        assert_eq!(out, [0xab, 0xcd]);
        assert_eq!(decode_to_slice("abc", &mut out), Err(InvalidHex));
        assert_eq!(decode_to_slice("abcdef", &mut out), Err(InvalidHex));
        assert_eq!(decode_to_slice("", &mut [0; 0]), Ok(()));
    }
}
