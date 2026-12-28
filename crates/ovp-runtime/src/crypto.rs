//! Native cryptographic primitives for `host.crypto`:
//! Hash (MD5/SHA1/SHA256/SHA512), HMAC, AES (CBC/ECB/CTR/GCM), RSA (1024-8192 bit),
//! random bytes, and UUID v4.

use aes::cipher::{
    block_padding::{NoPadding, Pkcs7},
    BlockDecryptMut, BlockEncryptMut, KeyInit, KeyIvInit, StreamCipher,
};
use aes::{Aes128, Aes192, Aes256};
use aes_gcm::aead::{Aead, Payload};
use aes_gcm::{Aes128Gcm, Aes256Gcm, Nonce};
use hmac::{Hmac, Mac};
use md5::Md5;
use ovp_model::{OvpError, Result};
use rand::RngCore;
use rsa::pkcs1::DecodeRsaPublicKey;
use rsa::pkcs8::DecodePublicKey;
use rsa::traits::PublicKeyParts;
use rsa::{Oaep, Pkcs1v15Encrypt, RsaPublicKey};
use sha1::Sha1;
use sha2::{Digest, Sha256, Sha512};

pub const MAX_RANDOM_BYTES: usize = 64 * 1024;

pub fn digest(algorithm: &str, data: &[u8]) -> Result<Vec<u8>> {
    match algorithm.to_ascii_lowercase().as_str() {
        "md5" => Ok(Md5::digest(data).to_vec()),
        "sha1" => Ok(Sha1::digest(data).to_vec()),
        "sha256" => Ok(Sha256::digest(data).to_vec()),
        "sha512" => Ok(Sha512::digest(data).to_vec()),
        _ => Err(OvpError::invalid(format!(
            "unsupported hash algorithm: {algorithm}"
        ))),
    }
}

pub fn hmac_sign(algorithm: &str, key: &[u8], data: &[u8]) -> Result<Vec<u8>> {
    match algorithm.to_ascii_lowercase().as_str() {
        "md5" => {
            let mut mac = <Hmac<Md5> as Mac>::new_from_slice(key)
                .map_err(|_| OvpError::invalid("invalid HMAC key"))?;
            mac.update(data);
            Ok(mac.finalize().into_bytes().to_vec())
        }
        "sha1" => {
            let mut mac = <Hmac<Sha1> as Mac>::new_from_slice(key)
                .map_err(|_| OvpError::invalid("invalid HMAC key"))?;
            mac.update(data);
            Ok(mac.finalize().into_bytes().to_vec())
        }
        "sha256" => {
            let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(key)
                .map_err(|_| OvpError::invalid("invalid HMAC key"))?;
            mac.update(data);
            Ok(mac.finalize().into_bytes().to_vec())
        }
        "sha512" => {
            let mut mac = <Hmac<Sha512> as Mac>::new_from_slice(key)
                .map_err(|_| OvpError::invalid("invalid HMAC key"))?;
            mac.update(data);
            Ok(mac.finalize().into_bytes().to_vec())
        }
        _ => Err(OvpError::invalid(format!(
            "unsupported HMAC algorithm: {algorithm}"
        ))),
    }
}

pub fn aes_encrypt(
    mode: &str,
    key: &[u8],
    iv: Option<&[u8]>,
    padding: &str,
    aad: Option<&[u8]>,
    data: &[u8],
) -> Result<Vec<u8>> {
    match mode.to_ascii_lowercase().as_str() {
        "cbc" => aes_cbc_encrypt(key, require_iv(iv, 16)?, padding, data),
        "ecb" => aes_ecb_encrypt(key, padding, data),
        "ctr" => aes_ctr_apply(key, require_iv(iv, 16)?, data),
        "gcm" => aes_gcm_encrypt(key, require_iv(iv, 12)?, aad.unwrap_or(&[]), data),
        _ => Err(OvpError::invalid(format!("unsupported AES mode: {mode}"))),
    }
}

pub fn aes_decrypt(
    mode: &str,
    key: &[u8],
    iv: Option<&[u8]>,
    padding: &str,
    aad: Option<&[u8]>,
    data: &[u8],
) -> Result<Vec<u8>> {
    match mode.to_ascii_lowercase().as_str() {
        "cbc" => aes_cbc_decrypt(key, require_iv(iv, 16)?, padding, data),
        "ecb" => aes_ecb_decrypt(key, padding, data),
        "ctr" => aes_ctr_apply(key, require_iv(iv, 16)?, data),
        "gcm" => aes_gcm_decrypt(key, require_iv(iv, 12)?, aad.unwrap_or(&[]), data),
        _ => Err(OvpError::invalid(format!("unsupported AES mode: {mode}"))),
    }
}

fn require_iv(iv: Option<&[u8]>, expected_len: usize) -> Result<&[u8]> {
    let bytes = iv.ok_or_else(|| OvpError::invalid("AES mode requires IV/nonce"))?;
    if bytes.len() != expected_len {
        return Err(OvpError::invalid(format!(
            "IV/nonce must be {expected_len} bytes, got {}",
            bytes.len()
        )));
    }
    Ok(bytes)
}

fn aes_cbc_encrypt(key: &[u8], iv: &[u8], padding: &str, data: &[u8]) -> Result<Vec<u8>> {
    let pkcs7 = parse_padding(padding)?;
    if !pkcs7 && !data.len().is_multiple_of(16) {
        return Err(OvpError::invalid(
            "unpadded AES-CBC input must be a multiple of 16 bytes",
        ));
    }
    match (key.len(), pkcs7) {
        (16, true) => Ok(cbc::Encryptor::<Aes128>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-128-CBC key/iv"))?
            .encrypt_padded_vec_mut::<Pkcs7>(data)),
        (24, true) => Ok(cbc::Encryptor::<Aes192>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-192-CBC key/iv"))?
            .encrypt_padded_vec_mut::<Pkcs7>(data)),
        (32, true) => Ok(cbc::Encryptor::<Aes256>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-256-CBC key/iv"))?
            .encrypt_padded_vec_mut::<Pkcs7>(data)),
        (16, false) => Ok(cbc::Encryptor::<Aes128>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-128-CBC key/iv"))?
            .encrypt_padded_vec_mut::<NoPadding>(data)),
        (24, false) => Ok(cbc::Encryptor::<Aes192>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-192-CBC key/iv"))?
            .encrypt_padded_vec_mut::<NoPadding>(data)),
        (32, false) => Ok(cbc::Encryptor::<Aes256>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-256-CBC key/iv"))?
            .encrypt_padded_vec_mut::<NoPadding>(data)),
        _ => Err(OvpError::invalid("AES key must be 16, 24, or 32 bytes")),
    }
}

fn aes_cbc_decrypt(key: &[u8], iv: &[u8], padding: &str, data: &[u8]) -> Result<Vec<u8>> {
    let pkcs7 = parse_padding(padding)?;
    match (key.len(), pkcs7) {
        (16, true) => cbc::Decryptor::<Aes128>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-128-CBC key/iv"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-CBC decryption/unpadding failed")),
        (24, true) => cbc::Decryptor::<Aes192>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-192-CBC key/iv"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-CBC decryption/unpadding failed")),
        (32, true) => cbc::Decryptor::<Aes256>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-256-CBC key/iv"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-CBC decryption/unpadding failed")),
        (16, false) => cbc::Decryptor::<Aes128>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-128-CBC key/iv"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-CBC decryption failed")),
        (24, false) => cbc::Decryptor::<Aes192>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-192-CBC key/iv"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-CBC decryption failed")),
        (32, false) => cbc::Decryptor::<Aes256>::new_from_slices(key, iv)
            .map_err(|_| OvpError::invalid("invalid AES-256-CBC key/iv"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-CBC decryption failed")),
        _ => Err(OvpError::invalid("AES key must be 16, 24, or 32 bytes")),
    }
}

fn aes_ecb_encrypt(key: &[u8], padding: &str, data: &[u8]) -> Result<Vec<u8>> {
    let pkcs7 = parse_padding(padding)?;
    if !pkcs7 && !data.len().is_multiple_of(16) {
        return Err(OvpError::invalid(
            "unpadded AES-ECB input must be a multiple of 16 bytes",
        ));
    }
    match (key.len(), pkcs7) {
        (16, true) => Ok(ecb::Encryptor::<Aes128>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-128-ECB key"))?
            .encrypt_padded_vec_mut::<Pkcs7>(data)),
        (24, true) => Ok(ecb::Encryptor::<Aes192>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-192-ECB key"))?
            .encrypt_padded_vec_mut::<Pkcs7>(data)),
        (32, true) => Ok(ecb::Encryptor::<Aes256>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-256-ECB key"))?
            .encrypt_padded_vec_mut::<Pkcs7>(data)),
        (16, false) => Ok(ecb::Encryptor::<Aes128>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-128-ECB key"))?
            .encrypt_padded_vec_mut::<NoPadding>(data)),
        (24, false) => Ok(ecb::Encryptor::<Aes192>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-192-ECB key"))?
            .encrypt_padded_vec_mut::<NoPadding>(data)),
        (32, false) => Ok(ecb::Encryptor::<Aes256>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-256-ECB key"))?
            .encrypt_padded_vec_mut::<NoPadding>(data)),
        _ => Err(OvpError::invalid("AES key must be 16, 24, or 32 bytes")),
    }
}

fn aes_ecb_decrypt(key: &[u8], padding: &str, data: &[u8]) -> Result<Vec<u8>> {
    let pkcs7 = parse_padding(padding)?;
    match (key.len(), pkcs7) {
        (16, true) => ecb::Decryptor::<Aes128>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-128-ECB key"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-ECB decryption/unpadding failed")),
        (24, true) => ecb::Decryptor::<Aes192>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-192-ECB key"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-ECB decryption/unpadding failed")),
        (32, true) => ecb::Decryptor::<Aes256>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-256-ECB key"))?
            .decrypt_padded_vec_mut::<Pkcs7>(data)
            .map_err(|_| OvpError::invalid("AES-ECB decryption/unpadding failed")),
        (16, false) => ecb::Decryptor::<Aes128>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-128-ECB key"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-ECB decryption failed")),
        (24, false) => ecb::Decryptor::<Aes192>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-192-ECB key"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-ECB decryption failed")),
        (32, false) => ecb::Decryptor::<Aes256>::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-256-ECB key"))?
            .decrypt_padded_vec_mut::<NoPadding>(data)
            .map_err(|_| OvpError::invalid("AES-ECB decryption failed")),
        _ => Err(OvpError::invalid("AES key must be 16, 24, or 32 bytes")),
    }
}

fn aes_ctr_apply(key: &[u8], iv: &[u8], data: &[u8]) -> Result<Vec<u8>> {
    let mut buf = data.to_vec();
    match key.len() {
        16 => {
            let mut cipher = ctr::Ctr128BE::<Aes128>::new_from_slices(key, iv)
                .map_err(|_| OvpError::invalid("invalid AES-128-CTR key/iv"))?;
            cipher.apply_keystream(&mut buf);
            Ok(buf)
        }
        24 => {
            let mut cipher = ctr::Ctr128BE::<Aes192>::new_from_slices(key, iv)
                .map_err(|_| OvpError::invalid("invalid AES-192-CTR key/iv"))?;
            cipher.apply_keystream(&mut buf);
            Ok(buf)
        }
        32 => {
            let mut cipher = ctr::Ctr128BE::<Aes256>::new_from_slices(key, iv)
                .map_err(|_| OvpError::invalid("invalid AES-256-CTR key/iv"))?;
            cipher.apply_keystream(&mut buf);
            Ok(buf)
        }
        _ => Err(OvpError::invalid("AES key must be 16, 24, or 32 bytes")),
    }
}

fn aes_gcm_encrypt(key: &[u8], nonce: &[u8], aad: &[u8], data: &[u8]) -> Result<Vec<u8>> {
    let nonce = Nonce::from_slice(nonce);
    let payload = Payload { msg: data, aad };
    match key.len() {
        16 => Aes128Gcm::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-128-GCM key"))?
            .encrypt(nonce, payload)
            .map_err(|_| OvpError::invalid("AES-GCM encryption failed")),
        32 => Aes256Gcm::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-256-GCM key"))?
            .encrypt(nonce, payload)
            .map_err(|_| OvpError::invalid("AES-GCM encryption failed")),
        _ => Err(OvpError::invalid("AES-GCM key must be 16 or 32 bytes")),
    }
}

fn aes_gcm_decrypt(key: &[u8], nonce: &[u8], aad: &[u8], data: &[u8]) -> Result<Vec<u8>> {
    let nonce = Nonce::from_slice(nonce);
    let payload = Payload { msg: data, aad };
    match key.len() {
        16 => Aes128Gcm::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-128-GCM key"))?
            .decrypt(nonce, payload)
            .map_err(|_| OvpError::invalid("AES-GCM authentication/decryption failed")),
        32 => Aes256Gcm::new_from_slice(key)
            .map_err(|_| OvpError::invalid("invalid AES-256-GCM key"))?
            .decrypt(nonce, payload)
            .map_err(|_| OvpError::invalid("AES-GCM authentication/decryption failed")),
        _ => Err(OvpError::invalid("AES-GCM key must be 16 or 32 bytes")),
    }
}

fn parse_padding(padding: &str) -> Result<bool> {
    match padding.to_ascii_lowercase().as_str() {
        "" | "pkcs7" => Ok(true),
        "none" => Ok(false),
        _ => Err(OvpError::invalid(format!(
            "unsupported AES padding: {padding}"
        ))),
    }
}

/// Encrypts plaintext using an RSA public key (SPKI or PKCS#1 PEM, 1024..=8192 bits).
pub fn rsa_encrypt(public_key_pem: &str, padding: &str, data: &[u8]) -> Result<Vec<u8>> {
    let pem = public_key_pem.trim();
    let key = RsaPublicKey::from_public_key_pem(pem)
        .or_else(|_| RsaPublicKey::from_pkcs1_pem(pem))
        .map_err(|_| OvpError::invalid("invalid RSA public key PEM (expected SPKI or PKCS#1)"))?;

    let bits = key.size() * 8;
    if !(1024..=8192).contains(&bits) {
        return Err(OvpError::invalid(format!(
            "RSA key size {bits} bits outside allowed 1024..=8192 range"
        )));
    }

    let mut rng = rand::rngs::OsRng;
    match padding.to_ascii_lowercase().as_str() {
        "pkcs1" => key
            .encrypt(&mut rng, Pkcs1v15Encrypt, data)
            .map_err(|_| OvpError::invalid("RSA PKCS#1 encryption failed (check plaintext length)")),
        "oaep-sha1" => key
            .encrypt(&mut rng, Oaep::new::<Sha1>(), data)
            .map_err(|_| OvpError::invalid("RSA OAEP-SHA1 encryption failed")),
        "oaep-sha256" => key
            .encrypt(&mut rng, Oaep::new::<Sha256>(), data)
            .map_err(|_| OvpError::invalid("RSA OAEP-SHA256 encryption failed")),
        _ => Err(OvpError::invalid(format!(
            "unsupported RSA padding: {padding}"
        ))),
    }
}

pub fn random_bytes(length: usize) -> Result<Vec<u8>> {
    if length > MAX_RANDOM_BYTES {
        return Err(OvpError::invalid(format!(
            "randomBytes length exceeds {MAX_RANDOM_BYTES}"
        )));
    }
    let mut out = vec![0u8; length];
    rand::rngs::OsRng.fill_bytes(&mut out);
    Ok(out)
}

pub fn random_uuid() -> String {
    uuid::Uuid::new_v4().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use rsa::pkcs8::EncodePublicKey;
    use rsa::RsaPrivateKey;

    #[test]
    fn aes_modes_roundtrip_cleanly() {
        let key = [0x11u8; 16];
        let iv16 = [0x22u8; 16];
        let nonce12 = [0x33u8; 12];
        let plain = b"OVP secret media token";

        let ct_cbc = aes_encrypt("cbc", &key, Some(&iv16), "pkcs7", None, plain).unwrap();
        assert_eq!(
            aes_decrypt("cbc", &key, Some(&iv16), "pkcs7", None, &ct_cbc).unwrap(),
            plain
        );

        let ct_ecb = aes_encrypt("ecb", &key, None, "pkcs7", None, plain).unwrap();
        assert_eq!(
            aes_decrypt("ecb", &key, None, "pkcs7", None, &ct_ecb).unwrap(),
            plain
        );

        let ct_ctr = aes_encrypt("ctr", &key, Some(&iv16), "none", None, plain).unwrap();
        assert_eq!(
            aes_decrypt("ctr", &key, Some(&iv16), "none", None, &ct_ctr).unwrap(),
            plain
        );

        let ct_gcm =
            aes_encrypt("gcm", &key, Some(&nonce12), "none", Some(b"aad"), plain).unwrap();
        assert_eq!(
            aes_decrypt("gcm", &key, Some(&nonce12), "none", Some(b"aad"), &ct_gcm).unwrap(),
            plain
        );
        assert!(aes_decrypt("gcm", &key, Some(&nonce12), "none", Some(b"wrong"), &ct_gcm).is_err());
    }

    #[test]
    fn rsa_encrypt_decrypt_roundtrip_for_all_three_paddings() {
        let mut rng = rand::rngs::OsRng;
        let priv_key = RsaPrivateKey::new(&mut rng, 1024).unwrap();
        let pub_pem = priv_key
            .to_public_key()
            .to_public_key_pem(rsa::pkcs8::LineEnding::LF)
            .unwrap();
        let msg = b"hello-ovp-rsa";

        let c1 = rsa_encrypt(&pub_pem, "pkcs1", msg).unwrap();
        assert_eq!(priv_key.decrypt(Pkcs1v15Encrypt, &c1).unwrap(), msg);

        let c2 = rsa_encrypt(&pub_pem, "oaep-sha1", msg).unwrap();
        assert_eq!(priv_key.decrypt(Oaep::new::<Sha1>(), &c2).unwrap(), msg);

        let c3 = rsa_encrypt(&pub_pem, "oaep-sha256", msg).unwrap();
        assert_eq!(priv_key.decrypt(Oaep::new::<Sha256>(), &c3).unwrap(), msg);
    }
}
