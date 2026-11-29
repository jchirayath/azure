#!/usr/bin/env bash
# =============================================================================
# platform/move-secrets.sh — copy Key Vault secrets between vaults, verified.
#
#   ./move-secrets.sh <from-vault> <to-vault> name [name...]          # copy
#   DELETE_SOURCE=true ./move-secrets.sh <from> <to> name [name...]   # copy, then soft-delete the source
#
# Values never reach the terminal, a command line or a log: each value is
# fetched as JSON into a 0600 file in a 0700 temp dir, written with
# `az keyvault secret set --file`, read back from the destination, and compared
# by SHA-256 (only "match"/"MISMATCH" is printed). Content type and tags are
# kept. A destination secret that already exists with a DIFFERENT value is
# left alone and reported (never overwritten). The source is soft-deleted
# (recoverable for the vault's retention) only with DELETE_SOURCE=true and
# only after its copy verified.
# =============================================================================
set -euo pipefail
[[ $# -ge 3 ]] || { sed -n '4,6p' "$0"; exit 2; }
FROM="$1"; TO="$2"; shift 2
T="$(mktemp -d)"; chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
umask 077
rc=0

val_hash() {   # val_hash <vault> <name> -> sha256 of the exact value, or "" if absent
  az keyvault secret show --vault-name "$1" -n "$2" -o json 2>/dev/null > "$T/h.json" || { echo ""; return; }
  python3 -I -c 'import json,sys,hashlib;print(hashlib.sha256(json.load(open(sys.argv[1]))["value"].encode()).hexdigest())' "$T/h.json"
  rm -f "$T/h.json"
}

for n in "$@"; do
  src="$(val_hash "$FROM" "$n")"
  [[ -n "$src" ]] || { echo "  SKIP   $n: not in $FROM"; rc=1; continue; }
  dst="$(val_hash "$TO" "$n")"
  if [[ -n "$dst" && "$dst" != "$src" ]]; then
    echo "  KEEP   $n: $TO already has a DIFFERENT value — not overwritten, decide by hand"; rc=1; continue
  fi
  if [[ -z "$dst" ]]; then
    az keyvault secret show --vault-name "$FROM" -n "$n" -o json > "$T/s.json"
    python3 -I - "$T/s.json" "$T/v" "$T/meta" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
open(sys.argv[2], "w", newline="").write(s["value"])
ct = s.get("contentType") or ""
tags = " ".join(f"{k}={v}" for k, v in (s.get("tags") or {}).items())
open(sys.argv[3], "w").write(ct + "\n" + tags + "\n")
EOF
    ct="$(sed -n 1p "$T/meta")"; tags="$(sed -n 2p "$T/meta")"
    args=(--vault-name "$TO" -n "$n" --file "$T/v" --encoding utf-8 -o none)
    [[ -n "$ct" ]] && args+=(--content-type "$ct")
    # shellcheck disable=SC2206
    [[ -n "$tags" ]] && args+=(--tags $tags)
    az keyvault secret set "${args[@]}"
    rm -f "$T/s.json" "$T/v" "$T/meta"
    dst="$(val_hash "$TO" "$n")"
  fi
  if [[ "$dst" == "$src" ]]; then
    echo "  match  $n -> $TO"
    if [[ "${DELETE_SOURCE:-false}" == "true" ]]; then
      az keyvault secret delete --vault-name "$FROM" -n "$n" -o none && echo "         soft-deleted from $FROM"
    fi
  else
    echo "  MISMATCH $n: copy in $TO does not match $FROM"; rc=1
  fi
done
exit $rc
