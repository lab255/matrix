//! The decision procedure of the specification, as a pure function (no I/O, no clock).

use serde::Serialize;
use sha2::{Digest, Sha384};

use crate::{Manifest, PublicKey, Release, Version};

pub struct DecideInput<'a> {
    pub manifest: &'a [u8],
    /// The raw signature bytes (decoded from the `.sig` base64).
    pub signature: &'a [u8],
    pub public_key: &'a PublicKey,
    pub platform: &'a str,
    pub channel: &'a str,
    pub installed: &'a str,
    /// 32 lowercase hex characters.
    pub install_id: &'a str,
    pub manual: bool,
    pub last_sequence: u64,
    /// The current time, at full precision (expiry is not rounded to seconds).
    pub now: crate::OffsetDateTime,
    /// The running OS version; `None` skips the `minimumSystem` check.
    pub system: Option<&'a str>,
}

/// A manifest that passed every check of step 1, and what to do about it.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "result", rename_all = "lowercase")]
pub enum Decision {
    Update {
        version: String,
        rollback: bool,
        build: u64,
        url: String,
        size: u64,
        sha384: String,
        critical: bool,
        /// The manifest's sequence; record it once the decision has been acted on.
        sequence: u64,
    },
    None {
        reason: String,
        sequence: u64,
    },
}

/// A manifest that must be ignored (bad signature, wrong feed, stale, expired, malformed…).
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Rejection {
    pub result: &'static str,
    pub reason: String,
}

impl Rejection {
    fn new(reason: impl Into<String>) -> Self {
        Rejection { result: "error", reason: reason.into() }
    }
}

impl Decision {
    pub fn sequence(&self) -> u64 {
        match self {
            Decision::Update { sequence, .. } | Decision::None { sequence, .. } => *sequence,
        }
    }
}

/// `(first 8 bytes, big-endian, of SHA-384(installId || 0x00 || version)) mod 100`.
pub fn bucket(install_id: &str, version: &str) -> u8 {
    let mut h = Sha384::new();
    h.update(install_id.as_bytes());
    h.update([0u8]);
    h.update(version.as_bytes());
    let d = h.finalize();
    let first: [u8; 8] = d[..8].try_into().expect("SHA-384 has 48 bytes");
    (u64::from_be_bytes(first) % 100) as u8
}

pub fn decide(input: &DecideInput) -> Result<Decision, Rejection> {
    // 1. Signature first; nothing in the bytes is looked at before it verifies.
    if !input.public_key.verify(input.manifest, input.signature) {
        return Err(Rejection::new("bad signature"));
    }
    let m = Manifest::parse(input.manifest).map_err(Rejection::new)?;
    if m.product != crate::manifest::PRODUCT {
        return Err(Rejection::new(format!("manifest is for product {:?}", m.product)));
    }
    if m.platform != input.platform {
        return Err(Rejection::new(format!("manifest is for platform {:?}, not {:?}", m.platform, input.platform)));
    }
    if m.channel != input.channel {
        return Err(Rejection::new(format!("manifest is for channel {:?}, not {:?}", m.channel, input.channel)));
    }
    if m.sequence < input.last_sequence {
        return Err(Rejection::new(format!(
            "stale manifest: sequence {} is lower than the last accepted {}",
            m.sequence, input.last_sequence
        )));
    }
    if let Some(expires) = &m.expires {
        let t = crate::parse_instant(expires).map_err(Rejection::new)?;
        if input.now > t {
            return Err(Rejection::new(format!("manifest expired at {expires}")));
        }
    }
    let installed = Version::parse(input.installed).map_err(|e| Rejection::new(format!("installed version: {e}")))?;
    if !crate::is_install_id(input.install_id) {
        return Err(Rejection::new("install id must be 32 lowercase hex characters"));
    }
    let system = match input.system {
        Some(s) => Some(Version::parse(s).map_err(|e| Rejection::new(format!("system version: {e}")))?),
        None => None,
    };
    let sequence = m.sequence;
    let none = |reason: &str| Ok(Decision::None { reason: reason.to_string(), sequence });

    // 2. Staged rollout.
    let mut candidate: Option<&Release> = Some(&m.release);
    if m.release.rollout < 100 && !input.manual && bucket(input.install_id, &m.release.version) >= m.release.rollout {
        candidate = m.previous.as_ref();
    }
    let Some(candidate) = candidate else {
        return none("not in the rollout yet");
    };

    // 3. System requirement.
    if let (Some(min), Some(system)) = (&candidate.minimum_system, &system) {
        let min = Version::parse(min).map_err(Rejection::new)?;
        if min > *system {
            return none("system too old");
        }
    }

    // 4. Newer, or a rollback away from a revoked version.
    let version = Version::parse(&candidate.version).map_err(Rejection::new)?;
    let rollback = if version > installed {
        false
    } else if version != installed && m.revoked.iter().any(|r| Version::parse(r).map(|r| r == installed).unwrap_or(false)) {
        true
    } else {
        return none(if version == installed { "up to date" } else { "installed version is newer" });
    };
    Ok(Decision::Update {
        version: candidate.version.clone(),
        rollback,
        build: candidate.build,
        url: candidate.url.clone(),
        size: candidate.size,
        sha384: candidate.sha384.to_ascii_lowercase(),
        critical: candidate.critical,
        sequence,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bucket_is_stable_and_in_range() {
        let b = bucket("00000000000000000000000000000000", "1.2.3");
        assert!(b < 100);
        assert_eq!(b, bucket("00000000000000000000000000000000", "1.2.3"));
        // Known answer computed independently from the definition.
        let mut h = Sha384::new();
        h.update(b"00000000000000000000000000000000\x001.2.3");
        let d = h.finalize();
        assert_eq!(b as u64, u64::from_be_bytes(d[..8].try_into().unwrap()) % 100);
    }

    #[test]
    fn bucket_distribution() {
        // 10,000 random installations at rollout 25: roughly a quarter are in.
        let n = 10_000;
        let inside = (0..n)
            .filter(|_| bucket(&crate::new_install_id().unwrap(), "1.2.3") < 25)
            .count();
        let share = inside as f64 / n as f64;
        assert!((0.22..0.28).contains(&share), "share {share}");
        // And every bucket gets used.
        let mut seen = [0u32; 100];
        for i in 0..20_000u32 {
            let id = crate::hex(&Sha384::digest(i.to_be_bytes())[..16]);
            seen[bucket(&id, "2.0.0") as usize] += 1;
        }
        assert!(seen.iter().all(|&c| c > 100), "{seen:?}");
    }
}
