#!/usr/bin/env bash
# =============================================================================
# 3-provision-portal.sh — stand up the public portal as a SINGLE Function App
# (Python) that serves the web UI + API, gated by App Service Easy Auth (AAD).
# The Function App's system managed identity does the Azure work — no secrets.
#
# Run AFTER 1-capture-image.sh. Idempotent. Needs: az (no npm/SWA CLI).
#
#   ./3-provision-portal.sh
# =============================================================================
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
# Optional private overrides (e.g. PORTAL_USERS) — gitignored, never committed.
if [[ -f ./.env ]]; then set -a; source ./.env; set +a; fi
source ./config.sh

log() { printf '\033[0;34m==>\033[0m %s\n' "$*"; }
ok()  { printf '\033[0;32m  ✓\033[0m %s\n' "$*"; }
die() { printf '\033[0;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

command -v az >/dev/null || die "az CLI not found"
az account show >/dev/null 2>&1 || die "run: az login"
az account set --subscription "$AZURE_SUBSCRIPTION"
SUB_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"

IMAGE_ID="$(az sig image-version show -g "$PLATFORM_RG" -r "$GALLERY_NAME" -i "$IMAGE_DEF" -e "$IMAGE_VERSION" --query id -o tsv 2>/dev/null)" \
  || die "Golden image not found — run ./1-capture-image.sh first."

az group show -n "$PLATFORM_RG" >/dev/null 2>&1 || az group create -n "$PLATFORM_RG" -l "$VM_REGION" -o none
az group show -n "$VM_RESOURCE_GROUP" >/dev/null 2>&1 || az group create -n "$VM_RESOURCE_GROUP" -l "$VM_REGION" -o none

log "Compiling VM template + bundling web UI into the function..."
az bicep build --file infra/vm-from-image.bicep --outfile api/vm-from-image.json
mkdir -p api/www && cp web/index.html web/vm.html web/credentials.html web/ops.html web/app.js api/www/

# ---- 1. Storage account (required by Functions) -----------------------------
SA="${FUNCTION_STORAGE:-axaportal$(echo "$SUB_ID" | tr -d '-' | cut -c1-12)}"
az storage account show -g "$PLATFORM_RG" -n "$SA" >/dev/null 2>&1 || {
  log "Creating storage account $SA..."
  az storage account create -g "$PLATFORM_RG" -n "$SA" -l "$PORTAL_REGION" --sku Standard_LRS -o none
}

# ---- 2. Function App (Linux, Python, system identity) -----------------------
az functionapp show -g "$PLATFORM_RG" -n "$FUNCTION_APP" >/dev/null 2>&1 || {
  log "Creating Function App $FUNCTION_APP..."
  az functionapp create -g "$PLATFORM_RG" -n "$FUNCTION_APP" \
    --storage-account "$SA" --consumption-plan-location "$PORTAL_REGION" \
    --runtime python --runtime-version 3.11 --functions-version 4 \
    --os-type Linux --assign-identity '[system]' -o none
}
FUNC_MI="$(az functionapp identity show -g "$PLATFORM_RG" -n "$FUNCTION_APP" --query principalId -o tsv)"

# ---- 3. Role assignments for the Function identity --------------------------
log "Granting Function identity Contributor on $VM_RESOURCE_GROUP + DNS rights on $DNS_ZONE_RG..."
az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
  --role "Contributor" --scope "/subscriptions/$SUB_ID/resourceGroups/$VM_RESOURCE_GROUP" -o none 2>/dev/null || true
az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
  --role "DNS Zone Contributor" --scope "/subscriptions/$SUB_ID/resourceGroups/$DNS_ZONE_RG" -o none 2>/dev/null || true
# Credentials page reads service passwords from the VM's Key Vault.
KV_NAME="${KEY_VAULT_NAME:-kv-${VM_HOSTNAME}-${VM_REGION}}"
az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
  --role "Key Vault Secrets User" \
  --scope "/subscriptions/$SUB_ID/resourceGroups/$VM_RESOURCE_GROUP/providers/Microsoft.KeyVault/vaults/$KV_NAME" \
  -o none 2>/dev/null || true
# The AVD local-admin password and the RemoteHound provisioning code (AVD_RH_SECRET) live in
# AVD's own vault (../platform/README.md). Vault-scope Secrets User covers both.
if [[ -n "${AVD_RG:-}" && -n "${AVD_KV_NAME:-}" ]]; then
  az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
    --role "Key Vault Secrets User" \
    --scope "/subscriptions/$SUB_ID/resourceGroups/$AVD_RG/providers/Microsoft.KeyVault/vaults/$AVD_KV_NAME" \
    -o none 2>/dev/null || log "WARNING: could not grant Secrets User on $AVD_KV_NAME (run ../CreateAvdAzure/deploy.sh first)"
fi

# Operations features (cost dashboard, activity log, image manager, self-repoint):
log "Granting Function identity Cost/Monitoring read + gallery write + self-config..."
# Cost dashboard (Cost Management query) — subscription scope.
az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
  --role "Cost Management Reader" --scope "/subscriptions/$SUB_ID" -o none 2>/dev/null || true
# Activity log read — subscription scope.
az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
  --role "Monitoring Reader" --scope "/subscriptions/$SUB_ID" -o none 2>/dev/null || true
# Recapture / list image versions — write on the Compute Gallery.
az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
  --role "Contributor" \
  --scope "/subscriptions/$SUB_ID/resourceGroups/$PLATFORM_RG/providers/Microsoft.Compute/galleries/$GALLERY_NAME" \
  -o none 2>/dev/null || true
# "Set current image" rewrites this Function App's own IMAGE_ID app setting.
az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
  --role "Website Contributor" \
  --scope "/subscriptions/$SUB_ID/resourceGroups/$PLATFORM_RG/providers/Microsoft.Web/sites/$FUNCTION_APP" \
  -o none 2>/dev/null || true

# ---- 3b. VM self-deallocate identity (for idle auto-stop) -------------------
# A user-assigned identity attached to each deployed VM, allowed to deallocate
# itself when the in-VM idle agent fires.
az identity show -g "$PLATFORM_RG" -n "$VM_IDENTITY" >/dev/null 2>&1 || {
  log "Creating VM identity $VM_IDENTITY..."
  az identity create -g "$PLATFORM_RG" -n "$VM_IDENTITY" -o none
}
VM_IDENTITY_RID="$(az identity show -g "$PLATFORM_RG" -n "$VM_IDENTITY" --query id -o tsv)"
VM_IDENTITY_PRINCIPAL="$(az identity show -g "$PLATFORM_RG" -n "$VM_IDENTITY" --query principalId -o tsv)"
log "Granting VM identity 'Virtual Machine Contributor' on $VM_RESOURCE_GROUP..."
az role assignment create --assignee-object-id "$VM_IDENTITY_PRINCIPAL" --assignee-principal-type ServicePrincipal \
  --role "Virtual Machine Contributor" --scope "/subscriptions/$SUB_ID/resourceGroups/$VM_RESOURCE_GROUP" -o none 2>/dev/null || true

# ---- 4. App settings --------------------------------------------------------
# Network tools on the AXA image — the same list 72-nettools.sh installs, plus the
# network tools 70-pentest.sh brings — for the portal's AXA card.
AXA_TOOLS="$(grep -v -e '^#' -e '^$' ../CreateAzaAzure/payload/files/network-tools.txt | cut -d'|' -f2 | paste -sd, -)"
AXA_TOOLS="${AXA_TOOLS},nmap,masscan,tcpdump,tshark,hping3,netcat,dig,whois"

log "Setting Function App settings..."
az functionapp config appsettings set -g "$PLATFORM_RG" -n "$FUNCTION_APP" --settings \
  SUBSCRIPTION_ID="$SUB_ID" VM_RESOURCE_GROUP="$VM_RESOURCE_GROUP" VM_HOSTNAME="$VM_HOSTNAME" \
  VM_SIZE="$VM_SIZE" VM_REGION="$VM_REGION" IMAGE_ID="$IMAGE_ID" VM_IDENTITY_ID="$VM_IDENTITY_RID" \
  DNS_ZONE="$DNS_ZONE" DNS_RECORD="$DNS_RECORD" DNS_ZONE_RG="$DNS_ZONE_RG" \
  GALLERY_RG="$PLATFORM_RG" GALLERY_NAME="$GALLERY_NAME" IMAGE_DEF="$IMAGE_DEF" \
  FUNCTION_APP="$FUNCTION_APP" KV_NAME="$KV_NAME" \
  MONTHLY_BUDGET_USD="${MONTHLY_BUDGET_USD:-150}" \
  AVD_RG="${AVD_RG:-}" AVD_HOSTPOOL="${AVD_HOSTPOOL:-}" AVD_WORKSPACE="${AVD_WORKSPACE:-}" \
  AVD_VM_PREFIX="${AVD_VM_PREFIX:-avdh}" AVD_VM_SIZE="${AVD_VM_SIZE:-Standard_D4ds_v4}" \
  AVD_ADMIN_USER="${AVD_ADMIN_USER:-avdadmin}" AVD_ADMIN_SECRET="${AVD_ADMIN_SECRET:-avdAdminPassword}" \
  AVD_KV_NAME="${AVD_KV_NAME:-}" AVD_RH_SECRET="${AVD_RH_SECRET:-rhProvisionCodeAvd}" AXA_TOOLS="$AXA_TOOLS" \
  AVD_IDLE_MINUTES="${AVD_IDLE_MINUTES:-30}" \
  PODCAST_RG="${PODCAST_RG:-}" PODCAST_VM="${PODCAST_VM:-podcast}" \
  PODCAST_DOMAIN="${PODCAST_DOMAIN:-}" PODCAST_FEED="${PODCAST_FEED:-}" -o none

# Let the portal READ the always-on podcast host and start it after an
# unplanned stop — and nothing else. A custom role with exactly the four calls
# shared.get_podcast()/start_podcast() make, assigned on the VM and its public IP
# only. NOT Virtual Machine Contributor: that includes runCommand (root on the
# box), delete and network changes, so a compromised portal would own betty.
if [[ -n "${PODCAST_RG:-}" ]]; then
  POD_ROLE="Podcast Host Status and Start"
  POD_RG_ID="/subscriptions/$SUB_ID/resourceGroups/$PODCAST_RG"
  POD_ROLE_JSON="$(mktemp)"
  cat > "$POD_ROLE_JSON" <<JSON
{
  "Name": "$POD_ROLE",
  "Description": "Read status of and start the podcast host VM (OnDemandPortal). No stop, delete, run-command or network write.",
  "Actions": [
    "Microsoft.Compute/virtualMachines/read",
    "Microsoft.Compute/virtualMachines/instanceView/read",
    "Microsoft.Compute/virtualMachines/start/action",
    "Microsoft.Network/publicIPAddresses/read"
  ],
  "NotActions": [],
  "AssignableScopes": ["$POD_RG_ID"]
}
JSON
  if [[ -z "$(az role definition list --custom-role-only true --name "$POD_ROLE" --query '[0].id' -o tsv)" ]]; then
    az role definition create --role-definition "@$POD_ROLE_JSON" -o none
  else
    az role definition update --role-definition "@$POD_ROLE_JSON" -o none
  fi
  rm -f "$POD_ROLE_JSON"
  for scope in "$POD_RG_ID/providers/Microsoft.Compute/virtualMachines/$PODCAST_VM" \
               "$POD_RG_ID/providers/Microsoft.Network/publicIPAddresses/$PODCAST_VM-ip"; do
    # A new role definition can take a few minutes to become assignable: retry.
    for try in $(seq 1 18); do
      az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
        --role "$POD_ROLE" --scope "$scope" -o none 2>/dev/null && break
      [[ $try -eq 18 ]] && { echo "could not assign $POD_ROLE on $scope" >&2; exit 1; }
      sleep 10
    done
  done
  # Remove the broad grant earlier versions of this script made.
  OLD_IDS="$(az role assignment list --assignee "$FUNC_MI" --scope "$POD_RG_ID" \
    --query "[?roleDefinitionName=='Virtual Machine Contributor' && scope=='$POD_RG_ID'].id" -o tsv)"
  # rg-podcast carries the CanNotDelete lock `permanent-server` (see PodcastHost
  # INVENTORY.md), which also blocks deleting role assignments under it. Removing the
  # old grant needs that lock lifted briefly — a deliberate act, so only report here.
  if [[ -n "$OLD_IDS" ]] && ! az role assignment delete --ids $OLD_IDS -o none 2>/dev/null; then
    echo "WARNING: the old Virtual Machine Contributor grant on $PODCAST_RG is still there" \
         "(blocked by its CanNotDelete lock). Lift the lock, run:" \
         "az role assignment delete --ids $OLD_IDS ; then re-create the lock." >&2
  fi
fi

# Let the portal start/stop the AVD session host + read sessions for idle auto-stop.
if [[ -n "${AVD_RG:-}" ]]; then
  az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
    --role "Virtual Machine Contributor" --scope "/subscriptions/$SUB_ID/resourceGroups/$AVD_RG" \
    -o none 2>/dev/null || true
  az role assignment create --assignee-object-id "$FUNC_MI" --assignee-principal-type ServicePrincipal \
    --role "Desktop Virtualization Reader" --scope "/subscriptions/$SUB_ID/resourceGroups/$AVD_RG" \
    -o none 2>/dev/null || true
  # Deploy/Destroy also need a registration token and to remove hosts from the pool.
  if [[ -n "${AVD_HOSTPOOL:-}" ]]; then
    ./avd-portal-role.sh "$FUNC_MI" "$AVD_RG" "$AVD_HOSTPOOL"
  fi
fi

# ---- 5. Deploy the code (zip deploy; remote build installs requirements) -----
log "Packaging and deploying function code..."
rm -f /tmp/aza-api.zip
( cd api && zip -qr /tmp/aza-api.zip . -x '*.pyc' '__pycache__/*' )
az functionapp deployment source config-zip -g "$PLATFORM_RG" -n "$FUNCTION_APP" \
  --src /tmp/aza-api.zip --build-remote true -o none
ok "Function deployed."

# ---- 6. Easy Auth (AAD), single-tenant -> locks sign-in to your org ----------
FQDN="${FUNCTION_APP}.azurewebsites.net"
log "Registering AAD app for sign-in..."
APP_ID="$(az ad app list --display-name "$FUNCTION_APP" --query '[0].appId' -o tsv 2>/dev/null)"
# One redirect URI per hostname the portal answers on. `--web-redirect-uris`
# REPLACES the list, so pass all of them (a bare azurewebsites URI here used to
# drop the custom-domain callbacks and break sign-in on portal.*).
REDIRECTS=("https://${FQDN}/.auth/login/aad/callback")
for d in ${PORTAL_CUSTOM_DOMAINS:-}; do REDIRECTS+=("https://${d}/.auth/login/aad/callback"); done
if [[ -z "$APP_ID" ]]; then
  APP_ID="$(az ad app create --display-name "$FUNCTION_APP" \
    --web-redirect-uris "${REDIRECTS[@]}" \
    --enable-id-token-issuance true --sign-in-audience AzureADMyOrg --query appId -o tsv)"
else
  az ad app update --id "$APP_ID" --web-redirect-uris "${REDIRECTS[@]}" \
    --enable-id-token-issuance true -o none
fi
# Service principal with "Assignment required" ON: only assigned users/groups may sign in.
SP_OID="$(az ad sp show --id "$APP_ID" --query id -o tsv 2>/dev/null || true)"
[[ -z "$SP_OID" ]] && SP_OID="$(az ad sp create --id "$APP_ID" --query id -o tsv)"
az ad sp update --id "$APP_ID" --set appRoleAssignmentRequired=true -o none
assign_portal() {  # principal object id, label
  az rest --method post \
    --url "https://graph.microsoft.com/v1.0/servicePrincipals/${SP_OID}/appRoleAssignedTo" \
    --body "{\"principalId\":\"$1\",\"resourceId\":\"${SP_OID}\",\"appRoleId\":\"00000000-0000-0000-0000-000000000000\"}" \
    -o none 2>/dev/null && ok "portal access: $2" || ok "portal access: $2 (already assigned)"
}
for u in ${PORTAL_USERS:-}; do
  oid="$(az ad user show --id "$u" --query id -o tsv 2>/dev/null)" || { echo "WARNING: no such user $u" >&2; continue; }
  assign_portal "$oid" "$u"
done
# Groups by OBJECT ID only: display names are not unique in Entra, so resolving a
# name could grant portal access to a look-alike group someone else created.
GUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
for g in ${PORTAL_GROUPS:-}; do
  [[ "$g" =~ $GUID_RE ]] || die "PORTAL_GROUPS entry '$g' is not a group object ID (names are not accepted)."
  info="$(az ad group show --group "$g" --query '[securityEnabled, length(groupTypes[?@==`Unified`]), displayName]' -o tsv 2>/dev/null)" \
    || die "PORTAL_GROUPS: no group with object ID $g."
  read -r sec unified gname <<< "$(echo $info)"
  [[ "$sec" == "true" && "$unified" == "0" ]] \
    || die "PORTAL_GROUPS: $g ($gname) must be a security group, not a Microsoft 365 group."
  assign_portal "$g" "group $gname ($g)"
done
SECRET="$(az ad app credential reset --id "$APP_ID" --display-name easyauth --query password -o tsv)"
# Microsoft Graph User.Read (delegated) — user-consentable, avoids AADSTS650056.
az ad app permission add --id "$APP_ID" \
  --api 00000003-0000-0000-c000-000000000000 \
  --api-permissions e1fe6dd8-ba31-4d61-89e7-88639da4683d=Scope -o none 2>/dev/null || true

log "Configuring Easy Auth (redirect unauthenticated users to AAD login)..."
az extension add --name authV2 --only-show-errors -y >/dev/null 2>&1 || true
# Store the provider secret as an app setting referenced by the auth config.
az functionapp config appsettings set -g "$PLATFORM_RG" -n "$FUNCTION_APP" \
  --settings MICROSOFT_PROVIDER_AUTHENTICATION_SECRET="$SECRET" -o none
# Apply authsettingsV2 via the management REST API (bypasses the CLI's v1/v2 guard).
SITE="/subscriptions/${SUB_ID}/resourceGroups/${PLATFORM_RG}/providers/Microsoft.Web/sites/${FUNCTION_APP}"
cat > /tmp/authv2.json <<JSON
{
  "properties": {
    "platform": { "enabled": true },
    "globalValidation": {
      "requireAuthentication": true,
      "unauthenticatedClientAction": "RedirectToLoginPage",
      "redirectToProvider": "azureactivedirectory"
    },
    "identityProviders": {
      "azureActiveDirectory": {
        "enabled": true,
        "registration": {
          "openIdIssuer": "https://login.microsoftonline.com/${TENANT_ID}/v2.0",
          "clientId": "${APP_ID}",
          "clientSecretSettingName": "MICROSOFT_PROVIDER_AUTHENTICATION_SECRET"
        },
        "login": { "loginParameters": ["scope=openid profile email"] },
        "validation": { "allowedAudiences": ["api://${APP_ID}"] }
      }
    },
    "login": { "tokenStore": { "enabled": true } }
  }
}
JSON
az rest --method put \
  --url "https://management.azure.com${SITE}/config/authsettingsV2?api-version=2022-03-01" \
  --body @/tmp/authv2.json -o none

# ---- 7. Custom hostnames + free managed certificates -------------------------
# Needs the CNAME (see config.sh) in place first; a missing one only warns.
for d in ${PORTAL_CUSTOM_DOMAINS:-}; do
  if ! az functionapp config hostname list -g "$PLATFORM_RG" --webapp-name "$FUNCTION_APP" \
       --query "[?name=='$d'].name" -o tsv | grep -q .; then
    log "Binding hostname $d..."
    az functionapp config hostname add -g "$PLATFORM_RG" --webapp-name "$FUNCTION_APP" --hostname "$d" -o none \
      || { echo "WARNING: could not bind $d (CNAME to $FQDN missing?)" >&2; continue; }
  fi
  THUMB="$(az functionapp config ssl list -g "$PLATFORM_RG" --query "[?canonicalName=='$d'].thumbprint | [0]" -o tsv 2>/dev/null)"
  if [[ -z "$THUMB" ]]; then
    log "Creating managed certificate for $d..."
    THUMB="$(az functionapp config ssl create -g "$PLATFORM_RG" -n "$FUNCTION_APP" --hostname "$d" \
      --query thumbprint -o tsv 2>/dev/null)" || { echo "WARNING: managed cert for $d failed" >&2; continue; }
  fi
  az functionapp config ssl bind -g "$PLATFORM_RG" -n "$FUNCTION_APP" \
    --certificate-thumbprint "$THUMB" --ssl-type SNI -o none 2>/dev/null \
    && ok "https://$d (managed cert)" || echo "WARNING: could not bind the cert for $d" >&2
done

echo
ok "Portal is live (sign-in restricted to tenant $TENANT_ID):"
echo "    https://${FQDN}"
echo "    Open it, sign in with your Azure AD account, and use Deploy / Destroy."
