# CLAUDE.md — CreateAvdAzure

On-demand **Azure Virtual Desktop** in its own RG, with deploy/start/stop/destroy +
idle auto-stop driven by the `aspl` portal — mirroring the AXA VM model. Built after
the original `rg-avd-quickstart-…` AVD broke (its session host sat deallocated ~7
months and the machine token expired → `EXPIRED_MACHINE_TOKEN`, host `Unavailable`).

## Architecture
- **`rg-avd`** (kept). Persistent control plane: host pool `hp-avd` (Pooled,
  BreadthFirst), app group `ag-avd-desktop` (Desktop), workspace `ws-avd`, vnet/subnet
  (no public IP — AVD uses **reverse connect**, zero inbound). The **session host VM**
  (`avdh<6 hex>`, Win11 24H2 multi-session, TrustedLaunch, **Azure AD-joined**, Standard SSD) is the
  deploy/destroy target.
- **Agent registration** uses a fresh host-pool **registration token**. `deploy.sh` and the portal
  both deploy `infra/sessionhost.bicep`, whose **managed run command** `avd-agent` installs the AVD
  Agent + BootLoader during provisioning. The deployment fails when the host does not register.
- **Secrets on the host** (the token and the RemoteHound code) travel as **custom data**, which the
  scripts delete. Never pass them as run-command parameters (see GOTCHAS).
- **Connect**: AVD web client `https://client.wvd.microsoft.com/arm/webclient/index.html`,
  sign in with the assigned AAD user. No inbound RDP port.

## Files
| File | Role |
|---|---|
| `config.sh` | names, region, pool type, image, sizes, assigned principal, agent URLs |
| `deploy.sh` | foundation (RG/network/host pool/app group/workspace/roles) + session host + register + wait Available |
| `destroy.sh` | unregister + delete session host VM/NIC/disk (`--all` deletes the RG) |
| `infra/sessionhost.bicep` | VM + AAD-join + (optional) run command `avd-agent` (`avd-agent-install.ps1`) + (optional) RemoteHound enrol (`rhProvisionCode`) |
| `remotehound.sh` / `remotehound-enrol.ps1` | RemoteHound enrolment: enrolment of a running host, code encrypted to a one-time key from `remotehound-key.ps1` (README "RemoteHound enrolment") |

## Connect prerequisites (all set by deploy.sh)
1. **Desktop Virtualization User** on the app group (to see/launch the desktop).
2. **Virtual Machine User Login** on the VM **and** at the `rg-avd` scope (so AAD sign-in
   works on redeployed hosts; the portal MI can't assign roles, so this is granted to the
   user at RG scope once).
3. Host pool custom RDP property **`enablerdsaadauth:i:1`** (AAD auth for AAD-joined hosts).

## Portal integration (OnDemandPortal)
- `/api/avd?action=deploy|destroy|start|stop` + GET status. `shared.avd_deploy()` generates
  a token, reads the local-admin password from Key Vault (`avdAdminPassword`), and ARM-deploys
  `api/avd-sessionhost.json` (compiled from the bicep). `avd_destroy()` unregisters + deletes.
- **Idle auto-stop**: the `scheduler` timer calls `run_avd_idle()` — deallocates after
  `AVD_IDLE_MINUTES` (30) with no **Active** sessions (tag `avdIdleSince`).
- MI roles on `rg-avd`: Virtual Machine Contributor + Desktop Virtualization Reader; on the host pool
  only: the custom role **AVD Session Host Registration** (`OnDemandPortal/avd-portal-role.sh`). Without
  it Deploy fails with a 403 on `hostPools/write` and Destroy leaves the host listed in the pool.
- App settings: `AVD_RG/AVD_VM_PREFIX/AVD_HOSTPOOL/AVD_WORKSPACE/AVD_VM_SIZE/AVD_ADMIN_USER/AVD_ADMIN_SECRET/AVD_IDLE_MINUTES/AVD_RH_SECRET`.
- `avd_deploy()` also reads `AVD_RH_SECRET` (`rhProvisionCodeAvd`) from `AVD_KV_NAME` and, when it
  is a valid `rhp_` code, passes it as `rhProvisionCode`; absent → deploys without enrolment.

## GOTCHAS
- **Stale AAD device object on redeploy (error `0x801c0083`, "hostnames already exists")**:
  destroying an AAD-joined host does NOT remove its Azure AD device object, so redeploying
  with the **same computer name** fails AAD join → host stays `Unavailable` → can't connect.
  Deleting device objects needs a directory role the automation lacks. **Fix: unique host
  name per deploy** (`SH_NAME=avdh$(openssl rand -hex 3)`; the portal generates `avdh<rand>`
  and discovers the current host by prefix). Old device objects linger harmlessly; an admin
  can prune them in Entra ID → Devices.
- **NAME_ALREADY_REGISTERED** (host stays `Unavailable`, `RDAgentBootLoader` stopped,
  `IsRegistered` not set; seen 2026-12-02): the agent was interrupted while registering, most
  likely by the `Restart-Service` that used to run 8 s after the install. Never restart the
  agent during install; wait for `IsRegistered=1`. `deploy.sh` (`reregister_host`) repairs it
  once by deleting the pool entry and registering again, and exits 1 if the host never becomes
  Available. The portal Deploy waits too, but does not repair.
- **EXPIRED_MACHINE_TOKEN**: a session host off longer than its token lifetime won't start
  the agent (`RDAgentBootLoader` starts then stops). Fix = re-register with a fresh token.
  The idle auto-stop keeps it cycling so it won't sit off for months.
- **`az network vnet subnet show` uses `--vnet-name`, not `-v`** (empty subnet id → bicep
  `LinkedInvalidPropertyId`).
- **Win11 needs TrustedLaunch** (secureBoot + vTPM) — set in the bicep `securityProfile`.
- **AVD agent download links** (`config.sh`, the bicep, both compiled JSONs): Microsoft's
  fwlinks `linkid=2310011` (Agent) and `linkid=2311028` (BootLoader) — the "latest" installers,
  no versioned DSC artifact zip. The old cms `RWrxrH` (BootLoader) went 404 by 2026-11-29 and
  a host then never registers (the run-command fails at the download; deploy.sh hides it).
- **Defender kills inline install commands** (`Behavior:Win32/Powessere.I`, seen 2026-12-02 on
  `avdh2c09f4`): the portal used a CustomScript with one long `powershell -Command "download; install;
  irm … | iex"`. Defender stopped it after a second and the extension still reported success, so the
  host never registered. Run scripts as files through managed run commands. Do not add Defender exclusions.
- **Protected run-command parameters are not secret on Windows** (found 2026-12-02 on `avdha40b3f`): the
  handler puts them on PowerShell's command line, which Windows writes to the `Windows PowerShell` log
  (400/403/600), and script text goes to 4104. Every signed-in user can read both. RemoteHound's `/e`
  script also has the code filled in, so `remotehound-enrol.ps1` swaps it for `$env:` before running it.
  A managed identity with Key Vault access would be worse: any process on the host could use it.
- **AVD metadata region** must support AVD (host pool/app group/workspace) — `westus3` works.
- **Portal MI can't assign RBAC** (only Contributor) → user login role is granted at RG scope
  by `deploy.sh`/an admin, not by the portal at deploy time.
- **Changing the image** means three places: `VM_IMAGE` in `config.sh` (deploy.sh), the
  bicep `imageSku` default (the portal passes no image params), then recompile
  `infra/sessionhost.json`, copy it to `../OnDemandPortal/api/avd-sessionhost.json`, and
  rerun `../OnDemandPortal/3-provision-portal.sh`. The OS disk cannot be smaller than the
  image (~127 GB); `config.sh` `VM_DISK_SIZE` is not passed to the template.

## Dependencies outside rg-avd (check before any rebuild)
- **The Key Vault is AVD's own** since 2026-11-29: `avdAdminPassword` lives in `kv-avd-462731`
  (rg-avd; `config.sh` `KEY_VAULT_NAME`). `deploy.sh` creates or recovers it; the portal reads it
  through app setting `AVD_KV_NAME` (`../OnDemandPortal/3-provision-portal.sh` grants it Key Vault
  Secrets User). `destroy.sh --all` deletes rg-avd and with it this vault (soft-deleted, recovered
  by the next deploy). Layout: `../platform/README.md`.
- The live host `avdh05f627` (built 2026-05-23, Win11 23H2 — out of servicing) had its
  local-admin password reset through the VMAccess extension (`enablevmaccess`) on
  2026-11-22. That is not in git; if it set a value other than the vaulted one, the portal
  shows a stale password. A redeploy uses the vaulted value again.
- **RemoteHound**: new hosts enrol themselves with the provisioning code `rhProvisionCodeAvd`
  (also in `kv-avd-462731`): the bicep run command `rh-enrol`, for `deploy.sh` and the portal;
  `remotehound.sh` enrols a running host by hand. Absent
  secret → skipped. The code is set to keep only the newest N hosts (RemoteHound 0.5.1), so
  each rebuild deletes the previous offline host's entry; hostname replace never matches
  (new `avdh<hex>` name per deploy). The old host `avdh05f627` was enrolled by hand with a one-time code;
  delete its entry in RemoteHound by hand once it is rebuilt.
- **RemoteHound Replace never matches AVD rebuilds**: it matches hostname + OS, and every
  deploy has a new random computer name. Each rebuild leaves the previous host's offline
  entry; delete it in RemoteHound → Devices. Never pass the code through
  `az vm run-command invoke --scripts` (Azure keeps that script in clear) or any run-command parameter.
