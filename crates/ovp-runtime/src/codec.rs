//! Encoding/decoding helpers for `host.codec` (Base64, strict Hex, UTF-8, multi-charset).

use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};
use base64::Engine;
use encoding_rs::Encoding;
use ovp_model::{OvpError, Result};

pub fn base64_encode(data: &[u8], url_safe: bool, pad: bool) -> String {
    match (url_safe, pad) {
        (false, true) => STANDARD.encode(data),
        (false, false) => STANDARD_NO_PAD.encode(data),
        (true, true) => URL_SAFE.encode(data),
        (true, false) => URL_SAFE_NO_PAD.encode(data),
    }
}

pub fn base64_decode(text: &str) -> Result<Vec<u8>> {
    let cleaned: String = text.chars().filter(|c| !c.is_ascii_whitespace()).collect();
    if cleaned.contains('-') || cleaned.contains('_') {
        URL_SAFE
            .decode(&cleaned)
            .or_else(|_| URL_SAFE_NO_PAD.decode(&cleaned))
            .map_err(|_| OvpError::invalid("invalid url-safe base64 input"))
    } else {
        STANDARD
            .decode(&cleaned)
            .or_else(|_| STANDARD_NO_PAD.decode(&cleaned))
            .map_err(|_| OvpError::invalid("invalid base64 input"))
    }
}

pub fn hex_encode(data: &[u8]) -> String {
    const LUT: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(data.len() * 2);
    for &b in data {
        out.push(LUT[(b >> 4) as usize] as char);
        out.push(LUT[(b & 0x0f) as usize] as char);
    }
    out
}

/// Strictly decodes hex pairs, rejecting odd lengths and signed/non-hex characters (e.g. `+1`, `-a`).
pub fn hex_decode(text: &str) -> Result<Vec<u8>> {
    let trimmed = text.trim();
    if !trimmed.len().is_multiple_of(2) {
        return Err(OvpError::invalid("hex string length must be even"));
    }
    let bytes = trimmed.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for chunk in bytes.chunks_exact(2) {
        let hi = decode_nibble(chunk[0])?;
        let lo = decode_nibble(chunk[1])?;
        out.push((hi << 4) | lo);
    }
    Ok(out)
}

fn decode_nibble(b: u8) -> Result<u8> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        b'A'..=b'F' => Ok(b - b'A' + 10),
        _ => Err(OvpError::invalid("invalid hex character")),
    }
}

pub fn decode_text(data: &[u8], charset: &str) -> Result<String> {
    let enc = Encoding::for_label(charset.trim().as_bytes())
        .ok_or_else(|| OvpError::invalid(format!("unsupported charset: {charset}")))?;
    let (decoded, _, _) = enc.decode(data);
    Ok(decoded.into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_rejects_signed_pairs_and_roundtrips_valid_bytes() {
        assert_eq!(hex_encode(&[0x0f, 0xa0, 0x12]), "0fa012");
        assert_eq!(hex_decode("0FA012").unwrap(), vec![0x0f, 0xa0, 0x12]);
        assert!(hex_decode("+1").is_err());
        assert!(hex_decode("-a").is_err());
        assert!(hex_decode("abc").is_err());
    }

    #[test]
    fn decodes_gbk_text_and_base64_variants() {
        // "中文" in GBK: D6 D0 CE C4
        let decoded = decode_text(&[0xD6, 0xD0, 0xCE, 0xC4], "gbk").unwrap();
        assert_eq!(decoded, "中文");

        let b64 = base64_encode(b"hello?world>", true, false);
        assert_eq!(base64_decode(&b64).unwrap(), b"hello?world>");
    }
}
