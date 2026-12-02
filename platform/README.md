# platform — shared, long-lived pieces

## Key Vault layout (decided 2026-11-29)

**One vault per application, in that application's resource group**, plus **one shared vault for
secrets nobody's deploy script owns**. The rule: a secret lives in the vault of whoever owns its
lifecycle; if nobody owns it, it lives in `kv-platform-462731`. Never put a secret in a vault that
another project's destroy script deletes.

| Vault | Resource group | Owner | Holds | Protection |
|---|---|---|---|---|
| `kv-axa-westus3` | `rg-axa` | CreateAzaAzure | what `deploy.sh` seeds (list in `CreateAzaAzure/destroy.sh` `AXA_OWNED_SECRETS`), plus `rhProvisionCodeAxa` (RemoteHound provisioning code, operator-written, read by `CreateAxa/remotehound-enrol.sh`; not in that list yet) | soft delete; dies with rg-axa (`destroy.sh` refuses while foreign secrets remain) |
| `kv-avd-462731` | `rg-avd` | CreateAvdAzure | `avdAdminPassword` (session-host local admin), `rhProvisionCodeAvd` (RemoteHound provisioning code, operator-written; read by `deploy.sh` and the portal) | soft delete; dies with rg-avd; `deploy.sh` recovers or recreates it and regenerates the password if missing (the RemoteHound code is not regenerated: re-create it in RemoteHound) |
| `kv-betty-599284` | `rg-podcast` | PodcastHost (betty) | `betty*` | rg-podcast `CanNotDelete` lock |
| `kv-platform-462731` | `rg-platform` | nobody (shared) | `appleApnsKey26C6PU2VJ9`, `appleAscApiKey35T3C33562`, `golfhoundAndroidUploadKeystore`, `golfhoundAndroidUploadKeystorePassword`, `golfhoundSupabaseDbPassword` | purge protection + `CanNotDelete` lock on the vault; no application identity has access |

Access:
- `kv-platform-462731`: the operator (Key Vault Secrets Officer). Add a build identity only when a
  pipeline needs a signing key, scoped to that one vault.
- `kv-avd-462731`: the portal's Function identity (`aspl`) has Key Vault Secrets User
  (`OnDemandPortal/3-provision-portal.sh`, app setting `AVD_KV_NAME`); the operator writes it.
- `kv-axa-westus3`: the axa VM identity and the portal (Secrets User).

## Scripts

- `keyvault.sh` — create/recover `kv-platform-462731` (RBAC, purge protection, lock). Idempotent.
- `move-secrets.sh <from> <to> name…` — copy secrets between vaults without printing values,
  verified by SHA-256; `DELETE_SOURCE=true` soft-deletes the source after a verified copy.
