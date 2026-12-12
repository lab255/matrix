//! ML-DSA-87 (FIPS 204) keys and signatures with the context string `matrix-update/1`.
//!
//! Encodings are plain FIPS 204 so Apple CryptoKit `MLDSA87` reads them unchanged:
//! private key = the 32-byte seed ξ (KeyGen_internal), public key = 2592 bytes, signature = 4627 bytes.
//! Key files and `.sig` files hold that binary as one line of base64.

use ml_dsa::{EncodedVerifyingKey, Keypair, MlDsa87, Seed, Signature, SigningKey, VerifyingKey};

/// FIPS 204 context string for every update manifest signature.
pub const CONTEXT: &[u8] = b"matrix-update/1";
pub const SEED_LEN: usize = 32;
pub const PUBLIC_KEY_LEN: usize = 2592;
pub const SIGNATURE_LEN: usize = 4627;

/// A private key: the 32-byte ML-DSA seed. Never printed (Debug is redacted).
pub struct SecretSeed([u8; SEED_LEN]);

impl std::fmt::Debug for SecretSeed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SecretSeed(<redacted>)")
    }
}

impl Drop for SecretSeed {
    fn drop(&mut self) {
        // Best effort: overwrite the seed before the memory is released.
        for b in self.0.iter_mut() {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
    }
}

impl SecretSeed {
    /// A fresh seed from the operating system's random source.
    pub fn generate() -> Result<Self, String> {
        let mut seed = [0u8; SEED_LEN];
        getrandom::fill(&mut seed).map_err(|e| format!("no system randomness: {e}"))?;
        Ok(SecretSeed(seed))
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, String> {
        let seed: [u8; SEED_LEN] = bytes
            .try_into()
            .map_err(|_| format!("a private key is a {SEED_LEN}-byte ML-DSA seed, this one has {} bytes", bytes.len()))?;
        Ok(SecretSeed(seed))
    }

    /// Reads the base64 text of a private key (whitespace around it is ignored). Error messages
    /// never contain the text itself.
    pub fn from_base64(text: &str) -> Result<Self, String> {
        let mut bytes = crate::b64_decode(text).map_err(|_| "the private key is not valid base64".to_string())?;
        let r = Self::from_bytes(&bytes);
        bytes.iter_mut().for_each(|b| *b = 0);
        r
    }

    pub fn to_base64(&self) -> String {
        crate::b64_encode(&self.0)
    }

    fn signing_key(&self) -> SigningKey<MlDsa87> {
        let seed = Seed::try_from(&self.0[..]).expect("32 bytes");
        SigningKey::<MlDsa87>::from_seed(&seed)
    }

    pub fn public_key(&self) -> PublicKey {
        PublicKey(self.signing_key().verifying_key())
    }

    /// Deterministic ML-DSA-87 signature (FIPS 204 Algorithm 2, deterministic variant) over
    /// `message` with the context `matrix-update/1`. Returns the 4627 encoded bytes.
    pub fn sign(&self, message: &[u8]) -> Vec<u8> {
        let sig = self
            .signing_key()
            .expanded_key()
            .sign_deterministic(message, CONTEXT)
            .expect("the context is shorter than 256 bytes");
        sig.encode().to_vec()
    }
}

/// A public key (2592 encoded bytes).
#[derive(Clone, Debug, PartialEq)]
pub struct PublicKey(VerifyingKey<MlDsa87>);

impl PublicKey {
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, String> {
        let enc = EncodedVerifyingKey::<MlDsa87>::try_from(bytes).map_err(|_| {
            format!("a public key is {PUBLIC_KEY_LEN} bytes (ML-DSA-87), this one has {} bytes", bytes.len())
        })?;
        Ok(PublicKey(VerifyingKey::<MlDsa87>::decode(&enc)))
    }

    pub fn from_base64(text: &str) -> Result<Self, String> {
        Self::from_bytes(&crate::b64_decode(text).map_err(|e| format!("public key: {e}"))?)
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        self.0.encode().to_vec()
    }

    pub fn to_base64(&self) -> String {
        crate::b64_encode(&self.to_bytes())
    }

    /// Verifies a 4627-byte signature over `message` with the context `matrix-update/1`.
    pub fn verify(&self, message: &[u8], signature: &[u8]) -> bool {
        if signature.len() != SIGNATURE_LEN {
            return false;
        }
        match Signature::<MlDsa87>::try_from(signature) {
            Ok(sig) => self.0.verify_with_context(message, CONTEXT, &sig),
            Err(_) => false,
        }
    }
}

/// Decodes the text of a `.sig` file: base64 of the 4627-byte signature, optional trailing newline.
pub fn signature_from_text(text: &str) -> Result<Vec<u8>, String> {
    let bytes = crate::b64_decode(text).map_err(|e| format!("signature: {e}"))?;
    if bytes.len() != SIGNATURE_LEN {
        return Err(format!("a signature is {SIGNATURE_LEN} bytes (ML-DSA-87), this one has {}", bytes.len()));
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_and_round_trip() {
        let sk = SecretSeed::generate().unwrap();
        let pk = sk.public_key();
        assert_eq!(pk.to_bytes().len(), PUBLIC_KEY_LEN);
        let sig = sk.sign(b"manifest bytes");
        assert_eq!(sig.len(), SIGNATURE_LEN);
        assert!(pk.verify(b"manifest bytes", &sig));
        // Key files round-trip through base64.
        let pk2 = PublicKey::from_base64(&format!("{}\n", pk.to_base64())).unwrap();
        assert_eq!(pk, pk2);
        let sk2 = SecretSeed::from_base64(&sk.to_base64()).unwrap();
        assert_eq!(sk2.public_key(), pk);
        assert_eq!(sk2.sign(b"x"), sk.sign(b"x"), "signing is deterministic");
    }

    #[test]
    fn tampering_is_rejected() {
        let sk = SecretSeed::from_bytes(&[7u8; 32]).unwrap();
        let pk = sk.public_key();
        let msg = b"{\"format\":1}".to_vec();
        let sig = sk.sign(&msg);
        assert!(pk.verify(&msg, &sig));
        // Changed message.
        let mut m2 = msg.clone();
        m2[2] ^= 1;
        assert!(!pk.verify(&m2, &sig));
        // Changed signature, at several places.
        for i in [0, 100, 2000, SIGNATURE_LEN - 1] {
            let mut s2 = sig.clone();
            s2[i] ^= 0x01;
            assert!(!pk.verify(&msg, &s2), "flip at {i}");
        }
        // Truncated / extended signature.
        assert!(!pk.verify(&msg, &sig[..SIGNATURE_LEN - 1]));
        let mut long = sig.clone();
        long.push(0);
        assert!(!pk.verify(&msg, &long));
        // Other key.
        let other = SecretSeed::from_bytes(&[8u8; 32]).unwrap().public_key();
        assert!(!other.verify(&msg, &sig));
    }

    #[test]
    fn context_is_bound() {
        // A signature with an empty context (or another one) must not verify under ours.
        let seed = Seed::try_from(&[9u8; 32][..]).unwrap();
        let raw = SigningKey::<MlDsa87>::from_seed(&seed);
        let msg = b"hello";
        let other = raw.expanded_key().sign_deterministic(msg, b"").unwrap().encode().to_vec();
        let pk = SecretSeed::from_bytes(&[9u8; 32]).unwrap().public_key();
        assert!(!pk.verify(msg, &other));
        let ours = raw.expanded_key().sign_deterministic(msg, CONTEXT).unwrap().encode().to_vec();
        assert!(pk.verify(msg, &ours));
    }

    #[test]
    fn bad_lengths() {
        assert!(SecretSeed::from_bytes(&[0u8; 31]).is_err());
        assert!(PublicKey::from_bytes(&[0u8; 2591]).is_err());
        assert!(signature_from_text("AAAA").is_err());
        let e = SecretSeed::from_base64("not base64!!").unwrap_err();
        assert!(!e.contains("not base64!!"));
    }
}
