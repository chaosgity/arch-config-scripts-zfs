sudo tee /usr/local/sbin/clone-be.sh > /dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

POOL="zroot"

if [[ $EUID -ne 0 ]]; then
    echo "Error: Run this script as root (sudo clone-be.sh ...)." >&2
    exit 1
fi

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <source_be@snapshot> <new_be_name> [new_hostname]"
    echo "Example: $0 cachy0@fresh-install cachy-hypr"
    exit 1
fi

SRC_SPEC="$1"
NEW_BE="$2"
NEW_HOSTNAME="${3:-$NEW_BE}"

if [[ "$SRC_SPEC" != *@* ]]; then
    echo "Error: Source must include a snapshot name (e.g., cachy0@fresh-install)." >&2
    exit 1
fi

SRC_BE="${SRC_SPEC%%@*}"
SNAP_NAME="${SRC_SPEC#*@}"

SRC_ROOT="${POOL}/ROOT/${SRC_BE}"
NEW_ROOT="${POOL}/ROOT/${NEW_BE}"

# Validate source snapshot and target dataset
if ! zfs list -t snapshot "${SRC_ROOT}@${SNAP_NAME}" &>/dev/null; then
    echo "Error: Source snapshot '${SRC_ROOT}@${SNAP_NAME}' does not exist." >&2
    exit 1
fi

if zfs list "${NEW_ROOT}" &>/dev/null; then
    echo "Error: Target Boot Environment '${NEW_ROOT}' already exists." >&2
    exit 1
fi

echo "==> Cloning '${SRC_ROOT}@${SNAP_NAME}' into '${NEW_ROOT}'..."

# 1. Clone root dataset and all recursive child datasets (e.g., /home, /home/chaos)
while IFS= read -r ds; do
    REL_PATH="${ds#"${SRC_ROOT}"}"
    TARGET_DS="${NEW_ROOT}${REL_PATH}"

    if [[ -z "$REL_PATH" ]]; then
        # Root dataset gets explicit mountpoint=/ and canmount=noauto
        zfs clone -o mountpoint=/ -o canmount=noauto "${ds}@${SNAP_NAME}" "${TARGET_DS}"
    else
        # Child datasets inherit mountpoint (/home, /home/chaos) from the new root
        zfs clone -o canmount=noauto "${ds}@${SNAP_NAME}" "${TARGET_DS}"
    fi
    echo "  + Cloned: ${TARGET_DS}"
done < <(zfs list -H -o name -r "${SRC_ROOT}")

# 2. Configure ZFSBootMenu properties on the new Boot Environment
echo "==> Setting ZFSBootMenu properties on '${NEW_ROOT}'..."
zfs set org.zfsbootmenu:keysource="${NEW_ROOT}" "${NEW_ROOT}"

CMDLINE=$(zfs get -H -o value org.zfsbootmenu:commandline "${SRC_ROOT}")
if [[ "$CMDLINE" != "-" ]]; then
    zfs set org.zfsbootmenu:commandline="${CMDLINE}" "${NEW_ROOT}"
fi

ROOTPREFIX=$(zfs get -H -o value org.zfsbootmenu:rootprefix "${SRC_ROOT}")
if [[ "$ROOTPREFIX" != "-" ]]; then
    zfs set org.zfsbootmenu:rootprefix="${ROOTPREFIX}" "${NEW_ROOT}"
fi

# 3. Temporarily mount the new root via zfsutil to update hostname and zfs-list.cache
TMP_MNT=$(mktemp -d /tmp/zbm-clone.XXXXXX)
cleanup() {
    if mountpoint -q "${TMP_MNT}"; then
        umount "${TMP_MNT}" || true
    fi
    rmdir "${TMP_MNT}" 2>/dev/null || true
}
trap cleanup EXIT

mount -t zfs -o zfsutil "${NEW_ROOT}" "${TMP_MNT}"

# Update /etc/hostname and /etc/hosts so DHCP leases and prompts identify the BE
OLD_HOSTNAME=$(cat "${TMP_MNT}/etc/hostname" 2>/dev/null || echo "${SRC_BE}")
echo "${NEW_HOSTNAME}" > "${TMP_MNT}/etc/hostname"
if [[ -f "${TMP_MNT}/etc/hosts" ]]; then
    sed -i "s/\b${OLD_HOSTNAME}\b/${NEW_HOSTNAME}/g" "${TMP_MNT}/etc/hosts"
fi

# Rewrite child dataset paths in zfs-list.cache so systemd mounts the cloned /home datasets
CACHE_FILE="${TMP_MNT}/etc/zfs/zfs-list.cache/${POOL}"
if [[ -f "${CACHE_FILE}" ]]; then
    sed -i "s|^${SRC_ROOT}/|${NEW_ROOT}/|g" "${CACHE_FILE}"
fi

umount "${TMP_MNT}"
trap - EXIT
rmdir "${TMP_MNT}"

# 4. Take a clean baseline snapshot of the new Boot Environment
zfs snapshot -r "${NEW_ROOT}@base"

echo "=========================================================="
echo "Success! Created Boot Environment: ${NEW_ROOT}"
echo "Hostname: ${NEW_HOSTNAME} | Initial snapshot: @base"
echo "Reboot and select '${NEW_ROOT}' in ZFSBootMenu."
echo "=========================================================="
EOF

sudo chmod +x /usr/local/sbin/clone-be.sh
