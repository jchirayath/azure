# CreateAvdAzure — on-demand Azure Virtual Desktop

A self-contained AVD stack in its own resource group (`rg-avd`), managed like the AXA
VM: **deploy / start / stop / destroy** + **idle auto-stop**, from scripts and the
`aspl` web portal. Pooled multi-session, **Azure AD-joined**, **reverse-connect** (no
inbound ports). No password is stored in git — the session host's local-admin password
lives in Key Vault.

## Quick start
```bash
az login
./deploy.sh            # build rg-avd: host pool + app group + workspace + session host (registers the agent)
./destroy.sh           # remove the session host (keeps the control plane); --all deletes the RG
```

## Connect
Open **https://client.wvd.microsoft.com/arm/webclient/index.html**, sign in with the
assigned Azure AD account (`ASSIGN_PRINCIPAL` in `config.sh`), and launch **SessionDesktop**.
The session host must be **running** (start it from the portal or `az vm start`) and
report **Available** first.

## Lifecycle from the portal
The `aspl` portal (OnDemandPortal) has an **Azure Virtual Desktop** box:
Deploy / Start / Stop / Destroy + live status + Connect link. It auto-stops the host
after 30 min with no active sessions. See `../OnDemandPortal` and `../CreateAzaAzure/CONFIGURATION.md`.

## Config
Edit `config.sh` (names, region, `POOL_TYPE`, `VM_SIZE`, `VM_IMAGE`, `MAX_SESSIONS`,
`ASSIGN_PRINCIPAL`). Everything supports env override, e.g. `VM_SIZE=Standard_D2as_v5 ./deploy.sh`.

## RemoteHound enrolment

Every new session host enrols itself in RemoteHound (`https://rh.aspl.net`, group **Lab**,
built-in device tasks allowed) with a reusable **provisioning code**, so nobody pastes a
one-time code after a rebuild.

- **`deploy.sh`** (step 12, after the host is Available) runs `./remotehound.sh <host>`. It
  reads the code from Key Vault and creates a **managed run command** `rh-enrol` whose
  **protected parameter** `RhCode` carries the code to `remotehound-enrol.ps1` on the host
  (runs as SYSTEM). The run command is deleted afterwards. Re-run by hand any time:
  `./remotehound.sh [host]`.
- **Portal Deploy** (`../OnDemandPortal`, `shared.avd_deploy()`) reads the same secret and
  passes it as the secureString parameter `rhProvisionCode` of `infra/sessionhost.bicep`;
  the CustomScript's `protectedSettings` enrols the host right after the AVD agent install.
- **Secret:** `rhProvisionCodeAvd` in **`kv-avd-462731`** (rg-avd). If it is absent, both
  paths skip the step with a message. A failed enrolment only warns; it never fails a deploy.
  To turn the step off: `AVD_RH_ENROL=false ./deploy.sh`, or delete the secret.
- Needs `jq` on the machine that runs `deploy.sh`. The code is never echoed, never on a
  command line (`ps`) or in a URL, and never in a plain `az vm run-command invoke` script.
  On the host it is visible to local administrators only while the enrolment runs.

**Create the code** in RemoteHound: **Enroll → Connection type → Provisioning: reusable, for
build scripts**. Label `AVD session hosts`, group **Lab**, machine type **Windows**,
enrolments allowed **20**, valid for **365** days, device tasks allowed **Catalog**, **Replace
the old entry of a rebuilt machine** on. The code (`rhp_…`) is shown once. Store it without
echoing it (`--file` keeps it off the command line; `--query name` stops az printing it back):

```bash
read -rs -p 'Provisioning code: ' RH_CODE; echo
az keyvault secret set --vault-name kv-avd-462731 --name rhProvisionCodeAvd \
  --file <(printf '%s' "$RH_CODE") --query name -o tsv
unset RH_CODE
```

**Rotate:** create a new code with the same settings, store it with the command above (a new
secret version), then **revoke** the old code on Enroll → Provisioning codes. Hosts it
enrolled stay. **If the code leaks:** revoke it in RemoteHound at once, then check Devices for
machines you did not expect. To stop builds trying, `az keyvault secret delete` the secret.

**Limits to know:**
- **Replace does not help here.** RemoteHound matches a rebuilt machine by hostname + OS, and
  every deploy gets a new computer name (`avdh<6 hex>`, the Azure AD device workaround). So
  each rebuild leaves the previous host's offline entry behind: delete it in RemoteHound →
  Devices after a rebuild. Each deploy uses one enrolment (20 a year at the settings above).
- **First rebuild after this change:** hosts enrolled earlier by hand with a one-time code
  (`avdh05f627`) are never replaced by a provisioning code. Delete those entries by hand once.
- `kv-avd-462731` dies with rg-avd (`destroy.sh --all`) and comes back, secrets included, when
  `deploy.sh` recovers it. If it was purged, create and store a new code (revoke the old).

See `CLAUDE.md` for architecture + gotchas.
