#!/bin/bash
# =============================================================================
# remotehound-enrol.sh — enrol the axa VM in RemoteHound, unattended.
#
#   ./remotehound-enrol.sh <resource-group> <vm-name> <key-vault>
#   ./remotehound-enrol.sh rg-axa axa kv-axa-westus3
#
# CreateVM.sh calls this after SetUpHost.sh and the reboot (so the VM reports its
# final hostname). Settings from variables.sh: RH_SERVER_URL, RH_SECRET_NAME.
#
# The provisioning code is read from Key Vault (<key-vault>/$RH_SECRET_NAME) and
# handed to scripts/RemoteHound_Enrol.sh as the PROTECTED parameter
# RH_PROVISION_CODE of a MANAGED run command (Linux: it arrives as an environment
# variable). The run command is created with `az rest` from a 0600 temp file, so
# the code is never on a command line (ps), in a log, or in a plain
# `az vm run-command invoke` script (which Azure keeps in clear). The run command
# is deleted afterwards, which removes the stored protected value.
#
# Exit: 0 enrolled or skipped (no secret), 2 enrolled but not online yet, 1 failed.
# Never prints the code; do not run it with `bash -x`.
# =============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source ./variables.sh
RG="${1:?usage: $0 <resource-group> <vm-name> <key-vault>}"
VM="${2:?usage: $0 <resource-group> <vm-name> <key-vault>}"
KV="${3:?usage: $0 <resource-group> <vm-name> <key-vault>}"
RH_SERVER_URL="${RH_SERVER_URL:-https://rh.aspl.net}"
RH_SECRET_NAME="${RH_SECRET_NAME:-rhProvisionCodeAxa}"
command -v jq >/dev/null || { echo "## RemoteHound: jq not found (needed to build the run-command body)" >&2; exit 1; }

# ---- The code, from the AXA vault. Absent => skip (never fail the build). -----
RH_CODE="$(az keyvault secret show --vault-name "$KV" --name "$RH_SECRET_NAME" \
  --query value -o tsv 2>/dev/null)" || RH_CODE=""
if [ -z "$RH_CODE" ]; then
  echo "## RemoteHound: no secret $RH_SECRET_NAME in $KV (or no read access) — skipping enrolment."
  exit 0
fi
if [[ ! "$RH_CODE" =~ ^rhp_[a-hjkmnp-z2-9]{32}$ ]]; then
  unset RH_CODE
  echo "## RemoteHound: $KV/$RH_SECRET_NAME is not a provisioning code (rhp_ + 32 characters) — skipping." >&2
  exit 1
fi

RC_NAME="rh-enrol"
umask 077   # the run-command body (holds the code) is private to this user
TMP="$(mktemp -d)"
cleanup() {
  unset RH_CODE
  rm -rf "$TMP"
  az vm run-command delete -g "$RG" --vm-name "$VM" -n "$RC_NAME" --yes -o none 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

VM_ID="$(az vm show -g "$RG" -n "$VM" --query id -o tsv)" || exit 1
LOC="$(az vm show -g "$RG" -n "$VM" --query location -o tsv)" || exit 1

# ---- Managed run command with the code as a protected parameter -------------
# jq reads the code from its environment (not argv); the body file is 0600 in a
# 0700 directory and removed as soon as the PUT returns.
echo "## RemoteHound: enrolling $VM via $RH_SERVER_URL (managed run command, protected parameter)"
RH_CODE="$RH_CODE" jq -n --rawfile script scripts/RemoteHound_Enrol.sh --arg loc "$LOC" --arg server "$RH_SERVER_URL" '{
  location: $loc,
  properties: {
    source: { script: $script },
    parameters: [ { name: "RH_SERVER", value: $server } ],
    protectedParameters: [ { name: "RH_PROVISION_CODE", value: env.RH_CODE } ],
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
[ "$put_rc" -eq 0 ] || { echo "## RemoteHound: could not create the run command on $VM" >&2; exit 1; }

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
  0) echo "## RemoteHound: $VM enrolled and connected."; exit 0 ;;
  2) echo "## RemoteHound: $VM enrolled but not online yet (it keeps retrying; check outbound TCP 2222)." >&2; exit 2 ;;
  *) echo "## RemoteHound: enrolment of $VM failed (state ${ST:-unknown}, exit ${RC:-none})." >&2; exit 1 ;;
esac
