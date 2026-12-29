#!/usr/bin/env bash
# Fetch the NetBird artifact signing key from OpenBao into a mode-600 file.
# Uses the Jenkins controller `bao-get` helper and never prints secret values.
#
# Usage: netbird_secret.sh <stg|prod> <output-file>
#
# OpenBao KV v2 paths use separate mounts:
#   stg  -> mount stg, path netbird
#   prod -> mount prod, path netbird
# Override with:
#   NETBIRD_OPENBAO_MOUNT_STG / NETBIRD_OPENBAO_MOUNT_PROD
#   NETBIRD_OPENBAO_PATH_STG / NETBIRD_OPENBAO_PATH_PROD
#   NETBIRD_OPENBAO_FIELD (default: discover from secret key names)
set -euo pipefail

channel="${1:?usage: $0 <stg|prod> <output-file>}"
out="${2:?usage: $0 <stg|prod> <output-file>}"

case "$channel" in
  stg)
    mount="${NETBIRD_OPENBAO_MOUNT_STG:-stg}"
    path="${NETBIRD_OPENBAO_PATH_STG:-netbird}"
    ;;
  prod)
    mount="${NETBIRD_OPENBAO_MOUNT_PROD:-prod}"
    path="${NETBIRD_OPENBAO_PATH_PROD:-netbird}"
    ;;
  *)
    echo "ERROR: invalid channel '$channel' (expected stg or prod)" >&2
    exit 2
    ;;
esac

field="${NETBIRD_OPENBAO_FIELD:-}"
if [ -z "$field" ]; then
  keys=$(OPENBAO_MOUNT_POINT="$mount" bao-get --keys "$path") || {
    echo "ERROR: could not read OpenBao secret key names at '$mount/$path'" >&2
    exit 1
  }
  for cand in ARTIFACT_PRIVATE_GIT_KEY artifact_private_key ARTIFACT_PRIVATE_KEY NETBIRD_ARTIFACT_SIGNING_KEY NB_ARTIFACT_PRIV_KEY \
              artifact-private-key private_key private_key_pem signing_key signing_key_pem signing-key \
              artifact_signing_key artifact-signing-key key value; do
    if printf '%s\n' "$keys" | grep -qx "$cand"; then
      field="$cand"
      break
    fi
  done
  if [ -z "$field" ]; then
    # Fall back to a single private/signing-looking key name (never a public key).
    matches=$(printf '%s\n' "$keys" | grep -Ei '(priv|sign)' | grep -Eiv '(pub|public)' || true)
    count=$(printf '%s\n' "$matches" | grep -c . || true)
    if [ "$count" -eq 1 ]; then
      field=$(printf '%s\n' "$matches" | head -n 1)
    elif [ "$count" -eq 0 ]; then
      key_count=$(printf '%s\n' "$keys" | grep -c . || true)
      if [ "$key_count" -eq 1 ]; then
        field=$(printf '%s\n' "$keys" | head -n 1)
      fi
    fi
    if [ -z "$field" ]; then
      echo "ERROR: could not choose a signing key field at '$path'; available keys: $(printf '%s' "$keys" | tr '\n' ' ')" >&2
      exit 1
    fi
  fi
fi

value=$(OPENBAO_MOUNT_POINT="$mount" bao-get "$path" "$field") || {
  echo "ERROR: could not read OpenBao field '$field' at '$mount/$path'" >&2
  exit 1
}
if [ -z "$value" ]; then
  echo "ERROR: OpenBao field '$field' at '$mount/$path' is empty" >&2
  exit 1
fi

umask 077
printf '%s\n' "$value" > "$out"
chmod 0600 "$out"
echo "Fetched NetBird signing key from OpenBao path '$path' field '$field' (value not printed)"
