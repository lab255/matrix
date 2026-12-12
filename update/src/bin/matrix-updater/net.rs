//! HTTPS with ureq: platform TLS and trust store (SChannel on Windows), redirects followed (GitHub
//! release assets redirect to a CDN), hard caps on what is read.

use std::io::{Read, Write};
use std::path::Path;
use std::time::Duration;

/// `https_only` is on in release builds; development builds may use plain HTTP for local tests.
pub fn agent(https_only: bool) -> ureq::Agent {
    let builder = ureq::Agent::config_builder()
        .https_only(https_only)
        .max_redirects(10)
        .user_agent(concat!("matrix-updater/", env!("CARGO_PKG_VERSION")))
        .timeout_connect(Some(Duration::from_secs(30)))
        .timeout_recv_response(Some(Duration::from_secs(60)))
        .timeout_per_read(Some(Duration::from_secs(60)))
        .timeout_global(Some(Duration::from_secs(30 * 60)));
    #[cfg(any(windows, target_os = "macos"))]
    let builder = builder.tls_config(
        ureq::tls::TlsConfig::builder()
            .provider(ureq::tls::TlsProvider::NativeTls)
            .root_certs(ureq::tls::RootCerts::PlatformVerifier)
            .build(),
    );
    builder.build().into()
}

/// GETs `url` and returns the body, refusing anything larger than `limit` bytes.
pub fn fetch_small(agent: &ureq::Agent, url: &str, limit: u64) -> Result<Vec<u8>, String> {
    let mut resp = agent.get(url).call().map_err(|e| format!("cannot fetch {url}: {e}"))?;
    if let Some(n) = resp.body().content_length() {
        if n > limit {
            return Err(format!("{url} is {n} bytes, more than the {limit} allowed"));
        }
    }
    resp.body_mut()
        .with_config()
        .limit(limit)
        .read_to_vec()
        .map_err(|e| format!("cannot read {url}: {e}"))
}

/// Downloads `url` to `dest` (a new file), insisting on exactly `size` bytes with SHA-384 `sha384`.
/// A Content-Length that disagrees with `size` is refused before anything is read.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn download(agent: &ureq::Agent, url: &str, size: u64, sha384: &str, dest: &Path) -> Result<(), String> {
    use sha2::{Digest, Sha384};
    let resp = agent.get(url).call().map_err(|e| format!("cannot fetch {url}: {e}"))?;
    if let Some(n) = resp.body().content_length() {
        if n != size {
            return Err(format!("{url} is {n} bytes, the manifest says {size}; refusing"));
        }
    }
    let _ = std::fs::remove_file(dest);
    let mut out = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dest)
        .map_err(|e| format!("cannot create {}: {e}", dest.display()))?;
    // One byte over `size` is enough to know it is wrong.
    let mut reader = resp.into_body().into_with_config().limit(size.saturating_add(1)).reader();
    let mut hasher = Sha384::new();
    let mut buf = vec![0u8; 256 * 1024];
    let mut total = 0u64;
    let result = (|| {
        loop {
            let n = match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(format!("download of {url} failed: {e}")),
            };
            total += n as u64;
            if total > size {
                return Err(format!("{url} is larger than the {size} bytes the manifest says"));
            }
            hasher.update(&buf[..n]);
            out.write_all(&buf[..n]).map_err(|e| format!("cannot write {}: {e}", dest.display()))?;
        }
        if total != size {
            return Err(format!("{url} gave {total} bytes, the manifest says {size}"));
        }
        let digest = matrix_update::hex(&hasher.finalize_reset());
        if !digest.eq_ignore_ascii_case(sha384) {
            return Err(format!("{url} has SHA-384 {digest}, the manifest says {sha384}"));
        }
        out.sync_all().map_err(|e| format!("cannot write {}: {e}", dest.display()))
    })();
    if result.is_err() {
        drop(out);
        let _ = std::fs::remove_file(dest);
    }
    result
}
