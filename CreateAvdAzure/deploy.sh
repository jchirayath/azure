#!/usr/bin/env bash
# =============================================================================
# CreateAvdAzure/deploy.sh — stand up the on-demand AVD stack in its own RG.
# Foundation (host pool / app group / workspace / network / roles) is idempotent;
# the session host VM is the deploy/destroy target. AAD-joined, reverse-connect
# (no inbound ports). Run start/stop/destroy from the portal afterwards.
# =============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source ./config.sh

log() { printf '\033[0;34m==>\033[0m %s\n' "$*"; }
ok()  { printf '\033[0;32m  \xe2\x9c\x93\033[0m %s\n' "$*"; }
warn(){ printf '\033[0;33m  ! %s\033[0m\n' "$*"; }
die() { printf '\033[0;31m\xe2\x9c\x97 %s\033[0m\n' "$*" >&2; exit 1; }

command -v az >/dev/null || die "az CLI not found"
command -v jq >/dev/null || die "jq not found"
az account show >/dev/null 2>&1 || die "run: az login"
az account set --subscription "$AZURE_SUBSCRIPTION"
SUB="$(az account show --query id -o tsv)"
az extension show -n desktopvirtualization >/dev/null 2>&1 || az extension add -n desktopvirtualization --only-show-errors -y

# ---- 1. Resource group ------------------------------------------------------
az group show -n "$AVD_RG" >/dev/null 2>&1 || { log "Creating $AVD_RG..."; az group create -n "$AVD_RG" -l "$AVD_REGION" -o none; }

# ---- 2. Network (no public IP / no inbound — AVD uses reverse connect) -------
if ! az network vnet show -g "$AVD_RG" -n avd-vnet >/dev/null 2>&1; then
  log "Creating vnet/subnet + NSG (deny inbound from internet)..."
  az network nsg create -g "$AVD_RG" -n avd-nsg -l "$AVD_REGION" -o none
  az network vnet create -g "$AVD_RG" -n avd-vnet -l "$AVD_REGION" \
    --address-prefixes 10.42.0.0/16 --subnet-name hosts --subnet-prefixes 10.42.1.0/24 \
    --network-security-group avd-nsg -o none
fi
SUBNET_ID="$(az network vnet subnet show -g "$AVD_RG" --vnet-name avd-vnet -n hosts --query id -o tsv)"

# ---- 3. Host pool (Pooled) --------------------------------------------------
if ! az desktopvirtualization hostpool show -g "$AVD_RG" -n "$HOSTPOOL" >/dev/null 2>&1; then
  log "Creating host pool $HOSTPOOL ($POOL_TYPE/$LOAD_BALANCER)..."
  az desktopvirtualization hostpool create -g "$AVD_RG" -n "$HOSTPOOL" --location "$AVD_METADATA_REGION" \
    --host-pool-type "$POOL_TYPE" --load-balancer-type "$LOAD_BALANCER" --max-session-limit "$MAX_SESSIONS" \
    --preferred-app-group-type Desktop --custom-rdp-property "$RDP_PROPERTIES" -o none \
    || die "host pool create failed (is $AVD_METADATA_REGION an AVD metadata region?)"
else
  az desktopvirtualization hostpool update -g "$AVD_RG" -n "$HOSTPOOL" --custom-rdp-property "$RDP_PROPERTIES" -o none 2>/dev/null || true
fi
HP_ID="$(az desktopvirtualization hostpool show -g "$AVD_RG" -n "$HOSTPOOL" --query id -o tsv)"

# ---- 4. App group (Desktop) + workspace -------------------------------------
if ! az desktopvirtualization applicationgroup show -g "$AVD_RG" -n "$APPGROUP" >/dev/null 2>&1; then
  log "Creating application group $APPGROUP..."
  az desktopvirtualization applicationgroup create -g "$AVD_RG" -n "$APPGROUP" --location "$AVD_METADATA_REGION" \
    --host-pool-arm-path "$HP_ID" --application-group-type Desktop -o none
fi
AG_ID="$(az desktopvirtualization applicationgroup show -g "$AVD_RG" -n "$APPGROUP" --query id -o tsv)"
if ! az desktopvirtualization workspace show -g "$AVD_RG" -n "$WORKSPACE" >/dev/null 2>&1; then
  log "Creating workspace $WORKSPACE..."
  az desktopvirtualization workspace create -g "$AVD_RG" -n "$WORKSPACE" --location "$AVD_METADATA_REGION" \
    --application-group-references "$AG_ID" -o none
else
  az desktopvirtualization workspace update -g "$AVD_RG" -n "$WORKSPACE" --application-group-references "$AG_ID" -o none 2>/dev/null || true
fi

# ---- 5. Access role on the app group ----------------------------------------
log "Granting '$ASSIGN_PRINCIPAL' Desktop Virtualization User on the app group..."
az role assignment create --assignee "$ASSIGN_PRINCIPAL" --role "Desktop Virtualization User" --scope "$AG_ID" -o none 2>/dev/null || true

# ---- 6. Local-admin password (vaulted in AVD's own vault) -------------------
if ! az keyvault show -n "$KEY_VAULT_NAME" >/dev/null 2>&1; then
  if [[ -n "$(az keyvault list-deleted --query "[?name=='$KEY_VAULT_NAME'].name" -o tsv 2>/dev/null)" ]]; then
    log "Recovering soft-deleted Key Vault $KEY_VAULT_NAME..."
    az keyvault recover -n "$KEY_VAULT_NAME" -o none || die "could not recover $KEY_VAULT_NAME"
  else
    log "Creating Key Vault $KEY_VAULT_NAME in $AVD_RG..."
    az keyvault create -n "$KEY_VAULT_NAME" -g "$AVD_RG" -l "$AVD_REGION" --enable-rbac-authorization true \
      --retention-days 90 -o none || die "could not create $KEY_VAULT_NAME"
  fi
fi
KV_SCOPE="$(az keyvault show -n "$KEY_VAULT_NAME" --query id -o tsv)"
az role assignment create --assignee-object-id "$(az ad signed-in-user show --query id -o tsv)" \
  --assignee-principal-type User --role "Key Vault Secrets Officer" --scope "$KV_SCOPE" -o none 2>/dev/null || true
for _ in 1 2 3 4 5 6; do   # a fresh RBAC grant takes a moment to apply
  az keyvault secret list --vault-name "$KEY_VAULT_NAME" -o none 2>/dev/null && break; sleep 10
done
ADMIN_PW="$(az keyvault secret show --vault-name "$KEY_VAULT_NAME" --name "$ADMIN_SECRET_NAME" --query value -o tsv 2>/dev/null)"
if [[ -z "$ADMIN_PW" ]]; then
  ADMIN_PW="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-20)Aa1!"
  az keyvault secret set --vault-name "$KEY_VAULT_NAME" --name "$ADMIN_SECRET_NAME" --value "$ADMIN_PW" -o none || die "could not vault admin password"
fi

# ---- 7. Registration token --------------------------------------------------
EXPIRY="$(date -u -v+23H +%Y-%m-%dT%H:%M:%S.0000000Z 2>/dev/null || date -u -d '+23 hours' +%Y-%m-%dT%H:%M:%S.0000000Z)"
az desktopvirtualization hostpool update -g "$AVD_RG" -n "$HOSTPOOL" \
  --registration-info expiration-time="$EXPIRY" registration-token-operation="Update" -o none
TOKEN="$(az desktopvirtualization hostpool retrieve-registration-token -g "$AVD_RG" -n "$HOSTPOOL" --query token -o tsv 2>/dev/null)"
[[ -z "$TOKEN" ]] && die "could not get registration token"

# ---- 8. Deploy the session host VM ------------------------------------------
log "Compiling bicep + deploying session host $SH_NAME ($VM_SIZE)..."
az bicep build --file infra/sessionhost.bicep --outfile infra/sessionhost.json >/dev/null 2>&1 || true
IMG_PUB="${VM_IMAGE%%:*}"; rest="${VM_IMAGE#*:}"; IMG_OFFER="${rest%%:*}"; rest="${rest#*:}"; IMG_SKU="${rest%%:*}"
# The secrets go in a private parameter file, never on a command line (ps). On the host
# they travel as custom data, so they stay out of its event logs (see the bicep).
RH_CODE=""
if [[ "${AVD_RH_ENROL}" == "true" ]]; then
  RH_CODE="$(az keyvault secret show --vault-name "$KEY_VAULT_NAME" --name "$RH_SECRET_NAME" --query value -o tsv 2>/dev/null)" || RH_CODE=""
  if [[ ! "$RH_CODE" =~ ^rhp_[a-hjkmnp-z2-9]{32}$ ]]; then
    warn "no usable provisioning code in $KEY_VAULT_NAME/$RH_SECRET_NAME — not enrolling in RemoteHound"
    RH_CODE=""
  fi
fi
RH_WANTED="${RH_CODE:+true}"
SECRETS_DIR="$(mktemp -d)"   # 0700
trap 'rm -rf "$SECRETS_DIR"' EXIT
trap 'exit 130' INT TERM
( umask 077; PW="$ADMIN_PW" TK="$TOKEN" RH="$RH_CODE" jq -n '{
    adminPassword: {value: env.PW}, registrationToken: {value: env.TK}, rhProvisionCode: {value: env.RH}
  }' > "$SECRETS_DIR/params.json" ) || die "could not write the parameter file (is jq installed?)"
unset RH_CODE TOKEN
HOST_OK=true
az deployment group create -g "$AVD_RG" -n "avd-host-$SH_NAME" --template-file infra/sessionhost.bicep \
  --parameters "@$SECRETS_DIR/params.json" \
  --parameters location="$AVD_REGION" shName="$SH_NAME" vmSize="$VM_SIZE" adminUser="$VM_ADMIN_USER" \
    subnetId="$SUBNET_ID" imagePublisher="$IMG_PUB" imageOffer="$IMG_OFFER" imageSku="$IMG_SKU" \
    agentUrl="$AVD_AGENT_URL" bootloaderUrl="$AVD_BOOTLOADER_URL" rhServerUrl="$RH_SERVER_URL" \
  -o none || HOST_OK=false
rm -rf "$SECRETS_DIR"
VM_ID="$(az vm show -g "$AVD_RG" -n "$SH_NAME" --query id -o tsv 2>/dev/null)"
[[ -n "$VM_ID" ]] || die "session host deployment failed"

# ---- 9. VM sign-in role (AAD-joined needs Virtual Machine User Login) --------
# Granted at the RG scope so it covers every (uniquely-named) session host that gets
# redeployed here — the portal can't assign roles, so this is the durable grant.
log "Granting '$ASSIGN_PRINCIPAL' Virtual Machine User Login on $AVD_RG..."
az role assignment create --assignee "$ASSIGN_PRINCIPAL" --role "Virtual Machine User Login" \
  --scope "/subscriptions/$SUB/resourceGroups/$AVD_RG" -o none 2>/dev/null || true

# ---- 10. Check that the AVD agent registered (the template installed it) ------
# The boot loader MSI starts the service, and the agent then registers by itself. Do
# NOT restart it here: a restart in the middle of registering leaves an entry in the
# pool that the host does not know about, and the agent stops for good with
# NAME_ALREADY_REGISTERED. Wait for IsRegistered instead (up to 5 min).
PS_WAIT_REG="\$k='HKLM:\\SOFTWARE\\Microsoft\\RDInfraAgent';
for (\$i=0; \$i -lt 60; \$i++) {
  if ((Get-ItemProperty \$k -ErrorAction SilentlyContinue).IsRegistered -eq 1) { break }
  if ((Get-Service RDAgentBootLoader -ErrorAction SilentlyContinue).Status -eq 'Stopped') { Start-Service RDAgentBootLoader -ErrorAction SilentlyContinue }
  Start-Sleep 5
}
Write-Output ('IsRegistered=' + [int](Get-ItemProperty \$k -ErrorAction SilentlyContinue).IsRegistered + ' RDAgentBootLoader=' + (Get-Service RDAgentBootLoader -ErrorAction SilentlyContinue).Status)"

# Repair a half-made registration: drop the pool entry, then register again. The agent
# keeps its token in the registry until it has registered, so none is sent here.
reregister_host() {
  warn "the AVD agent on $SH_NAME did not register — removing its pool entry and registering again"
  az rest --method delete --url "https://management.azure.com$HP_ID/sessionHosts/${SH_NAME}?api-version=2022-09-09" -o none 2>/dev/null || true
  az vm run-command invoke -g "$AVD_RG" -n "$SH_NAME" --command-id RunPowerShellScript --scripts \
    "Stop-Service RDAgentBootLoader -Force -ErrorAction SilentlyContinue;
Set-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\RDInfraAgent' -Name IsRegistered -Value 0 -Type DWord;
Start-Service RDAgentBootLoader;
$PS_WAIT_REG" --query "value[].message" -o tsv 2>&1 | grep -v -i registrationtoken | head -12
}

# One field (output, exitCode) of a run command that the template ran on the host.
rc_view() { az rest --method get --url "https://management.azure.com$VM_ID/runCommands/$1?api-version=2023-09-01&\$expand=instanceView" --query "properties.instanceView.$2" -o tsv 2>/dev/null; }
rc_view avd-agent output | head -12
[[ "$HOST_OK" == true ]] || reregister_host

# ---- 11. Wait for the session host to report Available -----------------------
log "Waiting for the session host to register (Available)..."
for i in $(seq 1 20); do
  ST="$(az rest --method get --url "https://management.azure.com$HP_ID/sessionHosts/${SH_NAME}?api-version=2022-09-09" --query 'properties.status' -o tsv 2>/dev/null)"
  echo "    [$i] status=$ST"
  [[ "$ST" == "Available" ]] && break
  sleep 15
done

# ---- 12. RemoteHound enrolment (provisioning code from Key Vault) -------------
# The template already enrolled the host, unless the agent step failed first or the
# enrolment did; then remotehound.sh tries again. A failure only warns.
RH_RC="$(rc_view rh-enrol exitCode)"
if [[ "$RH_WANTED" == "true" && "$HOST_OK" == true && ( "$RH_RC" == 0 || "$RH_RC" == 2 ) ]]; then
  ok "RemoteHound: $SH_NAME enrolled."
elif [[ "$RH_WANTED" == "true" ]]; then
  [[ "$ST" == "Available" ]] || warn "session host not Available (status=${ST:-none}) — enrolling in RemoteHound anyway, so you can reach it"
  ./remotehound.sh "$SH_NAME" || warn "RemoteHound enrolment did not complete (re-run ./remotehound.sh $SH_NAME)"
fi

# A host that never became Available cannot serve desktops: stop here, loudly.
[[ "$ST" == "Available" ]] || die "$SH_NAME never became Available in $HOSTPOOL (status=${ST:-none}). The VM is still there: see CLAUDE.md gotchas, or ./destroy.sh and ./deploy.sh again."

# ---- 13. Admin toolset (Chocolatey packages + RSAT) -------------------------
if [[ "${AVD_INSTALL_SOFTWARE}" == "true" ]]; then
  ./software.sh "$SH_NAME" || log "WARNING: software.sh reported a problem (re-run ./software.sh)"
fi

echo
ok "AVD on-demand stack deployed."
echo "    RG          : $AVD_RG   Host pool: $HOSTPOOL ($POOL_TYPE)"
echo "    Session host: $SH_NAME  ($VM_SIZE, Win11 multi-session, AAD-joined)"
echo "    Connect     : https://client.wvd.microsoft.com/arm/webclient/index.html  (sign in as $ASSIGN_PRINCIPAL)"
echo "    Admin pw    : Key Vault $KEY_VAULT_NAME / $ADMIN_SECRET_NAME"
