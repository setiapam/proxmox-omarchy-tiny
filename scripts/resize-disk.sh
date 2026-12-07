#!/usr/bin/env bash
# ==============================================================================
# resize-disk.sh - Grow the Omarchy root filesystem after enlarging the VM disk
#
# Run this INSIDE the Omarchy guest (as root), after you increased the disk size
# in Proxmox (Hardware -> Hard Disk -> Disk size -> Resize).
#
# Why this script exists:
#   Omarchy formats the root disk as Btrfs inside LUKS2 with sector_size=4096.
#   If the partition ends on a boundary that is not a multiple of 4096 bytes,
#   dm-crypt refuses to load the mapping and the machine drops to the LUKS
#   prompt on every boot (or hangs), with a very misleading error:
#
#     device-mapper: reload ioctl on ... failed: Invalid argument
#     The device size is not multiple of the requested sector size.
#
#   The passphrase is still perfectly valid -- `cryptsetup open --test-passphrase`
#   returns 0. Nothing is corrupted; the mapping just cannot be loaded because of
#   the alignment. This script does the alignment arithmetic for you.
# ==============================================================================

set -Eeuo pipefail

DISK="/dev/sda"
PARTNUM="2"
ALIGNMENT=4096

usage() {
  cat <<'EOF'
Usage: resize-disk.sh [OPTIONS]

Options:
  --disk DEV        Whole disk device (default: /dev/sda)
  --part N          Root partition number, the LUKS2 container (default: 2)
  --alignment BYTES LUKS2 sector size to respect (default: 4096)
  -h, --help        Show this help
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --disk) DISK="$2"; shift 2 ;;
    --part) PARTNUM="$2"; shift 2 ;;
    --alignment) ALIGNMENT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }
ok() { printf '  [ok] %s\n' "$*"; }

(( EUID == 0 )) || die "must run as root"
[[ -b "$DISK" ]] || die "$DISK is not a block device"
command -v parted >/dev/null || die "parted is required"
command -v cryptsetup >/dev/null || die "cryptsetup is required"

root_fstype=$(findmnt -no FSTYPE /)
[[ "$root_fstype" == "btrfs" ]] || die "root filesystem is '$root_fstype', this script expects btrfs"

part_dev="${DISK}${PARTNUM}"
[[ -b "$part_dev" ]] || part_dev="${DISK}p${PARTNUM}"
[[ -b "$part_dev" ]] || die "partition $part_dev not found"

mapper=$(findmnt -no SOURCE /)
# /dev/mapper/xxx -> xxx
mapper_name=$(basename "$mapper")
luks_uuid=$(cryptsetup luksUUID "$part_dev" 2>/dev/null || true)
[[ -n "$luks_uuid" ]] || die "$part_dev is not a LUKS container"
command -v cryptsetup >/dev/null && cryptsetup isLuks "$part_dev" || die "$part_dev is not LUKS"

info "disk=$DISK partition=$part_dev mapper=$mapper_name alignment=${ALIGNMENT}B"

total_bytes=$(blockdev --getsize64 "$DISK")
# Align the usable size DOWN to a multiple of the LUKS2 sector size.
usable_bytes=$(( total_bytes - (total_bytes % ALIGNMENT) ))
(( usable_bytes > 0 )) || die "cannot compute usable size from ${total_bytes} bytes"
end_sector=$(( usable_bytes / 512 - 1 ))

info "disk size ${total_bytes} bytes -> partition end sector ${end_sector} (multiple of ${ALIGNMENT}B: $(( (end_sector + 1) * 512 % ALIGNMENT == 0 )) )"

current_end=$(parted -s -m "$DISK" unit s print | awk -F: -v p="$PARTNUM" '$1==p {gsub(/s/,"",$3); print $3}')
if [[ "$current_end" == "$end_sector" ]]; then
  ok "partition already ends at sector ${end_sector}, nothing to grow"
else
  info "resizing partition ${PARTNUM}: ${current_end:-?}s -> ${end_sector}s"
  parted -s "$DISK" unit s resizepart "$PARTNUM" "${end_sector}s"
  partx -u "$DISK" 2>/dev/null || blockdev --rereadpt "$DISK" 2>/dev/null || true
  sleep 1
  ok "partition resized"
fi

# dm-crypt must be told about the new size, otherwise the mapping keeps the old one.
info "resizing dm-crypt mapping ${mapper_name}"
cryptsetup resize "$mapper_name" || die "cryptsetup resize failed"
map_sectors=$(dmsetup table "$mapper_name" | awk '{print $2; exit}')
if (( map_sectors % (ALIGNMENT / 512) == 0 )); then
  ok "mapping is ${map_sectors} sectors (aligned to ${ALIGNMENT}B)"
else
  die "mapping is ${map_sectors} sectors, not aligned to ${ALIGNMENT}B -> dm-crypt would refuse to load. Do not reboot; re-check the partition end."
fi

info "growing btrfs"
btrfs filesystem resize max / >/dev/null || die "btrfs resize failed"
ok "btrfs grown"

echo
df -h /
echo
ok "done — reboot is not required, but verify with: findmnt -no SIZE / && df -h /"
