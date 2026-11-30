#!/usr/bin/env bash
# =============================================================================
# restore.sh — push a previously-captured local backup back onto the VM
# (typically after a fresh deploy). Restores home dirs + scripts; not logs.
#
#   ./restore.sh                       # restores the newest backup
#   ./restore.sh backups/aza-20260522-101500   # restore a specific snapshot
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/common.sh"
load_config
require_cmd rsync
az_preflight

RESTORE_DIR="${1:-$BACKUP_DIR/${VM_HOSTNAME}-latest}"
[[ -d "$RESTORE_DIR" ]] || die "Backup directory not found: $RESTORE_DIR"
RESTORE_DIR="$(cd "$RESTORE_DIR" && pwd)"

vm_exists || die "VM $VM_HOSTNAME not found in $VM_RESOURCE_GROUP."
HOST="$(vm_fqdn)"; [[ -z "$HOST" ]] && HOST="$(vm_public_ip)"
[[ -z "$HOST" ]] && die "Could not determine VM address."

warn "About to push $RESTORE_DIR onto $HOST (overwrites matching files)."
read -r -p "Continue? (y/N) " reply
[[ "$reply" =~ ^[Yy]$ ]] || die "Aborted."

SSH_OPTS="-o StrictHostKeyChecking=no -i $VM_SSH_KEY"
for src in "${BACKUP_SOURCES[@]}"; do
  local_path="$RESTORE_DIR$src"      # e.g. <dir>/home  (matches /home on the VM)
  [[ -d "$local_path" ]] || { warn "  no captured data for $src; skipping"; continue; }
  log "  restoring $src"
  # Never copy owners: the backup's files belong to the local (Mac) user, and
  # `sudo rsync -a` would hand e.g. /home/azureuser/.ssh to that uid, which locks
  # sshd out (StrictModes) — found on the 2026-11-29 rebuild. Owners are set below.
  rsync -rlptD --no-owner --no-group -z -e "ssh $SSH_OPTS" --rsync-path="sudo rsync" \
    "$local_path/" "${VM_ADMIN_USER}@${HOST}:${src}/" \
    || warn "restore of $src reported errors."
done

log "  setting owners on the VM"
# shellcheck disable=SC2029,SC2016
ssh $SSH_OPTS "${VM_ADMIN_USER}@${HOST}" 'sudo sh -c "
  for d in /home/*; do u=\$(basename \$d); id \$u >/dev/null 2>&1 && chown -R \$u:\$u \$d; done
  chown -R root:root /root /usr/local/bin /etc/aza 2>/dev/null
  id opendkim >/dev/null 2>&1 && chown -R opendkim:opendkim /etc/opendkim/keys 2>/dev/null
  chmod 700 /home/'"${VM_ADMIN_USER}"'/.ssh 2>/dev/null; true"' \
  || warn "could not set owners — check /home/${VM_ADMIN_USER}/.ssh before logging out"

ok "Restore complete. You may need to restart affected services."
