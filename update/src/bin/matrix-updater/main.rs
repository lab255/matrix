//! `matrix-updater`: the Windows updater. Runs as SYSTEM from a daily scheduled task (no UI).
//!
//!   matrix-updater check            prints the decision (JSON); changes nothing
//!   matrix-updater apply [--manual] downloads, checks and installs the MSI the decision names
//!
//! Settings are compiled in (`option_env!`): MATRIX_UPDATE_FEED_URL, MATRIX_UPDATE_PUBLIC_KEY (base64),
//! MATRIX_UPDATE_KEY_KIND (`release` | `development`), MATRIX_VERSION (installed version, default 0.0.0).
//! With none of the update settings compiled in, updating is off.

mod net;
mod state;
#[cfg(windows)]
mod win;

use std::process::ExitCode;

use matrix_update::{decide, keys::signature_from_text, DecideInput, Decision, PublicKey};

const FEED_URL: Option<&str> = option_env!("MATRIX_UPDATE_FEED_URL");
const PUBLIC_KEY: Option<&str> = option_env!("MATRIX_UPDATE_PUBLIC_KEY");
const KEY_KIND: Option<&str> = option_env!("MATRIX_UPDATE_KEY_KIND");
const INSTALLED: &str = match option_env!("MATRIX_VERSION") {
    Some(v) => v,
    None => "0.0.0",
};
const CHANNEL: &str = "stable";
const PLATFORM: &str = if cfg!(windows) { "windows-x64" } else if cfg!(target_os = "macos") { "macos" } else { "unknown" };
const SIGNATURE_LIMIT: u64 = 16 * 1024;

const USAGE: &str = "\
usage:
  matrix-updater check              print the update decision as JSON (changes nothing)
  matrix-updater apply [--manual]   install the update the decision names (Windows, as SYSTEM)
  matrix-updater version            print the installed version and the compiled-in settings
options (only in builds whose key kind is `development`):
  --feed <url>         manifest URL instead of the compiled-in one (the signature is <url>.sig)
  --public-key <file>  base64 public key file instead of the compiled-in key
";

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum KeyKind {
    Release,
    Development,
}

pub struct Settings {
    pub feed: String,
    pub public_key: PublicKey,
    pub kind: KeyKind,
}

fn compiled(v: Option<&'static str>) -> Option<&'static str> {
    v.filter(|s| !s.trim().is_empty())
}

enum Outcome {
    Off,
    Settings(Settings),
}

/// The compiled-in settings decide everything. Overrides are honoured only in a build whose key
/// kind is explicitly `development`; a build without settings cannot update at all.
fn settings(feed_override: Option<String>, key_override: Option<String>) -> Result<Outcome, String> {
    let overrides = feed_override.is_some() || key_override.is_some();
    let (feed, key, kind) = (compiled(FEED_URL), compiled(PUBLIC_KEY), compiled(KEY_KIND));
    let kind = match kind {
        None if feed.is_none() && key.is_none() => {
            if overrides {
                return Err("updating is off in this build; --feed and --public-key need a development build".into());
            }
            return Ok(Outcome::Off);
        }
        None => return Err("this build's update settings are incomplete; missing MATRIX_UPDATE_KEY_KIND".into()),
        Some("release") => KeyKind::Release,
        Some("development") => KeyKind::Development,
        Some(other) => return Err(format!("this build has an unknown MATRIX_UPDATE_KEY_KIND {other:?}")),
    };
    let mut missing = Vec::new();
    if feed.is_none() {
        missing.push("MATRIX_UPDATE_FEED_URL");
    }
    if key.is_none() {
        missing.push("MATRIX_UPDATE_PUBLIC_KEY");
    }
    if !missing.is_empty() {
        return Err(format!("this build's update settings are incomplete; missing {}", missing.join(", ")));
    }
    if overrides && kind != KeyKind::Development {
        return Err("--feed and --public-key are only available in development builds".into());
    }
    let feed = feed_override.unwrap_or_else(|| feed.unwrap().to_string());
    let key_text = match key_override {
        Some(path) => std::fs::read_to_string(&path).map_err(|e| format!("cannot read {path}: {e}"))?,
        None => key.unwrap().to_string(),
    };
    let public_key = PublicKey::from_base64(&key_text)?;
    Ok(Outcome::Settings(Settings { feed, public_key, kind }))
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut cmd = None;
    let mut manual = false;
    let mut feed = None;
    let mut key = None;
    let mut it = args.into_iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--manual" => manual = true,
            "--feed" => feed = it.next().or_else(|| fail_usage("--feed needs a value")),
            "--public-key" => key = it.next().or_else(|| fail_usage("--public-key needs a value")),
            "-h" | "--help" | "help" => {
                print!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            "check" | "apply" | "version" | "--version" if cmd.is_none() => cmd = Some(a),
            _ => {
                eprintln!("matrix-updater: unexpected argument {a:?}\n\n{USAGE}");
                return ExitCode::from(2);
            }
        }
    }
    let Some(cmd) = cmd else {
        eprintln!("matrix-updater: no command given\n\n{USAGE}");
        return ExitCode::from(2);
    };
    if manual && cmd != "apply" {
        eprintln!("matrix-updater: --manual is only for apply");
        return ExitCode::from(2);
    }
    if cmd == "version" || cmd == "--version" {
        println!(
            "matrix-updater {INSTALLED} ({PLATFORM}); feed {}; key kind {}",
            compiled(FEED_URL).unwrap_or("(none)"),
            compiled(KEY_KIND).unwrap_or("(none)")
        );
        return ExitCode::SUCCESS;
    }
    let settings = match settings(feed, key) {
        Ok(Outcome::Off) => {
            println!("updating is off: this build has no update settings");
            return ExitCode::SUCCESS;
        }
        Ok(Outcome::Settings(s)) => s,
        Err(e) => {
            eprintln!("matrix-updater: error: {e}");
            return ExitCode::FAILURE;
        }
    };
    match cmd.as_str() {
        "check" => check(&settings),
        _ => apply(&settings, manual),
    }
}

fn fail_usage(msg: &str) -> Option<String> {
    eprintln!("matrix-updater: {msg}\n\n{USAGE}");
    std::process::exit(2);
}

/// The running OS version, for `minimumSystem`. `None` skips that check.
fn system_version() -> Option<String> {
    #[cfg(windows)]
    {
        win::os_version()
    }
    #[cfg(not(windows))]
    {
        None
    }
}

/// Fetches the manifest and its signature and runs the decision procedure.
fn fetch_and_decide(
    s: &Settings,
    agent: &ureq::Agent,
    install_id: &str,
    manual: bool,
    last_sequence: u64,
) -> Result<Result<Decision, matrix_update::Rejection>, String> {
    let manifest = net::fetch_small(agent, &s.feed, matrix_update::manifest::MAX_MANIFEST_BYTES as u64)?;
    let sig_url = format!("{}.sig", s.feed);
    let sig_text = net::fetch_small(agent, &sig_url, SIGNATURE_LIMIT)?;
    let sig_text = String::from_utf8(sig_text).map_err(|_| format!("{sig_url} is not text"))?;
    let signature = signature_from_text(&sig_text).map_err(|e| format!("{sig_url}: {e}"))?;
    let system = system_version();
    Ok(decide(&DecideInput {
        manifest: &manifest,
        signature: &signature,
        public_key: &s.public_key,
        platform: PLATFORM,
        channel: CHANNEL,
        installed: INSTALLED,
        install_id,
        manual,
        last_sequence,
        now: matrix_update::OffsetDateTime::now_utc(),
        system: system.as_deref(),
    }))
}

fn check(s: &Settings) -> ExitCode {
    // Read-only: an existing state file is used as is; without one, a throwaway install id.
    #[cfg(windows)]
    let st = state::State::load_readonly(win::state_dir_unverified().as_deref());
    #[cfg(not(windows))]
    let st = state::State::load_readonly(None);
    let install_id = st.as_ref().map(|s| s.install_id.clone()).unwrap_or_else(|| {
        matrix_update::new_install_id().unwrap_or_else(|_| "00000000000000000000000000000000".into())
    });
    let last = st.as_ref().map(|st| st.last_sequence(&s.feed)).unwrap_or(0);
    let agent = net::agent(s.kind == KeyKind::Release);
    match fetch_and_decide(s, &agent, &install_id, false, last) {
        Ok(Ok(d)) => {
            println!("{}", serde_json::to_string_pretty(&d).unwrap());
            ExitCode::SUCCESS
        }
        Ok(Err(r)) => {
            println!("{}", serde_json::to_string_pretty(&r).unwrap());
            ExitCode::FAILURE
        }
        Err(e) => {
            eprintln!("matrix-updater: error: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(not(windows))]
fn apply(_s: &Settings, _manual: bool) -> ExitCode {
    eprintln!("matrix-updater: apply works only on Windows");
    ExitCode::FAILURE
}

#[cfg(windows)]
fn apply(s: &Settings, manual: bool) -> ExitCode {
    let started = matrix_update::now_unix();
    let stamp = |line: &str| {
        format!(
            "{} apply{} installed={INSTALLED} {line}",
            matrix_update::format_time(started),
            if manual { " --manual" } else { "" }
        )
    };
    // Without a verified state directory there is nowhere safe to log either.
    let dir = match win::state_dir() {
        Ok(d) => d,
        Err(e) => {
            eprintln!("{}", stamp(&format!("error: {e}")));
            return ExitCode::FAILURE;
        }
    };
    // One apply at a time, for the whole run: state is read, changed and saved under the lock.
    let (code, line) = match state::lock(&dir) {
        Err(e) => (ExitCode::FAILURE, format!("error: {e}")),
        Ok(lock) => {
            let r = match apply_inner(s, manual, &dir) {
                Ok(msg) => (ExitCode::SUCCESS, format!("ok: {msg}")),
                Err(e) => (ExitCode::FAILURE, format!("error: {e}")),
            };
            drop(lock);
            r
        }
    };
    let line = stamp(&line);
    if code == ExitCode::SUCCESS {
        println!("{line}");
    } else {
        eprintln!("{line}");
    }
    if let Err(e) = state::append_log(&dir, &line) {
        eprintln!("matrix-updater: cannot write the log: {e}");
    }
    code
}

#[cfg(windows)]
fn apply_inner(s: &Settings, manual: bool, dir: &std::path::Path) -> Result<String, String> {
    let mut st = state::State::load_or_create(dir)?;
    let last = st.last_sequence(&s.feed);
    let agent = net::agent(s.kind == KeyKind::Release);
    let decision = match fetch_and_decide(s, &agent, &st.install_id.clone(), manual, last) {
        Err(e) => {
            st.attempt(None, &format!("error: {e}"));
            st.save(dir)?;
            return Err(e);
        }
        Ok(Err(rejection)) => {
            st.attempt(None, &format!("rejected: {}", rejection.reason));
            st.save(dir)?;
            return Err(format!("manifest rejected: {}", rejection.reason));
        }
        Ok(Ok(d)) => d,
    };
    // The manifest passed every check: record its sequence durably before anything else happens
    // (no replay of older manifests). If that cannot be saved, stop here.
    st.accept_sequence(&s.feed, decision.sequence());
    let (version, rollback, url, size, sha384) = match decision {
        Decision::None { reason, .. } => {
            st.attempt(None, &format!("no update: {reason}"));
            st.save(dir)?;
            return Ok(format!("no update ({reason})"));
        }
        Decision::Update { version, rollback, url, size, sha384, .. } => (version, rollback, url, size, sha384),
    };
    if !manual && st.failed.iter().any(|v| v == &version) {
        let msg = format!("{version} failed to install before; not retrying automatically (run apply --manual)");
        st.attempt(Some(&version), &format!("skipped: {msg}"));
        st.save(dir)?;
        return Ok(msg);
    }
    st.attempt(Some(&version), "downloading");
    st.save(dir).map_err(|e| format!("cannot record the accepted manifest, not updating: {e}"))?;

    let what = if rollback { "rollback to" } else { "update to" };
    let result = install(s, &agent, dir, &version, &url, size, &sha384);
    match &result {
        Ok(code) => {
            st.failed.retain(|v| v != &version);
            st.attempt(Some(&version), &format!("installed ({what} {version}, msiexec exit code {code})"));
        }
        Err(InstallError::Install(e)) => {
            if !st.failed.contains(&version) {
                st.failed.push(version.clone());
            }
            st.attempt(Some(&version), &format!("install failed: {e}"));
        }
        Err(InstallError::Check(e)) => st.attempt(Some(&version), &format!("not installed: {e}")),
    }
    st.save(dir)?;
    match result {
        Ok(code) => Ok(format!("{what} {version} installed (msiexec exit code {code})")),
        Err(InstallError::Install(e)) | Err(InstallError::Check(e)) => Err(format!("{what} {version}: {e}")),
    }
}

#[cfg(windows)]
enum InstallError {
    /// Download or verification failed: not counted as an install failure (may be transient).
    Check(String),
    /// msiexec ran and failed: the version is not retried automatically.
    Install(String),
}

#[cfg(windows)]
/// Returns msiexec's exit code when it means success (0, or 3010/1641: restart required/initiated).
/// The MSI is opened once, denying writers and deletion, and that handle stays open through the
/// hash check, WinVerifyTrust, the identity check and msiexec: the verified bytes are the installed bytes.
#[allow(clippy::too_many_arguments)]
fn install(
    s: &Settings,
    agent: &ureq::Agent,
    state_dir: &std::path::Path,
    version: &str,
    url: &str,
    size: u64,
    sha384: &str,
) -> Result<i32, InstallError> {
    use std::io::Seek;
    let dir = state::download_dir(state_dir).map_err(InstallError::Check)?;
    let path = dir.join(format!("Matrix-{version}-windows-x64.msi"));
    net::download(agent, url, size, sha384, &path).map_err(InstallError::Check)?;
    let mut file = win::open_locked(&path).map_err(InstallError::Check)?;
    let (n, digest) = matrix_update::sha384_reader(&mut file)
        .map_err(|e| InstallError::Check(format!("cannot read {}: {e}", path.display())))?;
    if n != size || !digest.eq_ignore_ascii_case(sha384) {
        return Err(InstallError::Check(format!("{} changed after download; refusing", path.display())));
    }
    file.rewind().map_err(|e| InstallError::Check(e.to_string()))?;
    win::check_same_signer(&path, &file, s.kind).map_err(InstallError::Check)?;
    win::check_msi_identity(&path, version).map_err(InstallError::Check)?;
    let code = win::run_msiexec(&path).map_err(InstallError::Install)?;
    drop(file);
    let _ = std::fs::remove_file(&path);
    match code {
        0 | 3010 | 1641 => Ok(code),
        // ERROR_INSTALL_ALREADY_RUNNING: another installation is in progress; try again next time.
        1618 => Err(InstallError::Check("msiexec exit code 1618 (another installation is in progress)".into())),
        other => Err(InstallError::Install(format!("msiexec exit code {other}"))),
    }
}
