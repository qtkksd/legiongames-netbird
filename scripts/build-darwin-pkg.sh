#!/bin/bash
# Builds a macOS component package from GoReleaser artifacts. Must run from the
# repository root on a macOS runner.
#
# Set MACOS_SIGNING_IDENTITY (Developer ID Application) and
# MACOS_INSTALLER_SIGNING_IDENTITY (Developer ID Installer) to sign, and
# MACOS_NOTARY_KEYCHAIN_PROFILE to notarize and staple. The runner keychain must
# already contain both certificates and the notarytool profile.
set -euo pipefail

fail() {
    echo "$1" >&2
    exit 1
}

[ "$#" -ge 2 ] || fail "usage: $0 <arch> <version> [client-artifacts] [ui-artifacts] [output-dir]"

ARCH=$1
VERSION=$2
CLIENT_ARTIFACTS=${3:-release}
UI_ARTIFACTS=${4:-release-ui-darwin}
OUTPUT_DIR=${5:-dist-pkg}

[ -n "$ARCH" ] || fail "arch must not be empty"
[ -n "$VERSION" ] || fail "version must not be empty"
BASE_VERSION=${VERSION%%-*}
BUNDLE_VERSION=$(printf '%s\n' "$VERSION" | awk -F- '{
    v=$1
    if (NF > 1) {
        suffix=$NF
        gsub(/[^0-9]/, "", suffix)
        if (suffix != "") v=v "." suffix
    }
    print v
}')
[ -n "$BUNDLE_VERSION" ] || fail "could not derive a numeric bundle version from $VERSION"
[ -f client/ui/build/darwin/Info.plist ] || fail "run this script from the repository root"
command -v pkgbuild >/dev/null 2>&1 || fail "pkgbuild not found; this script only runs on macOS"

WORK_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/netbird-pkg.XXXXXX")
trap 'rm -rf "$WORK_ROOT"' EXIT

# Artifact uploads do not preserve the executable bit, so binaries are located
# by name only and chmodded when they are copied into the app bundle.
find_file() {
    local dir=$1 name=$2 pattern=$3
    if [ -n "$pattern" ]; then
        find "$dir" -type f -name "$name" -path "*${pattern}*" 2>/dev/null | head -n 1 || true
    else
        find "$dir" -type f -name "$name" 2>/dev/null | head -n 1 || true
    fi
}

# Prefer the raw per-arch GoReleaser output, then the universal build, then the
# archives. The layout differs depending on universal_binaries replacement.
locate_binary() {
    local dir=$1 name=$2
    local found tarball extracted

    [ -d "$dir" ] || fail "artifact directory not found: $dir"

    found=$(find_file "$dir" "$name" "darwin_${ARCH}")
    if [ -z "$found" ]; then
        found=$(find_file "$dir" "$name" "darwin_all")
    fi
    if [ -z "$found" ]; then
        tarball=$(find_file "$dir" "*darwin_${ARCH}.tar.gz" "")
        if [ -z "$tarball" ]; then
            tarball=$(find_file "$dir" "*darwin_all.tar.gz" "")
        fi
        if [ -n "$tarball" ]; then
            extracted="$WORK_ROOT/$(basename "$tarball" .tar.gz)"
            mkdir -p "$extracted"
            tar -xzf "$tarball" -C "$extracted"
            found=$(find_file "$extracted" "$name" "")
        fi
    fi

    [ -n "$found" ] || fail "could not find $name for darwin_${ARCH} under $dir"
    printf '%s\n' "$found"
}

echo "Locating darwin_${ARCH} binaries"
DAEMON_BIN=$(locate_binary "$CLIENT_ARTIFACTS" netbird)
UI_BIN=$(locate_binary "$UI_ARTIFACTS" netbird-ui)
echo "Daemon: $DAEMON_BIN"
echo "UI:     $UI_BIN"

APP_ROOT="$WORK_ROOT/pkgroot"
APP_DIR="$APP_ROOT/Applications/NetBird.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

install -m 0755 "$DAEMON_BIN" "$APP_DIR/Contents/MacOS/netbird"
install -m 0755 "$UI_BIN" "$APP_DIR/Contents/MacOS/netbird-ui"
cp client/ui/build/darwin/Info.plist "$APP_DIR/Contents/Info.plist"
cp client/ui/build/darwin/icons.icns "$APP_DIR/Contents/Resources/icons.icns"
cp LICENSE "$APP_DIR/Contents/Resources/LICENSE"
mkdir -p "$APP_DIR/Contents/Resources/LICENSES"
cp LICENSES/BSD-3-Clause.txt "$APP_DIR/Contents/Resources/LICENSES/BSD-3-Clause.txt"

PLIST_BUDDY=/usr/libexec/PlistBuddy
[ -x "$PLIST_BUDDY" ] || fail "$PLIST_BUDDY not found"

set_plist_string() {
    local key=$1 value=$2
    "$PLIST_BUDDY" -c "Set :$key $value" "$APP_DIR/Contents/Info.plist" 2>/dev/null ||
        "$PLIST_BUDDY" -c "Add :$key string $value" "$APP_DIR/Contents/Info.plist"
}

set_plist_string CFBundleShortVersionString "$BASE_VERSION"
set_plist_string CFBundleVersion "$BASE_VERSION"
set_plist_string CFBundleGetInfoString "$VERSION"
"$PLIST_BUDDY" -c "Delete :CFBundleIconName" "$APP_DIR/Contents/Info.plist" 2>/dev/null || true

if [ -n "${MACOS_SIGNING_IDENTITY:-}" ]; then
    echo "Signing NetBird.app with $MACOS_SIGNING_IDENTITY"
    codesign --force --deep --options runtime --timestamp \
        --sign "$MACOS_SIGNING_IDENTITY" "$APP_DIR" || fail "codesign failed"
else
    echo "::warning::MACOS_SIGNING_IDENTITY is not set; ad-hoc signing NetBird.app"
    codesign --force --deep --sign - "$APP_DIR" || fail "ad-hoc codesign failed"
fi
codesign --verify --deep --strict "$APP_DIR" || fail "codesign verification failed"

chmod +x release_files/darwin_pkg/preinstall release_files/darwin_pkg/postinstall
mkdir -p "$OUTPUT_DIR"

PKG_PATH="$OUTPUT_DIR/netbird_${VERSION}_darwin_${ARCH}.pkg"
rm -f "$PKG_PATH"

PKGBUILD_ARGS=(
    --root "$APP_ROOT"
    --scripts release_files/darwin_pkg
    --identifier io.netbird.client
    --version "$BUNDLE_VERSION"
    --install-location /
)
if [ -n "${MACOS_INSTALLER_SIGNING_IDENTITY:-}" ]; then
    PKGBUILD_ARGS+=(--sign "$MACOS_INSTALLER_SIGNING_IDENTITY")
else
    echo "::warning::MACOS_INSTALLER_SIGNING_IDENTITY is not set; building an unsigned pkg"
fi

echo "Building $PKG_PATH"
pkgbuild "${PKGBUILD_ARGS[@]}" "$PKG_PATH" || fail "pkgbuild failed"

if [ -n "${MACOS_NOTARY_KEYCHAIN_PROFILE:-}" ]; then
    if [ -n "${MACOS_SIGNING_IDENTITY:-}" ] && [ -n "${MACOS_INSTALLER_SIGNING_IDENTITY:-}" ]; then
        echo "Submitting $PKG_PATH for notarization"
        xcrun notarytool submit --keychain-profile "$MACOS_NOTARY_KEYCHAIN_PROFILE" \
            --wait "$PKG_PATH" || fail "notarization failed"
        echo "Stapling notarization ticket to $PKG_PATH"
        xcrun stapler staple -v "$PKG_PATH" || fail "notarization ticket stapling failed"
    else
        echo "::warning::Skipping notarization: notary profile is set but the app and installer identities are not both set"
    fi
fi

echo "Created $PKG_PATH"
