//! `matrix-release`: keys, manifests and signatures for Matrix updates (used by CI and by hand).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use matrix_update::{
    decide, format_time, keys::signature_from_text, manifest::PLATFORMS, now_unix, parse_time, sha384_reader,
    DecideInput, Manifest, PublicKey, Release, SecretSeed, Version,
};

const USAGE: &str = "\
usage:
  matrix-release keygen   --private <file> --public <file>
  matrix-release manifest --platform <macos|windows-x64> --version <v> --build <n> --url <u> --file <artefact>
                          [--minimum-system <s>] [--notes <url>] [--rollout <0..100>] [--critical]
                          [--previous-from <older manifest.json>] [--revoke <v>]... [--expires <rfc3339>]
                          --out <manifest.json>
  matrix-release rollout  --in <manifest.json> --percent <0..100> --out <manifest.json>
  matrix-release rollback --in <manifest.json> --out <manifest.json>
  matrix-release sign     (--key-file <f> | --key-env <NAME>) <manifest.json>
  matrix-release verify   --public-key <file> <manifest.json>
  matrix-release decide   --public-key <file> --manifest <f> --platform <p> --installed <v> --install-id <hex>
                          [--manual] [--last-sequence <n>] [--system <v>] [--channel <c>] [--now <rfc3339>]
  matrix-release vectors  --key-file <f> --out <file>      (regenerates update/vectors/v1.json)
";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(code) => code,
        Err(Failure::Usage(msg)) => {
            eprintln!("matrix-release: {msg}\n\n{USAGE}");
            ExitCode::from(2)
        }
        Err(Failure::Error(msg)) => {
            eprintln!("matrix-release: error: {msg}");
            ExitCode::FAILURE
        }
    }
}

enum Failure {
    Usage(String),
    Error(String),
}

impl From<String> for Failure {
    fn from(s: String) -> Self {
        Failure::Error(s)
    }
}

type Res<T> = Result<T, Failure>;

fn usage<T>(msg: impl Into<String>) -> Res<T> {
    Err(Failure::Usage(msg.into()))
}

/// Parsed `--name value` options, `--flag` switches and positional arguments.
struct Args {
    values: HashMap<String, Vec<String>>,
    flags: Vec<String>,
    positional: Vec<String>,
}

impl Args {
    fn parse(args: &[String], value_opts: &[&str], flag_opts: &[&str], repeatable: &[&str]) -> Res<Args> {
        let mut a = Args { values: HashMap::new(), flags: Vec::new(), positional: Vec::new() };
        let mut i = 0;
        while i < args.len() {
            let arg = &args[i];
            if let Some(name) = arg.strip_prefix("--") {
                let (name, inline) = match name.split_once('=') {
                    Some((n, v)) => (n, Some(v.to_string())),
                    None => (name, None),
                };
                if value_opts.contains(&name) {
                    let v = match inline {
                        Some(v) => v,
                        None => {
                            i += 1;
                            match args.get(i) {
                                Some(v) => v.clone(),
                                None => return usage(format!("--{name} needs a value")),
                            }
                        }
                    };
                    let list = a.values.entry(name.to_string()).or_default();
                    if !list.is_empty() && !repeatable.contains(&name) {
                        return usage(format!("--{name} given twice"));
                    }
                    list.push(v);
                } else if flag_opts.contains(&name) && inline.is_none() {
                    a.flags.push(name.to_string());
                } else {
                    return usage(format!("unknown option --{name}"));
                }
            } else {
                a.positional.push(arg.clone());
            }
            i += 1;
        }
        Ok(a)
    }

    fn opt(&self, name: &str) -> Option<&str> {
        self.values.get(name).and_then(|v| v.first()).map(String::as_str)
    }

    fn req(&self, name: &str) -> Res<&str> {
        match self.opt(name) {
            Some(v) => Ok(v),
            None => usage(format!("--{name} is required")),
        }
    }

    fn all(&self, name: &str) -> Vec<String> {
        self.values.get(name).cloned().unwrap_or_default()
    }

    fn flag(&self, name: &str) -> bool {
        self.flags.iter().any(|f| f == name)
    }

    fn no_positional(&self) -> Res<()> {
        match self.positional.first() {
            Some(p) => usage(format!("unexpected argument {p:?}")),
            None => Ok(()),
        }
    }

    fn one_positional(&self, what: &str) -> Res<&str> {
        match self.positional.as_slice() {
            [p] => Ok(p),
            [] => usage(format!("{what} is required")),
            _ => usage(format!("expected one {what}, got {}", self.positional.len())),
        }
    }
}

fn run(args: &[String]) -> Res<ExitCode> {
    let Some((cmd, rest)) = args.split_first() else {
        return usage("no command given");
    };
    match cmd.as_str() {
        "keygen" => keygen(rest),
        "manifest" => manifest(rest),
        "rollout" => rollout(rest),
        "rollback" => rollback(rest),
        "sign" => sign(rest),
        "verify" => verify(rest),
        "decide" => decide_cmd(rest),
        "vectors" => vectors(rest),
        "help" | "--help" | "-h" => {
            print!("{USAGE}");
            Ok(ExitCode::SUCCESS)
        }
        other => usage(format!("unknown command {other:?}")),
    }
}

fn read(path: &str) -> Res<Vec<u8>> {
    std::fs::read(path).map_err(|e| Failure::Error(format!("cannot read {path}: {e}")))
}

fn read_text(path: &str) -> Res<String> {
    String::from_utf8(read(path)?).map_err(|_| Failure::Error(format!("{path} is not UTF-8 text")))
}

fn write(path: &str, bytes: &[u8]) -> Res<()> {
    std::fs::write(path, bytes).map_err(|e| Failure::Error(format!("cannot write {path}: {e}")))
}

fn read_manifest(path: &str) -> Res<Manifest> {
    Manifest::parse(&read(path)?).map_err(|e| Failure::Error(format!("{path}: {e}")))
}

fn read_public_key(path: &str) -> Res<PublicKey> {
    PublicKey::from_base64(&read_text(path)?).map_err(|e| Failure::Error(format!("{path}: {e}")))
}

fn parse_percent(s: &str) -> Res<u8> {
    match s.parse::<u8>() {
        Ok(p) if p <= 100 => Ok(p),
        _ => usage(format!("rollout must be an integer 0..100, not {s:?}")),
    }
}

/// The sequence for a manifest written now: the current Unix time, but always above `previous`.
fn next_sequence(previous: Option<u64>) -> u64 {
    let now = now_unix().max(0) as u64;
    match previous {
        Some(p) if p >= now => p + 1,
        _ => now,
    }
}

fn keygen(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(args, &["private", "public"], &[], &[])?;
    a.no_positional()?;
    let private = a.req("private")?;
    let public = a.req("public")?;
    let seed = SecretSeed::generate()?;
    let pk = seed.public_key();
    write_private(private, &seed)?;
    write(public, format!("{}\n", pk.to_base64()).as_bytes())?;
    println!("wrote the private key (ML-DSA-87 seed) to {private}: keep it secret");
    println!("wrote the public key to {public}");
    Ok(ExitCode::SUCCESS)
}

/// Writes a private key file that did not exist before, readable by the owner only.
fn write_private(path: &str, seed: &SecretSeed) -> Res<()> {
    use std::io::Write;
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(path).map_err(|e| match e.kind() {
        std::io::ErrorKind::AlreadyExists => Failure::Error(format!("{path} exists; refusing to overwrite a key")),
        _ => Failure::Error(format!("cannot create {path}: {e}")),
    })?;
    f.write_all(format!("{}\n", seed.to_base64()).as_bytes())
        .map_err(|e| Failure::Error(format!("cannot write {path}: {e}")))?;
    Ok(())
}

fn manifest(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(
        args,
        &[
            "platform", "version", "build", "url", "file", "minimum-system", "notes", "rollout", "previous-from",
            "revoke", "expires", "out",
        ],
        &["critical"],
        &["revoke"],
    )?;
    a.no_positional()?;
    let platform = a.req("platform")?;
    if !PLATFORMS.contains(&platform) {
        return usage(format!("--platform must be one of {}, not {platform:?}", PLATFORMS.join(", ")));
    }
    let version = a.req("version")?;
    let new_version = Version::parse(version)?;
    let build: u64 = a.req("build")?.parse().or_else(|_| usage("--build must be a non-negative integer"))?;
    let url = a.req("url")?;
    let file = a.req("file")?;
    let out = a.req("out")?;
    let minimum_system = a.opt("minimum-system").map(String::from);
    if let Some(s) = &minimum_system {
        Version::parse(s).map_err(|e| Failure::Error(format!("--minimum-system: {e}")))?;
    }
    let rollout = match a.opt("rollout") {
        Some(r) => parse_percent(r)?,
        None => 100,
    };
    let expires = a.opt("expires").map(String::from);
    if let Some(e) = &expires {
        parse_time(e).map_err(|e| Failure::Error(format!("--expires: {e}")))?;
    }

    let f = std::fs::File::open(file).map_err(|e| Failure::Error(format!("cannot open {file}: {e}")))?;
    let (size, sha384) = sha384_reader(f).map_err(|e| Failure::Error(format!("cannot read {file}: {e}")))?;

    let mut previous = None;
    let mut revoked: Vec<String> = Vec::new();
    let mut last_sequence = None;
    if let Some(path) = a.opt("previous-from") {
        let old = read_manifest(path)?;
        if old.platform != platform {
            return Err(Failure::Error(format!("{path} is for platform {}, not {platform}", old.platform)));
        }
        if Version::parse(&old.release.version)? >= new_version {
            return Err(Failure::Error(format!(
                "{path} releases {}, which is not older than {version}",
                old.release.version
            )));
        }
        revoked = old.revoked.clone();
        last_sequence = Some(old.sequence);
        previous = Some(old.release);
    }
    for r in a.all("revoke") {
        Version::parse(&r).map_err(|e| Failure::Error(format!("--revoke: {e}")))?;
        if !revoked.contains(&r) {
            revoked.push(r);
        }
    }
    if revoked.iter().any(|r| Version::parse(r).map(|r| r == new_version).unwrap_or(false)) {
        return Err(Failure::Error(format!("{version} is listed as revoked; it cannot be the release")));
    }

    let now = now_unix();
    let m = Manifest {
        format: 1,
        product: "matrix".into(),
        platform: platform.into(),
        channel: "stable".into(),
        sequence: next_sequence(last_sequence),
        published: format_time(now),
        expires,
        release: Release {
            version: version.into(),
            build,
            url: url.into(),
            size,
            sha384,
            minimum_system,
            notes: a.opt("notes").map(String::from),
            rollout,
            critical: a.flag("critical"),
            extra: Default::default(),
        },
        previous,
        revoked,
        extra: Default::default(),
    };
    m.check_shape()?;
    write(out, &m.to_bytes())?;
    println!(
        "wrote {out}: {platform} {version} (build {build}), {size} bytes, rollout {rollout}%, sequence {}",
        m.sequence
    );
    Ok(ExitCode::SUCCESS)
}

fn reissue(m: &mut Manifest) {
    m.sequence = next_sequence(Some(m.sequence));
    m.published = format_time(now_unix());
}

fn rollout(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(args, &["in", "percent", "out"], &[], &[])?;
    a.no_positional()?;
    let mut m = read_manifest(a.req("in")?)?;
    let percent = parse_percent(a.req("percent")?)?;
    let out = a.req("out")?;
    let before = m.release.rollout;
    m.release.rollout = percent;
    reissue(&mut m);
    write(out, &m.to_bytes())?;
    println!(
        "wrote {out}: {} rollout {before}% -> {percent}%, sequence {} (sign it again)",
        m.release.version, m.sequence
    );
    Ok(ExitCode::SUCCESS)
}

fn rollback(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(args, &["in", "out"], &[], &[])?;
    a.no_positional()?;
    let input = a.req("in")?;
    let out = a.req("out")?;
    let mut m = read_manifest(input)?;
    let Some(mut previous) = m.previous.take() else {
        return Err(Failure::Error(format!("{input} has no previous release to roll back to")));
    };
    let bad = std::mem::take(&mut m.release.version);
    previous.rollout = 100;
    m.release = previous;
    if !m.revoked.contains(&bad) {
        m.revoked.push(bad.clone());
    }
    reissue(&mut m);
    write(out, &m.to_bytes())?;
    println!(
        "wrote {out}: release {} (rolled back from {bad}, now revoked), sequence {} (sign it again)",
        m.release.version, m.sequence
    );
    Ok(ExitCode::SUCCESS)
}

fn sig_path(manifest: &str) -> PathBuf {
    let mut p = Path::new(manifest).as_os_str().to_owned();
    p.push(".sig");
    PathBuf::from(p)
}

fn sign(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(args, &["key-file", "key-env"], &[], &[])?;
    let path = a.one_positional("manifest file")?;
    let seed = match (a.opt("key-file"), a.opt("key-env")) {
        (Some(_), Some(_)) => return usage("give either --key-file or --key-env, not both"),
        (None, None) => return usage("--key-file <file> or --key-env <NAME> is required"),
        (Some(f), None) => SecretSeed::from_base64(&read_text(f)?).map_err(|e| Failure::Error(format!("{f}: {e}")))?,
        (None, Some(name)) => match std::env::var(name) {
            Ok(v) if !v.trim().is_empty() => {
                SecretSeed::from_base64(&v).map_err(|e| Failure::Error(format!("environment variable {name}: {e}")))?
            }
            Ok(_) => return Err(Failure::Error(format!("environment variable {name} is empty; it must hold the base64 signing key"))),
            Err(std::env::VarError::NotPresent) => {
                return Err(Failure::Error(format!("environment variable {name} is not set; it must hold the base64 signing key")))
            }
            Err(std::env::VarError::NotUnicode(_)) => {
                return Err(Failure::Error(format!("environment variable {name} is not valid text")))
            }
        },
    };
    let bytes = read(path)?;
    // Refuse to sign something clients would reject anyway.
    let m = Manifest::parse(&bytes).map_err(|e| Failure::Error(format!("{path}: {e}")))?;
    let sig = seed.sign(&bytes);
    if !seed.public_key().verify(&bytes, &sig) {
        return Err(Failure::Error("the new signature does not verify (internal error)".into()));
    }
    let out = sig_path(path);
    let out_s = out.display().to_string();
    write(&out_s, format!("{}\n", matrix_update::b64_encode(&sig)).as_bytes())?;
    println!("wrote {out_s}: {} {} sequence {}", m.platform, m.release.version, m.sequence);
    Ok(ExitCode::SUCCESS)
}

fn verify(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(args, &["public-key"], &[], &[])?;
    let path = a.one_positional("manifest file")?;
    let pk = read_public_key(a.req("public-key")?)?;
    let bytes = read(path)?;
    let sp = sig_path(path).display().to_string();
    let sig = signature_from_text(&read_text(&sp)?).map_err(|e| Failure::Error(format!("{sp}: {e}")))?;
    if !pk.verify(&bytes, &sig) {
        eprintln!("matrix-release: BAD signature: {sp} does not match {path} under this public key");
        return Ok(ExitCode::FAILURE);
    }
    let m = Manifest::parse(&bytes).map_err(|e| Failure::Error(format!("{path}: signature is good but {e}")))?;
    println!(
        "OK: {path} is signed; {} {} {} rollout {}%, sequence {}",
        m.platform, m.channel, m.release.version, m.release.rollout, m.sequence
    );
    Ok(ExitCode::SUCCESS)
}

fn decide_cmd(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(
        args,
        &["public-key", "manifest", "platform", "installed", "install-id", "last-sequence", "system", "channel", "now"],
        &["manual"],
        &[],
    )?;
    a.no_positional()?;
    let pk = read_public_key(a.req("public-key")?)?;
    let path = a.req("manifest")?;
    let bytes = read(path)?;
    let sp = sig_path(path).display().to_string();
    let sig = signature_from_text(&read_text(&sp)?).map_err(|e| Failure::Error(format!("{sp}: {e}")))?;
    let last_sequence = match a.opt("last-sequence") {
        Some(s) => s.parse().or_else(|_| usage("--last-sequence must be a non-negative integer"))?,
        None => 0,
    };
    let now = match a.opt("now") {
        Some(t) => matrix_update::parse_instant(t)?,
        None => matrix_update::OffsetDateTime::now_utc(),
    };
    let input = DecideInput {
        manifest: &bytes,
        signature: &sig,
        public_key: &pk,
        platform: a.req("platform")?,
        channel: a.opt("channel").unwrap_or("stable"),
        installed: a.req("installed")?,
        install_id: a.req("install-id")?,
        manual: a.flag("manual"),
        last_sequence,
        now,
        system: a.opt("system"),
    };
    match decide(&input) {
        Ok(d) => {
            println!("{}", serde_json::to_string_pretty(&d).unwrap());
            Ok(ExitCode::SUCCESS)
        }
        Err(r) => {
            println!("{}", serde_json::to_string_pretty(&r).unwrap());
            Ok(ExitCode::FAILURE)
        }
    }
}

fn vectors(args: &[String]) -> Res<ExitCode> {
    let a = Args::parse(args, &["key-file", "out"], &[], &[])?;
    a.no_positional()?;
    let f = a.req("key-file")?;
    let seed = SecretSeed::from_base64(&read_text(f)?).map_err(|e| Failure::Error(format!("{f}: {e}")))?;
    let out = a.req("out")?;
    let v = matrix_update::vectors::generate(&seed);
    write(out, &matrix_update::vectors::to_file_bytes(&v))?;
    println!(
        "wrote {out}: {} manifests, {} cases",
        v["manifests"].as_array().map_or(0, Vec::len),
        v["cases"].as_array().map_or(0, Vec::len)
    );
    Ok(ExitCode::SUCCESS)
}
