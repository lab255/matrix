//! Smoke tests of the `matrix-release` command line: keygen → manifest → sign → verify → decide →
//! rollout → rollback, in a temporary directory.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use serde_json::Value;

const BIN: &str = env!("CARGO_BIN_EXE_matrix-release");

struct TempDir(PathBuf);

impl TempDir {
    fn new(tag: &str) -> TempDir {
        let p = std::env::temp_dir().join(format!("matrix-release-test-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        TempDir(p)
    }
    fn path(&self, name: &str) -> String {
        self.0.join(name).display().to_string()
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn run(args: &[&str]) -> Output {
    Command::new(BIN).args(args).env_remove("MATRIX_TEST_KEY").output().unwrap()
}

fn ok(args: &[&str]) -> String {
    let o = run(args);
    assert!(o.status.success(), "{args:?} failed: {}", String::from_utf8_lossy(&o.stderr));
    String::from_utf8(o.stdout).unwrap()
}

fn fails(args: &[&str]) -> String {
    let o = run(args);
    assert!(!o.status.success(), "{args:?} should fail; stdout: {}", String::from_utf8_lossy(&o.stdout));
    String::from_utf8(o.stderr).unwrap()
}

fn json(path: &str) -> Value {
    serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
}

#[test]
fn full_cycle() {
    let t = TempDir::new("cycle");
    let (key, public) = (t.path("k.key"), t.path("k.pub"));
    let out = ok(&["keygen", "--private", &key, "--public", &public]);
    let seed_text = std::fs::read_to_string(&key).unwrap();
    assert!(!out.contains(seed_text.trim()), "keygen must not print the private key");
    assert_eq!(seed_text.trim().len(), 44);
    // keygen does not overwrite.
    assert!(fails(&["keygen", "--private", &key, "--public", &t.path("x.pub")]).contains("refusing"));

    // Two releases.
    let old_file = t.path("Matrix-1.0.0-macos.zip");
    std::fs::write(&old_file, b"old app").unwrap();
    let new_file = t.path("Matrix-1.1.0-macos.zip");
    std::fs::write(&new_file, vec![7u8; 5000]).unwrap();
    let m1 = t.path("m1.json");
    ok(&["manifest", "--platform", "macos", "--version", "1.0.0", "--build", "1", "--url", "https://x.invalid/a.zip",
         "--file", &old_file, "--minimum-system", "26.0", "--out", &m1]);
    let m2 = t.path("update-macos.json");
    ok(&["manifest", "--platform", "macos", "--version", "1.1.0", "--build", "2", "--url", "https://x.invalid/b.zip",
         "--file", &new_file, "--rollout", "5", "--critical", "--previous-from", &m1, "--revoke", "0.9.0",
         "--notes", "https://x.invalid/notes", "--expires", "2099-01-01T00:00:00Z", "--out", &m2]);
    let v = json(&m2);
    assert_eq!(v["format"], 1);
    assert_eq!(v["product"], "matrix");
    assert_eq!(v["channel"], "stable");
    assert_eq!(v["release"]["version"], "1.1.0");
    assert_eq!(v["release"]["size"], 5000);
    assert_eq!(v["release"]["sha384"], matrix_update::sha384_hex(&[7u8; 5000]));
    assert_eq!(v["release"]["rollout"], 5);
    assert_eq!(v["release"]["critical"], true);
    assert_eq!(v["previous"]["version"], "1.0.0");
    assert_eq!(v["previous"]["minimumSystem"], "26.0");
    assert_eq!(v["revoked"], serde_json::json!(["0.9.0"]));
    assert_eq!(v["expires"], "2099-01-01T00:00:00Z");
    let seq1 = v["sequence"].as_u64().unwrap();
    assert!(seq1 > json(&m1)["sequence"].as_u64().unwrap());

    // previous must be older.
    assert!(fails(&["manifest", "--platform", "macos", "--version", "1.0.0", "--build", "3", "--url", "u",
                    "--file", &old_file, "--previous-from", &m2, "--out", &t.path("bad.json")]).contains("not older"));
    assert!(fails(&["manifest", "--platform", "linux", "--version", "1.0.0", "--build", "3", "--url", "u",
                    "--file", &old_file, "--out", &t.path("bad.json")]).contains("--platform"));
    assert!(fails(&["manifest", "--platform", "macos", "--version", "1.0", "--build", "3", "--url", "u",
                    "--file", &old_file, "--rollout", "101", "--out", &t.path("bad.json")]).contains("0..100"));

    // Sign with a key file; verify.
    ok(&["sign", "--key-file", &key, &m2]);
    let sig_text = std::fs::read_to_string(format!("{m2}.sig")).unwrap();
    assert!(sig_text.ends_with('\n'));
    assert_eq!(matrix_update::b64_decode(&sig_text).unwrap().len(), 4627);
    assert!(ok(&["verify", "--public-key", &public, &m2]).starts_with("OK"));

    // Sign with a key from the environment gives a signature that verifies too.
    let o = Command::new(BIN).args(["sign", "--key-env", "MATRIX_TEST_KEY", &m2]).env("MATRIX_TEST_KEY", seed_text.trim()).output().unwrap();
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    assert!(!String::from_utf8_lossy(&o.stdout).contains(seed_text.trim()));
    ok(&["verify", "--public-key", &public, &m2]);

    // Decide: inside (manual) and a stale sequence.
    let id = "0123456789abcdef0123456789abcdef";
    let d: Value = serde_json::from_str(&ok(&["decide", "--public-key", &public, "--manifest", &m2, "--platform", "macos",
        "--installed", "1.0.5", "--install-id", id, "--manual", "--system", "26.1"])).unwrap();
    assert_eq!(d["result"], "update");
    assert_eq!(d["version"], "1.1.0");
    assert_eq!(d["rollback"], false);
    assert_eq!(d["sha384"], v["release"]["sha384"]);
    let o = run(&["decide", "--public-key", &public, "--manifest", &m2, "--platform", "macos", "--installed", "1.0.5",
        "--install-id", id, "--last-sequence", &(seq1 + 1).to_string()]);
    assert!(!o.status.success());
    let d: Value = serde_json::from_slice(&o.stdout).unwrap();
    assert_eq!(d["result"], "error");

    // Tampering: change one byte of the manifest, verification fails with exit 1.
    let mut bytes = std::fs::read(&m2).unwrap();
    let pos = bytes.iter().position(|&b| b == b'5').unwrap();
    bytes[pos] = b'6';
    let tampered = t.path("tampered.json");
    std::fs::write(&tampered, &bytes).unwrap();
    std::fs::copy(format!("{m2}.sig"), format!("{tampered}.sig")).unwrap();
    let o = run(&["verify", "--public-key", &public, &tampered]);
    assert_eq!(o.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&o.stderr).contains("BAD"));
    // Other key: fails.
    let (k2, p2) = (t.path("k2.key"), t.path("k2.pub"));
    ok(&["keygen", "--private", &k2, "--public", &p2]);
    assert_eq!(run(&["verify", "--public-key", &p2, &m2]).status.code(), Some(1));

    // Rollout 5 -> 25: new, higher sequence, everything else kept; old signature no longer valid.
    let m3 = t.path("m3.json");
    ok(&["rollout", "--in", &m2, "--percent", "25", "--out", &m3]);
    let v3 = json(&m3);
    assert_eq!(v3["release"]["rollout"], 25);
    assert!(v3["sequence"].as_u64().unwrap() > seq1);
    assert_eq!(v3["previous"], v["previous"]);
    assert_eq!(v3["revoked"], v["revoked"]);
    assert_eq!(v3["release"]["sha384"], v["release"]["sha384"]);
    std::fs::copy(format!("{m2}.sig"), format!("{m3}.sig")).unwrap();
    assert_eq!(run(&["verify", "--public-key", &public, &m3]).status.code(), Some(1));
    ok(&["sign", "--key-file", &key, &m3]);
    ok(&["verify", "--public-key", &public, &m3]);
    assert!(fails(&["rollout", "--in", &m2, "--percent", "250", "--out", &m3]).contains("0..100"));

    // Rollback: release := previous, revoked += 1.1.0, rollout 100, previous null.
    let m4 = t.path("m4.json");
    ok(&["rollback", "--in", &m3, "--out", &m4]);
    let v4 = json(&m4);
    assert_eq!(v4["release"]["version"], "1.0.0");
    assert_eq!(v4["release"]["rollout"], 100);
    assert_eq!(v4["previous"], Value::Null);
    assert_eq!(v4["revoked"], serde_json::json!(["0.9.0", "1.1.0"]));
    assert!(v4["sequence"].as_u64().unwrap() > v3["sequence"].as_u64().unwrap());
    ok(&["sign", "--key-file", &key, &m4]);
    // A client on the bad version is rolled back.
    let d: Value = serde_json::from_str(&ok(&["decide", "--public-key", &public, "--manifest", &m4, "--platform", "macos",
        "--installed", "1.1.0", "--install-id", id])).unwrap();
    assert_eq!(d["result"], "update");
    assert_eq!(d["version"], "1.0.0");
    assert_eq!(d["rollback"], true);
    // Rolling back again has no previous.
    assert!(fails(&["rollback", "--in", &m4, "--out", &t.path("m5.json")]).contains("no previous"));
    // A new manifest from the rolled-back one carries the revocations forward.
    let m6 = t.path("m6.json");
    ok(&["manifest", "--platform", "macos", "--version", "1.1.1", "--build", "4", "--url", "u", "--file", &new_file,
         "--previous-from", &m4, "--out", &m6]);
    assert_eq!(json(&m6)["revoked"], serde_json::json!(["0.9.0", "1.1.0"]));
    // But re-releasing a revoked version is refused.
    assert!(fails(&["manifest", "--platform", "macos", "--version", "1.1.0", "--build", "4", "--url", "u", "--file",
                    &new_file, "--previous-from", &m4, "--out", &t.path("m7.json")]).contains("revoked"));
}

#[test]
fn key_env_errors_name_the_variable() {
    let t = TempDir::new("env");
    let m = t.path("m.json");
    let f = t.path("a.bin");
    std::fs::write(&f, b"x").unwrap();
    ok(&["manifest", "--platform", "windows-x64", "--version", "1.0.0", "--build", "1", "--url", "u", "--file", &f, "--out", &m]);
    let e = fails(&["sign", "--key-env", "MATRIX_TEST_KEY", &m]);
    assert!(e.contains("MATRIX_TEST_KEY") && e.contains("not set"), "{e}");
    let o = Command::new(BIN).args(["sign", "--key-env", "MATRIX_TEST_KEY", &m]).env("MATRIX_TEST_KEY", "").output().unwrap();
    assert!(!o.status.success());
    let e = String::from_utf8_lossy(&o.stderr);
    assert!(e.contains("MATRIX_TEST_KEY") && e.contains("empty"), "{e}");
    let o = Command::new(BIN).args(["sign", "--key-env", "MATRIX_TEST_KEY", &m]).env("MATRIX_TEST_KEY", "c2VjcmV0").output().unwrap();
    assert!(!o.status.success());
    let e = String::from_utf8_lossy(&o.stderr);
    assert!(e.contains("MATRIX_TEST_KEY") && !e.contains("c2VjcmV0"), "{e}");
    assert!(!Path::new(&format!("{m}.sig")).exists());
}

#[test]
fn usage_errors() {
    assert_eq!(run(&[]).status.code(), Some(2));
    assert_eq!(run(&["frobnicate"]).status.code(), Some(2));
    assert_eq!(run(&["sign", "x.json"]).status.code(), Some(2));
    assert_eq!(run(&["verify", "--public-key", "/nonexistent.pub", "/nonexistent.json"]).status.code(), Some(1));
}
