//! Runs every case of the shared vectors (`vectors/v1.json`) through the library.

use matrix_update::{b64_decode, decide, parse_instant, DecideInput, Decision, PublicKey, SecretSeed};
use serde_json::Value;

fn root() -> std::path::PathBuf {
    std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

fn load() -> Value {
    let text = std::fs::read_to_string(root().join("vectors/v1.json")).expect("vectors/v1.json");
    serde_json::from_str(&text).unwrap()
}

#[test]
fn every_case() {
    let v = load();
    assert_eq!(v["context"], "matrix-update/1");
    let pk = PublicKey::from_base64(v["publicKey"].as_str().unwrap()).unwrap();
    let manifests: Vec<(String, Vec<u8>, Vec<u8>)> = v["manifests"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| {
            (
                m["name"].as_str().unwrap().to_string(),
                b64_decode(m["manifest"].as_str().unwrap()).unwrap(),
                b64_decode(m["signature"].as_str().unwrap()).unwrap(),
            )
        })
        .collect();
    let cases = v["cases"].as_array().unwrap();
    assert!(cases.len() >= 14);
    for c in cases {
        let name = c["name"].as_str().unwrap();
        let mname = c["manifest"].as_str().unwrap();
        let (_, bytes, sig) = manifests.iter().find(|(n, _, _)| n == mname).unwrap_or_else(|| panic!("{name}: no manifest {mname}"));
        let input = DecideInput {
            manifest: bytes,
            signature: sig,
            public_key: &pk,
            platform: c["platform"].as_str().unwrap(),
            channel: c["channel"].as_str().unwrap(),
            installed: c["installed"].as_str().unwrap(),
            install_id: c["installId"].as_str().unwrap(),
            manual: c["manual"].as_bool().unwrap(),
            last_sequence: c["lastSequence"].as_u64().unwrap(),
            now: parse_instant(c["now"].as_str().unwrap()).unwrap(),
            system: c["system"].as_str(),
        };
        let expect = &c["expect"];
        let got = decide(&input);
        let (result, version, rollback, reason) = match &got {
            Ok(Decision::Update { version, rollback, .. }) => ("update", Some(version.as_str()), *rollback, String::new()),
            Ok(Decision::None { reason, .. }) => ("none", None, false, reason.clone()),
            Err(r) => ("error", None, false, r.reason.clone()),
        };
        assert_eq!(result, expect["result"].as_str().unwrap(), "{name}: {got:?}");
        assert_eq!(version, expect["version"].as_str(), "{name}: {got:?}");
        assert_eq!(rollback, expect["rollback"].as_bool().unwrap(), "{name}: {got:?}");
        eprintln!("ok  {name}: {result} {version:?} {reason}");
    }
}

#[test]
fn every_good_manifest_verifies_and_the_bad_one_does_not() {
    let v = load();
    let pk = PublicKey::from_base64(v["publicKey"].as_str().unwrap()).unwrap();
    for m in v["manifests"].as_array().unwrap() {
        let bytes = b64_decode(m["manifest"].as_str().unwrap()).unwrap();
        let sig = b64_decode(m["signature"].as_str().unwrap()).unwrap();
        assert_eq!(sig.len(), 4627);
        assert_eq!(pk.verify(&bytes, &sig), m["name"] != "bad-signature", "{}", m["name"]);
    }
}

#[test]
fn vectors_are_signed_with_the_committed_dev_key_and_up_to_date() {
    let keys = root().join("../release/keys");
    let seed = SecretSeed::from_base64(&std::fs::read_to_string(keys.join("update-dev.key")).unwrap()).unwrap();
    let public = PublicKey::from_base64(&std::fs::read_to_string(keys.join("update-dev.pub")).unwrap()).unwrap();
    assert_eq!(seed.public_key(), public);
    let v = load();
    assert_eq!(v["publicKey"].as_str().unwrap(), public.to_base64());
    // The committed file is exactly what the generator makes (deterministic signatures).
    let fresh = matrix_update::vectors::generate(&seed);
    assert_eq!(fresh, v, "vectors/v1.json is stale: regenerate it (see src/vectors.rs)");
}
