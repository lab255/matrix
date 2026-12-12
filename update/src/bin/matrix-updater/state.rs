//! Updater state and log in `<install dir>\state` (Windows; see `win.rs` for how that directory
//! is found and verified).
//!
//! `update-state.json`:
//! { "installId": "<32 hex>", "sequences": { "<feed url>": 1797000000 },
//!   "lastAttempt": { "time": "…", "version": "1.2.3" | null, "result": "…" }, "failed": ["1.2.3"] }
//!
//! An existing state file that cannot be read or trusted is never replaced by a fresh one (that
//! would forget the accepted sequences and re-open replays): `apply` refuses until someone looks.

use std::collections::BTreeMap;
use std::path::Path;

use serde::{Deserialize, Serialize};

pub const STATE_FILE: &str = "update-state.json";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct State {
    #[serde(rename = "installId")]
    pub install_id: String,
    #[serde(default)]
    pub sequences: BTreeMap<String, u64>,
    #[serde(rename = "lastAttempt", default)]
    pub last_attempt: Option<Attempt>,
    /// Versions whose installation failed; not retried automatically (only with `apply --manual`).
    #[serde(default)]
    pub failed: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Attempt {
    pub time: String,
    pub version: Option<String>,
    pub result: String,
}

impl State {
    pub fn last_sequence(&self, feed: &str) -> u64 {
        self.sequences.get(feed).copied().unwrap_or(0)
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub fn accept_sequence(&mut self, feed: &str, sequence: u64) {
        let e = self.sequences.entry(feed.to_string()).or_insert(0);
        *e = (*e).max(sequence);
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub fn attempt(&mut self, version: Option<&str>, result: &str) {
        self.last_attempt = Some(Attempt {
            time: matrix_update::format_time(matrix_update::now_unix()),
            version: version.map(String::from),
            result: result.to_string(),
        });
    }

    fn parse(bytes: &[u8]) -> Option<State> {
        let s: State = serde_json::from_slice(bytes).ok()?;
        matrix_update::is_install_id(&s.install_id).then_some(s)
    }

    /// The saved state in `dir`, if there is a readable one. Never writes.
    pub fn load_readonly(dir: Option<&Path>) -> Option<State> {
        State::parse(&std::fs::read(dir?.join(STATE_FILE)).ok()?)
    }
}

#[cfg(windows)]
impl State {
    /// Loads the state from the verified state directory; creates it only if there is none.
    pub fn load_or_create(dir: &Path) -> Result<State, String> {
        let p = dir.join(STATE_FILE);
        match std::fs::symlink_metadata(&p) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let s = State {
                    install_id: matrix_update::new_install_id()?,
                    sequences: BTreeMap::new(),
                    last_attempt: None,
                    failed: Vec::new(),
                };
                s.save(dir)?;
                Ok(s)
            }
            Err(e) => Err(format!("cannot inspect {}: {e}", p.display())),
            Ok(meta) => {
                let refuse = |why: &str| {
                    Err(format!(
                        "{} {why}; refusing to start over (that would forget accepted manifests). Inspect it, then fix or delete it by hand",
                        p.display()
                    ))
                };
                if crate::win::reparse_point(&p) || !meta.is_file() {
                    return refuse("is not a plain file");
                }
                if !crate::win::trusted_owner(&p)? {
                    return refuse("is not owned by SYSTEM, Administrators or TrustedInstaller");
                }
                let bytes = std::fs::read(&p).map_err(|e| format!("cannot read {}: {e}", p.display()))?;
                match State::parse(&bytes) {
                    Some(s) => Ok(s),
                    None => refuse("is not a valid state file"),
                }
            }
        }
    }

    /// Writes the state durably (new file, flushed, renamed over the old one).
    pub fn save(&self, dir: &Path) -> Result<(), String> {
        let mut bytes = serde_json::to_vec_pretty(self).expect("state serialises");
        bytes.push(b'\n');
        crate::win::write_file_replacing(&dir.join(STATE_FILE), &bytes, crate::win::FILE_SDDL)
    }
}

/// Holds `<state>\update.lock` open exclusively for as long as the returned file lives.
#[cfg(windows)]
pub fn lock(dir: &Path) -> Result<std::fs::File, String> {
    crate::win::exclusive_lock(&dir.join("update.lock"))
}

/// Appends one line to `<state>\update.log`; at 1 MB the log moves to `update.log.1`.
#[cfg(windows)]
pub fn append_log(dir: &Path, line: &str) -> Result<(), String> {
    use std::io::Write;
    const LIMIT: u64 = 1024 * 1024;
    let p = dir.join("update.log");
    if let Ok(meta) = std::fs::symlink_metadata(&p) {
        let trusted = meta.is_file() && !crate::win::reparse_point(&p) && crate::win::trusted_owner(&p).unwrap_or(false);
        if meta.len() >= LIMIT || !trusted {
            let old = dir.join("update.log.1");
            let _ = std::fs::remove_file(&old);
            if trusted {
                std::fs::rename(&p, &old).map_err(|e| format!("cannot rotate {}: {e}", p.display()))?;
            } else {
                std::fs::remove_file(&p).map_err(|e| format!("cannot replace {}: {e}", p.display()))?;
            }
        }
    }
    if !p.exists() {
        return crate::win::write_file_replacing(&p, format!("{line}\n").as_bytes(), crate::win::FILE_SDDL);
    }
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(&p)
        .map_err(|e| format!("cannot open {}: {e}", p.display()))?;
    f.write_all(format!("{line}\n").as_bytes())
        .map_err(|e| format!("cannot write {}: {e}", p.display()))
}

/// A fresh, empty `<state>\download` only SYSTEM and Administrators can use.
#[cfg(windows)]
pub fn download_dir(dir: &Path) -> Result<std::path::PathBuf, String> {
    let d = dir.join("download");
    crate::win::fresh_private_dir(&d)?;
    Ok(d)
}
