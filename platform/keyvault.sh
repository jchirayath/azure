#!/usr/bin/env bash
# =============================================================================
# platform/keyvault.sh — the long-lived shared vault (kv-platform-462731).
#
#   ./keyvault.sh            # create or check it (idempotent)
#
# What lives here: secrets that outlive any one application and are never
# recreated by a deploy script — app-store signing keys (Apple, GolfHound),
# third-party credentials with no owning stack. Everything an application
# creates and can recreate lives in THAT application's own vault, in its own
# resource group, and dies with it (see README.md "Key Vault layout").
#
# Protection: RBAC mode, 90-day soft delete, PURGE PROTECTION (cannot be
# turned off), and a CanNotDelete lock on the vault itself. No application
# identity gets standing access; the signed-in operator gets
# Key Vault Secrets Officer.
# =============================================================================
set -euo pipefail
VAULT="${PLATFORM_KV:-kv-platform-462731}"
RG="${PLATFORM_RG:-rg-platform}"
REGION="${PLATFORM_REGION:-westus3}"

c()   { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
ok()  { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

az account show >/dev/null 2>&1 || die "az login first"
SUB="$(az account show --query id -o tsv)"
ME="$(az ad signed-in-user show --query id -o tsv)"

if az keyvault show -n "$VAULT" -g "$RG" >/dev/null 2>&1; then
  ok "$VAULT exists in $RG"
elif [[ -n "$(az keyvault list-deleted --query "[?name=='$VAULT'].name" -o tsv)" ]]; then
  c "Recovering soft-deleted $VAULT"
  az keyvault recover -n "$VAULT" -o none
else
  c "Creating $VAULT in $RG ($REGION)"
  az keyvault create -n "$VAULT" -g "$RG" -l "$REGION" --enable-rbac-authorization true \
    --retention-days 90 --enable-purge-protection true -o none
fi
SCOPE="/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.KeyVault/vaults/$VAULT"

# Purge protection is one-way; make sure it is on (older vaults may lack it).
[[ "$(az keyvault show -n "$VAULT" --query properties.enablePurgeProtection -o tsv)" == "true" ]] \
  || az keyvault update -n "$VAULT" --enable-purge-protection true -o none
ok "RBAC + purge protection on"

az role assignment create --assignee-object-id "$ME" --assignee-principal-type User \
  --role "Key Vault Secrets Officer" --scope "$SCOPE" -o none 2>/dev/null || true
ok "signed-in operator: Key Vault Secrets Officer"

if [[ -z "$(az lock list --resource "$SCOPE" --query "[?level=='CanNotDelete'].name" -o tsv 2>/dev/null)" ]]; then
  az lock create -n keep-platform-vault --lock-type CanNotDelete --resource "$SCOPE" \
    --notes "Long-lived shared secrets (signing keys). See ~/code/azure/platform/README.md" -o none
fi
ok "CanNotDelete lock on the vault"
