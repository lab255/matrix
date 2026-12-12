//! Matrix update manifests, format 1: model, ML-DSA-87 signatures and the update decision.
//!
//! The contract lives in the release specification; this crate is the Rust half of it. The Swift
//! half (Sources/) must reach the same decisions; `vectors/v1.json` pins both down.

pub mod keys;
pub mod manifest;
pub mod version;
pub mod decide;
pub mod vectors;

pub use decide::{decide, bucket, Decision, DecideInput, Rejection};
pub use keys::{PublicKey, SecretSeed, CONTEXT, PUBLIC_KEY_LEN, SEED_LEN, SIGNATURE_LEN};
pub use manifest::{Manifest, Release};
pub use version::Version;
pub use time::OffsetDateTime;

use sha2::{Digest, Sha384};

/// SHA-384 of `bytes`, lowercase hex (96 characters).
pub fn sha384_hex(bytes: &[u8]) -> String {
    hex(&Sha384::digest(bytes))
}

/// Streams `reader` through SHA-384; returns (bytes read, lowercase hex digest).
pub fn sha384_reader(mut reader: impl std::io::Read) -> std::io::Result<(u64, String)> {
    let mut hasher = Sha384::new();
    let mut buf = vec![0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    Ok((total, hex(&hasher.finalize())))
}

/// Checks that the file at `path` has exactly `size` bytes and the SHA-384 `sha384` (hex, any case).
pub fn check_file(path: &std::path::Path, size: u64, sha384: &str) -> Result<(), String> {
    let file = std::fs::File::open(path).map_err(|e| format!("cannot open {}: {e}", path.display()))?;
    let (n, digest) = sha384_reader(file).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    if n != size {
        return Err(format!("{} has {n} bytes, the manifest says {size}", path.display()));
    }
    if !digest.eq_ignore_ascii_case(sha384) {
        return Err(format!("{} has SHA-384 {digest}, the manifest says {sha384}", path.display()));
    }
    Ok(())
}

/// Lowercase hex.
pub fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push(DIGITS[(b >> 4) as usize] as char);
        s.push(DIGITS[(b & 15) as usize] as char);
    }
    s
}

/// True if `s` is exactly 32 lowercase hex characters (an install id).
pub fn is_install_id(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// A fresh install id: 16 random bytes, lowercase hex.
pub fn new_install_id() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|e| format!("no system randomness: {e}"))?;
    Ok(hex(&bytes))
}

/// Base64, standard alphabet with padding.
pub fn b64_encode(bytes: &[u8]) -> String {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

/// Decodes base64 text (standard alphabet, padding), ignoring surrounding whitespace such as a
/// trailing newline.
pub fn b64_decode(text: &str) -> Result<Vec<u8>, String> {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD
        .decode(text.trim())
        .map_err(|e| format!("not valid base64: {e}"))
}

/// Parses an RFC 3339 time, keeping fractional seconds.
pub fn parse_instant(s: &str) -> Result<OffsetDateTime, String> {
    OffsetDateTime::parse(s, &time::format_description::well_known::Rfc3339)
        .map_err(|e| format!("not an RFC 3339 time: {s:?} ({e})"))
}

/// Parses an RFC 3339 time to Unix seconds (fraction dropped; for tools, not for decisions).
pub fn parse_time(s: &str) -> Result<i64, String> {
    parse_instant(s).map(|t| t.unix_timestamp())
}

/// Formats Unix seconds as RFC 3339 UTC, e.g. `2026-12-12T10:00:00Z`.
pub fn format_time(unix: i64) -> String {
    let t = time::OffsetDateTime::from_unix_timestamp(unix).unwrap_or(time::OffsetDateTime::UNIX_EPOCH);
    t.format(&time::format_description::well_known::Rfc3339).unwrap_or_default()
}

/// Seconds since the Unix epoch, now.
pub fn now_unix() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha384_known_answer() {
        assert_eq!(
            sha384_hex(b"abc"),
            "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"
        );
    }

    #[test]
    fn check_file_size_and_digest() {
        let dir = std::env::temp_dir().join(format!("matrix-update-check-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("a.bin");
        std::fs::write(&p, b"abc").unwrap();
        let good = sha384_hex(b"abc");
        assert!(check_file(&p, 3, &good).is_ok());
        assert!(check_file(&p, 3, &good.to_uppercase()).is_ok());
        assert!(check_file(&p, 4, &good).is_err());
        assert!(check_file(&p, 3, &sha384_hex(b"abd")).is_err());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn install_ids() {
        let id = new_install_id().unwrap();
        assert!(is_install_id(&id));
        assert!(!is_install_id(&id.to_uppercase().replace(|c: char| c.is_ascii_digit(), "A")));
        assert!(!is_install_id("abc"));
    }

    #[test]
    fn times() {
        assert_eq!(parse_time("2026-12-12T10:00:00Z").unwrap(), 1_797_069_600);
        assert_eq!(format_time(1_797_069_600), "2026-12-12T10:00:00Z");
        assert_eq!(parse_time("2026-12-12T11:00:00+01:00").unwrap(), 1_797_069_600);
        assert!(parse_time("yesterday").is_err());
        assert!(parse_instant("2026-12-12T10:00:00.5Z").unwrap() > parse_instant("2026-12-12T10:00:00Z").unwrap());
    }
}
