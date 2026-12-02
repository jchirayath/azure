#!/usr/bin/env bash
# =============================================================================
# remotehound.sh — enrol the current AVD session host in RemoteHound, unattended.
#
#   ./remotehound.sh              # the host found in rg-avd (prefix SH_PREFIX)
#   ./remotehound.sh avdh2ad6b0   # a specific host
#
# deploy.sh calls this after the host reports Available. A portal Deploy enrols
# through the bicep's own rh-enrol run command (see README "RemoteHound enrolment").
#
# The provisioning code is read from Key Vault ($KEY_VAULT_NAME / $RH_SECRET_NAME)
# and handed to remotehound-enrol.ps1 as a PROTECTED parameter of a MANAGED run
# command (Microsoft.Compute/virtualMachines/runCommands), created with `az rest`
# from a 0600 temp file so the code is never on a command line (ps), in a log, or
# in a plain `az vm run-command invoke` script (which Azure keeps in clear). The
# run command is deleted afterwards, which removes the stored protected value.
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
umask 077   # the run-command body (holds the code) is private to this user
TMP="$(mktemp -d)"
cleanup() {
  unset RH_CODE
  rm -rf "$TMP"
  az vm run-command delete -g "$AVD_RG" --vm-name "$HOST" -n "$RC_NAME" --yes -o none 2>/dev/null || true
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

# ---- Managed run command with the code as a protected parameter -------------
# jq reads the code from its environment (not argv); the body file is 0600 in a
# 0700 directory and removed as soon as the PUT returns.
log "RemoteHound: enrolling $HOST via $RH_SERVER_URL (managed run command, protected parameter)..."
RH_CODE="$RH_CODE" jq -n --rawfile script remotehound-enrol.ps1 --arg loc "$LOC" --arg server "$RH_SERVER_URL" '{
  location: $loc,
  properties: {
    source: { script: $script },
    parameters: [ { name: "RhServer", value: $server } ],
    protectedParameters: [ { name: "RhCode", value: env.RH_CODE } ],
    asyncExecution: false,
    timeoutInSeconds: 900,
    treatFailureAsDeploymentFailure: false
  }
}' > "$TMP/body.json" || exit 1
unset RH_CODE
az rest --method put --url "https://management.azure.com${VM_ID}/runCommands/${RC_NAME}?api-version=2023-09-01" \
  --body "@$TMP/body.json" -o none
put_rc=$?
rm -f "$TMP/body.json"
(( put_rc == 0 )) || { warn "RemoteHound: could not create the run command on $HOST"; exit 1; }

# The PUT returns while the command is still Pending, so poll its instance view.
# ARM GET with $expand, not `az vm run-command show` (az 2.84 rejects -n there,
# which left the state empty and reported a successful enrolment as failed).
RC_URL="https://management.azure.com${VM_ID}/runCommands/${RC_NAME}?api-version=2023-09-01&\$expand=instanceView"
ST=""; RC=""; IV=""
for _ in $(seq 1 60); do   # up to 15 min
  IV="$(az rest --method get --url "$RC_URL" --query 'properties.instanceView' -o json 2>/dev/null)" || IV=""
  ST="$(printf '%s' "$IV" | jq -r '.executionState // empty' 2>/dev/null)"
  case "$ST" in Succeeded|Failed|TimedOut|Canceled) break ;; esac
  sleep 15
done
RC="$(printf '%s' "$IV" | jq -r '.exitCode // empty' 2>/dev/null)"
# The script never prints the code; drop any line that looks like one regardless.
printf '%s' "$IV" | jq -r '.output // empty, .error // empty' 2>/dev/null | grep -v 'rhp_' | tail -25

case "$RC" in
  0) ok "RemoteHound: $HOST enrolled and connected."; exit 0 ;;
  2) warn "RemoteHound: $HOST enrolled but not online yet (it keeps retrying; check outbound TCP 2222)."; exit 2 ;;
  *) warn "RemoteHound: enrolment of $HOST failed (state ${ST:-unknown}, exit ${RC:-none})."; exit 1 ;;
esac
