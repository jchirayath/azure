#!/usr/bin/env bash
# =============================================================================
# remotehound.sh — enrol the current AVD session host in RemoteHound, unattended.
#
#   ./remotehound.sh              # the host found in rg-avd (prefix SH_PREFIX)
#   ./remotehound.sh avdh2ad6b0   # a specific host
#
# For a host that is already running. New hosts enrol during the deployment
# (infra/sessionhost.bicep); deploy.sh calls this only when that did not work.
#
# The provisioning code is read from Key Vault ($KEY_VAULT_NAME / $RH_SECRET_NAME) and
# must not reach the host in clear: Windows logs PowerShell's command line, PROTECTED
# run-command parameters included, where every signed-in user can read it. So the host
# first makes a one-time key (remotehound-key.ps1), the code is encrypted to it here, and
# remotehound-enrol.ps1 decrypts it and deletes the key. The code is never on a command
# line here either (ps), and both run commands are deleted afterwards.
#
# Exit: 0 enrolled or skipped (no secret), 2 enrolled but not online yet, 1 failed.
# Never prints the code; do not run it with `bash -x`.
# =============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source ./config.sh
log() { printf '\033[0;34m==>\033[0m %s\n' "$*"; }
ok()  { printf '\033[0;32m  \xe2\x9c\x93\033[0m %s\n' "$*"; }
warn(){ printf '\033[0;33m  ! %s\033[0m\n' "$*" >&2; }
command -v jq >/dev/null || { warn "jq not found (needed to build the run-command body)"; exit 1; }
command -v openssl >/dev/null || { warn "openssl not found (needed to encrypt the code)"; exit 1; }
az account set --subscription "$AZURE_SUBSCRIPTION" || exit 1

HOST="${1:-$(az vm list -g "$AVD_RG" --query "[?starts_with(name,'${SH_PREFIX}')].name | [0]" -o tsv)}"
[[ -n "$HOST" ]] || { warn "no session host in $AVD_RG"; exit 1; }

# ---- The code, from AVD's own vault. Absent => skip (never fail the deploy). ---
RH_CODE="$(az keyvault secret show --vault-name "$KEY_VAULT_NAME" --name "$RH_SECRET_NAME" \
  --query value -o tsv 2>/dev/null)" || RH_CODE=""
if [[ -z "$RH_CODE" ]]; then
  log "RemoteHound: no secret $RH_SECRET_NAME in $KEY_VAULT_NAME (or no read access) — skipping enrolment."
  exit 0
fi
if [[ ! "$RH_CODE" =~ ^rhp_[a-hjkmnp-z2-9]{32}$ ]]; then
  unset RH_CODE
  warn "RemoteHound: $KEY_VAULT_NAME/$RH_SECRET_NAME is not a provisioning code (rhp_ + 32 characters) — skipping."
  exit 1
fi

RC_NAME="rh-enrol"
KEY_NAME="rh-enrol-key"
umask 077
TMP="$(mktemp -d)"
cleanup() {
  unset RH_CODE
  rm -rf "$TMP"
  az vm run-command delete -g "$AVD_RG" --vm-name "$HOST" -n "$RC_NAME" --yes -o none 2>/dev/null || true
  az vm run-command delete -g "$AVD_RG" --vm-name "$HOST" -n "$KEY_NAME" --yes -o none 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---- Running host, idle auto-stop held (same reason as software.sh) ----------
VM_ID="$(az vm show -g "$AVD_RG" -n "$HOST" --query id -o tsv)" || exit 1
LOC="$(az vm show -g "$AVD_RG" -n "$HOST" --query location -o tsv)" || exit 1
az tag update --resource-id "$VM_ID" --operation Merge \
  --tags "avdIdleSince=$(( $(date +%s) + 1800 ))" -o none 2>/dev/null \
  || warn "could not hold the idle auto-stop"
az vm start -g "$AVD_RG" -n "$HOST" -o none || { warn "could not start $HOST"; exit 1; }

# ---- Run commands ------------------------------------------------------------
# The PUT returns while the command is still Pending, so poll its instance view.
# ARM GET with $expand, not `az vm run-command show` (az 2.84 rejects -n there,
# which left the state empty and reported a successful enrolment as failed).
run_on_host() {  # name, body file -> sets IV and ST
  local url="https://management.azure.com${VM_ID}/runCommands/$1?api-version=2023-09-01"
  IV=""; ST=""
  az rest --method put --url "$url" --body "@$2" -o none || return 1
  for _ in $(seq 1 90); do   # up to 15 min
    IV="$(az rest --method get --url "$url&\$expand=instanceView" --query 'properties.instanceView' -o json 2>/dev/null)" || IV=""
    ST="$(printf '%s' "$IV" | jq -r '.executionState // empty' 2>/dev/null)"
    case "$ST" in Succeeded|Failed|TimedOut|Canceled) return 0 ;; esac
    sleep 10
  done
}

# An rh-enrol left by the deployment has the same name: start clean.
az vm run-command delete -g "$AVD_RG" --vm-name "$HOST" -n "$RC_NAME" --yes -o none 2>/dev/null || true
log "RemoteHound: asking $HOST for a one-time key..."
jq -n --rawfile script remotehound-key.ps1 --arg loc "$LOC" '{ location: $loc, properties: {
  source: { script: $script }, asyncExecution: false, timeoutInSeconds: 300 } }' > "$TMP/key.json" || exit 1
run_on_host "$KEY_NAME" "$TMP/key.json" || { warn "RemoteHound: could not create the run command on $HOST"; exit 1; }
read -r _ THUMB CERT < <(printf '%s' "$IV" | jq -r '.output // empty' | tr -d '\r' | grep '^CERT ')
[[ "${THUMB:-}" =~ ^[0-9A-F]{40}$ && -n "${CERT:-}" ]] || {
  printf '%s' "$IV" | jq -r '.error // empty' 2>/dev/null | head -5
  warn "RemoteHound: $HOST did not return a key (state ${ST:-unknown})"; exit 1; }
{ echo "-----BEGIN CERTIFICATE-----"; printf '%s\n' "$CERT" | fold -w 64; echo "-----END CERTIFICATE-----"; } > "$TMP/host.pem"
ENC="$(printf '%s' "$RH_CODE" | openssl pkeyutl -encrypt -certin -inkey "$TMP/host.pem" \
  -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 | openssl base64 -A)"
unset RH_CODE
[[ ${#ENC} -eq 344 ]] || { warn "RemoteHound: could not encrypt the code"; exit 1; }

log "RemoteHound: enrolling $HOST via $RH_SERVER_URL (code encrypted to the host's key)..."
jq -n --rawfile script remotehound-enrol.ps1 --arg loc "$LOC" --arg server "$RH_SERVER_URL" --arg enc "$ENC" --arg thumb "$THUMB" '{
  location: $loc,
  properties: {
    source: { script: $script },
    parameters: [ { name: "RhServer", value: $server }, { name: "RhCodeEnc", value: $enc }, { name: "RhCertThumb", value: $thumb } ],
    asyncExecution: false,
    timeoutInSeconds: 900,
    treatFailureAsDeploymentFailure: false
  }
}' > "$TMP/body.json" || exit 1
run_on_host "$RC_NAME" "$TMP/body.json" || { warn "RemoteHound: could not create the run command on $HOST"; exit 1; }
RC="$(printf '%s' "$IV" | jq -r '.exitCode // empty' 2>/dev/null)"
# The script never prints the code; drop any line that looks like one regardless.
printf '%s' "$IV" | jq -r '.output // empty, .error // empty' 2>/dev/null | grep -v 'rhp_' | tail -25

case "$RC" in
  0) ok "RemoteHound: $HOST enrolled and connected."; exit 0 ;;
  2) warn "RemoteHound: $HOST enrolled but not online yet (it keeps retrying; check outbound TCP 2222)."; exit 2 ;;
  *) warn "RemoteHound: enrolment of $HOST failed (state ${ST:-unknown}, exit ${RC:-none})."; exit 1 ;;
esac
