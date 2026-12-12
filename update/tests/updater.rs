//! `matrix-updater` against a local HTTP server. Overrides (`--feed`, `--public-key`) only work in a
//! build whose key kind is `development`, so the tests build one into their own target directory.
//! `apply` itself only runs on Windows.

use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::Command;
use std::sync::OnceLock;

use matrix_update::{b64_encode, Manifest, Release, SecretSeed};
use serde_json::Value;

const BIN: &str = env!("CARGO_BIN_EXE_matrix-updater");

/// Serves `routes` (path -> (status, extra headers, body)) on 127.0.0.1 until the process exits.
fn serve(routes: Vec<(&'static str, u16, String, Vec<u8>)>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut request = String::new();
            reader.read_line(&mut request).unwrap();
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" {
                    break;
                }
            }
            let path = request.split_whitespace().nth(1).unwrap_or("/").to_string();
            let (status, headers, body) = routes
                .iter()
                .find(|(p, ..)| *p == path)
                .map(|(_, s, h, b)| (*s, h.clone(), b.clone()))
                .unwrap_or((404, String::new(), b"not found".to_vec()));
            let head = format!(
                "HTTP/1.1 {status} X\r\nContent-Length: {}\r\nConnection: close\r\n{headers}\r\n",
                body.len()
            );
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(&body);
        }
    });
    format!("http://{addr}")
}

fn platform() -> &'static str {
    if cfg!(windows) { "windows-x64" } else { "macos" }
}

fn signed_manifest(seed: &SecretSeed, version: &str) -> (Vec<u8>, String) {
    let m = Manifest {
        format: 1,
        product: "matrix".into(),
        platform: platform().into(),
        channel: "stable".into(),
        sequence: 1_797_000_000,
        published: "2026-12-12T10:00:00Z".into(),
        expires: None,
        release: Release {
            version: version.into(),
            build: 7,
            url: "https://example.invalid/Matrix.msi".into(),
            size: 10,
            sha384: "0".repeat(96),
            minimum_system: None,
            notes: None,
            rollout: 100,
            critical: false,
            extra: Default::default(),
        },
        previous: None,
        revoked: vec![],
        extra: Default::default(),
    };
    let bytes = m.to_bytes();
    let sig = format!("{}\n", b64_encode(&seed.sign(&bytes)));
    (bytes, sig)
}

fn updater_is_unconfigured() -> bool {
    let o = Command::new(BIN).arg("version").output().unwrap();
    String::from_utf8_lossy(&o.stdout).contains("key kind (none)")
}

/// `matrix-updater` built with `kind` and placeholder settings (a separate target directory, so
/// this does not contend with the outer `cargo test`).
fn build_updater(kind: &str) -> PathBuf {
    let target = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("updater-{kind}"));
    let key = SecretSeed::from_bytes(&[9u8; 32]).unwrap().public_key().to_base64();
    let o = Command::new(env!("CARGO"))
        .args(["build", "--quiet", "--locked", "--bin", "matrix-updater", "--target-dir"])
        .arg(&target)
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .env("MATRIX_UPDATE_KEY_KIND", kind)
        .env("MATRIX_UPDATE_FEED_URL", "http://127.0.0.1:9/update.json")
        .env("MATRIX_UPDATE_PUBLIC_KEY", key)
        .env("MATRIX_VERSION", "1.0.0")
        .output()
        .unwrap();
    assert!(o.status.success(), "building the {kind} updater failed: {}", String::from_utf8_lossy(&o.stderr));
    target.join("debug").join(if cfg!(windows) { "matrix-updater.exe" } else { "matrix-updater" })
}

fn dev_updater() -> &'static PathBuf {
    static DEV: OnceLock<PathBuf> = OnceLock::new();
    DEV.get_or_init(|| build_updater("development"))
}

#[test]
fn overrides_need_an_explicit_development_build() {
    // Unconfigured: off, and the overrides do not turn it on (neither for check nor apply).
    if updater_is_unconfigured() {
        for cmd in ["check", "apply"] {
            let o = Command::new(BIN).arg(cmd).output().unwrap();
            assert!(o.status.success());
            assert!(String::from_utf8_lossy(&o.stdout).contains("updating is off"));
            let o = Command::new(BIN).args([cmd, "--feed", "http://127.0.0.1:9/x.json"]).output().unwrap();
            assert!(!o.status.success());
            assert!(String::from_utf8_lossy(&o.stderr).contains("development build"));
        }
    }
    // Release: refused.
    let rel = build_updater("release");
    let o = Command::new(&rel).args(["check", "--feed", "http://127.0.0.1:9/x.json"]).output().unwrap();
    assert!(!o.status.success());
    assert!(String::from_utf8_lossy(&o.stderr).contains("only available in development builds"));
}

#[test]
fn off_without_settings() {
    if !updater_is_unconfigured() {
        return; // built with update settings in the environment
    }
    let o = Command::new(BIN).arg("check").output().unwrap();
    assert!(o.status.success());
    assert!(String::from_utf8_lossy(&o.stdout).contains("updating is off"));
}

#[test]
fn check_against_a_local_feed() {
    let bin = dev_updater();
    let seed = SecretSeed::from_bytes(&[3u8; 32]).unwrap();
    let dir = std::env::temp_dir().join(format!("matrix-updater-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let pubfile = dir.join("k.pub");
    std::fs::write(&pubfile, seed.public_key().to_base64()).unwrap();
    let other = dir.join("other.pub");
    std::fs::write(&other, SecretSeed::from_bytes(&[4u8; 32]).unwrap().public_key().to_base64()).unwrap();

    let (bytes, sig) = signed_manifest(&seed, "9.9.9");
    let base = serve(vec![
        ("/update.json", 200, String::new(), bytes.clone()),
        ("/update.json.sig", 200, String::new(), sig.into_bytes()),
        // A redirect, as GitHub does for release assets.
        ("/latest/update.json", 302, "Location: /update.json\r\n".into(), vec![]),
        ("/latest/update.json.sig", 302, "Location: /update.json.sig\r\n".into(), vec![]),
        ("/big.json", 200, String::new(), vec![b' '; (1 << 20) + 1]),
        ("/big.json.sig", 200, String::new(), vec![]),
    ]);
    let check = |feed: &str, key: &std::path::Path| {
        Command::new(bin).args(["check", "--feed", feed, "--public-key"]).arg(key).output().unwrap()
    };

    for feed in [format!("{base}/update.json"), format!("{base}/latest/update.json")] {
        let o = check(&feed, &pubfile);
        assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
        let d: Value = serde_json::from_slice(&o.stdout).unwrap();
        assert_eq!(d["result"], "update");
        assert_eq!(d["version"], "9.9.9");
    }
    // Wrong key: rejected, non-zero exit.
    let o = check(&format!("{base}/update.json"), &other);
    assert!(!o.status.success());
    let d: Value = serde_json::from_slice(&o.stdout).unwrap();
    assert_eq!(d["result"], "error");
    assert_eq!(d["reason"], "bad signature");
    // Manifests over 1 MiB are refused before reading.
    let o = check(&format!("{base}/big.json"), &pubfile);
    assert!(!o.status.success());
    assert!(String::from_utf8_lossy(&o.stderr).contains("more than"), "{}", String::from_utf8_lossy(&o.stderr));
    // Missing feed: an error, not a crash.
    let o = check(&format!("{base}/nothing.json"), &pubfile);
    assert!(!o.status.success());

    #[cfg(not(windows))]
    {
        let o = Command::new(bin)
            .args(["apply", "--feed", &format!("{base}/update.json"), "--public-key"])
            .arg(&pubfile)
            .output()
            .unwrap();
        assert!(!o.status.success());
        assert!(String::from_utf8_lossy(&o.stderr).contains("only on Windows"));
    }
    std::fs::remove_dir_all(&dir).ok();
}
