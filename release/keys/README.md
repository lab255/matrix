# Update signing keys

Update manifests are signed with ML-DSA-87 (FIPS 204, context `matrix-update/1`); see `update/`.
Each file holds one line of base64: a `.key` is the 32-byte seed, a `.pub` the 2592-byte public key.

- `update-dev.key`, `update-dev.pub`: the **development** pair. The private half is public on
  purpose, so dry runs and tests can sign and verify. Anyone can sign with it: a build that trusts
  it must never be distributed.
- `update-release.pub`: the **release** public key, added by the owner (not present yet). Generate the
  pair with `matrix-release keygen --private update-release.key --public update-release.pub`, commit
  only the `.pub`, store the base64 seed as the `release` environment secret `UPDATE_SIGNING_KEY` and
  keep the `.key` offline. Release builds fail when this file is missing.
