# ModaInnovation/.github

[简体中文](README.zh-CN.md)

Shared reusable GitHub Actions workflows for Moda Innovation’s native macOS apps (`modaBar`, `modaShot`, `modaTile`, `modaPaste`), plus the parameterized scripts that build and sign them, generate Sparkle update feeds, publish releases and verify public downloads.

## Layout

```text
.github/workflows/
  ci.yml                         # Self-test: bash -n, shellcheck and all unit tests
  macos-ci.yml                   # CI: tests and builds in parallel, rehearses ad hoc signing, packaging and release, uploads main artifacts
  macos-release.yml              # Release: three isolated jobs (cancel duplicate CI, unprivileged build -> privileged signing, DMG, Sparkle, GitHub Release and R2)
  macos-verify-distribution.yml  # Distribution check: Sparkle appcast.xml (with Ed25519 verification), DMG and website download links
scripts/macos/
  lib.sh                         # Loads and validates app settings from Resources/Info.plist and the environment
  resolve-env.sh                 # Writes shared app variables to GITHUB_ENV
  sparkle.sh                     # Single source of truth: pins Sparkle 2.11.0 and its SHA-256 checksums
  compile.sh                     # Apple silicon release build (swiftc / swiftpm / custom script)
  setup-signing.sh               # Creates a temporary self-signed keychain and identity, locally or in CI
  prepare-signing.sh             # Restores release credentials to $RUNNER_TEMP/moda-signing in CI and pins the certificate SHA-256 fingerprint
  runner-signing.sh              # Sets up temporary code signing trust on GitHub-hosted runners or disposable self-hosted VMs (refuses to run on physical machines)
  build.sh                       # Assembles the unsigned .app (--unsigned), or goes on to sign and package it in local and rehearsal modes
  unpack-unsigned-app.sh         # Checks the unsigned app archive's SHA-256 and unpacks it safely, blocking path traversal and out-of-bounds links
  sign-and-package.sh            # Trusted signing and DMG packaging (embeds Sparkle, signs, builds the DMG, never runs caller scripts)
  ci-prepare.sh                  # Safely verifies and reuses main build artifacts, or tests and builds in parallel
  release-version.sh             # Validates the tag, verifies the previous appcast and stops Sparkle build numbers from going backwards
  release-notes.sh               # Generates sanitized Markdown, HTML (<description>), and summary release notes (annotated tag > API > git log > footer)
  appcast.sh                     # Mounts and checks the DMG, checks the Ed25519 key pair, generates and signs appcast.xml and appcast-r2.xml
  publish.sh                     # Creates a draft release, uploads assets, checks SHA-256 and promotes it to Latest
  upload-r2-release.sh           # Syncs the DMG, .sha256, appcast.xml and latest.json atomically under the shared R2 contract (supports --r2-only and public checks)
  verify-self-update-gate.sh     # Self-update gate (PR / release modes: Sparkle keys, Ed25519 key pair and increasing remote version, fails closed)
  test-release.sh                # Release rehearsal: Info.plist / .strings syntax, signing, negative cases, build number rollback
  verify-distribution.sh         # Checks public downloads (real Ed25519 verification of the Sparkle feed and DMG, SHA-256, website links)
  local-release.sh               # Runs the whole release from a local machine with local signing
```

## Quick start (caller workflow)

In production, pin both `@<commit-sha>` and `infra_ref: <commit-sha>` to the same 40-character lowercase commit SHA. All three reusable workflows check the format of `inputs.infra_ref` on entry and require it to match the `@<ref>` at the end of `job.workflow_ref`.

```yaml
name: macOS

on:
  push:
    branches: ['**']
    tags: ['v*.*.*']
  pull_request:
  workflow_dispatch:
  release:
    types: [released]

permissions:
  contents: read
  actions: read

jobs:
  ci:
    if: github.ref_type != 'tag' && github.event_name != 'release'
    uses: ModaInnovation/.github/.github/workflows/macos-ci.yml@<commit-sha>
    with:
      build_mode: swiftpm
      infra_ref: <commit-sha>

  release:
    # Replace repository_id with the target repository's numeric ID, which survives renames and transfers.
    # Recommended (environment isolation): store the 4 release credentials only in the tag-protected macos-release environment,
    # not at repository or organization level. Use secrets: inherit only in the release job, never in ci or verify-downloads.
    if: github.event_name == 'push' && github.ref_type == 'tag' && github.repository_id == '1502809902' && vars.MODAPASTE_LOCAL_SIGNING != 'true'
    permissions:
      contents: write
      # Allows the no-checkout cancel-duplicate-ci job to cancel queued or just-started main push CI for the same SHA.
      actions: write
    uses: ModaInnovation/.github/.github/workflows/macos-release.yml@<commit-sha>
    with:
      build_mode: swiftpm
      signing_cert_sha256: '<64-digit lowercase SHA-256 certificate fingerprint>'
      infra_ref: <commit-sha>
    secrets: inherit

  verify-downloads:
    needs: release
    if: ${{ !cancelled() && (needs.release.result == 'success' || github.event_name == 'release') }}
    permissions:
      contents: read
    uses: ModaInnovation/.github/.github/workflows/macos-verify-distribution.yml@<commit-sha>
    with:
      # Defaults to ubuntu-latest (no macOS VM required).
      extra_download_urls: 'https://modainnovation.com/modapaste/download'
      infra_ref: <commit-sha>
```

## Security model and permission isolation

- **Three isolated jobs (`macos-release.yml`)**:
  - The parallel `cancel-duplicate-ci` job runs on `ubuntu-latest` with only `actions: write`, no `release_environment`, no secrets and no repository checkout. It cancels queued or `<60s` in-progress `main` push CI runs for the same commit SHA while leaving completed or longer-running runs untouched for `--reuse`.
  - The `build` job has read-only permissions (`contents: read`, `actions: read`). It isn’t bound to `release_environment` and never touches signing certificates, the Sparkle private key or Cloudflare R2 credentials. It runs fast `Info.plist` / `*.strings` checks, overlaps `swift test` with `swift build -c release` via a cloned SwiftPM cache, runs `post_bundle_script`, assembles the unsigned `.app`, archives it and passes on the archive’s SHA-256.
  - The `sign-and-publish` job is bound to `release_environment` and has `contents: write`. It must never run `./build.sh`, tests or `post_bundle_script` from the calling repository. It checks the unsigned artifact’s SHA-256 and unpacks it safely, unpacks signing material only in `$RUNNER_TEMP/moda-signing` (`umask 077`) and removes it under `if: always()`. Trusted shared scripts then handle code signing, DMG packaging, Sparkle signing, the GitHub Release and the R2 sync.
- **Locked context and base URLs**:
  - `macos-release.yml` requires `github.ref_type == 'tag'` and `github.repository_owner == 'ModaInnovation'`.
  - R2 uploads prefer an upload proxy token scoped to each app’s prefix (`MODA_R2_UPLOAD_TOKEN`). Both the workflow and `upload-r2-release.sh` lock the proxy base URL to `https://notify.modainnovation.com/internal/r2` and reject any other host. The legacy direct upload is used only when `MODA_R2_UPLOAD_TOKEN` is missing, and both layers then lock `CLOUDFLARE_API_BASE_URL=https://api.cloudflare.com/client/v4`.
  - Tokens reach `curl` only through temporary header files created with `umask 077` / `chmod 600`. They must never appear in command-line arguments, and `--proto '=https' --proto-redir '=https'` is always set.
- **Cross-platform end-to-end Ed25519 verification**:
  - `macos-verify-distribution.yml` defaults to `ubuntu-latest`. `verify-distribution.sh` reads `SUPublicEDKey` via `plutil` or Python `plistlib`, parses `appcast.xml` via Python `xml.etree.ElementTree` (rejecting `<!DOCTYPE`/`<!ENTITY>`), and verifies the full feed signature and DMG `<enclosure>` signature with OpenSSL 3+ (`-rawin`) on Linux or Swift CryptoKit on macOS.
- **Optional Sparkle archive cache**:
  - `sparkle.sh` checks `${MODA_SPARKLE_CACHE_DIR:-/opt/moda-cache/sparkle}` before downloading, rejecting symlinks and requiring an exact SHA-256 match.

## Per-app differences and extension hooks

App metadata (`CFBundleName`, `CFBundleIdentifier`, `LSMinimumSystemVersion`, `SUFeedURL`, `SUPublicEDKey`) is read from the calling repository’s `Resources/Info.plist`. Pass only what differs:

| Repository | `extra_resources` | `test_command` | `post_bundle_script` | `extra_download_urls` |
| :--- | :--- | :--- | :--- | :--- |
| `modapaste` | Empty (copied automatically) | Default `bash Tests/run.sh` | None | `https://modainnovation.com/modapaste/download` |
| `modabar` | `modaBarMark.png Coast.jpg` | Default `bash Tests/run.sh` | None | `https://modainnovation.com/modabar/download` |
| `modatile` | `Coast.jpg` | Default `bash Tests/run.sh` | None | `https://modainnovation.com/modatile/download` |
| `modashot` | `Lago.jpg Sounds` | `bash Tests/run.sh --ci` | `Scripts/intents.sh` (receives absolute paths `app work sparkle`) | `https://modainnovation.com/modashot/download` |

Notes:
- `Resources/*.lproj` is copied automatically when packaging. `test-release.sh` runs `plutil -lint -s` on every `*.strings` file inside and compares them byte for byte.
- If a repository keeps the thin local wrappers `./build.sh` and `./setup-signing.sh`, the CI rehearsal calls them in full mode and the unprivileged `build` job calls them with `--unsigned`. Signing always happens in this repository’s trusted `scripts/macos/sign-and-package.sh`.

## Secret scoping and the R2 upload proxy

- `macos-ci.yml` and `macos-verify-distribution.yml` **need no secrets**. Never use `secrets: inherit` in the `ci` or `verify-downloads` jobs.
- `macos-release.yml` declares these four release secrets in `on.workflow_call.secrets` (all `required: false`). The `build` job isn’t bound to `release_environment` and never sees them:
  - `APP_KEYCHAIN_BASE64`: the app’s release signing keychain (Base64).
  - `APP_KEYCHAIN_PASSWORD`: the password for that keychain.
  - `SPARKLE_PRIVATE_KEY`: the Sparkle Ed25519 private key.
  - `MODA_R2_UPLOAD_TOKEN`: an R2 upload proxy token scoped to the app’s prefix. It uploads the DMG, `.sha256`, `appcast.xml` and `latest.json` in that order to the locked proxy `https://notify.modainnovation.com/internal/r2` (`latest.json` always goes last), so bucket-level Cloudflare R2 credentials are no longer needed.
- **Two ways to scope credentials, depending on where they’re stored**:
  1. **Recommended (environment isolation)**: GitHub Actions doesn’t allow a job that calls a reusable workflow to declare `environment:`. An explicit `secrets:` block in the caller can therefore resolve only repository or organization secrets, and `macos-release` environment secrets silently evaluate to empty strings. Store the four credentials **only in the tag-protected `macos-release` environment**, with nothing sensitive at repository or organization level, and use `secrets: inherit` in the caller’s `release` job. That keeps the environment’s tag protection and exposes the credentials only to the `sign-and-publish` job.
  2. **Alternative (repository-level credentials)**: if the credentials are stored at repository level instead, pass them with an explicit `secrets:` block in the caller’s `release` job (no `secrets: inherit` needed):
     ```yaml
     secrets:
       APP_KEYCHAIN_BASE64: ${{ secrets.APP_KEYCHAIN_BASE64 }}
       APP_KEYCHAIN_PASSWORD: ${{ secrets.APP_KEYCHAIN_PASSWORD }}
       SPARKLE_PRIVATE_KEY: ${{ secrets.SPARKLE_PRIVATE_KEY }}
       MODA_R2_UPLOAD_TOKEN: ${{ secrets.MODA_R2_UPLOAD_TOKEN }}
     ```
- **Backward compatibility**: existing callers can keep using the optional inputs `keychain_base64_secret` / `keychain_password_secret` / `sparkle_private_key_secret` (empty by default) or the legacy direct upload credentials while they migrate. `APP_KEYCHAIN_BASE64` / `APP_KEYCHAIN_PASSWORD` / `MODA_R2_UPLOAD_TOKEN` take precedence when present.

### Certificate SHA-256 fingerprint policy
- `require_signing_cert_sha256` defaults to `true`, so the check is on by default.
- Pass the fingerprint through the non-secret input `signing_cert_sha256` or the explicit secret `SIGNING_CERT_SHA256` (with colons or as 64 plain hex digits).
- Set `require_signing_cert_sha256: false` only while an existing repository hasn’t recorded its fingerprint yet.

## Inputs and secrets reference

### `macos-ci.yml` inputs
- `infra_ref` (**required**): the ref used to check out this repository’s shared scripts. Must be a 40-character lowercase SHA that matches `@<commit-sha>` in `uses:`.
- `app_name`: optional, defaults to `CFBundleName` in `Info.plist`.
- `build_mode`: `swiftc` (default) or `swiftpm`.
- `compile_script`: optional path to a custom build script.
- `test_command`: test entry point, defaults to `bash Tests/run.sh`.
- `extra_resources`: list of extra resource paths, relative to `Resources/`.
- `post_bundle_script`: hook that runs after bundling and before signing.
- `expected_feed_url`: optional, overrides the default `SUFeedURL` check for custom update domains.
- `workflow_file`: the caller’s workflow file name, defaults to `macos.yml`.
- `reuse_on_dispatch`: whether manual runs reuse `main` artifacts, defaults to `true`.
- `runs_on` / `developer_dir`: runner and Xcode path.

### `macos-release.yml` inputs and secrets
- `infra_ref` (**required**): a 40-character lowercase SHA that matches `@<commit-sha>` in `uses:`.
- Takes the build inputs above, plus `release_environment` (defaults to `macos-release`), `signing_cert_sha256`, `require_signing_cert_sha256` (defaults to `true`) and `release_notes` (defaults to `''`, enabling automatic release notes generation). The optional inputs `keychain_base64_secret`, `keychain_password_secret`, `sparkle_private_key_secret` and `signing_cert_sha256_secret` (all empty by default) exist only to help older callers migrate.
- Cloudflare R2 inputs: `r2_public_base_url` (defaults to `https://dl.modainnovation.com`), `r2_app_slug` (defaults to the lowercase repository name) and `require_r2_upload` (defaults to `false`, which prints a warning and skips the upload when credentials are missing). `r2_bucket` (defaults to `moda-releases`), `r2_account_id_secret` and `r2_api_token_secret` are only for the legacy direct upload.
- Recommended explicit secrets: `APP_KEYCHAIN_BASE64`, `APP_KEYCHAIN_PASSWORD`, `SPARKLE_PRIVATE_KEY`, `MODA_R2_UPLOAD_TOKEN` (used with the locked proxy `https://notify.modainnovation.com/internal/r2`) and, optionally, `SIGNING_CERT_SHA256`.
- Backward-compatible secrets, used only when the ones above are missing: `KEYCHAIN_BASE64`, `KEYCHAIN_PASSWORD`, `CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_R2_API_TOKEN`, `CLOUDFLARE_API_TOKEN`.

### `macos-verify-distribution.yml` inputs
- `infra_ref` (**required**): a 40-character lowercase SHA that matches `@<commit-sha>` in `uses:`.
- `tag`: the tag to verify. Leave empty to use `release.tag_name` or `github.ref_name`.
- `app_name`: optional app name.
- `extra_download_urls`: optional list of website download URLs (302 redirects to `dl.modainnovation.com` or GitHub Releases are supported).
- `r2_public_base_url` / `r2_app_slug`: optional overrides for the public R2 base URL and slug.
- `runs_on`: runner label (defaults to `ubuntu-latest`).

## Automatic release notes

`scripts/macos/release-notes.sh` runs once in `macos-release.yml` (before signing credentials are loaded) and writes three sanitized outputs for every release:

- `notes.md` → GitHub Release body (passed via `publish.sh --notes-file`, which also feeds Feishu release notifications)
- `notes.html` → Sparkle `appcast.xml` / `appcast-r2.xml` `<description><![CDATA[...]]></description>` (HTML-escaped, `]]>`-split, `<= 4096` UTF-8 bytes)
- `notes.txt` → R2 `latest.json` optional `"releaseNotes"` field (`<= 4000` UTF-8 bytes/chars, no HTML comments)

Sources are resolved in strict priority order:
1. Explicit `--notes-file` / `MODA_RELEASE_NOTES_FILE` or non-empty `release_notes` / `MODA_RELEASE_NOTES` override.
2. Annotated Git tag message (`git cat-file -t refs/tags/<tag> == "tag"` only; lightweight tags are ignored).
3. GitHub Release Notes API (`POST repos/<owner>/<repo>/releases/generate-notes`, failing over quietly if offline or empty).
4. `git log <prev_tag>..HEAD --no-merges` (capped at 25 bullets, or the last 20 non-merge commits on the first tag) under `## What's New`.
5. Bilingual macOS 15 Apple silicon footer appended once when absent (or emitted alone when no notes or commits exist).

To write custom release notes for a tag, use an annotated tag:

```bash
git tag -a v1.2.3 -m $'## Highlights\n\n- Improved startup speed'
git push origin v1.2.3
```

## R2-only self-update for private repositories (such as `modahub`)

A private repository can sparsely check out `scripts/macos` from this repository at a pinned 40-character SHA (`sparse-checkout: scripts/macos`) and reuse the shared self-update tooling through the interfaces below. No private GitHub Release URL ever appears in the public `appcast.xml` or `Info.plist`.

1. **PR gate**:
   `bash _moda-infra/scripts/macos/verify-self-update-gate.sh --mode pr --r2-only --plist App/Info.plist --expected-feed-url https://dl.modainnovation.com/modahub/appcast.xml`
2. **Pre-release gate** (checks that the key pair matches and that the version is higher than in the remote R2 `appcast.xml`; a missing feed passes only on a 404 with an explicit `--allow-initial-release`):
   `SPARKLE_PRIVATE_KEY=... bash _moda-infra/scripts/macos/verify-self-update-gate.sh --mode release --r2-only --plist App/Info.plist --expected-tag "$TAG"`
3. **Signing and DMG packaging** (`prepare-signing.sh` supports `.p12` certificates and pinning with `SIGNING_CERT_SHA256`; `sign-and-package.sh` supports `--pin-leaf-sha1` for an explicit `-r` designated requirement, keeps the official `Sparkle.framework` signature, and accepts `--dmg-name` and `--write-sha256`):
   `MODA_INFO_PLIST=App/Info.plist bash _moda-infra/scripts/macos/sign-and-package.sh --unsigned-app "$UNSIGNED_APP" --refresh-info-plist --pin-leaf-sha1 "$SHA1" --keychain "$KEYCHAIN" --dmg-name "Moda-Hub-${TAG}-macos-arm64.dmg" --write-sha256`
4. **Generate and verify the R2-only appcast**:
   `MODA_INFO_PLIST=App/Info.plist MODA_R2_APP_SLUG=modahub bash _moda-infra/scripts/macos/appcast.sh --r2-only --dmg "$DMG" --tag "$TAG" --key "$KEY"`
5. **Atomic R2 upload and public checks** (uploads strictly in the order DMG -> `.sha256` -> `appcast.xml` -> `latest.json`, checking at each step that the public URL returns HTTP 200 and readable content):
   `bash _moda-infra/scripts/macos/upload-r2-release.sh --r2-only --no-overwrite-immutable --slug modahub --tag "$TAG" --dmg "$DMG" --appcast "$APPCAST"`
