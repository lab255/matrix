# Releasing Matrix

Two workflows do everything: `.github/workflows/release.yml` builds, signs and publishes;
`.github/workflows/rollout.yml` changes what the update feed offers after a release.

## Current state (GitHub side)

- Environment `release` exists. Deployment policy: `v*` tags only. No required reviewers (the
  repository's plan rejects them with HTTP 422).
- Releases repository `lab255/matrix-releases` exists and is public; the environment variable
  `RELEASES_REPO` is set to it.
- Environment secrets present: `MACOS_CERTIFICATE_P12` (Developer ID Application: Lab255 Private
  Limited (CPSYSMAZTA)), `MACOS_CERTIFICATE_PASSWORD`, `APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD`,
  `APPLE_TEAM_ID`, `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, `UPDATE_SIGNING_KEY`,
  `RELEASES_DEPLOY_KEY`.
- `lab255/matrix-releases` carries the matching write deploy key ("matrix release workflow (write
  deploy key)") and, on its default branch, the receiving workflows `publish-release.yml` and
  `rollout-release.yml`.
- Environment variables present: `RELEASES_REPO`, `AZURE_SIGNING_ENDPOINT`
  (`https://eus.codesigning.azure.net`), `AZURE_SIGNING_ACCOUNT` (`Lab255`), `AZURE_SIGNING_PROFILE`
  (`Lab255`).
- `release/keys/update-release.pub` is committed.
- Nothing is missing on the GitHub side. No workflow run has completed yet.

A release-mode run that lacks something stops in `gate` or `preflight` and names every missing item.

Because the environment admits `v*` tags only, everything that uses it runs on a tag ref: tag pushes,
release-signed dry runs (dispatched with `--ref <tag>`) and `rollout.yml` (dispatched with
`--ref <latest release tag>`). A dispatch from `main` with `-f signing=release` cannot enter the
environment, and `gate` rejects it before that with the command to use instead.

## Cutting a release

```
git tag v1.2.3 origin/main && git push origin v1.2.3
```

A tag `vX.Y.Z` always means release signing and publishing. The run goes:

1. `gate`: no environment, no secrets. Resolves mode, version and build number (the run number),
   and in release mode checks that the ref is a `v*` tag and that its commit is on `main`.
2. `preflight`: in the `release` environment. Checks every secret and variable listed below, picks
   the notarisation method, checks that `release/keys/update-release.pub` exists and is not the
   development key, on tags checks over SSH that the deploy key is accepted and that the version is
   higher than every release tag in the releases repository, and checks that
   `UPDATE_SIGNING_KEY` belongs to the public key (signs a probe manifest and verifies it).
3. `macos` and `windows` in parallel, then `manifests`, then `publish`.

`publish` does not call the GitHub API and holds no token. It checks out the releases repository
with the deploy key and pushes one branch, `release/vX.Y.Z`, made from that repository's default
branch (so it carries the receiving workflow) plus:

```
payload/                  every release asset: the DMG, the zip, the MSI, SHA384SUMS,
                          update-macos.json(.sig), update-windows-x64.json(.sig)
tools/matrix-release      linux x64 verifier
keys/update-release.pub   the key the manifests were signed for
previous/tag              the release the manifests were built on (empty for the first release)
previous/update-<platform>.json(.sig)   that release's manifests as they were then
```

A push made with a deploy key starts workflows (a `GITHUB_TOKEN` push would not), so
`publish-release.yml` in the releases repository runs with that repository's own `GITHUB_TOKEN`: it
verifies checksums and signatures, refuses a version that is not higher than the latest release,
refuses if the latest release or its manifests changed since `previous/` was recorded (a rollout or
rollback in between: re-run the release workflow), creates a draft release, uploads exactly the files
of `payload/`, compares the asset list with that directory, publishes, and deletes the branch.
Drafts are invisible to `releases/latest`, so the feed never points at a half-uploaded release.

`publish` then waits up to 15 minutes for the public feed to serve exactly the manifests it pushed
and verifies them; that is how the result of the receiving run reaches this one. If it times out,
look at the run under `https://github.com/lab255/matrix-releases/actions`. A failed receiving run
leaves the branch in place: re-run it there, or re-run `publish` here (it replaces the branch). A
published release is never overwritten.

Each file travels as a git blob, so it must stay under GitHub's 100 MB push limit; `publish` checks
this before pushing.

## Dry run

```
gh workflow run release.yml -f signing=development                 # version 0.0.0
gh workflow run release.yml -f signing=development -f version=1.2.3 -f rollout=25
```

Runs everything except `publish`. The files are attached to the run as the workflow artefact
`release-files-development`. Development runs use no environment and no secrets.

A release-signed dry run checks real signing, notarisation and manifest signing end to end without
publishing. It needs the `release` environment, so it must run on a `v*` tag whose commit is on
`main`. Use a tag that the push trigger (`vX.Y.Z` exactly) ignores, so pushing it starts nothing:

```
git tag v0.0.1-dryrun.1 origin/main && git push origin v0.0.1-dryrun.1
gh workflow run release.yml --ref v0.0.1-dryrun.1 -f signing=release -f version=0.0.1
git push origin :refs/tags/v0.0.1-dryrun.1     # afterwards
```

The workflow file that runs is the one in that tag. A dispatch never publishes, whatever the ref;
the files are kept as the artefact `release-files-release` of that run. Dispatching on a real
release tag (`--ref v1.2.3`) also works and is equally unpublished. The tag ruleset below applies to
these tags too, so only people allowed to release can create them.

## Signing modes

| | development | release |
|---|---|---|
| macOS app | `SIGN_IDENTITY` if set, else a local self-signed identity; not notarised | Developer ID Application, hardened runtime, notarised and stapled |
| Windows files | one throwaway self-signed certificate per build, timestamped | Azure Trusted Signing (`trusted-signing-cli`), RFC 3161 timestamp from `timestamp.acs.microsoft.com` |
| Update manifests | `release/keys/update-dev.key` (committed on purpose) | `UPDATE_SIGNING_KEY` |
| Key compiled into builds | `release/keys/update-dev.pub` | `release/keys/update-release.pub` |
| Published | never | on tags |

Nothing from a development run is distributable: builds trust a key whose private half is in the
repository. Development output cannot reach `publish`: only a tag push sets `publish`, a tag push
always signs for release, the job repeats both conditions, and it downloads only the artefact
`release-files-release`. In release mode any missing credential fails the run and names every
missing item; it never falls back to development signing, and the development public key is refused
wherever a release key is expected. (On Windows 11 with Smart App Control on, development-signed
executables are blocked from running; that was seen on the test machine.)

## Repository settings (to be applied by the owner)

The workflows check what they can, but who may start a release is decided by repository settings.
Apply all of these before adding any secret:

1. **Tag ruleset** (Settings → Rules → Rulesets → New tag ruleset): target tags matching `v*`,
   enforcement Active; rules "Restrict creations", "Restrict updates", "Restrict deletions", and
   "Block force pushes"; bypass list: only the people allowed to release (or a release team).
   Without this, anyone who can push to the repository can create a `v*` tag.
2. **Branch protection for `main`** (ruleset on the default branch): require a pull request with at
   least one approving review, block force pushes and deletions. The `gate` job refuses tags whose
   commit is not on `main`, so this is what makes "on main" mean "reviewed".
3. **Environment `release`** (exists): deployment branches and tags "Selected branches and tags"
   with the tag pattern `v*` only. Together with the tag ruleset, only protected tags reach the
   secrets. Required reviewers are not available on the repository's plan (HTTP 422), so the tag
   ruleset and the `main` protection are what decide who can release. Keep the secrets below in this
   environment only, never as repository secrets. Do not add `main` to the policy: the workflows
   are built to run on tag refs, and each one checks in a secretless `gate` job that the tag's commit
   is on `main`.
4. Actions are pinned to commit SHAs in the workflows; update them deliberately (the comment after
   each SHA names the version).

## Secrets and variables

Set a secret from a file with `gh secret set NAME --env release < file`, a variable with
`gh variable set NAME --env release --body VALUE`.

Required in release mode (`preflight` lists every one that is missing):

- secrets `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD`;
- one complete notarisation set (below);
- secrets `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, `UPDATE_SIGNING_KEY`;
- variables `AZURE_SIGNING_ENDPOINT`, `AZURE_SIGNING_ACCOUNT`, `AZURE_SIGNING_PROFILE`;
- secret `RELEASES_DEPLOY_KEY`, only when publishing (tag pushes; `rollout.yml` always).

| Secret | What it is | How to produce it |
|---|---|---|
| `MACOS_CERTIFICATE_P12` | Base64 of the Developer ID Application certificate with its private key | Keychain Access → My Certificates → "Developer ID Application: …" → Export as .p12 with a password; `base64 -i DeveloperID.p12 \| gh secret set MACOS_CERTIFICATE_P12 --env release` |
| `MACOS_CERTIFICATE_PASSWORD` | Password of that .p12 | chosen when exporting |
| `APPSTORE_CONNECT_API_KEY_P8` | Base64 of an App Store Connect API key (.p8), for notarisation | App Store Connect → Users and Access → Integrations → App Store Connect API → Team Keys → generate (role Developer); the .p8 downloads once; `base64 -i AuthKey_XXXX.p8 \| gh secret set …` |
| `APPSTORE_CONNECT_KEY_ID` | That key's ID | shown next to the key |
| `APPSTORE_CONNECT_ISSUER_ID` | The team's issuer ID | shown above the key list |
| `APPLE_ID` | Alternative to the three above: Apple Account email | — |
| `APPLE_APP_SPECIFIC_PASSWORD` | App-specific password for that account | account.apple.com → Sign-In and Security → App-Specific Passwords |
| `APPLE_TEAM_ID` | Ten-character team ID | developer.apple.com → Membership |
| `AZURE_TENANT_ID` | Entra tenant of the service principal that signs | Entra ID → App registrations → the app → Overview |
| `AZURE_CLIENT_ID` | Application (client) ID of that service principal | same page |
| `AZURE_CLIENT_SECRET` | A client secret of that app | the app → Certificates & secrets; note its expiry. The app needs the role "Trusted Signing Certificate Profile Signer" on the signing account or profile |
| `UPDATE_SIGNING_KEY` | ML-DSA-87 update signing key: base64 of the 32-byte seed | see "Update key" below |
| `RELEASES_DEPLOY_KEY` | Private half of an SSH deploy key of the releases repository with write access; the only cross-repository credential (no personal access token, no GitHub App) | `ssh-keygen -t ed25519 -N '' -f matrix-releases-deploy`; add the `.pub` under the releases repository's Settings → Deploy keys with "Allow write access"; `gh secret set RELEASES_DEPLOY_KEY --env release < matrix-releases-deploy`; delete both files. It does not expire; rotate by adding a new key and removing the old one |

Exactly one notarisation set must be complete: the three `APPSTORE_CONNECT_*` or the three `APPLE_*`.
Both complete is an error; an incomplete second set is ignored with a warning. `preflight` decides,
and the macOS job passes only the chosen set to `scripts/release-macos`.

Environment variables of `release` for Windows signing (not secret):

| Variable | Value | What |
|---|---|---|
| `AZURE_SIGNING_ENDPOINT` | `https://eus.codesigning.azure.net` | regional Trusted Signing endpoint of the account |
| `AZURE_SIGNING_ACCOUNT` | `Lab255` | Trusted Signing account name |
| `AZURE_SIGNING_PROFILE` | `Lab255` | certificate profile name |

Windows release signing (`release/windows/sign.ps1 -Mode release`, mirroring OpenBook's pipeline):
the job installs `trusted-signing-cli` 0.9.0 with `cargo install --locked`, sets `SIGNTOOL_PATH` to
the newest x64 signtool of the Windows SDK, and seeds the Trusted Signing dlib from the NuGet package
`Microsoft.Trusted.Signing.Client` 1.0.95, checked against a pinned SHA-256, so the CLI never
downloads an unpinned one. The two signing steps (executables, then the MSI) are the only steps that
receive the Azure secrets. `trusted-signing-cli` logs in with the Azure CLI that the runner image
provides, into `AZURE_CONFIG_DIR` under the runner's temporary directory, and an `always()` step
deletes that directory afterwards. It signs with `--fd SHA256 --tr http://timestamp.acs.microsoft.com
--td SHA256` (and `--description Matrix`, which is the name UAC shows for the MSI). `sign.ps1` then
checks every file: signature Valid, timestamped, and every file with the same signer subject. Without
the CLI, signtool, the pinned dlib or any of the Azure values it fails and names each missing item;
it never signs with anything else and never leaves a file unsigned.

Other variables, all optional. Except `MACOS_RUNNER` (used in `runs-on`, which only sees repository
variables), each may be set on the repository or on the `release` environment; environment values
apply to release-mode runs and `rollout.yml` only.

| Variable | Default | What |
|---|---|---|
| `RELEASES_REPO` | `lab255/matrix-releases` | where releases are published and where the feed is (set on the environment) |
| `INITIAL_ROLLOUT` | `100` | rollout percentage of a new tag's manifests |
| `MACOS_RUNNER` | `macos-26` | runner label for the macOS job |
| `MACOS_XCODE` | runner default | path of an Xcode to select, e.g. `/Applications/Xcode_26.2.app` |
| `UPDATE_SIGNING_PUBLIC_KEY_FILE` | `release/keys/update-release.pub` | public half of `UPDATE_SIGNING_KEY`: what newly signed manifests are verified with. Only changed during key rotation |
| `UPDATE_FEED_PUBLIC_KEY_FILE` | same as the previous | what the manifests currently live in the feed are verified with. Only changed during key rotation |

### Update key

```
cargo run --release --manifest-path update/Cargo.toml --bin matrix-release -- \
  keygen --private ~/update-release.key --public release/keys/update-release.pub
gh secret set UPDATE_SIGNING_KEY --env release < ~/update-release.key
git add release/keys/update-release.pub && git commit -m "Release update public key"
```

Run it from the repository root. Keep an offline copy of the private key (it cannot be recovered, and
every installed release trusts only its public half), then delete `~/update-release.key`.

## Releases repository

The source repository is private, and private release assets cannot be downloaded without a token.
Updaters must download anonymously, so releases go to a separate public repository holding nothing
but releases: `lab255/matrix-releases` (variable `RELEASES_REPO`). Its default branch holds a README
and the two receiving workflows (`publish-release.yml` on pushes of `release/v*`,
`rollout-release.yml` on pushes of `rollout/*`) and must hold nothing named `payload`, `feed`,
`tools`, `keys`, `previous` or `tag`. Do not protect the `release/*` and `rollout/*` branch names
against the deploy key, and do not turn on immutable releases: rollouts replace the manifest assets
of the latest release. Whoever holds the deploy key can push anything there, including a changed
workflow; what protects users is that every client verifies the manifest with the public key built
into the app. The feed is GitHub's
stable address for the newest release's assets:

```
https://github.com/lab255/matrix-releases/releases/latest/download/update-macos.json        (+ .sig)
https://github.com/lab255/matrix-releases/releases/latest/download/update-windows-x64.json  (+ .sig)
```

The manifests point at the versioned download URLs (`…/releases/download/vX.Y.Z/…`). `SHA384SUMS`
lists the three installers only; the manifests carry their own signatures and change with every
rollout.

## Staged rollout, halt, rollback

Every manifest has `release.rollout` (0–100). An installation is in the rollout when its bucket,
derived from its random install id and the version, is below that number; a user's manual check
ignores it. Everyone else is offered `previous`, the release before.

1. Release with a small rollout: set the variable `INITIAL_ROLLOUT` to e.g. `5`, then push the tag.
2. Widen: `gh workflow run rollout.yml --ref v1.2.3 -f action=set-percent -f percent=25`, later `-f percent=100`.
3. Halt: `gh workflow run rollout.yml --ref v1.2.3 -f action=halt` (rollout 0: nobody new is offered it).
4. Roll back: `gh workflow run rollout.yml --ref v1.2.3 -f action=rollback`. The manifest's `release`
   becomes the previous version and the bad version is listed in `revoked`, so installations that
   already have it are moved back down to the previous version. Needs a `previous` (the first release
   cannot be rolled back). Then fix and release a higher version; `revoked` is carried forward.

Add `-f platform=macos` or `-f platform=windows-x64` to change one feed only.

`rollout.yml` needs the `release` environment, which admits `v*` tags only, so it is dispatched on a
tag ref, normally the latest release tag (`v1.2.3` above). The ref only selects which version of
`rollout.yml` runs and lets the job into the environment; what is rewritten is always the latest
release in the releases repository, whichever tag is given. A secretless `gate` job first refuses
any ref that is not a `v*` tag or whose commit is not on `main`. A change to `rollout.yml` therefore
takes effect with the next release tag (or a `v*` tag made on `main` for the purpose).

It downloads the latest release's manifests from their public address, verifies them, rewrites them
with `matrix-release`, re-signs, and pushes a branch `rollout/<label>-<UTC timestamp>` to the
releases repository with the deploy key (`<label>` is the percentage, `0` for halt, `rollback` for a
rollback). The branch holds `tag` (the release being changed), `feed/update-<platform>.json(.sig)`
for the selected feeds, `tools/matrix-release` and `keys/update-release.pub`. `rollout-release.yml`
there checks that `tag` is still the latest release, verifies the manifests, replaces the assets and
deletes the branch. `rollout.yml` then waits for the public feed to serve the new manifests.

A client fetches a manifest and its `.sig` as two requests, and GitHub replaces assets one at a time
(delete, then upload). During that a client can see a missing file or a mismatched pair; it fails
verification and tries again at its next check. If the receiving run fails half way, re-run it in
the releases repository: its branch is still there and it uploads both files again. `rollout.yml`
and the `publish` job share one concurrency group and each waits for the feed, and the receiving
`publish-release.yml` re-checks the feed against `previous/`, so a rollout or rollback is never
undone by a release built before it.

## How updates are verified

Both platforms implement the same decision procedure, tested against the shared vectors in
`update/vectors/v1.json`: verify the ML-DSA-87 signature (context `matrix-update/1`) over the exact
manifest bytes with the public key built into the app; reject a wrong format, product, platform or
channel, a sequence lower than the highest one accepted before, or an expired manifest; then apply
rollout, minimum system version, version comparison and `revoked`.

### macOS client

The app reads the feed URL, the public key and the key kind from its Info.plist (`MatrixUpdateFeedURL`,
`MatrixUpdatePublicKey`, `MatrixUpdateKeyKind`, written by `scripts/bundle`; absent keys mean updating
is off). Before installing, the downloaded zip must match the manifest's `size` and `sha384`, and the
app inside must satisfy the running app's designated requirement (same Developer ID team and bundle
identifier).

### Windows

`matrix-updater.exe apply` runs daily as SYSTEM from the scheduled task "Matrix Update" (random delay
up to four hours after 03:00). Its feed URL, public key and key kind are compiled in
(`MATRIX_UPDATE_FEED_URL`, `MATRIX_UPDATE_PUBLIC_KEY`, `MATRIX_UPDATE_KEY_KIND`; absent means updating
is off). Before installing, the downloaded MSI must match `size` and `sha384`, carry a valid
Authenticode chain whose signer matches the running updater's, and have the
product's UpgradeCode (`0C193F80-ADFB-4A75-8D1B-FAF46E7C8441`) and a ProductVersion equal to the
manifest's version. The MSI allows downgrades, which is what a rollback installs.

Signer match and Trusted Signing: Azure Trusted Signing issues a new short-lived certificate every
few days (with the same subject, chained to the same Microsoft identity verification CA), so the
updater installed from one release and the MSI of the next are signed by different certificates. The
updater (`update/src/bin/matrix-updater/win.rs`, `check_same_signer`) handles this: in release
builds it requires both chains to verify (with revocation checks over the whole chain) and compares
the signer certificate's subject (DER), not its thumbprint; only development builds, whose
self-signed certificates are untrusted, compare the SHA-256 thumbprint. Timestamps keep the
signatures valid after the certificates expire. No change to the updater is needed for Trusted
Signing. The subject is the validated organisation name of the signing account, so it stays stable
as long as the same Trusted Signing identity is used.

What the MSI (`release/windows/Matrix.wxs`) does so a silent update by SYSTEM works:

- The task copies `matrix-updater.exe` to `%ProgramFiles%\Matrix\run\` and runs the copy, so the MSI
  it starts can replace the installed updater without a file in use.
- The updater keeps its state, log and downloads in `%ProgramFiles%\Matrix\state\`, which it creates
  itself (admin-only, like the rest of Program Files). `run\` and `state\` survive upgrades and
  downgrades and are removed on a full uninstall.
- The old version is removed in the same transaction as the new one is installed, so a failed
  upgrade or downgrade leaves the old version installed.
- The running `matrix-clipd.exe` is terminated before files are replaced; afterwards the on-demand task
  "Matrix Clipboard" (principal: the Users group) is run once to start it again. Which logged-on
  sessions that reaches has not been verified; at the latest, the HKLM Run value "Matrix Clipboard"
  starts it at the next logon.
- Both tasks are registered on a fresh install only and deleted only on a full uninstall (and
  registered again if that uninstall rolls back), so an update never re-registers or deletes the task
  that is running it. Changing a task definition therefore needs an uninstall and reinstall (or a
  custom action written for it).

## Key rotation

Installed copies trust only the update public key they were built with, so a new key reaches them
through a release signed with the old one, and the workflows verify incoming and outgoing manifests
with separate keys during the change:

1. Generate the new pair. Copy the old public key to `release/keys/update-release-old.pub`, commit the
   new public half as `release/keys/update-release.pub`, set `UPDATE_SIGNING_PUBLIC_KEY_FILE` to
   `release/keys/update-release-old.pub`, keep `UPDATE_SIGNING_KEY` on the old key. Release: builds
   now trust the new key, manifests are still signed with the old one.
2. Once enough installations run that release: set `UPDATE_SIGNING_KEY` to the new key, delete
   `UPDATE_SIGNING_PUBLIC_KEY_FILE`, set `UPDATE_FEED_PUBLIC_KEY_FILE` to
   `release/keys/update-release-old.pub` (the live feed is still old-signed), and re-sign the feed
   with `rollout.yml -f action=set-percent -f percent=<current>` or release.
3. Delete `UPDATE_FEED_PUBLIC_KEY_FILE` and `release/keys/update-release-old.pub`.

Installations that never got the step 1 release stop receiving updates after step 2. For the
code-signing certificates nothing like this is needed on macOS (the designated requirement names the
team, not the certificate); on Windows the updater compares the signer subject, so Trusted Signing's
rotating certificates need nothing, but moving to a different identity validation or signing
provider with a different subject would cut installed copies off from updates.

## Not covered

- No Windows client yet; the MSI holds the clipboard daemon and the updater. `Matrix.wxs` and
  `build.ps1` mark where a client executable goes.
- No Linux packages.
- No build-provenance attestations: they would be issued for the private source repository and
  could not be checked by anyone without access to it.
- No release notes beyond a fixed text; edit the release on GitHub if needed.
