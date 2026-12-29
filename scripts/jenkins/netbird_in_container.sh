#!/bin/sh
# Runs inside the local golang:1.26-alpine Jenkins build container.
# POSIX sh compatible (the Alpine image has no bash).
set -eu

export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
export GOFLAGS="${GOFLAGS:-} -buildvcs=false"
export GOFLAGS="${GOFLAGS# }"
mkdir -p "$HOME" "$GOCACHE" "$GOMODCACHE" "$GOPATH" 2>/dev/null || true

NFPM_VERSION="2.49.2"
NFPM_URL="https://github.com/goreleaser/nfpm/releases/download/v${NFPM_VERSION}/nfpm_${NFPM_VERSION}_Linux_x86_64.tar.gz"
NFPM_SHA256="494554fc9105c0bcea5c5e8e6cb9b4ac155ff5b22f27501c9e9e8d8803ca1c15"

ensure_nfpm() {
  if [ -x /ci-cache/bin/nfpm ]; then
    return 0
  fi
  mkdir -p /ci-cache/bin /ci-cache/downloads
  tmp="/ci-cache/downloads/nfpm_${NFPM_VERSION}.tar.gz"
  if [ ! -f "$tmp" ] || ! printf '%s  %s\n' "$NFPM_SHA256" "$tmp" | sha256sum -c - >/dev/null 2>&1; then
    rm -f "$tmp"
    if command -v wget >/dev/null 2>&1 && wget -q -O "$tmp" "$NFPM_URL"; then
      printf '%s  %s\n' "$NFPM_SHA256" "$tmp" | sha256sum -c - >/dev/null || {
        echo "ERROR: nfpm download checksum mismatch" >&2
        rm -f "$tmp"
        exit 1
      }
    else
      rm -f "$tmp"
      echo "nfpm download failed; building nfpm v${NFPM_VERSION} with go install..."
      GOBIN=/ci-cache/bin go install "github.com/goreleaser/nfpm/v2/cmd/nfpm@v${NFPM_VERSION}"
      [ -x /ci-cache/bin/nfpm ] || { echo "ERROR: nfpm install failed" >&2; exit 1; }
      return 0
    fi
  fi
  tmpdir=$(mktemp -d)
  tar -xzf "$tmp" -C "$tmpdir" nfpm
  install -m 0755 "$tmpdir/nfpm" /ci-cache/bin/nfpm
  rm -rf "$tmpdir"
  /ci-cache/bin/nfpm --version >/dev/null
}

cmd_test() {
  go version
  go mod download
  # Exclude client/ui (requires a built frontend/dist embed) and privileged
  # tests (need NET_ADMIN/root). Keep the client/updater/version tests real.
  pkgs=$(go list -e -buildvcs=false ./client/... ./version/... ./shared/... 2>/dev/null \
    | grep -v -E '/client/ui($|/)|/client/testutil/privileged($|/)' || true)
  if [ -z "$pkgs" ]; then
    echo "ERROR: no Go packages resolved for tests" >&2
    exit 1
  fi
  # shellcheck disable=SC2086
  CGO_ENABLED=0 go test -tags devcert -timeout 10m -p 1 $pkgs
}

cmd_build_linux() {
  : "${NETBIRD_VERSION:?NETBIRD_VERSION is required}"
  : "${NETBIRD_COMMIT_FULL:?NETBIRD_COMMIT_FULL is required}"
  : "${NETBIRD_BUILD_DATE:?NETBIRD_BUILD_DATE is required}"

  ensure_nfpm

  rm -rf dist/jenkins/artifacts/linux
  mkdir -p dist/jenkins/artifacts/linux/amd64 dist/jenkins/artifacts/linux/arm64

  (
    cd client
    for arch in amd64 arm64; do
      out="../dist/jenkins/artifacts/linux/${arch}/netbird.bin"
      echo "Building NetBird linux/${arch} ${NETBIRD_VERSION}..."
      CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build \
        -trimpath -buildvcs=false -tags load_wgnt_from_rsrc \
        -ldflags "-s -w -X github.com/netbirdio/netbird/version.version=${NETBIRD_VERSION} -X main.commit=${NETBIRD_COMMIT_FULL} -X main.date=${NETBIRD_BUILD_DATE} -X main.builtBy=jenkins" \
        -o "$out" .
      chmod 0755 "$out"
    done
  )

  NFPM_BIN=/ci-cache/bin/nfpm sh scripts/jenkins/netbird_linux_packages.sh \
    dist/jenkins/artifacts "$NETBIRD_VERSION"
}

sign_one() {
  local_file="$1"
  [ -s "$local_file" ] || { echo "ERROR: missing artifact to sign: $local_file" >&2; exit 1; }
  rm -f "$local_file.sig"
  NB_ARTIFACT_PRIV_KEY= ./dist/jenkins/netbird-signer sign-artifact \
    --artifact-key-file "$NETBIRD_SIGNING_KEY_FILE" \
    --artifact-file "$local_file" >/dev/null
  [ -s "$local_file.sig" ] || { echo "ERROR: missing signature for $local_file" >&2; exit 1; }
  chmod 0644 "$local_file.sig"
}

cmd_sign_all() {
  : "${NETBIRD_VERSION:?NETBIRD_VERSION is required}"
  : "${NETBIRD_SIGNING_KEY_FILE:?NETBIRD_SIGNING_KEY_FILE is required}"
  [ -s "$NETBIRD_SIGNING_KEY_FILE" ] || { echo "ERROR: signing key file missing/empty" >&2; exit 1; }

  go build -buildvcs=false -o dist/jenkins/netbird-signer ./client/cmd/signer

  for arch in amd64 arm64; do
    for name in netbird.bin netbird.deb netbird.rpm; do
      sign_one "dist/jenkins/artifacts/linux/${arch}/${name}"
    done
  done

  for pair in "x64 amd64" "arm64 arm64"; do
    wdir="${pair%% *}"
    arch="${pair#* }"
    for ext in exe msi; do
      sign_one "dist/jenkins/artifacts/windows/${wdir}/netbird_installer_${NETBIRD_VERSION}_windows_${arch}.${ext}"
    done
    for name in netbird.exe netbird-ui.exe; do
      f="dist/jenkins/artifacts/windows/${wdir}/standalone/${name}"
      if [ -s "$f" ]; then
        sign_one "$f"
      fi
    done
  done

  echo "Signed all Linux and Windows artifacts with OpenBao key (not printed)"
}

cmd="${1:-}"
case "$cmd" in
  test)
    cmd_test
    ;;
  build-linux)
    cmd_build_linux
    ;;
  sign-all)
    cmd_sign_all
    ;;
  build-sign)
    # Backwards-compatible combined command for local/manual invocations.
    cmd_build_linux
    cmd_sign_all
    ;;
  *)
    echo "Usage: $0 test|build-linux|sign-all|build-sign" >&2
    exit 2
    ;;
esac
