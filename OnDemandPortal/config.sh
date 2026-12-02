# =============================================================================
# OnDemandPortal — shared configuration (non-secret, committed).
# Sourced by the local foundation scripts (1-capture-image.sh, etc.).
# The Function App reads the same values from its App Settings (set by
# 3-provision-portal.sh), so there is ONE source of truth.
# =============================================================================

# ---- Subscription / target VM (must match CreateAzaAzure) -------------------
AZURE_SUBSCRIPTION="${AZURE_SUBSCRIPTION:-JacobAzure}"
VM_REGION="${VM_REGION:-westus3}"

# The ephemeral VM the portal builds/destroys on demand.
VM_RESOURCE_GROUP="${VM_RESOURCE_GROUP:-rg-axa}"   # kept; emptied when "down"
VM_HOSTNAME="${VM_HOSTNAME:-axa}"
VM_SIZE="${VM_SIZE:-Standard_D4s_v3}"
VM_ADMIN_USER="${VM_ADMIN_USER:-azureuser}"

# ---- Custom DNS (managed by CreateAzaAzure; portal just updates the A record) -
DNS_ZONE="${DNS_ZONE:-az.aspl.net}"
DNS_RECORD="${DNS_RECORD:-axa}"
DNS_ZONE_RG="${DNS_ZONE_RG:-rg-dns}"

# ---- Persistent platform (created once, never torn down) --------------------
PLATFORM_RG="${PLATFORM_RG:-rg-platform}"
GALLERY_NAME="${GALLERY_NAME:-galAxa}"               # Azure Compute Gallery (alphanumeric only)
IMAGE_DEF="${IMAGE_DEF:-axa-img}"                    # image definition name
IMAGE_VERSION="${IMAGE_VERSION:-1.0.11}"              # latest golden image; bump when you recapture
IMAGE_PUBLISHER="${IMAGE_PUBLISHER:-aspl}"
IMAGE_OFFER="${IMAGE_OFFER:-axa}"
IMAGE_SKU="${IMAGE_SKU:-ubuntu2204}"

# (unused) The Function runs as its SYSTEM-assigned identity; no user-assigned
# axa-portal-identity exists. Kept so old overrides do not break.
PORTAL_IDENTITY="${PORTAL_IDENTITY:-axa-portal-identity}"
# User-assigned identity attached to each VM so it can deallocate itself when idle.
VM_IDENTITY="${VM_IDENTITY:-axa-vm-identity}"

# ---- Portal hosting ---------------------------------------------------------
STATIC_WEBAPP="${STATIC_WEBAPP:-axa-portal-swa}"      # (unused — superseded by the Function App)
FUNCTION_APP="${FUNCTION_APP:-aspl}"                  # Function App serving the portal UI + API (aspl.azurewebsites.net)
# Storage account for Functions — global-unique, 3-24 lowercase alnum. Derived
# deterministically from the subscription in 3-provision-portal.sh (stable across runs).
FUNCTION_STORAGE="${FUNCTION_STORAGE:-}"
PORTAL_REGION="${PORTAL_REGION:-westus2}"             # SWA free tier regions are limited

# Custom hostnames bound to the Function App, each with a free App Service managed
# certificate (SNI). DNS must already point at <app>.azurewebsites.net:
#   portal.az.aspl.net -> CNAME in Azure DNS (rg-dns/az.aspl.net)
#   portal.aspl.net    -> CNAME at the aspl.net registrar/BIND (outside Azure)
# Each also needs the redirect URI https://<host>/.auth/login/aad/callback on the
# Entra app — 3-provision-portal.sh adds them.
PORTAL_CUSTOM_DOMAINS="${PORTAL_CUSTOM_DOMAINS:-portal.az.aspl.net portal.aspl.net}"

# Who may sign in. The Entra app's service principal has "Assignment required"
# ON, so only users/groups assigned to the app get past Easy Auth (a tenant
# account alone is not enough). PORTAL_USERS: space-separated UPNs (unique).
# PORTAL_GROUPS: space-separated group OBJECT IDs of security groups — display
# names are refused (not unique in Entra; a look-alike group could get access),
# as are Microsoft 365 groups. Assigned idempotently. Keep the list OUT of this public repo: set it in
# OnDemandPortal/.env (gitignored) or the environment. Empty = leave the
# current assignments alone.
PORTAL_USERS="${PORTAL_USERS:-}"
PORTAL_GROUPS="${PORTAL_GROUPS:-}"

# ---- Cost dashboard ---------------------------------------------------------
# Display-only monthly spend target shown on the Operations page (no Azure budget
# / alerts are created — just MTD vs this number + remaining headroom).
MONTHLY_BUDGET_USD="${MONTHLY_BUDGET_USD:-150}"

# ---- Podcast host (ALWAYS-ON stack — see ../PodcastHost) ---------------------
# A separate small VM in its own RG running Castopod. The portal shows its
# status and can start it after an unplanned stop; it deliberately cannot stop
# or destroy it, and no schedule/idle automation here touches PODCAST_RG.
# Leave PODCAST_RG empty to hide the card entirely.
PODCAST_RG="${PODCAST_RG:-rg-podcast}"
PODCAST_VM="${PODCAST_VM:-podcast}"
PODCAST_DOMAIN="${PODCAST_DOMAIN:-podcast.aspl.net}"
# Full RSS feed URL, known only after the show is created in Castopod
# (https://podcast.aspl.net/@<show>/feed.xml). Optional; the card links to the
# site until it is set.
PODCAST_FEED="${PODCAST_FEED:-}"

# ---- Azure Virtual Desktop (on-demand stack — see ../CreateAvdAzure) ----------
# Portal MI gets Virtual Machine Contributor + Desktop Virtualization Reader on AVD_RG
# and AVD Session Host Registration on AVD_HOSTPOOL (granted in provision). The session host is discovered by AVD_VM_PREFIX (unique name
# per deploy), so there is no fixed AVD_VM.
AVD_RG="${AVD_RG:-rg-avd}"
AVD_HOSTPOOL="${AVD_HOSTPOOL:-hp-avd}"
AVD_WORKSPACE="${AVD_WORKSPACE:-ws-avd}"
AVD_VM_PREFIX="${AVD_VM_PREFIX:-avdh}"
AVD_VM_SIZE="${AVD_VM_SIZE:-Standard_D4ds_v4}"
AVD_ADMIN_USER="${AVD_ADMIN_USER:-avdadmin}"
AVD_ADMIN_SECRET="${AVD_ADMIN_SECRET:-avdAdminPassword}"
AVD_KV_NAME="${AVD_KV_NAME:-kv-avd-462731}"   # AVD's own vault (../CreateAvdAzure/config.sh KEY_VAULT_NAME)
AVD_IDLE_MINUTES="${AVD_IDLE_MINUTES:-30}"   # auto-deallocate host after N min with no Active sessions
# RemoteHound provisioning code in AVD_KV_NAME; a portal Deploy enrols the new host with it
# (absent secret = deploy without enrolment). README "RemoteHound enrolment".
AVD_RH_SECRET="${AVD_RH_SECRET:-rhProvisionCodeAvd}"
