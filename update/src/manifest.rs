//! The update manifest, format 1. Unknown fields are kept (so `rollout`/`rollback` round-trip them)
//! and otherwise ignored.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

pub const FORMAT: u64 = 1;
pub const PRODUCT: &str = "matrix";
pub const PLATFORMS: &[&str] = &["macos", "windows-x64"];
pub const DEFAULT_CHANNEL: &str = "stable";
/// Manifests larger than this are refused before parsing.
pub const MAX_MANIFEST_BYTES: usize = 1 << 20;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct Manifest {
    pub format: u64,
    pub product: String,
    pub platform: String,
    pub channel: String,
    pub sequence: u64,
    pub published: String,
    #[serde(default)]
    pub expires: Option<String>,
    pub release: Release,
    #[serde(default)]
    pub previous: Option<Release>,
    #[serde(default, deserialize_with = "null_as_default")]
    pub revoked: Vec<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct Release {
    pub version: String,
    pub build: u64,
    pub url: String,
    pub size: u64,
    pub sha384: String,
    #[serde(rename = "minimumSystem", default)]
    pub minimum_system: Option<String>,
    #[serde(default)]
    pub notes: Option<String>,
    #[serde(default = "full_rollout", deserialize_with = "null_as_full_rollout")]
    pub rollout: u8,
    #[serde(default, deserialize_with = "null_as_default")]
    pub critical: bool,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

fn full_rollout() -> u8 {
    100
}

// Optional fields may be absent or null; both mean the default.
fn null_as_default<'de, D: serde::Deserializer<'de>, T: Default + Deserialize<'de>>(d: D) -> Result<T, D::Error> {
    Ok(Option::<T>::deserialize(d)?.unwrap_or_default())
}

fn null_as_full_rollout<'de, D: serde::Deserializer<'de>>(d: D) -> Result<u8, D::Error> {
    Ok(Option::<u8>::deserialize(d)?.unwrap_or(100))
}

impl Manifest {
    /// Parses manifest bytes. A `format` other than 1 is rejected before the rest is looked at.
    pub fn parse(bytes: &[u8]) -> Result<Manifest, String> {
        if bytes.len() > MAX_MANIFEST_BYTES {
            return Err(format!("manifest is larger than {MAX_MANIFEST_BYTES} bytes"));
        }
        let value: Value = serde_json::from_slice(bytes).map_err(|e| format!("manifest is not JSON: {e}"))?;
        let format = value.get("format").ok_or("manifest has no format")?;
        if format.as_u64() != Some(FORMAT) {
            return Err(format!("unsupported manifest format {format}"));
        }
        let m: Manifest = serde_json::from_value(value).map_err(|e| format!("manifest is malformed: {e}"))?;
        m.check_shape()?;
        Ok(m)
    }

    /// Structural checks that do not depend on the client (used by the tools too).
    pub fn check_shape(&self) -> Result<(), String> {
        self.release.check_shape("release")?;
        if let Some(p) = &self.previous {
            p.check_shape("previous")?;
        }
        if let Some(e) = &self.expires {
            crate::parse_time(e).map_err(|err| format!("expires: {err}"))?;
        }
        for r in &self.revoked {
            crate::Version::parse(r).map_err(|e| format!("revoked: {e}"))?;
        }
        Ok(())
    }

    /// The canonical file form written by `matrix-release`: pretty JSON, two-space indent, final newline.
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = serde_json::to_vec_pretty(self).expect("a manifest always serialises");
        out.push(b'\n');
        out
    }
}

impl Release {
    fn check_shape(&self, what: &str) -> Result<(), String> {
        crate::Version::parse(&self.version).map_err(|e| format!("{what}.version: {e}"))?;
        if let Some(s) = &self.minimum_system {
            crate::Version::parse(s).map_err(|e| format!("{what}.minimumSystem: {e}"))?;
        }
        if self.size == 0 {
            return Err(format!("{what}.size must be greater than 0"));
        }
        if self.rollout > 100 {
            return Err(format!("{what}.rollout is {}, must be 0..100", self.rollout));
        }
        if self.sha384.len() != 96 || !self.sha384.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(format!("{what}.sha384 must be 96 hex characters"));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = r#"{
  "format": 1, "product": "matrix", "platform": "macos", "channel": "stable",
  "sequence": 1797000000, "published": "2026-12-12T10:00:00Z", "expires": null,
  "release": { "version": "1.2.3", "build": 45, "url": "https://example.invalid/a.zip", "size": 1234,
               "sha384": "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000",
               "minimumSystem": "26.0", "notes": null, "rollout": 25, "critical": false, "future": [1] },
  "previous": null, "revoked": [], "somethingNew": {"a": 1}
}"#;

    #[test]
    fn parses_and_keeps_unknown_fields() {
        let m = Manifest::parse(SAMPLE.as_bytes()).unwrap();
        assert_eq!(m.release.rollout, 25);
        assert_eq!(m.extra.get("somethingNew"), Some(&serde_json::json!({"a": 1})));
        assert_eq!(m.release.extra.get("future"), Some(&serde_json::json!([1])));
        let again = Manifest::parse(&m.to_bytes()).unwrap();
        assert_eq!(again, m);
    }

    #[test]
    fn rejects_other_formats() {
        let s = SAMPLE.replacen("\"format\": 1", "\"format\": 2", 1);
        assert!(Manifest::parse(s.as_bytes()).unwrap_err().contains("format"));
        let s = SAMPLE.replacen("\"format\": 1", "\"format\": \"1\"", 1);
        assert!(Manifest::parse(s.as_bytes()).is_err());
    }

    #[test]
    fn rejects_bad_rollout() {
        let s = SAMPLE.replacen("\"rollout\": 25", "\"rollout\": 101", 1);
        assert!(Manifest::parse(s.as_bytes()).is_err());
    }
}
