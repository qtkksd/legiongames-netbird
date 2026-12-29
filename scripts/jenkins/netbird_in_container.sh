#!/bin/sh
# Runs inside the local golang:1.26-alpine Jenkins build container.
# POSIX sh compatible (the Alpine image has no bash).
set -eu

export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
export GOFLAGS="${GOFLAGS:-} -buildvcs=false"
export GOFLAGS="${GOFLAGS# }"
mkdir -p "$HOME" "$GOCACHE" "$GOMODCACHE" "$GOPATH" 2>/dev/null || true

cmd="${1:-}"
case "$cmd" in
  test)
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
    ;;
  build-sign)
    : "${NETBIRD_VERSION:?NETBIRD_VERSION is required}"
    : "${NETBIRD_COMMIT_FULL:?NETBIRD_COMMIT_FULL is required}"
    : "${NETBIRD_BUILD_DATE:?NETBIRD_BUILD_DATE is required}"
    : "${NETBIRD_SIGNING_KEY_FILE:?NETBIRD_SIGNING_KEY_FILE is required}"
    [ -s "$NETBIRD_SIGNING_KEY_FILE" ] || { echo "ERROR: signing key file missing/empty" >&2; exit 1; }

    rm -rf dist/jenkins/artifacts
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
      done
    )

    go build -buildvcs=false -o dist/jenkins/netbird-signer ./client/cmd/signer
    for arch in amd64 arm64; do
      out="dist/jenkins/artifacts/linux/${arch}/netbird.bin"
      [ -s "$out" ] || { echo "ERROR: missing built binary $out" >&2; exit 1; }
      NB_ARTIFACT_PRIV_KEY= ./dist/jenkins/netbird-signer sign-artifact \
        --artifact-key-file "$NETBIRD_SIGNING_KEY_FILE" \
        --artifact-file "$out"
      [ -s "$out.sig" ] || { echo "ERROR: missing signature for $out" >&2; exit 1; }
      chmod 0644 "$out" "$out.sig"
    done
    ;;
  *)
    echo "Usage: $0 test|build-sign" >&2
    exit 2
    ;;
esac
