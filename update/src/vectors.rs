//! Generator for the shared test vectors `vectors/v1.json` (read by the Rust and Swift tests).
//!
//! Regenerate with (from `update/`):
//!     cargo run --bin matrix-release -- vectors --key-file ../release/keys/update-dev.key --out vectors/v1.json
//! Signing is deterministic, so regenerating with the same key gives the same file.

use serde_json::{json, Map, Value};
use sha2::Digest;

use crate::{bucket, b64_encode, hex, sha384_hex, Manifest, Release, SecretSeed, CONTEXT};

pub const NOW: &str = "2026-12-12T12:00:00Z";
pub const SEQUENCE: u64 = 1_797_000_000;
pub const PUBLISHED: &str = "2026-12-12T10:00:00Z";

fn release(version: &str, platform: &str, build: u64, rollout: u8, minimum_system: &str) -> Release {
    let ext = if platform == "macos" { "zip" } else { "msi" };
    let name = format!("Matrix-{version}-{platform}.{ext}");
    Release {
        version: version.into(),
        build,
        url: format!("https://github.com/lab255/matrix-releases/releases/download/v{version}/{name}"),
        size: 1000 + build,
        sha384: sha384_hex(name.as_bytes()),
        minimum_system: Some(minimum_system.into()),
        notes: Some(format!("https://github.com/lab255/matrix-releases/releases/tag/v{version}")),
        rollout,
        critical: false,
        extra: Map::new(),
    }
}

fn manifest(platform: &str, release: Release, previous: Option<Release>, revoked: &[&str]) -> Manifest {
    Manifest {
        format: 1,
        product: "matrix".into(),
        platform: platform.into(),
        channel: "stable".into(),
        sequence: SEQUENCE,
        published: PUBLISHED.into(),
        expires: None,
        release,
        previous,
        revoked: revoked.iter().map(|s| s.to_string()).collect(),
        extra: Map::new(),
    }
}

/// Deterministic install ids: the first one inside / outside `rollout` for `version`.
fn find_id(version: &str, rollout: u8, inside: bool) -> String {
    (0u32..)
        .map(|i| hex(&sha2::Sha384::digest(format!("matrix-vector-{i}").as_bytes())[..16]))
        .find(|id| (bucket(id, version) < rollout) == inside)
        .expect("some id fits")
}

pub fn generate(key: &SecretSeed) -> Value {
    let mac = "macos";
    let win = "windows-x64";
    let m = |r, p, rev: &[&str]| manifest(mac, r, p, rev);

    // name, manifest bytes, signature override
    type Entry = (&'static str, Vec<u8>, Option<Vec<u8>>);
    let mut list: Vec<Entry> = Vec::new();
    let mut add = |name: &'static str, man: Manifest| list.push((name, man.to_bytes(), None));

    add("full", m(release("1.2.3", mac, 45, 100, "26.0"), Some(release("1.2.2", mac, 44, 100, "26.0")), &[]));
    add("staged", m(release("1.2.3", mac, 45, 25, "26.0"), Some(release("1.2.2", mac, 44, 100, "26.0")), &[]));
    add("staged-no-previous", m(release("1.2.3", mac, 45, 25, "26.0"), None, &[]));
    add("halted", m(release("1.2.3", mac, 45, 0, "26.0"), Some(release("1.2.2", mac, 44, 100, "26.0")), &[]));
    add("rollback", m(release("1.2.2", mac, 44, 100, "26.0"), None, &["1.2.3"]));
    add("needs-newer-system", m(release("1.3.0", mac, 50, 100, "27.0"), Some(release("1.2.3", mac, 45, 100, "26.0")), &[]));
    add("windows", manifest(win, release("1.2.3", win, 45, 100, "10.0.17763"), None, &[]));
    add("minor-ten", m(release("1.10.0", mac, 60, 100, "26.0"), None, &[]));
    let mut expired = m(release("1.2.3", mac, 45, 100, "26.0"), None, &[]);
    expired.expires = Some("2026-12-01T00:00:00Z".into());
    add("expired", expired);
    let mut expires_later = m(release("1.2.3", mac, 45, 100, "26.0"), None, &[]);
    expires_later.expires = Some("2027-01-01T00:00:00Z".into());
    add("expires-later", expires_later);
    let mut unknown = m(release("1.2.3", mac, 45, 100, "26.0"), None, &[]);
    unknown.extra.insert("mirrors".into(), json!(["https://mirror.invalid/"]));
    unknown.release.extra.insert("delta".into(), json!({"from": "1.2.2", "size": 10}));
    add("unknown-fields", unknown);
    let mut other_product = m(release("1.2.3", mac, 45, 100, "26.0"), None, &[]);
    other_product.product = "not-matrix".into();
    add("other-product", other_product);
    // Format 2: same shape, other number (a real format 2 might look different; it must be refused either way).
    let mut f2 = m(release("1.2.3", mac, 45, 100, "26.0"), None, &[]);
    f2.format = 2;
    add("format-2", f2);
    let mut at_noon = m(release("1.2.3", mac, 45, 100, "26.0"), None, &[]);
    at_noon.expires = Some("2026-12-12T12:00:00Z".into());
    add("expires-at-noon", at_noon);

    // Field rules both implementations follow (manifests written as raw JSON):
    // required: format, product, platform, channel, sequence, published, release;
    // in a release entry: version, build, url, size (> 0), sha384; everything else optional, and an
    // optional field may also be null. Nothing is trimmed.
    let plain = serde_json::to_value(m(release("1.2.3", mac, 45, 100, "26.0"), None, &[])).unwrap();
    let raw = |v: &Value| {
        let mut b = serde_json::to_vec_pretty(v).unwrap();
        b.push(b'\n');
        b
    };
    for field in ["format", "product", "platform", "channel", "sequence", "published", "release"] {
        let mut v = plain.clone();
        v.as_object_mut().unwrap().remove(field);
        let name: &'static str = Box::leak(format!("missing-{field}").into_boxed_str());
        list.push((name, raw(&v), None));
    }
    for field in ["version", "build", "url", "size", "sha384"] {
        let mut v = plain.clone();
        v["release"].as_object_mut().unwrap().remove(field);
        let name: &'static str = Box::leak(format!("missing-release-{field}").into_boxed_str());
        list.push((name, raw(&v), None));
    }
    let mut minimal = plain.clone();
    for f in ["expires", "previous", "revoked"] {
        minimal.as_object_mut().unwrap().remove(f);
    }
    for f in ["minimumSystem", "notes", "rollout", "critical"] {
        minimal["release"].as_object_mut().unwrap().remove(f);
    }
    list.push(("minimal", raw(&minimal), None));
    let mut nulls = plain.clone();
    for f in ["expires", "previous", "revoked"] {
        nulls[f] = Value::Null;
    }
    for f in ["minimumSystem", "notes", "rollout", "critical"] {
        nulls["release"][f] = Value::Null;
    }
    list.push(("nulls", raw(&nulls), None));
    let mut size_zero = plain.clone();
    size_zero["release"]["size"] = json!(0);
    list.push(("size-zero", raw(&size_zero), None));
    let mut spaced = plain.clone();
    spaced["release"]["version"] = json!(" 1.2.3");
    list.push(("version-with-spaces", raw(&spaced), None));
    let mut spaced_min = plain.clone();
    spaced_min["release"]["minimumSystem"] = json!("26.0 ");
    list.push(("minimum-system-with-spaces", raw(&spaced_min), None));

    // Bad signature: these bytes, but the signature of "full".
    let full_bytes = list[0].1.clone();
    let mut tampered = full_bytes.clone();
    let text = String::from_utf8(tampered.clone()).unwrap().replacen("\"1.2.3\"", "\"9.9.9\"", 1);
    tampered = text.into_bytes();
    list.push(("bad-signature", tampered, Some(key.sign(&full_bytes))));

    let manifests: Vec<Value> = list
        .iter()
        .map(|(name, bytes, sig)| {
            let sig = sig.clone().unwrap_or_else(|| key.sign(bytes));
            json!({ "name": name, "manifest": b64_encode(bytes), "signature": b64_encode(&sig) })
        })
        .collect();

    // Leaked so the case table below can hold plain `&'static str`s (this runs once, in a tool).
    let inside: &'static str = Box::leak(find_id("1.2.3", 25, true).into_boxed_str());
    let outside: &'static str = Box::leak(find_id("1.2.3", 25, false).into_boxed_str());

    struct Case<'a> {
        name: &'a str,
        manifest: &'a str,
        platform: &'a str,
        channel: &'a str,
        installed: &'a str,
        id: &'a str,
        manual: bool,
        last: u64,
        system: Option<&'a str>,
        now: &'a str,
        result: &'a str,
        version: Option<&'a str>,
        rollback: bool,
        reason: &'a str,
    }
    let base = Case {
        name: "",
        manifest: "full",
        platform: mac,
        channel: "stable",
        installed: "1.2.2",
        id: inside,
        manual: false,
        last: 0,
        system: Some("26.1"),
        now: NOW,
        result: "update",
        version: Some("1.2.3"),
        rollback: false,
        reason: "newer version",
    };
    let none = |reason| ("none", None, reason);
    let err = |reason| ("error", None, reason);
    let upd = |v, reason| ("update", Some(v), reason);
    let mut cases: Vec<Case> = Vec::new();
    let mut c = |name, manifest, f: &dyn Fn(&mut Case), expect: (&'static str, Option<&'static str>, &'static str), rollback: bool| {
        let mut k = Case { name, manifest, id: base.id, ..base };
        f(&mut k);
        k.result = expect.0;
        k.version = expect.1;
        k.reason = expect.2;
        k.rollback = rollback;
        cases.push(k);
    };
    let nop = &|_: &mut Case| {};

    c("plain update", "full", nop, upd("1.2.3", "newer version"), false);
    c("up to date", "full", &|k| k.installed = "1.2.3", none("up to date"), false);
    c("installed newer, not revoked", "full", &|k| k.installed = "1.3.0", none("installed version is newer"), false);
    c("missing version part counts as zero", "full", &|k| k.installed = "1.2", upd("1.2.3", "newer version"), false);
    c("numeric comparison 1.10.0 > 1.9.9", "minor-ten", &|k| k.installed = "1.9.9", upd("1.10.0", "newer version"), false);
    c("numeric comparison 1.10.0 is not older than 1.9.0", "full", &|k| k.installed = "1.10.0", none("installed version is newer"), false);
    c("inside rollout bucket", "staged", &|k| k.id = inside, upd("1.2.3", "in rollout"), false);
    c("outside rollout bucket, previous is newer", "staged", &|k| { k.id = outside; k.installed = "1.2.1" }, upd("1.2.2", "previous release"), false);
    c("outside rollout bucket, previous installed", "staged", &|k| k.id = outside, none("up to date"), false);
    c("outside rollout bucket, no previous", "staged-no-previous", &|k| k.id = outside, none("not in the rollout yet"), false);
    c("inside rollout bucket, no previous", "staged-no-previous", &|k| k.id = inside, upd("1.2.3", "in rollout"), false);
    c("manual overrides rollout", "staged", &|k| { k.id = outside; k.manual = true }, upd("1.2.3", "manual"), false);
    c("manual overrides rollout, no previous", "staged-no-previous", &|k| { k.id = outside; k.manual = true }, upd("1.2.3", "manual"), false);
    c("halted rollout falls back to previous", "halted", &|k| { k.id = inside; k.installed = "1.2.2" }, none("up to date"), false);
    c("halted rollout, manual still updates", "halted", &|k| { k.id = inside; k.manual = true }, upd("1.2.3", "manual"), false);
    c("rollback via revoked", "rollback", &|k| k.installed = "1.2.3", upd("1.2.2", "rollback"), true);
    c("rollback manifest, already on good version", "rollback", &|k| k.installed = "1.2.2", none("up to date"), false);
    c("rollback manifest, older install updates normally", "rollback", &|k| k.installed = "1.2.1", upd("1.2.2", "newer version"), false);
    c("lower version without revocation", "rollback", &|k| k.installed = "1.2.4", none("installed version is newer"), false);
    c("system too old", "needs-newer-system", &|k| { k.installed = "1.2.3"; k.system = Some("26.1") }, none("system too old"), false);
    c("system exactly the minimum", "needs-newer-system", &|k| { k.installed = "1.2.3"; k.system = Some("27") }, upd("1.3.0", "newer version"), false);
    c("windows manifest on windows", "windows", &|k| { k.platform = win; k.system = Some("10.0.26100") }, upd("1.2.3", "newer version"), false);
    c("wrong platform", "full", &|k| k.platform = win, err("wrong platform"), false);
    c("wrong platform (windows manifest on macos)", "windows", nop, err("wrong platform"), false);
    c("wrong channel", "full", &|k| k.channel = "beta", err("wrong channel"), false);
    c("stale sequence", "full", &|k| k.last = SEQUENCE + 1, err("stale"), false);
    c("equal sequence is fine", "full", &|k| k.last = SEQUENCE, upd("1.2.3", "newer version"), false);
    c("expired", "expired", nop, err("expired"), false);
    c("not yet expired", "expires-later", nop, upd("1.2.3", "newer version"), false);
    c("unknown fields are ignored", "unknown-fields", nop, upd("1.2.3", "newer version"), false);
    c("other product", "other-product", nop, err("wrong product"), false);
    c("bad signature", "bad-signature", nop, err("bad signature"), false);
    c("format 2", "format-2", nop, err("unsupported format"), false);
    c("expiry: the exact instant is still valid", "expires-at-noon", &|k| k.now = "2026-12-12T12:00:00Z", upd("1.2.3", "newer version"), false);
    c("expiry: half a second later is expired", "expires-at-noon", &|k| k.now = "2026-12-12T12:00:00.5Z", err("expired"), false);
    c("expiry: half a second earlier is valid", "expires-at-noon", &|k| k.now = "2026-12-12T11:59:59.5Z", upd("1.2.3", "newer version"), false);
    for f in ["format", "product", "platform", "channel", "sequence", "published", "release"] {
        let name: &'static str = Box::leak(format!("missing required field {f}").into_boxed_str());
        let man: &'static str = Box::leak(format!("missing-{f}").into_boxed_str());
        c(name, man, nop, err("malformed"), false);
    }
    for f in ["version", "build", "url", "size", "sha384"] {
        let name: &'static str = Box::leak(format!("missing required field release.{f}").into_boxed_str());
        let man: &'static str = Box::leak(format!("missing-release-{f}").into_boxed_str());
        c(name, man, nop, err("malformed"), false);
    }
    c("optional fields absent (rollout means 100)", "minimal", &|k| k.id = outside, upd("1.2.3", "newer version"), false);
    c("optional fields null (rollout means 100)", "nulls", &|k| k.id = outside, upd("1.2.3", "newer version"), false);
    c("size 0 is malformed", "size-zero", nop, err("malformed"), false);
    c("release version with spaces is malformed", "version-with-spaces", nop, err("malformed"), false);
    c("minimumSystem with spaces is malformed", "minimum-system-with-spaces", nop, err("malformed"), false);
    c("installed version with spaces is an error", "full", &|k| k.installed = " 1.2.2", err("malformed installed version"), false);
    c("malformed OS version is an error", "full", &|k| k.system = Some("26.x"), err("malformed system version"), false);
    c("OS version with spaces is an error", "full", &|k| k.system = Some("26.1 "), err("malformed system version"), false);
    c("absent OS version: no system check", "needs-newer-system", &|k| { k.installed = "1.2.3"; k.system = None }, upd("1.3.0", "no system check"), false);

    let cases: Vec<Value> = cases
        .iter()
        .map(|k| {
            json!({
                "name": k.name, "manifest": k.manifest, "platform": k.platform, "channel": k.channel,
                "installed": k.installed, "installId": k.id, "manual": k.manual, "lastSequence": k.last,
                "now": k.now, "system": k.system,
                "expect": { "result": k.result, "version": k.version, "rollback": k.rollback, "reason": k.reason },
            })
        })
        .collect();

    json!({
        "publicKey": key.public_key().to_base64(),
        "context": std::str::from_utf8(CONTEXT).unwrap(),
        "manifests": manifests,
        "cases": cases,
    })
}

/// The file form: pretty JSON with a final newline.
pub fn to_file_bytes(v: &Value) -> Vec<u8> {
    let mut out = serde_json::to_vec_pretty(v).expect("serialises");
    out.push(b'\n');
    out
}
