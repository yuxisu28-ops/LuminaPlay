//! Bounded resource byte transforms (native AES-CBC) and HTTP Range slicing on
//! transformed or converted byte buffers.

use aes::cipher::{
    block_padding::{NoPadding, Pkcs7},
    BlockDecryptMut, KeyIvInit,
};
use aes::{Aes128, Aes192, Aes256};
use base64::Engine;
use ovp_model::{content::AesPadding, OvpError, ResourceTransform, Result};

pub const MAX_TRANSFORM_BYTES: usize = 8 * 1024 * 1024;

pub fn apply_native_transform(transform: &ResourceTransform, raw: &[u8]) -> Result<Vec<u8>> {
    if raw.len() > MAX_TRANSFORM_BYTES {
        return Err(OvpError::invalid(format!(
            "resource exceeds {MAX_TRANSFORM_BYTES} byte transform limit"
        )));
    }
    match transform {
        ResourceTransform::AesCbc { key, iv, padding } => {
            let key_bytes = decode_key_material(key)?;
            let iv_bytes = decode_key_material(iv)?;
            if iv_bytes.len() != 16 {
                return Err(OvpError::invalid("AES-CBC IV must be 16 bytes"));
            }
            let pkcs7 = !matches!(padding, Some(AesPadding::None));
            aes_cbc_decrypt(&key_bytes, &iv_bytes, pkcs7, raw)
        }
        ResourceTransform::Plugin { name, .. } => Err(OvpError::unsupported(format!(
            "plugin transform '{name}' requires worker transform hook"
        ))),
    }
}

fn decode_key_material(raw: &str) -> Result<Vec<u8>> {
    let trimmed = raw.trim();
    // Accept hex (32/48/64 hex chars -> 16/24/32 bytes) or standard/url-safe base64.
    if (trimmed.len() == 32 || trimmed.len() == 48 || trimmed.len() == 64)
        && trimmed.bytes().all(|b| b.is_ascii_hexdigit())
    {
        let mut out = Vec::with_capacity(trimmed.len() / 2);
        for pair in trimmed.as_bytes().chunks_exact(2) {
            let s = std::str::from_utf8(pair).unwrap();
            let byte = u8::from_str_radix(s, 16)
                .map_err(|_| OvpError::invalid("invalid hex key material"))?;
            out.push(byte);
        }
        return Ok(out);
    }
    base64::engine::general_purpose::STANDARD
        .decode(trimmed)
        .or_else(|_| base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(trimmed))
        .map_err(|_| OvpError::invalid("invalid base64/hex key material"))
}

fn aes_cbc_decrypt(key: &[u8], iv: &[u8], pkcs7: bool, data: &[u8]) -> Result<Vec<u8>> {
    match (key.len(), pkcs7) {
        (16, true) => cbc::Decryptor::<Aes128>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-128-CBC key/iv"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-128-CBC decryption failed")),
        (24, true) => cbc::Decryptor::<Aes192>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-192-CBC key/iv"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-192-CBC decryption failed")),
        (32, true) => cbc::Decryptor::<Aes256>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-256-CBC key/iv"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-256-CBC decryption failed")),
        (16, false) => cbc::Decryptor::<Aes128>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-128-CBC key/iv"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-128-CBC decryption failed")),
        (24, false) => cbc::Decryptor::<Aes192>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-192-CBC key/iv"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-192-CBC decryption failed")),
        (32, false) => cbc::Decryptor::<Aes256>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-256-CBC key/iv"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-256-CBC decryption failed")),
        _ => Err(OvpError::invalid("AES-CBC key must be 16, 24, or 32 bytes")),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ByteRangeOutcome {
    Full,
    Partial { start: usize, end_inclusive: usize },
    Unsatisfiable,
}

/// Parses a single `Range: bytes=start-end` header against a known total byte length.
pub fn parse_byte_range(header: Option<&str>, total_len: usize) -> ByteRangeOutcome {
    let Some(raw) = header.map(str::trim).filter(|s| !s.is_empty()) else {
        return ByteRangeOutcome::Full;
    };
    let Some(spec) = raw.strip_prefix("bytes=") else {
        return ByteRangeOutcome::Full;
    };
    // Only single range is supported for media playback.
    if spec.contains(',') {
        return ByteRangeOutcome::Full;
    }
    let Some((start_s, end_s)) = spec.split_once('-') else {
        return ByteRangeOutcome::Unsatisfiable;
    };
    if total_len == 0 {
        return ByteRangeOutcome::Unsatisfiable;
    }
    if start_s.is_empty() {
        // Suffix range: bytes=-500
        let Ok(suffix) = end_s.parse::<usize>() else {
            return ByteRangeOutcome::Unsatisfiable;
        };
        if suffix == 0 {
            return ByteRangeOutcome::Unsatisfiable;
        }
        let start = total_len.saturating_sub(suffix);
        return ByteRangeOutcome::Partial {
            start,
            end_inclusive: total_len - 1,
        };
    }
    let Ok(start) = start_s.parse::<usize>() else {
        return ByteRangeOutcome::Unsatisfiable;
    };
    if start >= total_len {
        return ByteRangeOutcome::Unsatisfiable;
    }
    let end_inclusive = if end_s.is_empty() {
        total_len - 1
    } else {
        let Ok(end) = end_s.parse::<usize>() else {
            return ByteRangeOutcome::Unsatisfiable;
        };
        if end < start {
            return ByteRangeOutcome::Unsatisfiable;
        }
        end.min(total_len - 1)
    };
    ByteRangeOutcome::Partial {
        start,
        end_inclusive,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use aes::cipher::BlockEncryptMut;

    #[test]
    fn decrypts_aes_cbc_and_slices_byte_ranges() {
        let key = [0x42u8; 16];
        let iv = [0x24u8; 16];
        let plain = b"0123456789abcdefghijklmnopqrstuvwxyz";
        let ct = cbc::Encryptor::<Aes128>::new_from_slices(&key, &iv)
            .unwrap()
            .encrypt_padded_vec_mut::<Pkcs7>(plain);

        let tf = ResourceTransform::AesCbc {
            key: "42".repeat(16),
            iv: "24".repeat(16),
            padding: Some(AesPadding::Pkcs7),
        };
        let dec = apply_native_transform(&tf, &ct).unwrap();
        assert_eq!(dec, plain);

        assert_eq!(
            parse_byte_range(Some("bytes=0-9"), dec.len()),
            ByteRangeOutcome::Partial {
                start: 0,
                end_inclusive: 9
            }
        );
        assert_eq!(
            parse_byte_range(Some("bytes=999-1000"), dec.len()),
            ByteRangeOutcome::Unsatisfiable
        );
    }
}
