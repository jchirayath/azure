# AXA Cloud — Configuration Reference

Complete configuration of the on-demand `axa` VM and its portal. This file is part
of the base install: it is baked onto every VM at `/etc/aza/CONFIGURATION.md`.

Two projects make up the system:

| Project | Role |
|---|---|
| **CreateAzaAzure** | Builds + fully provisions the `axa` Ubuntu VM (all services, security, monitoring). |
| **OnDemandPortal** | Captures the box as a golden image and serves a web portal (`aspl`) to deploy/start/stop/destroy it on demand. |

---

## 1. Azure resources

| Resource | Name | RG | Notes |
|---|---|---|---|
| Subscription | `JacobAzure` | — | tenant `aspl.net` (`6308c3aa-…`) |
| VM (ephemeral) | `axa` (Standard_D4s_v3, Ubuntu 22.04, TrustedLaunch) | `rg-axa` | built/destroyed on demand |
| Key Vault (RBAC) | `kv-axa-westus3` | `rg-axa` | all secrets |
| Compute Gallery + image | `galAxa` / `axa-img` | `rg-platform` | golden image (persistent) |
| Portal Function App | `aspl` → `aspl.azurewebsites.net` | `rg-platform` | Python, Consumption, Easy Auth |
| DNS zone | `az.aspl.net` | `rg-dns` | delegated from BIND `aspl.net` |
| VM self-stop identity | `axa-vm-identity` | `rg-platform` | VM Contributor on rg-axa |
| Portal identity | system MI of `aspl` | — | Contributor on rg-axa, DNS Zone Contributor on rg-dns, KV Secrets User |

`rg-platform` and `rg-dns` are **persistent**; `rg-axa` is filled/emptied on demand (the RG itself is kept so role assignments survive).

---

## 2. Services & reverse proxy

All web services sit behind nginx on the VM with a Let's Encrypt cert for the
cloudapp FQDN. Base URL: `https://axa.westus3.cloudapp.azure.com/` (also
`https://axa.az.aspl.net/`).

| Path | Service | Backend | Auth | Secret (Key Vault) |
|---|---|---|---|---|
| `/` | Tools landing page | nginx static | none | — |
| `/guacamole/` | Apache Guacamole (Docker) | :8080 | guacadmin login | `guacAdminPassword` |
| `/db/` | Adminer DB editor (Docker) | :8085 | **Azure AD** (oauth2-proxy) | — |
| `/shell/` | ttyd web terminal | :7681 | **Azure AD** (oauth2-proxy) | — |
| `/webmin/` | Webmin | :10000 (https) | root login | `webminPassword` |
| `/kibana/` | Kibana | :5601 | **Azure AD** (oauth2-proxy) | — |
| `/grafana/` | Grafana | :3000 | admin login | `grafanaAdminPassword` |
| `/prometheus/` | Prometheus | :9090 (route-prefix /prometheus) | **Azure AD** (oauth2-proxy) | — |
| `/splunk/` | Splunk Free | :8000 (root_endpoint /splunk) | admin login | `splunkAdminPassword` |
| `/netdata/` | Netdata (real-time metrics) | :19999 | **Azure AD** (oauth2-proxy) | — |
| `/ntopng/` | ntopng (live traffic analyzer) | :3001 (http-prefix /ntopng) | **Azure AD** + own login (admin) | — |
| `/privoxy/` | Privoxy (note: forward proxy on :8118) | :8118 | — | — |
| `/health.json` | service health (for portal dots) | static file | none | — |
| `/oauth2/` | oauth2-proxy (AAD gate) | :4180 | — | — |

Other listeners: SSH :22, node_exporter :9100 (internal), guacd :4822 (internal),
Elasticsearch :9200 (internal), Postfix 25/587/465/143/993.

### Auth model
- **Azure AD (oauth2-proxy)** gates `/shell/`, `/db/`, `/kibana/`, `/prometheus/` —
  one Microsoft login (tenant-locked, AAD app `axa-vm-tools`). No passwords.
- **Service-native logins**: Guacamole, Grafana, Webmin, Splunk (passwords vaulted).
- **Forward proxy**: Privoxy is an HTTP proxy on `:8118` (not a reverse-proxied web app).

### Hardening & public attack surface
- **SSH**: key-only (`PasswordAuthentication no`, pubkey only, root login key-only).
- **fail2ban** (all services): `sshd` (SSH); `aza-weblogin` (failed POST logins to
  Guacamole/Grafana/Webmin/Splunk via the nginx access log — without false-banning the
  AAD/oauth2 GET redirect flow); `nginx-botsearch` (scanners); `postfix-sasl`/`dovecot`
  (mail); `recidive` (repeat offenders → 1-week all-ports ban). The AAD-gated tools
  (`/shell`,`/db`,`/kibana`,`/prometheus`) are brute-force-protected by Azure AD itself.
- **NSG (the public boundary)**: default-deny; **only `22`, `80`, `443`, `8118`, `587`
  (mail submission) are open to the internet.** Every other service is reached through
  nginx (TLS + the AAD gate).
- **node_exporter / Elasticsearch / MySQL / oauth2-proxy / ttyd / Adminer** bind to
  **localhost** — never public listeners.
- **UFW** allows the service ports so the NSG is the single effective gate; truly-internal
  backends stay localhost-bound regardless.
- **On-demand ports**: the portal can open/close the service ports
  (`8080`/`10000`/`3000`/`8000`/`5601`/`9090`/`3011` Uptime Kuma + mail) at the NSG on
  demand. Kibana & Prometheus have **no native auth** — opening them exposes them raw (the portal warns).
  See [On-demand ports](#on-demand-ports-firewall) under the portal.

### Mail relay (authenticated submission, multi-domain, DKIM)
Postfix is an **authenticated submission relay** on `:587` (STARTTLS required, cyrus
SASL — **not an open relay**) that **delivers directly** (outbound `:25` is open on this
subscription) and signs every message with **OpenDKIM**. Reverse DNS (PTR) is set on the
public IP (`reverseFqdn` → cloudapp FQDN) for valid FCrDNS.
- **SASL user**: `relay` (realm = cloudapp FQDN), password in Key Vault `mailRelayPassword`.
  Clients submit as `relay@<cloudapp-fqdn>` over `:587` with AUTH LOGIN/PLAIN + TLS.
- **Domains** (`MAIL_DOMAINS` in `config.sh`): each gets its own DKIM key/selector
  (`mail`). Currently **`az.aspl.net`** only — `poker-mates.com` moved to betty.aspl.net
  (`../PodcastHost`), whose IP is the one its SPF now lists.
- **DNS per domain** (in each domain's zone): `mail._domainkey.<d>` (DKIM),
  `<d>` SPF `v=spf1 a:axa.az.aspl.net mx ~all`, `_dmarc.<d>` DMARC `p=none`. The module
  writes the exact records to **`/etc/aza/mail-dns.txt`**. `az.aspl.net` records are
  published in Azure DNS; external domains are published at their own DNS host.
- **fail2ban**: `postfix-sasl` jail covers `:587` brute-force. **Spamhaus**: the IP must
  stay unlisted (it cleared once PTR was set); re-check if delivery degrades.

---

## 3. Key Vault secrets (`kv-axa-westus3`)

| Secret | Used by | Created by |
|---|---|---|
| `mysqlRootPassword` | local MySQL root | `deploy.sh` (`seed_secret`) |
| `guacDbPassword` | local Guacamole DB user (only if `GUAC_USE_LOCAL_MYSQL=true`) | `deploy.sh` |
| `guacamoleHost` / `guacamoleUser` / `guacamolePassword` | external Guacamole DB (default) | `deploy.sh` from `.env` `GUAC_SQL_*` — **exists only here; required on a fresh vault** |
| `guacAdminPassword` | Guacamole `guacadmin` web login | `deploy.sh` |
| `grafanaAdminPassword` | Grafana `admin` | `deploy.sh` |
| `webminPassword` | Webmin `root` | `deploy.sh` |
| `splunkAdminPassword` | Splunk `admin` | `deploy.sh` |
| `mailRelayPassword` | SASL relay user, port 587 | `deploy.sh` |
| `uptimeKumaPassword` | Uptime Kuma `admin` (portal Credentials page) | `deploy.sh` (was manual until 2026-11) |
| `vmToolsClientId` / `vmToolsClientSecret` / `vmToolsCookieSecret` | oauth2-proxy (AAD gate for /shell, /db, /kibana, /prometheus) | `deploy.sh` step 4b (AAD app `axa-vm-tools`) |
**The vault is axa's only** (2026-11-29, `../platform/README.md`): the `betty*`
secrets moved to `kv-betty-599284`, the `apple*` / `golfhound*` signing material to
the shared `kv-platform-462731`, and `avdAdminPassword` to AVD's `kv-avd-462731`.
A rollback copy of `avdAdminPassword` stays here until the portal is redeployed with
app setting `AVD_KV_NAME` (`3-provision-portal.sh`); delete it then
(`az keyvault secret delete --vault-name kv-axa-westus3 -n avdAdminPassword`).
Deleting `rg-axa` deletes the vault. `destroy.sh` therefore refuses while any secret outside
the AXA set above is present (`ALLOW_FOREIGN_SECRETS=true` overrides), and keeps the
vault soft-deleted (90 days) unless `PURGE_KV=true`; `deploy.sh` **recovers** a
soft-deleted vault of the same name (`KV_PURGE_DELETED=true` to purge instead).
Deleting the vault also deletes the role assignments on it (VM identity, portal
identity, `AAD DC Administrators`) — rerun `deploy.sh` and
`../OnDemandPortal/3-provision-portal.sh` to restore them.

Read in the portal **Credentials** page (`/credentials`) via the Function's managed
identity (Key Vault Secrets User). The VM also keeps `webssh`/Guacamole creds in
`/etc/aza/` (root-only) for the keepalive and operator reference.

---

## 4. Guacamole

- Uses an **external MySQL** (persists connections/users across rebuilds): host/user
  from `guacamoleHost`/`guacamoleUser`/`guacamolePassword`. Toggle with
  `GUAC_USE_LOCAL_MYSQL` in `config.sh`.
- Container env: `GUACD_HOSTNAME=guacd`, `MYSQL_HOSTNAME=<host>`. `guacadmin` reset to
  `guacAdminPassword`. A 3-min keepalive (`aza-guac-keepalive.timer`) keeps the DB
  pool warm (external DBs drop idle connections).

---

## 5. DNS

- **cloudapp**: `axa.westus3.cloudapp.azure.com` (VM), `aspl.azurewebsites.net` (portal) — always valid TLS.
- **Custom (Azure DNS `az.aspl.net`, delegated from BIND `aspl.net`)**:
  - `axa.az.aspl.net` → A → VM public IP (updated by the portal on each deploy).
  - `portal.az.aspl.net` → CNAME → `aspl.azurewebsites.net`.
- **BIND `aspl.net`**: `portal.aspl.net` CNAME → `aspl.azurewebsites.net`; `az` NS delegation to Azure.
- Custom domains are bound on the `aspl` Function App with free **App Service managed
  certificates** (SNI) — `../OnDemandPortal/3-provision-portal.sh` binds them from
  `PORTAL_CUSTOM_DOMAINS` and adds their Entra redirect URIs.
- Mail records in `az.aspl.net` (`@` SPF, `_dmarc`, `mail._domainkey`) are published
  **by hand** from `/etc/aza/mail-dns.txt` (module 40). The SPF lists the VM IP and the
  DKIM TXT matches the private key in `/etc/opendkim/keys` (backed up by `backup.sh`);
  a fresh build makes a new key → republish `mail._domainkey`. `uptime` CNAME →
  `axa.az.aspl.net` is set by `deploy.sh`.

---

## 6. Monitoring & log collection

### Metrics — Prometheus → Grafana
- `node_exporter` (:9100) → host CPU/mem/disk/network.
- Prometheus (`/opt/prometheus/prometheus.yml`) scrapes `node` (:9100) + `prometheus`
  (`/prometheus/metrics`). Served under `/prometheus/`.
- Grafana datasources provisioned (`/etc/grafana/provisioning/datasources/aza.yaml`):
  **Prometheus** (default) + **Elasticsearch** (`filebeat-*`). Dashboard: **Node
  Exporter Full** (`/grafana/d/.../node-exporter-full`).

### Logs — Filebeat → Elasticsearch/Kibana
- Filebeat ships `/var/log/{syslog,auth.log}`, nginx, mysql + the `system` module → ES.
- `filebeat setup` (with `setup.kibana.path=/kibana`) created the `filebeat-*` data
  view + dashboards. View in Kibana → Discover / Dashboards.

### Logs — Splunk
- `inputs.conf` monitors syslog, auth.log, nginx, mysql, fail2ban → index `main`.

---

## 7. On-demand portal (`aspl`)

`https://aspl.azurewebsites.net` — Azure AD Easy Auth (tenant-locked, app `aspl`).

- **Landing** (`/`): VM status card + quick Start/Stop, technical/service links (with
  live green/red **health dots** from `/api/health` ← VM `/health.json`), and the
  full external tools list.
- **VM Manager** (`/vm`): Deploy / Start / Stop / Destroy, Connect (web SSH / Guacamole
  / SSH cmd), Services, and the **keep-running Hold**.
- **Operations** (`/ops`): cost & running-hours, scheduled start/stop, snapshot &
  image manager, activity log, and DNS editor (see below).
- **Credentials** (`/credentials`): service passwords from Key Vault (masked, reveal/copy);
  DB rows also show host + database name.
- **Azure Virtual Desktop** (on-demand stack — see sibling project `CreateAvdAzure`):
  landing-page box with **Deploy / Start / Stop / Destroy** + live status + a **Connect**
  link to the AVD web client (`client.wvd.microsoft.com`). Own RG **`rg-avd`**: persistent
  control plane (host pool `hp-avd` Pooled multi-session, app group `ag-avd-desktop`,
  workspace `ws-avd`, vnet — reverse-connect, no inbound) + the ephemeral session host
  `avdhost0` (Win11 multi-session, AAD-joined). **Deploy** = ARM-deploy `avd-sessionhost.json`
  with a fresh registration token (a managed run command installs/registers the AVD agent).
  **Idle auto-stop**: the `scheduler` timer's `run_avd_idle()` deallocates the host after
  `AVD_IDLE_MINUTES` (30) with **no Active** sessions (tag `avdIdleSince`). Portal MI:
  Virtual Machine Contributor + Desktop Virtualization Reader on `rg-avd`, plus the custom role
  AVD Session Host Registration on the host pool. Connect needs
  Desktop Virtualization User (app group) + Virtual Machine User Login (VM/RG) — granted
  by `CreateAvdAzure/deploy.sh`. The original `rg-avd-quickstart-…` was deleted (its host's
  machine token had expired after months off → `EXPIRED_MACHINE_TOKEN`).
- **API**: `/api/{status,deploy,start,stop,destroy,hold,secrets,health,cost,schedule,
  snapshots,snapshot,images,image,activity,dns,ports,avd}`. Long ops are non-blocking; the UI polls `/api/status`.

### Operations page (`/ops`)
- **Cost / hours**: month-to-date spend for `rg-axa` (Cost Management API) + current-session
  uptime and an estimated session cost (VM start time × retail hourly rate from the public
  Azure Retail Prices API). Cost data lags ~8–24h.
- **Scheduled start/stop**: a daily window (start/stop time, ISO weekdays Mon=1…Sun=7, tz)
  stored as **`rg-axa` RG tags** (`schedEnabled/Start/Stop/Days/Tz`). A Function **timer**
  (every 15 min) resumes a deallocated VM inside the window and deallocates a running VM
  outside it (a keep-running Hold overrides stop). It only *resumes* an existing VM — never deploys.
- **Snapshots & images**: list/create/delete OS-disk snapshots and **restore** (swaps the
  VM's OS disk from a snapshot; deallocates first). Lists gallery image versions, **recapture**
  (snapshot running VM → next image version), and **Set current** (repoints the portal's
  `IMAGE_ID`, restarts the app).
- **Activity log**: recent control-plane events for `rg-axa` (who started/stopped/deleted, when).
- **DNS**: view all records in `az.aspl.net`; add/update/delete A/CNAME/TXT/MX (NS/SOA read-only).

Extra portal MI roles for the above: **Cost Management Reader** + **Monitoring Reader**
(subscription), **Contributor** on the `galAxa` gallery (recapture), **Website Contributor**
on the `aspl` app (self-repoint `IMAGE_ID`).

### Lifecycle & cost control
- **Deploy** = ARM deploy of the VM from the golden image (specialized, ~3–5 min).
- **Stop** = deallocate (compute billing stops). **Start** = resume. **Destroy** = delete the VM stack (RG kept).
- **Idle auto-stop**: in-VM `aza-idle.timer` (every 5 min) deallocates the VM after
  `/etc/aza/idle-minutes` (default 30) with no interactive session (SSH/web-SSH/RDP/guacd).
- **Keep-running Hold**: portal sets VM tag `keepUntil` (epoch); the idle agent skips
  auto-stop while active. Set days in the portal; `0` clears.

---

## 8. Provisioning modules (run order)

`00`-base · `10`-firewall(UFW) · `15`-fail2ban · `20`-mysql · `25`-guacamole ·
`27`-dbeditor(Adminer) · `28`-vmtools-auth(oauth2-proxy) · `30`-nginx(+TLS) ·
`35`-privoxy · `40`-mail(relay+DKIM) · `50`-lynis · `55`-webmin · `60`-elk(ES/Kibana/
Logstash/Grafana/Prometheus) · `62`-monitoring(node_exporter/datasources/dashboard/
filebeat) · `65`-splunk · `70`-pentest · `72`-nettools(Netdata/ntopng/blackbox/Uptime
Kuma/CLI) · `75`-webssh(ttyd) · `80`-idle-shutdown · `85`-health · `90`-snapshot.
Toggle each with `ENABLE_*` in `config.sh`.

### Real-time network tools (module 72)
- **CLI** (via `/shell`): `mtr`, `iftop`, `nload`, `bmon`, `nethogs`, `iptraf-ng`, `vnstat`,
  `iperf3`, `speedtest-cli`, `tcptraceroute`.
- **Netdata** `/netdata/` — per-second host/network metrics (localhost:19999, AAD-gated).
- **ntopng** `/ntopng/` — live traffic/flow analyzer (localhost:3001, AAD-gated; own admin login).
- **blackbox_exporter** (localhost:9115) — ICMP/TCP/HTTP/DNS latency probes scraped by
  Prometheus; **Blackbox** Grafana dashboard (id 13659) imported. Latency/uptime in Grafana.
- **Uptime Kuma** (Docker, `:3011`) — uptime/probe monitors with its own login; **closed by
  default**, opened on demand from the portal (Operations → Ports). No TLS on the raw port.

---

## 9. Backup / restore

`OnDemandPortal` uses a golden image, so the box rebuilds identically. For user data,
`CreateAzaAzure/backup.sh` rsyncs `/home`, `/root`, `/usr/local/bin`, `/etc/aza`,
`/etc/opendkim/keys` (logs excluded) to `./backups`; `restore.sh` pushes it back.
Guacamole data persists in the external DB regardless.

**Not backed up** (lost on a from-scratch rebuild unless the box is recaptured as an
image first): Docker volumes (Uptime Kuma history/accounts, Adminer), Elasticsearch /
Splunk indexes, Grafana DB, Netdata/ntopng state, Let's Encrypt account + certs
(re-issued), anything installed by hand (e.g. a RemoteHound client — enrolment is
manual, not in any script).

---

## 10. Operational runbook

```bash
# Portal: open https://aspl.azurewebsites.net (AAD sign-in) → Deploy / Start / Stop / Destroy

# SSH to the VM
ssh -i ~/.ssh/aza_ed25519 azureuser@axa.westus3.cloudapp.azure.com

# On the VM
sudo systemctl status <svc>            # nginx, mysql, grafana-server, prometheus, kibana, ttyd, fail2ban
sudo docker ps                         # some-guacamole, some-guacd, adminer, oauth2-proxy
cat /etc/aza/CONFIGURATION.md          # this file
cat /etc/aza/idle-minutes              # idle timeout (0 disables auto-stop)

# Recapture the golden image after changing the box (OnDemandPortal/)
IMAGE_VERSION=1.0.x ./1-capture-image.sh
az functionapp config appsettings set -g rg-platform -n aspl --settings \
  IMAGE_ID=$(az sig image-version show -g rg-platform -r galAxa -i axa-img -e 1.0.x --query id -o tsv)
```

---

## 11. Known limitations
- **External Guacamole DB** (GearHost) drops idle connections — mitigated by the keepalive.
- **Kibana/Prometheus** have no native auth — gated by Azure AD (oauth2-proxy) instead.
- Per-service metric exporters (mysqld/nginx) and Splunk apps are not installed (base config only).
- **Grafana is installed unpinned** (apt.grafana.com stable). On the 2026-11-29 rebuild 13.3.2
  crash-looped from first boot (`Datasource provisioning error: NOT NULL constraint failed:
  data_keys.id`; a known 13.3.x failure on a DB first written by another run/version). Recovery:
  stop grafana-server, move `/var/lib/grafana/grafana.db` aside, start it (fresh DB), reset the
  admin password from `grafanaAdminPassword`, re-run `modules/62-monitoring.sh` for the
  dashboard. If it recurs on a clean build, pin the last good version in `60-elk.sh`.

---

## 12. Rebuild from scratch (what git + Key Vault cover)

Order: secrets → backup → (optional) recapture → teardown → build → image → portal.

1. **Vault first.** Move every non-AXA secret out of `kv-axa-westus3` (see §3) — or
   keep the vault and never delete `rg-axa` as a whole. `destroy.sh` refuses otherwise.
2. `./backup.sh` (needs the VM running; it is idle-stopped by default).
3. Teardown. The live box was built by `deploy.sh` (`az vm create` names `axaVMNic`,
   `axaVNET`), not by the portal bicep (`axa-nic`, `axa-vnet`), so the portal's
   **Destroy** cannot fully remove it (it deletes by bicep names). Use `./destroy.sh`
   (after step 1), or delete the VM/NIC/VNet/disk by name to keep the RG + vault.
4. `VM_DISK_SIZE=30 ./deploy.sh` — one cloud-init boot; needs `.env` only if the vault
   is new (then `GUAC_SQL_*` are required). 30 GB is the Ubuntu 22.04 image minimum;
   the full module set (ELK, Splunk, pentest, Docker images) leaves little room for
   indexes — trim modules or use 64 GB if Splunk/ES will hold data.
5. Publish DNS by hand if the DKIM key changed (`/etc/aza/mail-dns.txt`); the A record
   and `uptime` CNAME are set by `deploy.sh`; the `az` delegation is one-time.
6. `./restore.sh`, then re-enrol any manually installed agent (RemoteHound).
7. Golden image: `IMAGE_VERSION=1.0.9 ../OnDemandPortal/1-capture-image.sh`. A VM from
   an image cannot be smaller than the image's disk: `axa-img:1.0.8` is **100 GB**, so a
   30 GB box needs a new version captured from the 30 GB build. Then point the portal
   at it (`IMAGE_VERSION` in `OnDemandPortal/config.sh` + rerun `3-provision-portal.sh`,
   or Operations → Images → select).
8. `../OnDemandPortal/3-provision-portal.sh` restores the portal identity's roles on
   `rg-axa` and on the vault, and re-applies Easy Auth.
