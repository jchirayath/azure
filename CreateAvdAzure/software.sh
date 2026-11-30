#!/usr/bin/env bash
# =============================================================================
# software.sh — install the admin toolset on the current AVD session host.
#
#   ./software.sh              # the host found in rg-avd (prefix SH_PREFIX)
#   ./software.sh avdh2ad6b0   # a specific host
#
# Runs as SYSTEM through `az vm run-command` (no inbound ports needed):
#   1. Chocolatey (community.chocolatey.org installer) if missing, then every
#      package in AVD_CHOCO_PACKAGES (config.sh) — install or upgrade, idempotent.
#   2. RSAT (Remote Server Administration Tools) — a Windows capability, not a
#      Chocolatey package: every Rsat.* capability not yet installed (from Windows
#      Update; the slow part, ~10–20 min the first time).
# deploy.sh calls this after registration; run it by hand after a portal Deploy
# (the portal's own deploy does not install software).
# =============================================================================
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source ./config.sh
log() { printf '\033[0;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[0;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
az account set --subscription "$AZURE_SUBSCRIPTION"

HOST="${1:-$(az vm list -g "$AVD_RG" --query "[?starts_with(name,'${SH_PREFIX}')].name | [0]" -o tsv)}"
[[ -n "$HOST" ]] || die "no session host in $AVD_RG"
VM_ID="$(az vm show -g "$AVD_RG" -n "$HOST" --query id -o tsv)"
# The portal's idle timer (run_avd_idle) deallocates a host AVD_IDLE_MINUTES after
# the time in tag avdIdleSince, and a session-less install looks idle: on
# 2026-11-29 it stopped the host in the middle of the RSAT step, and again right
# after a start. Push the mark an hour ahead BEFORE starting, so the install gets
# AVD_IDLE_MINUTES + 60 min; the timer resets the tag once a session starts or the
# host stops. (`az tag update` stores strings; `az vm update --set` sends a number
# and fails.)
az tag update --resource-id "$VM_ID" --operation Merge \
  --tags "avdIdleSince=$(( $(date +%s) + 3600 ))" -o none \
  || log "WARNING: could not hold the idle auto-stop; a long install may be cut off"
log "Starting $HOST (idle auto-stop may have deallocated it)..."
az vm start -g "$AVD_RG" -n "$HOST" -o none

PKGS="${AVD_CHOCO_PACKAGES}"
TMP_OUT="$(mktemp)"; TMP_RSAT="$(mktemp)"; trap 'rm -f "$TMP_OUT" "$TMP_RSAT"' EXIT
log "Chocolatey + packages on $HOST: $PKGS"
az vm run-command invoke -g "$AVD_RG" -n "$HOST" --command-id RunPowerShellScript --scripts "
\$ErrorActionPreference='Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
  Set-ExecutionPolicy Bypass -Scope Process -Force
  Invoke-Expression ((New-Object Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
  \$env:Path += ';C:\\ProgramData\\chocolatey\\bin'
}
choco feature enable -n allowGlobalConfirmation | Out-Null
foreach (\$p in '$PKGS'.Split(' ', [StringSplitOptions]::RemoveEmptyEntries)) {
  choco upgrade \$p -y --no-progress --limit-output | Select-Object -Last 1
}
'== installed (choco)'; choco list --limit-output | Out-String
" --query "value[0].message" -o tsv > "$TMP_OUT"
tail -40 "$TMP_OUT"

log "RSAT capabilities on $HOST (Windows Update; slow the first time)..."
az vm run-command invoke -g "$AVD_RG" -n "$HOST" --command-id RunPowerShellScript --scripts "
\$todo = Get-WindowsCapability -Online -Name 'Rsat*' | Where-Object State -ne 'Installed'
foreach (\$c in \$todo) { try { Add-WindowsCapability -Online -Name \$c.Name -ErrorAction Stop | Out-Null; 'added ' + \$c.Name } catch { 'FAILED ' + \$c.Name + ': ' + \$_.Exception.Message } }
'== RSAT installed: ' + (Get-WindowsCapability -Online -Name 'Rsat*' | Where-Object State -eq 'Installed').Count + ' of ' + (Get-WindowsCapability -Online -Name 'Rsat*').Count
" --query "value[0].message" -o tsv > "$TMP_RSAT"
tail -30 "$TMP_RSAT"

# ---- Record what is really installed, for the portal's AVD card --------------
# Tag avdSoftware = the requested package ids choco lists as installed, plus
# rsat:<installed>/<total>; avdSoftwareAt = when. (Tag values are capped at 256
# chars; the default list is ~110.)
have=()
for p in $PKGS; do
  grep -qi "^${p}|" "$TMP_OUT" && have+=("$p")
done
rsat="$(sed -n 's/.*== RSAT installed: \([0-9]*\) of \([0-9]*\).*/\1\/\2/p' "$TMP_RSAT" | tail -1)"
[[ -n "$rsat" ]] && have+=("rsat:$rsat")
sw="$(IFS=,; echo "${have[*]}")"
az tag update --resource-id "$VM_ID" --operation Merge --tags "avdSoftware=${sw:0:256}" \
  "avdSoftwareAt=$(date -u +%Y-%m-%dT%H:%M:%SZ)" -o none \
  && log "Recorded on $HOST: $sw" || log "WARNING: could not record the installed list (portal card)"
