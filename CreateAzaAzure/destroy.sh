#!/usr/bin/env bash
# =============================================================================
# destroy.sh — one-touch teardown of the entire resource group (VM + all deps).
#
#   ./destroy.sh          # prompts for confirmation
#   ./destroy.sh --yes    # no prompt (scripted)
#
# NOTE: this does NOT back up first. Run ./backup.sh beforehand to preserve
# home dirs / scripts (see README).
# It refuses while the Key Vault holds secrets other stacks own, and leaves the
# vault soft-deleted (recoverable by deploy.sh) unless PURGE_KV=true.
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/common.sh"
load_config
az_preflight

group_exists || { ok "Resource group $VM_RESOURCE_GROUP does not exist — nothing to do."; exit 0; }

# ---- Guard: the vault is shared ---------------------------------------------
# The Key Vault lives in this RG, so deleting the RG deletes it. Other stacks keep
# secrets there too (../CreateAvdAzure's avdAdminPassword, read by the portal, and
# historically betty*/app-signing secrets). Refuse unless every secret is one this
# project creates (deploy.sh seed_secret / 4b), or the caller explicitly accepts
# the loss with ALLOW_FOREIGN_SECRETS=true. See CONFIGURATION.md "Key Vault secrets".
AXA_OWNED_SECRETS=(
  mysqlRootPassword guacDbPassword guacAdminPassword grafanaAdminPassword webminPassword
  splunkAdminPassword mailRelayPassword uptimeKumaPassword guacamoleHost guacamoleUser
  guacamolePassword vmToolsClientId vmToolsClientSecret vmToolsCookieSecret
  rhProvisionCodeAxa  # RemoteHound provisioning code (CreateAxa); revoke it in RemoteHound, re-create on the next build
)
if az keyvault show -n "$KEY_VAULT_NAME" >/dev/null 2>&1; then
  names="$(az keyvault secret list --vault-name "$KEY_VAULT_NAME" --query '[].name' -o tsv 2>/dev/null)" \
    || die "Cannot list secrets in $KEY_VAULT_NAME (need Key Vault read rights) — refusing to delete it blind."
  owned=" ${AXA_OWNED_SECRETS[*]} "
  foreign=()
  for n in $names; do
    [[ "$owned" == *" $n "* ]] || foreign+=("$n")
  done
  if (( ${#foreign[@]} )) && [[ "${ALLOW_FOREIGN_SECRETS:-false}" != "true" ]]; then
    warn "Key Vault $KEY_VAULT_NAME holds ${#foreign[@]} secret(s) this project does not own:"
    printf '      %s\n' "${foreign[@]}" >&2
    die "Move them to their own vault first (or rerun with ALLOW_FOREIGN_SECRETS=true to lose them)."
  fi
fi

if [[ "${1:-}" != "--yes" ]]; then
  warn "This deletes resource group '$VM_RESOURCE_GROUP' and EVERYTHING in it"
  warn "(VM, disk, Key Vault, identity, public IP, NSG) — and every role assignment"
  warn "scoped to it, incl. the portal identity's Contributor (rerun ../OnDemandPortal/3-provision-portal.sh)."
  warn "Run ./backup.sh first if you want to keep any data."
  read -r -p "Type the resource group name to confirm: " reply
  [[ "$reply" == "$VM_RESOURCE_GROUP" ]] || die "Confirmation did not match. Aborted."
fi

# Key Vaults are soft-deleted (90-day retention). Keep it recoverable by default:
# deploy.sh recovers a soft-deleted vault of the same name, secrets intact.
# PURGE_KV=true frees the name immediately and destroys the secrets for good.
PURGE_KV="${PURGE_KV:-false}"

log "Deleting resource group $VM_RESOURCE_GROUP..."
az group delete --name "$VM_RESOURCE_GROUP" --yes

if [[ "$PURGE_KV" == "true" ]]; then
  if az keyvault list-deleted --query "[?name=='$KEY_VAULT_NAME']" -o tsv 2>/dev/null | grep -q .; then
    log "Purging soft-deleted Key Vault $KEY_VAULT_NAME..."
    az keyvault purge --name "$KEY_VAULT_NAME" 2>/dev/null || warn "KV purge failed (may need 'Key Vault Purge' permission)."
  fi
fi

ok "Teardown complete."
