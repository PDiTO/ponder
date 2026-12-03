# Ponder

## Releases

Every change that ships a new build of the Mac app or `ponder-server` gets a new GitHub release, so the signed and notarized app can be downloaded without granting permissions again.

1. Bump the version in the same PR as the change:
   - `version` in `Cargo.toml` (workspace), then build so `Cargo.lock` updates.
   - `CFBundleShortVersionString` in `macos/build-app.sh`, and increase `CFBundleVersion` by 1.
   - The `Ponder-vX.Y.Z-macos-arm64.zip` name in `README.md`.
2. Merge the PR into `main`.
3. Tag the merge commit `vX.Y.Z` and push the tag. `.github/workflows/release.yml` builds, signs and notarizes the app and attaches the zip to the release.
4. Check that the workflow passed and the zip is attached.
5. If `ponder-server` changed, install the new build on `ai`: `cargo build --release -p ponder-server`, copy it to `~/.local/bin/ponder-server`, and run `systemctl --user restart ponder-server`.
