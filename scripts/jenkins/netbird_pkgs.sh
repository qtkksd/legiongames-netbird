#!/usr/bin/env bash
# Publish/promote/rollback NetBird artifacts under /pkgs/netbird.
#
# Layout:
#   Staging (never touches prod paths):
#     /pkgs/netbird/stg/v<version>/{manifest.json,version,linux/<arch>/netbird.bin(.sig)}
#     /pkgs/netbird/stg/artifact-signatures/tag/v<version>/*.sig
#     /pkgs/netbird/stg/artifact-signatures/keys/*
#     /pkgs/netbird/stg/latest -> v<version>
#   Production:
#     /pkgs/netbird/v<version>/{manifest.json,version,linux/<arch>/netbird.bin(.sig)}
#     /pkgs/netbird/artifact-signatures/tag/v<version>/*.sig
#     /pkgs/netbird/artifact-signatures/keys/*
#     /pkgs/netbird/latest -> v<version>
#
# Manifest schema matches scripts/stage_release_v2.py on the pkgs host
# (version, tag, commit, commit_full, build, channel, min_supported,
# released_at, assets). Existing URLs use https://.../netbird/latest/...
# for production; staging uses https://.../netbird/stg/latest/...
#
# All mutations are staged in temp directories and atomically swapped; the
# rollback trap restores the previous version/signature/key directories and
# latest symlink if any step fails. Production publish/promotion/rollback must
# be called only after Jenkins input approval.
#
# Local Linux builds currently produce signed raw updater binaries for amd64
# and arm64 only. Optional .deb/.rpm/.exe/.msi/.pkg artifacts are included in
# the manifest when present in the version directory (for example if a Windows
# installer was staged separately); the Windows UI build is not part of this
# local Jenkins pipeline (see docs/jenkins.md).
set -euo pipefail

BASE="${NETBIRD_PKGS_BASE:-/pkgs/netbird}"
PUBLIC_BASE="${NETBIRD_PUBLIC_BASE:-https://pkgs.legiongames.ru/netbird}"

log() { printf '%s\n' "$*"; }
die() {
  if [ "${ATOMIC_ACTIVE:-0}" = "1" ]; then atomic_rollback || true; fi
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

sha256_file() { sha256sum "$1" | cut -d' ' -f1; }
size_file() { stat -c %s "$1"; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

normalize_version() {
  local v="${1#v}"
  [ -n "$v" ] || die "version is required"
  printf '%s' "$v"
}

compute_build() {
  local version="$1" fallback="${2:-0}" b
  b=$(printf '%s' "$version" | sed -n 's/.*\.\([0-9][0-9]*\)$/\1/p')
  if [ -z "$b" ]; then
    case "$fallback" in ''|*[!0-9]*) b=0 ;; *) b="$fallback" ;; esac
  fi
  printf '%s' "$b"
}

# ---------------------------------------------------------------------------
# Atomic mutation helpers with rollback on failure
# ---------------------------------------------------------------------------
ATOMIC_ACTIVE=0
ATOMIC_TMPS=()
ATOMIC_DESTS=()
ATOMIC_BAKS=()
ATOMIC_LINK=""
ATOMIC_LINK_HAD=0
ATOMIC_LINK_PREV=""

atomic_reset() {
  ATOMIC_ACTIVE=0
  ATOMIC_TMPS=()
  ATOMIC_DESTS=()
  ATOMIC_BAKS=()
  ATOMIC_LINK=""
  ATOMIC_LINK_HAD=0
  ATOMIC_LINK_PREV=""
}

atomic_rollback() {
  ATOMIC_ACTIVE=0
  local i tmp dest bak
  for tmp in "${ATOMIC_TMPS[@]:-}"; do
    [ -n "${tmp:-}" ] && rm -rf "$tmp" 2>/dev/null || true
  done
  if [ "${#ATOMIC_DESTS[@]}" -gt 0 ]; then
    for ((i=${#ATOMIC_DESTS[@]}-1; i>=0; i--)); do
      dest="${ATOMIC_DESTS[$i]}"
      bak="${ATOMIC_BAKS[$i]}"
      if [ -n "$bak" ] && [ -e "$bak" ]; then
        rm -rf "$dest" 2>/dev/null || true
        mv "$bak" "$dest" 2>/dev/null || true
      else
        rm -rf "$dest" 2>/dev/null || true
      fi
    done
  fi
  if [ -n "$ATOMIC_LINK" ]; then
    if [ "$ATOMIC_LINK_HAD" = "1" ] && [ -n "$ATOMIC_LINK_PREV" ]; then
      set_symlink "$ATOMIC_LINK" "$ATOMIC_LINK_PREV" 2>/dev/null || true
    else
      rm -f "$ATOMIC_LINK" 2>/dev/null || true
    fi
  fi
  ATOMIC_TMPS=()
  ATOMIC_DESTS=()
  ATOMIC_BAKS=()
  ATOMIC_LINK=""
  ATOMIC_LINK_HAD=0
  ATOMIC_LINK_PREV=""
}

atomic_begin() {
  atomic_reset
  ATOMIC_ACTIVE=1
  trap 'atomic_rollback' ERR
}

atomic_track_tmp() {
  ATOMIC_TMPS+=("$@")
}

atomic_swap_dir() {
  local tmp="$1" dest="$2" bak=""
  mkdir -p "$(dirname "$dest")"
  if [ -e "$dest" ]; then
    bak="${dest}.bak.$$"
    rm -rf "$bak"
    mv "$dest" "$bak" || die "failed to back up $dest"
  fi
  ATOMIC_DESTS+=("$dest")
  ATOMIC_BAKS+=("$bak")
  if ! mv "$tmp" "$dest"; then
    die "failed to move $tmp to $dest"
  fi
}

atomic_record_link() {
  local link="$1"
  ATOMIC_LINK="$link"
  if [ -L "$link" ]; then
    ATOMIC_LINK_HAD=1
    ATOMIC_LINK_PREV=$(readlink "$link" || true)
  else
    ATOMIC_LINK_HAD=0
    ATOMIC_LINK_PREV=""
  fi
}

set_symlink() {
  local link="$1" target="$2" dir base tmp
  dir=$(dirname "$link")
  base=$(basename "$link")
  mkdir -p "$dir"
  tmp=".${base}.new.$$"
  ln -sfn "$target" "$dir/$tmp"
  mv -T "$dir/$tmp" "$link"
}

atomic_commit() {
  local i bak
  for ((i=0; i<${#ATOMIC_BAKS[@]}; i++)); do
    bak="${ATOMIC_BAKS[$i]}"
    [ -n "$bak" ] && rm -rf "$bak" 2>/dev/null || true
  done
  ATOMIC_ACTIVE=0
  trap - ERR
  ATOMIC_TMPS=()
  ATOMIC_DESTS=()
  ATOMIC_BAKS=()
  ATOMIC_LINK=""
  ATOMIC_LINK_HAD=0
  ATOMIC_LINK_PREV=""
}

# ---------------------------------------------------------------------------
# Artifact staging & manifest helpers
# ---------------------------------------------------------------------------
copy_signing_keys() {
  local dest="$1" signrepo="$2" f
  [ -n "$signrepo" ] || die "signrepo directory is required (public verification metadata)"
  [ -d "$signrepo" ] || die "signrepo directory not found: $signrepo"
  mkdir -p "$dest"
  for f in artifact-key-pub.pem artifact-key-pub.pem.sig revocation-list.json revocation-list.json.sig; do
    [ -f "$signrepo/$f" ] || die "missing signing metadata $signrepo/$f"
    cp -f "$signrepo/$f" "$dest/$f"
  done
}

# Copy signed Linux artifacts from a build artifacts directory into version dir
# and write compatibility signature aliases into sig_dir.
prepare_linux_artifacts() {
  local artifacts="$1" version_dir="$2" version="$3" sig_dir="$4"
  local arch src out sig
  mkdir -p "$version_dir/linux/amd64" "$version_dir/linux/arm64" "$sig_dir"
  for arch in amd64 arm64; do
    src="$artifacts/linux/$arch/netbird.bin"
    sig="$artifacts/linux/$arch/netbird.bin.sig"
    [ -s "$src" ] || die "missing build artifact $src"
    [ -s "$sig" ] || die "missing artifact signature $sig"
    out="$version_dir/linux/$arch/netbird.bin"
    cp -f "$src" "$out"
    chmod 0755 "$out"
    cp -f "$sig" "$out.sig"
    cp -f "$sig" "$sig_dir/netbird-${arch}.bin.sig"
    cp -f "$sig" "$sig_dir/netbird_${version}_linux_${arch}.bin.sig"
    if [ "$arch" = "amd64" ]; then
      cp -f "$sig" "$sig_dir/netbird.bin.sig"
    fi
    # Optional packages if a caller staged them alongside the binary.
    for ext in deb rpm; do
      if [ -s "$artifacts/linux/$arch/netbird.$ext" ]; then
        cp -f "$artifacts/linux/$arch/netbird.$ext" "$version_dir/linux/$arch/netbird.$ext"
        if [ -s "$artifacts/linux/$arch/netbird.$ext.sig" ]; then
          cp -f "$artifacts/linux/$arch/netbird.$ext.sig" "$version_dir/linux/$arch/netbird.$ext.sig"
          cp -f "$artifacts/linux/$arch/netbird.$ext.sig" "$sig_dir/netbird_${version}_linux_${arch}.${ext}.sig"
        fi
      fi
    done
  done
}

# Write manifest scanning known files. Args:
#   dir version tag commit_short commit_full build channel min_supported url_prefix out
write_manifest_from_dir() {
  local dir="$1" version="$2" tag="$3" cshort="$4" cfull="$5"
  local build="$6" channel="$7" min_supported="$8" url_prefix="$9" out="${10}"
  local assets='{}' ts h sz url
  _add_asset() {
    local key="$1" rel="$2"
    [ -f "$dir/$rel" ] || return 0
    h=$(sha256_file "$dir/$rel")
    sz=$(size_file "$dir/$rel")
    url="${url_prefix}/${rel}"
    assets=$(jq -n --argjson a "$assets" --arg k "$key" --arg url "$url" \
      --arg h "$h" --argjson sz "$sz" \
      '$a + {($k):{url:$url,sha256:$h,size:$sz}}')
  }
  local arch
  for arch in amd64 arm64; do
    _add_asset "linux_${arch}_bin" "linux/${arch}/netbird.bin"
    _add_asset "linux_${arch}_deb" "linux/${arch}/netbird.deb"
    _add_asset "linux_${arch}_rpm" "linux/${arch}/netbird.rpm"
  done
  _add_asset windows_x64 "windows/x64/netbird.exe"
  _add_asset windows_arm64 "windows/arm64/netbird.exe"
  _add_asset windows_x64_installer_exe "windows/x64/netbird_installer_${version}_windows_amd64.exe"
  _add_asset windows_x64_installer_msi "windows/x64/netbird_installer_${version}_windows_amd64.msi"
  _add_asset windows_arm64_installer_exe "windows/arm64/netbird_installer_${version}_windows_arm64.exe"
  _add_asset windows_arm64_installer_msi "windows/arm64/netbird_installer_${version}_windows_arm64.msi"
  _add_asset macos_amd64_tar "macos/amd64/netbird.tar.gz"
  _add_asset macos_arm64_tar "macos/arm64/netbird.tar.gz"
  _add_asset macos_arm64_pkg "macos/arm64/netbird_${version}_darwin_arm64.pkg"
  ts=$(now_iso)
  jq -n --arg version "$version" --arg tag "$tag" --arg commit "$cshort" \
    --arg commit_full "$cfull" --argjson build "$build" --arg channel "$channel" \
    --arg min_supported "$min_supported" --arg released_at "$ts" \
    --argjson assets "$assets" \
    '{version:$version,tag:$tag,commit:$commit,commit_full:$commit_full,
      build:$build,channel:$channel,min_supported:$min_supported,
      released_at:$released_at,assets:$assets}' > "$out"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_stage_stg() {
  local artifacts="${1:?artifacts dir required}"
  local version tag cshort cfull build min_supported="${6:-0.0.0}" signrepo="${7:-}"
  version=$(normalize_version "${2:?version required}")
  cshort="${3:?commit short required}"
  cfull="${4:?commit full required}"
  build=$(compute_build "$version" "${5:-0}")
  tag="v$version"
  local root="$BASE/stg"
  local dest_ver="$root/$tag"
  local dest_sig="$root/artifact-signatures/tag/$tag"
  local dest_keys="$root/artifact-signatures/keys"
  local tmp_ver="${dest_ver}.tmp.$$"
  local tmp_sig="${dest_sig}.tmp.$$"
  local tmp_keys="${dest_keys}.tmp.$$"

  atomic_begin
  atomic_track_tmp "$tmp_ver" "$tmp_sig" "$tmp_keys"
  rm -rf "$tmp_ver" "$tmp_sig" "$tmp_keys"
  mkdir -p "$tmp_ver" "$tmp_sig" "$tmp_keys"
  prepare_linux_artifacts "$artifacts" "$tmp_ver" "$version" "$tmp_sig"
  copy_signing_keys "$tmp_keys" "$signrepo"
  write_manifest_from_dir "$tmp_ver" "$version" "$tag" "$cshort" "$cfull" "$build" \
    "staging" "$min_supported" "${PUBLIC_BASE}/stg/latest" "$tmp_ver/manifest.json"
  printf '%s\n' "$version" > "$tmp_ver/version"

  atomic_swap_dir "$tmp_ver" "$dest_ver"
  atomic_swap_dir "$tmp_sig" "$dest_sig"
  atomic_swap_dir "$tmp_keys" "$dest_keys"
  atomic_record_link "$root/latest"
  set_symlink "$root/latest" "$tag" || die "failed to update staging latest symlink"
  atomic_commit
  log "Staged NetBird staging release ${tag} at ${dest_ver}"
  log "Staging latest -> ${tag}"
}

# Promote an already-staged release from /pkgs/netbird/stg/v<version> to prod.
cmd_promote_prod() {
  local version tag
  version=$(normalize_version "${1:?version required}")
  tag="v$version"
  local min_override="${2:-}"
  local signrepo="${3:-}"
  local src="$BASE/stg/$tag"
  [ -f "$src/manifest.json" ] || die "staged manifest not found: $src/manifest.json"
  [ -f "$src/version" ] || die "staged version file not found: $src/version"
  [ -s "$src/linux/amd64/netbird.bin" ] || die "missing staged linux/amd64/netbird.bin"
  [ -s "$src/linux/amd64/netbird.bin.sig" ] || die "missing staged linux/amd64/netbird.bin.sig"
  [ -s "$src/linux/arm64/netbird.bin" ] || die "missing staged linux/arm64/netbird.bin"
  [ -s "$src/linux/arm64/netbird.bin.sig" ] || die "missing staged linux/arm64/netbird.bin.sig"
  local cshort cfull build min_supported
  cshort=$(jq -r '.commit // ""' "$src/manifest.json")
  cfull=$(jq -r '.commit_full // ""' "$src/manifest.json")
  build=$(jq -r '.build // 0' "$src/manifest.json")
  case "$build" in ''|*[!0-9]*) build=$(compute_build "$version" 0) ;; esac
  min_supported="${min_override:-$(jq -r '.min_supported // "0.0.0"' "$src/manifest.json")}"
  [ -n "$cshort" ] && [ -n "$cfull" ] || die "staged manifest missing commit metadata"

  local dest_ver="$BASE/$tag"
  local dest_sig="$BASE/artifact-signatures/tag/$tag"
  local dest_keys="$BASE/artifact-signatures/keys"
  local tmp_ver="${dest_ver}.tmp.$$"
  local tmp_sig="${dest_sig}.tmp.$$"
  local tmp_keys="${dest_keys}.tmp.$$"

  atomic_begin
  atomic_track_tmp "$tmp_ver" "$tmp_sig" "$tmp_keys"
  rm -rf "$tmp_ver" "$tmp_sig" "$tmp_keys"
  mkdir -p "$tmp_ver" "$tmp_sig" "$tmp_keys"

  # Preserve any non-Linux assets already present in the target version (e.g.
  # Windows artifacts staged manually), then overlay the signed staging files.
  if [ -d "$dest_ver" ]; then
    cp -a "$dest_ver/." "$tmp_ver/"
    rm -f "$tmp_ver/manifest.json" "$tmp_ver/version"
  fi
  if [ -d "$dest_sig" ]; then
    cp -a "$dest_sig/." "$tmp_sig/"
  fi
  local d base
  for d in "$src"/*; do
    [ -e "$d" ] || continue
    base=$(basename "$d")
    case "$base" in
      manifest.json|version) continue ;;
    esac
    rm -rf "$tmp_ver/$base"
    cp -a "$d" "$tmp_ver/$base"
  done
  # Rebuild compatibility signature aliases from the signed binaries.
  local arch sig
  for arch in amd64 arm64; do
    sig="$tmp_ver/linux/$arch/netbird.bin.sig"
    [ -s "$sig" ] || die "missing staged signature for linux/$arch"
    cp -f "$sig" "$tmp_sig/netbird-${arch}.bin.sig"
    cp -f "$sig" "$tmp_sig/netbird_${version}_linux_${arch}.bin.sig"
    if [ "$arch" = "amd64" ]; then
      cp -f "$sig" "$tmp_sig/netbird.bin.sig"
    fi
    for ext in deb rpm; do
      if [ -s "$tmp_ver/linux/$arch/netbird.$ext.sig" ]; then
        cp -f "$tmp_ver/linux/$arch/netbird.$ext.sig" "$tmp_sig/netbird_${version}_linux_${arch}.${ext}.sig"
      fi
    done
  done
  copy_signing_keys "$tmp_keys" "$signrepo"
  write_manifest_from_dir "$tmp_ver" "$version" "$tag" "$cshort" "$cfull" "$build" \
    "prerelease" "$min_supported" "${PUBLIC_BASE}/latest" "$tmp_ver/manifest.json"
  printf '%s\n' "$version" > "$tmp_ver/version"

  atomic_swap_dir "$tmp_ver" "$dest_ver"
  atomic_swap_dir "$tmp_sig" "$dest_sig"
  atomic_swap_dir "$tmp_keys" "$dest_keys"
  atomic_record_link "$BASE/latest"
  set_symlink "$BASE/latest" "$tag" || die "failed to update production latest symlink"
  atomic_commit
  log "Published NetBird production ${tag} (commit ${cshort}) to ${dest_ver}"
  log "Production latest -> ${tag}"
}

# Direct production publish from workspace artifacts (used by a -prod job).
cmd_publish_prod() {
  local artifacts="${1:?artifacts dir required}"
  local version tag cshort cfull build min_supported="${6:-0.0.0}" signrepo="${7:-}"
  version=$(normalize_version "${2:?version required}")
  cshort="${3:?commit short required}"
  cfull="${4:?commit full required}"
  build=$(compute_build "$version" "${5:-0}")
  tag="v$version"
  local dest_ver="$BASE/$tag"
  local dest_sig="$BASE/artifact-signatures/tag/$tag"
  local dest_keys="$BASE/artifact-signatures/keys"
  local tmp_ver="${dest_ver}.tmp.$$"
  local tmp_sig="${dest_sig}.tmp.$$"
  local tmp_keys="${dest_keys}.tmp.$$"

  atomic_begin
  atomic_track_tmp "$tmp_ver" "$tmp_sig" "$tmp_keys"
  rm -rf "$tmp_ver" "$tmp_sig" "$tmp_keys"
  mkdir -p "$tmp_ver" "$tmp_sig" "$tmp_keys"
  prepare_linux_artifacts "$artifacts" "$tmp_ver" "$version" "$tmp_sig"
  copy_signing_keys "$tmp_keys" "$signrepo"
  write_manifest_from_dir "$tmp_ver" "$version" "$tag" "$cshort" "$cfull" "$build" \
    "prerelease" "$min_supported" "${PUBLIC_BASE}/latest" "$tmp_ver/manifest.json"
  printf '%s\n' "$version" > "$tmp_ver/version"

  atomic_swap_dir "$tmp_ver" "$dest_ver"
  atomic_swap_dir "$tmp_sig" "$dest_sig"
  atomic_swap_dir "$tmp_keys" "$dest_keys"
  atomic_record_link "$BASE/latest"
  set_symlink "$BASE/latest" "$tag" || die "failed to update production latest symlink"
  atomic_commit
  log "Published NetBird production ${tag} (commit ${cshort}) to ${dest_ver}"
  log "Production latest -> ${tag}"
}

cmd_staged_info() {
  local version tag src
  version=$(normalize_version "${1:?version required}")
  tag="v$version"
  src="$BASE/stg/$tag"
  [ -f "$src/manifest.json" ] || die "staged manifest not found: $src/manifest.json"
  [ -s "$src/linux/amd64/netbird.bin.sig" ] || die "staged amd64 binary/signature missing"
  [ -s "$src/linux/arm64/netbird.bin.sig" ] || die "staged arm64 binary/signature missing"
  local cshort cfull build min_supported
  cshort=$(jq -r '.commit // ""' "$src/manifest.json")
  cfull=$(jq -r '.commit_full // ""' "$src/manifest.json")
  build=$(jq -r '.build // 0' "$src/manifest.json")
  min_supported=$(jq -r '.min_supported // "0.0.0"' "$src/manifest.json")
  printf '%s|%s|%s|%s|%s|%s\n' "$version" "$tag" "$cshort" "$cfull" "$build" "$min_supported"
}

validate_rollback_target() {
  local version tag dest
  version=$(normalize_version "${1:?version required}")
  tag="v$version"
  dest="$BASE/$tag"
  [ -f "$dest/manifest.json" ] || die "target manifest not found: $dest/manifest.json"
  [ -f "$dest/version" ] || die "target version file not found: $dest/version"
  local verfile mver mtag
  verfile=$(cat "$dest/version")
  mver=$(jq -r '.version // ""' "$dest/manifest.json")
  mtag=$(jq -r '.tag // ""' "$dest/manifest.json")
  [ "$verfile" = "$version" ] || die "target version file ($verfile) does not match $version"
  [ "$mver" = "$version" ] || die "target manifest version ($mver) does not match $version"
  [ "$mtag" = "$tag" ] || die "target manifest tag ($mtag) does not match $tag"

  local key rel sha size actual_sha actual_size url
  while IFS=$'\t' read -r key url sha size; do
    [ -n "${url:-}" ] || continue
    rel="${url#*/latest/}"
    [ "$rel" != "$url" ] || rel="${url##*/}"
    [ -f "$dest/$rel" ] || die "target asset missing: $dest/$rel"
    actual_sha=$(sha256_file "$dest/$rel")
    actual_size=$(size_file "$dest/$rel")
    [ "$actual_sha" = "$sha" ] || die "target asset sha256 mismatch: $dest/$rel"
    [ "$actual_size" = "$size" ] || die "target asset size mismatch: $dest/$rel"
  done < <(jq -r '.assets | to_entries[] | [.key, .value.url, .value.sha256, (.value.size|tostring)] | @tsv' "$dest/manifest.json")

  # Verify each Linux updater binary has a signature next to it and an alias
  # under artifact-signatures/tag/v<version>/.
  local arch
  for arch in amd64 arm64; do
    if [ -f "$dest/linux/$arch/netbird.bin" ]; then
      [ -s "$dest/linux/$arch/netbird.bin.sig" ] || die "target signature missing: $dest/linux/$arch/netbird.bin.sig"
      [ -s "$BASE/artifact-signatures/tag/$tag/netbird-${arch}.bin.sig" ] || die "target signature alias missing for $arch in artifact-signatures/tag/$tag"
    fi
  done

  local link="$BASE/latest" previous=""
  if [ -L "$link" ]; then previous=$(readlink "$link" || true); fi
  printf '%s|%s\n' "$previous" "$tag"
}

cmd_validate_rollback() {
  local result previous target
  result=$(validate_rollback_target "${1:?version required}")
  IFS='|' read -r previous target <<< "$result"
  log "current latest: ${previous:-<none>}"
  log "rollback target: ${target}"
}

cmd_rollback() {
  local result previous target
  result=$(validate_rollback_target "${1:?version required}")
  IFS='|' read -r previous target <<< "$result"
  local link="$BASE/latest"
  if [ "$previous" = "$target" ]; then
    log "NetBird latest already points to $target; nothing to do"
    return 0
  fi
  atomic_begin
  atomic_record_link "$link"
  set_symlink "$link" "$target" || die "failed to update latest symlink"
  atomic_commit
  log "Rolled back NetBird latest: ${previous:-<none>} -> ${target}"
}

usage() {
  cat >&2 <<EOF
Usage:
  $0 stage-stg <artifacts_dir> <version> <commit_short> <commit_full> [build] [min_supported] <signrepo_dir>
  $0 publish-prod <artifacts_dir> <version> <commit_short> <commit_full> [build] [min_supported] <signrepo_dir>
  $0 staged-info <version>
  $0 promote-prod <version> [min_supported] <signrepo_dir>
  $0 validate-rollback <version>
  $0 rollback <version>
Environment:
  NETBIRD_PKGS_BASE (default /pkgs/netbird)
  NETBIRD_PUBLIC_BASE (default https://pkgs.legiongames.ru/netbird)
EOF
}

main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
    stage-stg) cmd_stage_stg "$@" ;;
    publish-prod) cmd_publish_prod "$@" ;;
    staged-info) cmd_staged_info "$@" ;;
    promote-prod) cmd_promote_prod "$@" ;;
    validate-rollback) cmd_validate_rollback "$@" ;;
    rollback) cmd_rollback "$@" ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
