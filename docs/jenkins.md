# Local Jenkins pipelines (NetBird)

The Jenkins controller runs on LXC 115 (label `controller`, Linux/Docker).
There are no macOS build stages or jobs. Source checkouts still use the repo
remote/GitHub source; builds, tests, signing and publishing run locally.

## Jobs and channels

| Jenkins job | Script | Channel | Output |
| --- | --- | --- | --- |
| `netbird-stg` | `Jenkinsfile` | `stg` (inferred from `-stg`) | `/pkgs/netbird/stg/v<version>/`, `stg/artifact-signatures/tag/v<version>/`, `stg/artifact-signatures/keys/`, `stg/latest` |
| `netbird-prod` | `Jenkinsfile` | `prod` (inferred from `-prod`) | `/pkgs/netbird/v<version>/`, `artifact-signatures/tag/v<version>/`, `artifact-signatures/keys/`, `latest` |
| `netbird-publish` (manual) | `Jenkinsfile.publish` | promotes staged version to prod | prod layout above |
| `netbird-rollback` (manual) | `Jenkinsfile.rollback` | repoints `latest` to an existing prod release | validates manifest/assets/signatures, swaps `latest` |

`CHANNEL` parameter overrides job-name inference; unknown job names default to
`stg` (never prod). Public URLs remain
`https://pkgs.legiongames.ru/netbird/...`.

## Build, test and signing

All local build steps run in Docker image `golang:1.26-alpine` on the
`controller` node (mounted workspace/cache, non-root container user):

- **Test**: `go mod download`, then `go test -tags devcert` for
  `./client/... ./version/... ./shared/...` (excluding `client/ui`, which needs
  a built frontend `dist/`, and `client/testutil/privileged`, which needs root
  and NET_ADMIN). This is a real unit/package test run, not a stub.
- **Build/sign**: builds Linux `amd64` and `arm64` client binaries
  (`CGO_ENABLED=0`, `-tags load_wgnt_from_rsrc`, same `ldflags` as
  GoReleaser), compiles `./client/cmd/signer`, and signs each
  `netbird.bin` via `sign-artifact --artifact-key-file ...`.
- **Signing key**: `scripts/jenkins/netbird_secret.sh` fetches the artifact
  private key through the controller's `bao-get` from OpenBao paths
  `stg/netbird` (staging) and `prod/netbird` (prod) in the default `prod`
  mount, discovering the field name from `bao-get --keys` (typical candidates:
  `artifact_private_key`, `NETBIRD_ARTIFACT_SIGNING_KEY`, etc.). Override with
  `NETBIRD_OPENBAO_PATH_STG`, `NETBIRD_OPENBAO_PATH_PROD`, or
  `NETBIRD_OPENBAO_FIELD`. The key is written to a mode-600 temp file outside
  archived artifacts, bind-mounted read-only into the build container, and
  deleted after signing. Secret values are never printed.

## Staging vs production

- Staging (`netbird-stg`) only writes under `/pkgs/netbird/stg/...` and never
  mutates `/pkgs/netbird/v*`, `/pkgs/netbird/artifact-signatures/tag`,
  `/pkgs/netbird/artifact-signatures/keys`, or `/pkgs/netbird/latest`.
- Production publish (`netbird-prod`) runs build/test first, requires an exact
  `v*` tag (or explicit `VERSION` parameter; derived `0.0.0-dev.<sha>` versions
  are refused), then requires manual Jenkins `input` approval inside the
  pipeline before writing production paths.
- `Jenkinsfile.publish` validates the staged version and requires manual
  `input` approval before promoting `/pkgs/netbird/stg/v<version>` to
  `/pkgs/netbird/v<version>` + production signatures/keys + `latest`.
- `Jenkinsfile.rollback` validates the target version file, manifest, every
  listed asset's sha256/size, and Linux signatures, then requires manual
  `input` approval before atomically repointing `latest`; it does not delete
  newer releases.
- `scripts/jenkins/netbird_pkgs.sh` stages every mutation in temp directories
  and atomically swaps them; any failure restores the previous version,
  signature, key directories and `latest` symlink.

Manifest schema matches the existing pkgs host `stage_release_v2.py`
(`version`, `tag`, `commit`, `commit_full`, `build`, `channel`,
`min_supported`, `released_at`, `assets`). Production URLs stay
`https://pkgs.legiongames.ru/netbird/latest/...`; staging manifests use
`.../netbird/stg/latest/...`. Linux artifacts publish `netbird.bin` and `.sig`
per arch, with signature aliases under
`artifact-signatures/tag/v<version>/` (`netbird-<arch>.bin.sig`,
`netbird_<version>_linux_<arch>.bin.sig`, and `netbird.bin.sig` for amd64)
matching the existing updater verification paths.

## Known gaps

- **Windows UI/installer build is not implemented locally.** The GitHub
  workflow built the Wails UI and NSIS/MSI installers on Windows; this Jenkins
  pipeline intentionally does not fake that. It produces real signed Linux
  amd64/arm64 update binaries and manifests. If `windows/` (or `macos/` or
  `.deb`/`.rpm`) files matching the known pkgs layout already exist in the
  target/staged version directory, the publish script preserves them and
  includes their `assets` entries, but the local pipeline does not create
  Windows installers. A separate Windows job can populate them before
  production promotion.
- **Optional Linux packages (`deb`/`rpm`)** are not built by the local Docker
  pipeline; raw `netbird.bin` is the updater path. The manifest/publisher
  supports them if staged.
- **macOS** is intentionally absent (no stages/jobs).
