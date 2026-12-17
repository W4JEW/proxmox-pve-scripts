#!/usr/bin/env bash
#
# pve-rename-vmid.sh
#
# Rename a Proxmox VE VM's VMID, including its ZFS-backed disk dataset(s)
# and its qemu-server config file.
#
# Usage:
#   pve-rename-vmid.sh -o OLD_VMID -n NEW_VMID [-p ZFS_POOL_PATH] [-y] [-d]
#
# Options:
#   -o  Old VMID (required)
#   -n  New VMID (required)
#   -p  ZFS pool dataset path holding the VM disks (default: rpool/data)
#   -y  Skip the interactive confirmation prompt
#   -d  Dry-run: print actions without executing
#   -h  Show this help
#
# Requirements / assumptions:
#   - Must be run as root on a Proxmox VE host.
#   - VM must be stopped.
#   - Storage backend is ZFS (datasets named vm-<VMID>-*).
#   - No HA / replication / firewall / backup-job entries reference the old VMID,
#     OR the operator will handle those separately. The script warns if it finds any.
#   - Companion files handled automatically when present:
#       * /etc/pve/firewall/<VMID>.fw
#
# Exit codes:
#   0  success
#   1  usage / argument error
#   2  pre-check failure
#   3  runtime failure during rename
#
set -euo pipefail

OLD=""
NEW=""
POOL="rpool/data"
ASSUME_YES=0
DRY_RUN=0

usage() {
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-1}"
}

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit "${2:-3}"; }

run() {
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  DRY-RUN: %s\n' "$*"
    else
        eval "$@"
    fi
}

while getopts ":o:n:p:ydh" opt; do
    case "$opt" in
        o) OLD="$OPTARG" ;;
        n) NEW="$OPTARG" ;;
        p) POOL="$OPTARG" ;;
        y) ASSUME_YES=1 ;;
        d) DRY_RUN=1 ;;
        h) usage 0 ;;
        \?) die "Unknown option: -$OPTARG" 1 ;;
        :)  die "Option -$OPTARG requires an argument" 1 ;;
    esac
done

# --- argument validation -----------------------------------------------------

[[ -z "$OLD" || -z "$NEW" ]] && usage 1
[[ "$OLD" =~ ^[0-9]+$ ]] || die "OLD VMID must be numeric: $OLD" 1
[[ "$NEW" =~ ^[0-9]+$ ]] || die "NEW VMID must be numeric: $NEW" 1
[[ "$OLD" == "$NEW" ]] && die "OLD and NEW VMID are identical" 1
[[ $EUID -eq 0 ]] || die "Must be run as root" 1

OLD_CONF="/etc/pve/qemu-server/${OLD}.conf"
NEW_CONF="/etc/pve/qemu-server/${NEW}.conf"
OLD_FW="/etc/pve/firewall/${OLD}.fw"
NEW_FW="/etc/pve/firewall/${NEW}.fw"

# --- pre-checks --------------------------------------------------------------

log "Pre-flight checks for VM ${OLD} -> ${NEW} (pool: ${POOL})"

command -v qm  >/dev/null || die "'qm' not found - are you on a Proxmox host?" 2
command -v zfs >/dev/null || die "'zfs' not found" 2

[[ -f "$OLD_CONF" ]] || die "Source config not found: $OLD_CONF" 2
[[ -e "$NEW_CONF" ]] && die "Target config already exists: $NEW_CONF" 2

if ! qm status "$OLD" 2>/dev/null | grep -q '^status: stopped'; then
    die "VM $OLD is not stopped (or does not exist on this node)" 2
fi

if qm status "$NEW" >/dev/null 2>&1; then
    die "VM $NEW already exists on this node" 2
fi

# Discover datasets matching vm-<OLD>-*
mapfile -t DATASETS < <(zfs list -H -o name -r "$POOL" 2>/dev/null \
    | awk -v p="$POOL" -v o="$OLD" 'index($0, p"/vm-"o"-")==1')

if [[ ${#DATASETS[@]} -eq 0 ]]; then
    warn "No ZFS datasets matched ${POOL}/vm-${OLD}-* (continuing - config-only rename)"
fi

# Check that no target datasets exist
for ds in "${DATASETS[@]}"; do
    new_ds="${ds/\/vm-${OLD}-/\/vm-${NEW}-}"
    if zfs list "$new_ds" >/dev/null 2>&1; then
        die "Target dataset already exists: $new_ds" 2
    fi
done

# Warn on companion references
if [[ -f "$OLD_FW" ]]; then
    log "Found firewall config: $OLD_FW (will be renamed)"
fi
if grep -qE "\b${OLD}\b" /etc/pve/replication.cfg 2>/dev/null; then
    warn "References to VMID $OLD found in /etc/pve/replication.cfg - handle manually"
fi
if grep -rqE "\b${OLD}\b" /etc/pve/ha/ 2>/dev/null; then
    warn "References to VMID $OLD found under /etc/pve/ha/ - handle manually"
fi
if grep -rqE "vmid[: ]+${OLD}\b|[, ]${OLD}[, ]" /etc/pve/jobs.cfg /etc/vzdump.conf 2>/dev/null; then
    warn "References to VMID $OLD found in backup job configs - handle manually"
fi

# --- summary & confirmation --------------------------------------------------

echo
log "Planned actions:"
for ds in "${DATASETS[@]}"; do
    new_ds="${ds/\/vm-${OLD}-/\/vm-${NEW}-}"
    printf '  zfs rename %s -> %s\n' "$ds" "$new_ds"
done
printf '  sed update: %s (vm-%s- -> vm-%s-)\n' "$OLD_CONF" "$OLD" "$NEW"
printf '  mv %s -> %s\n' "$OLD_CONF" "$NEW_CONF"
[[ -f "$OLD_FW" ]] && printf '  mv %s -> %s\n' "$OLD_FW" "$NEW_FW"
echo

if [[ $ASSUME_YES -ne 1 && $DRY_RUN -ne 1 ]]; then
    read -r -p "Proceed? [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]] || die "Aborted by user" 1
fi

# --- execute -----------------------------------------------------------------

log "Renaming ZFS dataset(s)..."
for ds in "${DATASETS[@]}"; do
    new_ds="${ds/\/vm-${OLD}-/\/vm-${NEW}-}"
    run "zfs rename '$ds' '$new_ds'"
done

log "Updating disk references in config..."
run "sed -i 's|vm-${OLD}-|vm-${NEW}-|g' '$OLD_CONF'"

log "Moving config file..."
run "mv '$OLD_CONF' '$NEW_CONF'"

if [[ -f "$OLD_FW" ]]; then
    log "Moving firewall config..."
    run "mv '$OLD_FW' '$NEW_FW'"
fi

# --- verification ------------------------------------------------------------

echo
log "Verification:"
if [[ $DRY_RUN -ne 1 ]]; then
    echo "--- qm config $NEW ---"
    qm config "$NEW"
    echo "--- zfs datasets ---"
    zfs list -H -o name -r "$POOL" | grep -- "/vm-${NEW}-" || true
    echo "--- qm showcmd $NEW (dry preview) ---"
    qm showcmd "$NEW" || warn "qm showcmd failed - inspect config manually"
fi

echo
log "Done. To boot the VM: qm start $NEW"
log "Rollback (only if VM not yet started):"
log "  for ds in $(printf '%s ' "${DATASETS[@]}"); do zfs rename \"\${ds/\\/vm-${OLD}-/\\/vm-${NEW}-}\" \"\$ds\"; done"
log "  sed -i 's|vm-${NEW}-|vm-${OLD}-|g' $NEW_CONF && mv $NEW_CONF $OLD_CONF"
[[ -f "$NEW_FW" && ! -f "$OLD_FW" ]] && log "  mv $NEW_FW $OLD_FW"

exit 0
