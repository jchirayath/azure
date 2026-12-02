#!/usr/bin/env bash
# =============================================================================
# avd-portal-role.sh — let the portal's identity register and unregister AVD
# session hosts: a custom role with only the host-pool calls that
# shared._avd_token() and shared.avd_destroy() make, assigned on ONE host pool.
#
# Called by 3-provision-portal.sh; also safe to run alone (idempotent, touches
# nothing but this role and its assignment).
#
#   ./avd-portal-role.sh <portal identity object id> <AVD resource group> <host pool>
#
# NOT Desktop Virtualization Contributor / Host Pool Contributor: those also allow
# deleting the pool or changing application groups and workspaces.
# hostpools/write is the narrowest permission Azure has for creating a registration
# token; it also allows changing the pool's own settings.
# =============================================================================
set -euo pipefail
[[ $# -eq 3 ]] || { echo "usage: $0 <identity object id> <AVD resource group> <host pool>" >&2; exit 2; }
MI="$1" RG="$2" POOL="$3"
ROLE="AVD Session Host Registration"
RG_ID="/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$RG"
SCOPE="$RG_ID/providers/Microsoft.DesktopVirtualization/hostPools/$POOL"

ROLE_JSON="$(mktemp)"
trap 'rm -f "$ROLE_JSON"' EXIT
cat > "$ROLE_JSON" <<JSON
{
  "Name": "$ROLE",
  "Description": "Create a host-pool registration token and remove session hosts (OnDemandPortal Deploy/Destroy). No pool delete.",
  "Actions": [
    "Microsoft.DesktopVirtualization/hostpools/read",
    "Microsoft.DesktopVirtualization/hostpools/write",
    "Microsoft.DesktopVirtualization/hostpools/retrieveRegistrationToken/action",
    "Microsoft.DesktopVirtualization/hostpools/sessionhosts/read",
    "Microsoft.DesktopVirtualization/hostpools/sessionhosts/delete"
  ],
  "NotActions": [],
  "AssignableScopes": ["$RG_ID"]
}
JSON
if [[ -z "$(az role definition list --custom-role-only true --name "$ROLE" --scope "$RG_ID" --query '[0].id' -o tsv)" ]]; then
  az role definition create --role-definition "@$ROLE_JSON" -o none
else
  az role definition update --role-definition "@$ROLE_JSON" -o none
fi

# A new role definition can take a few minutes to become assignable: retry.
for try in $(seq 1 18); do
  if err="$(az role assignment create --assignee-object-id "$MI" --assignee-principal-type ServicePrincipal \
      --role "$ROLE" --scope "$SCOPE" -o none 2>&1)"; then
    echo "$ROLE assigned on $POOL"
    exit 0
  fi
  [[ $try -eq 18 ]] || sleep 10
done
echo "could not assign $ROLE on $SCOPE: $err" >&2
exit 1
