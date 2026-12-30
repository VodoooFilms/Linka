//! ECDH (P-256) + HKDF/SAS/HMAC + per-direction AES-256-GCM frame cipher.
//! Mirrors shared/PROTOCOL.md §3–4 byte for byte; verified by shared/vectors.json.

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use p256::ecdh::diffie_hellman;
use p256::elliptic_curve::sec1::ToEncodedPoint;
use p256::{PublicKey, SecretKey};
use sha2::{Digest, Sha256};

use crate::messages::Proto;

type HmacSha256 = Hmac<Sha256>;

pub fn sha256(data: &[u8]) -> [u8; 32] {
    let digest = Sha256::digest(data);
    digest.into()
}

pub fn hkdf_sha256(ikm: &[u8], salt: &[u8], info: &[u8], length: usize) -> Vec<u8> {
    let hkdf = Hkdf::<Sha256>::new(Some(salt), ikm);
    let mut out = vec![0u8; length];
    hkdf.expand(info, &mut out).expect("hkdf length fits");
    out
}

pub fn sas_code(transcript: &[u8]) -> String {
    let mut input = Proto::SAS_INFO.as_bytes().to_vec();
    input.extend_from_slice(transcript);
    let digest = sha256(&input);
    let value = u32::from_le_bytes([digest[0], digest[1], digest[2], digest[3]]) % 1_000_000;
    format!("{value:06}")
}

#[derive(Clone)]
pub struct SessionKeys {
    pub host_to_client: [u8; 32],
    pub client_to_host: [u8; 32],
    pub confirm: [u8; 32],
}

impl std::fmt::Debug for SessionKeys {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SessionKeys(..)")
    }
}

fn hmac(key: &[u8; 32], data: &[u8]) -> [u8; 32] {
    let mut mac = <HmacSha256 as Mac>::new_from_slice(key).expect("hmac key");
    mac.update(data);
    mac.finalize().into_bytes().into()
}

impl SessionKeys {
    pub fn mac_host(&self, transcript: &[u8]) -> [u8; 32] {
        let mut msg = b"host".to_vec();
        msg.extend_from_slice(transcript);
        hmac(&self.confirm, &msg)
    }
    pub fn mac_client(&self, transcript: &[u8]) -> [u8; 32] {
        let mut msg = b"client".to_vec();
        msg.extend_from_slice(transcript);
        hmac(&self.confirm, &msg)
    }
}

pub fn derive_keys(shared_secret_z: &[u8; 32], pair_secret: Option<&[u8]>, transcript: &[u8]) -> SessionKeys {
    let mut ikm = shared_secret_z.to_vec();
    if let Some(secret) = pair_secret {
        ikm.extend_from_slice(secret);
    }
    let okm = hkdf_sha256(&ikm, transcript, Proto::KEYS_INFO.as_bytes(), 96);
    let mut host_to_client = [0u8; 32];
    let mut client_to_host = [0u8; 32];
    let mut confirm = [0u8; 32];
    host_to_client.copy_from_slice(&okm[0..32]);
    client_to_host.copy_from_slice(&okm[32..64]);
    confirm.copy_from_slice(&okm[64..96]);
    SessionKeys { host_to_client, client_to_host, confirm }
}

/// Per-direction AES-256-GCM frame cipher (nonce = u64 seq LE || 4 zero bytes).
pub struct FrameCipher {
    key: [u8; 32],
    seq: u64,
}

impl FrameCipher {
    pub fn new(key: [u8; 32]) -> Self {
        Self { key, seq: 0 }
    }
    pub fn seq(&self) -> u64 {
        self.seq
    }
    fn nonce(&self, seq: u64) -> [u8; 12] {
        let mut nonce = [0u8; 12];
        nonce[..8].copy_from_slice(&seq.to_le_bytes());
        nonce
    }
    pub fn seal(&mut self, channel: u8, type_: u8, body: &[u8]) -> Vec<u8> {
        let cipher = Aes256Gcm::new_from_slice(&self.key).expect("aes key length");
        let nonce_bytes = self.nonce(self.seq);
        let nonce = Nonce::from_slice(&nonce_bytes);
        let aad = [channel, type_];
        let sealed = cipher
            .encrypt(nonce, Payload { msg: body, aad: &aad })
            .expect("aes-gcm seal");
        self.seq += 1;
        sealed
    }
    pub fn open(&mut self, channel: u8, type_: u8, body: &[u8]) -> Result<Vec<u8>, String> {
        if body.len() < 16 {
            return Err("frame too short to decrypt".into());
        }
        let cipher = Aes256Gcm::new_from_slice(&self.key).expect("aes key length");
        let nonce_bytes = self.nonce(self.seq);
        let nonce = Nonce::from_slice(&nonce_bytes);
        let aad = [channel, type_];
        let plain = cipher
            .decrypt(nonce, Payload { msg: body, aad: &aad })
            .map_err(|e| format!("decrypt: {e}"))?;
        self.seq += 1;
        Ok(plain)
    }
}

// MARK: - EC helpers

pub fn random_bytes(n: usize) -> Vec<u8> {
    let mut buf = vec![0u8; n];
    getrandom::getrandom(&mut buf).expect("OS random number generator");
    buf
}

pub fn new_ephemeral_key() -> SecretKey {
    // A random 32-byte string is a valid scalar unless it is zero or >= n; retry.
    loop {
        let bytes = random_bytes(32);
        if let Ok(key) = SecretKey::from_slice(&bytes) {
            return key;
        }
    }
}

pub fn public_bytes65(key: &SecretKey) -> Vec<u8> {
    key.public_key().to_encoded_point(false).as_bytes().to_vec()
}

pub fn public_bytes65_of(secret_bytes: &[u8]) -> Result<Vec<u8>, String> {
    let key = SecretKey::from_slice(secret_bytes).map_err(|e| e.to_string())?;
    Ok(public_bytes65(&key))
}

pub fn shared_secret_z(private_key: &SecretKey, peer_public_bytes: &[u8]) -> Result<[u8; 32], String> {
    let peer = PublicKey::from_sec1_bytes(peer_public_bytes).map_err(|e| e.to_string())?;
    let shared = diffie_hellman(private_key.to_nonzero_scalar(), peer.as_affine());
    let mut z = [0u8; 32];
    z.copy_from_slice(shared.raw_secret_bytes());
    Ok(z)
}

pub fn constant_time_equal(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn transcript_of(hello_c_body: &[u8], hello_h_body: &[u8], reveal_body: &[u8]) -> [u8; 32] {
    let mut input = Vec::with_capacity(hello_c_body.len() + hello_h_body.len() + reveal_body.len());
    input.extend_from_slice(hello_c_body);
    input.extend_from_slice(hello_h_body);
    input.extend_from_slice(reveal_body);
    sha256(&input)
}
