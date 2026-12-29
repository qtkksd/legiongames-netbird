#!/bin/sh
# Build Linux .deb and .rpm packages from already-built client binaries.
#
# POSIX sh (runs inside golang:1.26-alpine in Jenkins). Uses nfpm:
#   NFPM_BIN (default: /ci-cache/bin/nfpm, then nfpm from PATH)
#
# Usage: netbird_linux_packages.sh <artifacts_root> <version>
# Expects <artifacts_root>/linux/{amd64,arm64}/netbird.bin and writes
# <artifacts_root>/linux/{amd64,arm64}/netbird.{deb,rpm}.
set -eu

artifacts_root="${1:?usage: $0 <artifacts_root> <version>}"
version="${2:?usage: $0 <artifacts_root> <version>}"
artifacts_root=$(cd "$artifacts_root" && pwd)
repo_root=$(cd "$(dirname "$0")/../.." && pwd)

nfpm="${NFPM_BIN:-}"
if [ -z "$nfpm" ]; then
  if [ -x /ci-cache/bin/nfpm ]; then
    nfpm=/ci-cache/bin/nfpm
  elif command -v nfpm >/dev/null 2>&1; then
    nfpm=$(command -v nfpm)
  else
    echo "ERROR: nfpm binary not found (set NFPM_BIN or install /ci-cache/bin/nfpm)" >&2
    exit 1
  fi
fi

# Reuse the repository's existing maintainer string (never hardcode identity here).
maintainer=$(sed -n 's/^[[:space:]]*-[[:space:]]*maintainer:[[:space:]]*//p' "$repo_root/.goreleaser.yaml" \
  | head -n 1 | sed 's/^"//; s/"$//; s/^'"'"'//; s/'"'"'$//')
[ -n "$maintainer" ] || maintainer="NetBird"

# RPM EVR must match nfpm's semver rendering: prerelease "0.79.0-awg.18"
# becomes "0.79.0~awg.18-1".
v="${version%%+*}"
case "$v" in
  *-*)
    core="${v%%-*}"
    pre="${v#*-}"
    pre=$(printf '%s' "$pre" | tr '-' '_')
    evr="${core}~${pre}-1"
    ;;
  *)
    evr="${v}-1"
    ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/deb.yaml" <<EOF
name: netbird
arch: ARCH
platform: linux
version: "$version"
version_schema: semver
section: net
priority: optional
maintainer: "$maintainer"
description: "NetBird client with AmneziaWG support for censored networks"
vendor: "NetBird GmbH"
homepage: "https://netbird.io"
license: "BSD-3-Clause"
contents:
  - src: BINARY
    dst: /usr/bin/netbird
    file_info:
      mode: 0755
scripts:
  postinstall: $repo_root/release_files/post_install.sh
  preremove: $repo_root/release_files/pre_remove.sh
EOF

cat > "$work/rpm.yaml" <<EOF
name: netbird
arch: ARCH
platform: linux
version: "$version"
version_schema: semver
section: net
priority: optional
maintainer: "$maintainer"
description: "NetBird client with AmneziaWG support for censored networks"
vendor: "NetBird GmbH"
homepage: "https://netbird.io"
license: "BSD-3-Clause"
depends:
  - ca-certificates
recommends:
  - netbird-selinux
provides:
  - "netbird(PROVIDES_ARCH) = $evr"
contents:
  - src: BINARY
    dst: /usr/bin/netbird
    file_info:
      mode: 0755
  - src: $repo_root/LICENSE
    dst: /usr/share/licenses/netbird/LICENSE
    type: license
  - src: $repo_root/README.md
    dst: /usr/share/doc/netbird/README.md
    type: doc
  - src: $repo_root/release_files/netbird.sysconfig
    dst: /etc/sysconfig/netbird
    type: config|noreplace
    file_info:
      mode: 0600
scripts:
  postinstall: $repo_root/release_files/post_install.sh
  preremove: $repo_root/release_files/pre_remove.sh
EOF

for arch in amd64 arm64; do
  bin="$artifacts_root/linux/$arch/netbird.bin"
  [ -s "$bin" ] || { echo "ERROR: missing Linux binary $bin" >&2; exit 1; }
  case "$arch" in
    amd64) provides_arch="x86-64" ;;
    arm64) provides_arch="aarch-64" ;;
    *) echo "ERROR: unsupported arch $arch" >&2; exit 1 ;;
  esac

  sed -e "s|ARCH|$arch|g" -e "s|BINARY|$bin|g" "$work/deb.yaml" > "$work/deb-$arch.yaml"
  sed -e "s|ARCH|$arch|g" -e "s|BINARY|$bin|g" -e "s|PROVIDES_ARCH|$provides_arch|g" \
    "$work/rpm.yaml" > "$work/rpm-$arch.yaml"

  outdir="$artifacts_root/linux/$arch"
  rm -f "$outdir/netbird.deb" "$outdir/netbird.rpm"
  echo "Packaging netbird ${version} linux/${arch} (.deb, .rpm)..."
  "$nfpm" package --config "$work/deb-$arch.yaml" --target "$outdir/netbird.deb"
  "$nfpm" package --config "$work/rpm-$arch.yaml" --target "$outdir/netbird.rpm"
  [ -s "$outdir/netbird.deb" ] || { echo "ERROR: nfpm did not produce $outdir/netbird.deb" >&2; exit 1; }
  [ -s "$outdir/netbird.rpm" ] || { echo "ERROR: nfpm did not produce $outdir/netbird.rpm" >&2; exit 1; }
  chmod 0644 "$outdir/netbird.deb" "$outdir/netbird.rpm"
done

echo "Built Linux packages for ${version}: amd64 and arm64 .deb/.rpm"
