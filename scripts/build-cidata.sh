#!/usr/bin/env bash

# ==============================================================================
# build-cidata.sh - Standalone generator for Omarchy Tiny unattended cidata.iso
#
# Builds a NoCloud-labeled (cidata) ISO containing:
#   - user_configuration.json  (Omarchy v4.6+ archinstall layout)
#   - user_credentials.json    (or defer-provisioning marker)
#   - authorized_keys          (optional: enables sshd + UFW port 22)
#   - tailscale_authkey        (optional: auto-joins tailnet on first boot)
#   - meta-data & user-data    (cloud-init hook to auto-arm Omarchy Tiny)
# ==============================================================================

set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage: build-cidata.sh [OPTIONS]

Required:
  -o, --output PATH        Output ISO path (e.g. ./cidata.iso) OR directory when --dir-only is set

Options:
  --dir-only               Write cidata files into --output directory without building an ISO
  --mode MODE              unattended (default) | deferred
  --hostname NAME          VM hostname (default: omarchy-tiny)
  --disk-gb N              Target disk size in GiB (default: 40)
  --disk-device DEV        Target block device inside VM (default: /dev/sda)
  --username USER          Linux user to create (default: omarchy; ignored in deferred mode)
  --password PASS          Login & LUKS passphrase (required in unattended mode)
  --timezone TZ            IANA timezone (default: UTC)
  --keyboard LAYOUT        Keyboard layout (default: us)
  --language CODE          Omarchy language code (default: en)
  --ssh-key KEY            SSH public key string (or @/path/to/key.pub)
  --tailscale-key KEY      Tailscale auth key (tskey-auth-...)
  --no-tiny                Do not arm Omarchy Tiny automatically
  --no-guest-agent         Do not auto-install qemu-guest-agent on first boot
  -h, --help               Show this help
EOF
}

OUTPUT=""
DIR_ONLY=0
MODE="unattended"
HOSTNAME="omarchy-tiny"
DISK_GB="40"
DISK_DEVICE="/dev/sda"
USERNAME="omarchy"
PASSWORD=""
TIMEZONE="UTC"
KEYBOARD="us"
LANGUAGE="en"
SSH_KEY=""
TAILSCALE_KEY=""
AUTO_TINY=1
GUEST_AGENT=1

while (( $# > 0 )); do
  case "$1" in
    -o|--output) OUTPUT="$2"; shift 2 ;;
    --dir-only) DIR_ONLY=1; shift ;;
    --mode) MODE="$2"; shift 2 ;;
    --hostname) HOSTNAME="$2"; shift 2 ;;
    --disk-gb) DISK_GB="$2"; shift 2 ;;
    --disk-device) DISK_DEVICE="$2"; shift 2 ;;
    --username) USERNAME="$2"; shift 2 ;;
    --password) PASSWORD="$2"; shift 2 ;;
    --timezone) TIMEZONE="$2"; shift 2 ;;
    --keyboard) KEYBOARD="$2"; shift 2 ;;
    --language) LANGUAGE="$2"; shift 2 ;;
    --ssh-key) SSH_KEY="$2"; shift 2 ;;
    --tailscale-key) TAILSCALE_KEY="$2"; shift 2 ;;
    --no-tiny) AUTO_TINY=0; shift ;;
    --no-guest-agent) GUEST_AGENT=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ -n "$OUTPUT" ]] || { echo "Error: --output is required" >&2; exit 2; }
[[ "$MODE" == "unattended" || "$MODE" == "deferred" ]] || { echo "Error: --mode must be unattended or deferred" >&2; exit 2; }
[[ "$DISK_GB" =~ ^[0-9]+$ ]] && (( DISK_GB >= 20 )) || { echo "Error: --disk-gb must be >= 20" >&2; exit 2; }

if [[ "$MODE" == "unattended" && -z "$PASSWORD" ]]; then
  echo "Error: --password is required in unattended mode" >&2
  exit 2
fi

if [[ "$SSH_KEY" == @* ]]; then
  key_file="${SSH_KEY#@}"
  [[ -r "$key_file" ]] || { echo "Error: cannot read SSH key file: $key_file" >&2; exit 1; }
  SSH_KEY=$(cat "$key_file")
fi

WORK_DIR=""
cleanup() {
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT

if (( DIR_ONLY == 1 )); then
  CIDATA_DIR="$OUTPUT"
  mkdir -p "$CIDATA_DIR"
else
  WORK_DIR=$(mktemp -d)
  CIDATA_DIR="${WORK_DIR}/cidata"
  mkdir -p "$CIDATA_DIR"
fi

PASS_HASH=""
if [[ "$MODE" == "unattended" ]]; then
  PASS_HASH=$(openssl passwd -6 -stdin <<<"$PASSWORD")
fi

OMARCHY_DISK_GB="$DISK_GB" \
OMARCHY_DISK_DEVICE="$DISK_DEVICE" \
OMARCHY_HOSTNAME="$HOSTNAME" \
OMARCHY_TIMEZONE="$TIMEZONE" \
OMARCHY_KEYBOARD="$KEYBOARD" \
OMARCHY_LANGUAGE="$LANGUAGE" \
OMARCHY_MODE="$MODE" \
OMARCHY_USERNAME="$USERNAME" \
OMARCHY_PASSWORD="$PASSWORD" \
OMARCHY_PASS_HASH="$PASS_HASH" \
CIDATA_DIR="$CIDATA_DIR" \
python3 - <<'PY'
import json
import os
from pathlib import Path

cidata = Path(os.environ["CIDATA_DIR"])
disk_gb = int(os.environ["OMARCHY_DISK_GB"])
disk_dev = os.environ["OMARCHY_DISK_DEVICE"]
hostname = os.environ["OMARCHY_HOSTNAME"]
timezone = os.environ["OMARCHY_TIMEZONE"]
keyboard = os.environ["OMARCHY_KEYBOARD"]
language = os.environ["OMARCHY_LANGUAGE"]
mode = os.environ["OMARCHY_MODE"]
defer = (mode == "deferred")

mib = 1024 * 1024
gib = 1024 * mib
disk_size_bytes = disk_gb * gib
gpt_backup_reserve = mib
boot_start = mib
boot_size = 2 * gib
main_start = boot_start + boot_size
main_size = disk_size_bytes - main_start - gpt_backup_reserve

user_config = {
    "app_config": None,
    "archinstall-language": "English",
    "auth_config": {},
    "audio_config": {"audio": "pipewire"},
    "bootloader_config": {"bootloader": "Limine", "uki": False, "removable": False},
    "custom_commands": [],
    "omarchy_install": {
        "input_method": "none",
        "input_xkb_layout": "",
        "language": language,
        "mode": "full_disk",
        "defer_provisioning": defer,
        "target_mount": "/mnt",
        "boot": {
            "esp_mount": "/boot",
            "esp_path": "/EFI/limine",
            "efi_binary": "limine_x64.efi",
            "enable_fallback": True,
        },
        "storage": {
            "kernel": "linux-omarchy",
        },
    },
    "disk_config": {
        "config_type": "default_layout",
        "device_modifications": [
            {
                "device": disk_dev,
                "partitions": [
                    {
                        "btrfs": [],
                        "dev_path": None,
                        "flags": ["boot", "esp"],
                        "fs_type": "fat32",
                        "mount_options": [],
                        "mountpoint": "/boot",
                        "obj_id": "ea21d3f2-82bb-49cc-ab5d-6f81ae94e18d",
                        "size": {"sector_size": {"unit": "B", "value": 512}, "unit": "B", "value": boot_size},
                        "start": {"sector_size": {"unit": "B", "value": 512}, "unit": "B", "value": boot_start},
                        "status": "create",
                        "type": "primary",
                    },
                    {
                        "btrfs": [
                            {"mountpoint": "/", "name": "@"},
                            {"mountpoint": "/home", "name": "@home"},
                            {"mountpoint": "/var/log", "name": "@log"},
                            {"mountpoint": "/var/cache/pacman/pkg", "name": "@pkg"},
                        ],
                        "dev_path": None,
                        "flags": [],
                        "fs_type": "btrfs",
                        "mount_options": ["noatime", "compress=zstd:1"],
                        "mountpoint": None,
                        "obj_id": "8c2c2b92-1070-455d-b76a-56263bab24aa",
                        "size": {"sector_size": {"unit": "B", "value": 512}, "unit": "B", "value": main_size},
                        "start": {"sector_size": {"unit": "B", "value": 512}, "unit": "B", "value": main_start},
                        "status": "create",
                        "type": "primary",
                    },
                ],
                "wipe": True,
            }
        ],
        "disk_encryption": {
            "encryption_type": "luks",
            "lvm_volumes": [],
            "iter_time": 2000,
            "partitions": ["8c2c2b92-1070-455d-b76a-56263bab24aa"],
        },
    },
    "hostname": hostname,
    "kernels": ["linux-omarchy"],
    "network_config": {"type": "iso"},
    "ntp": True,
    "parallel_downloads": 8,
    "script": None,
    "services": [],
    "swap": True,
    "timezone": timezone,
    "locale_config": {
        "kb_layout": keyboard,
        "sys_enc": "UTF-8",
        "sys_lang": "en_US.UTF-8",
    },
    "mirror_config": {
        "custom_repositories": [],
        "custom_servers": [
            {"url": "https://mirror.omarchy.org/$repo/os/$arch"},
            {"url": "https://mirror.rackspace.com/archlinux/$repo/os/$arch"},
            {"url": "https://geo.mirror.pkgbuild.com/$repo/os/$arch"},
        ],
        "mirror_regions": {},
        "optional_repositories": [],
    },
    "packages": [
        "base-devel",
        "git",
        "omarchy-keyring",
        "omarchy-settings",
        "omarchy",
    ],
    "profile_config": {
        "gfx_driver": None,
        "greeter": None,
        "profile": {},
    },
    "version": "3.0.9",
}

(cidata / "user_configuration.json").write_text(json.dumps(user_config, indent=4) + "\n")

if defer:
    (cidata / "defer-provisioning").write_text("")
else:
    user_creds = {
        "encryption_password": os.environ["OMARCHY_PASSWORD"],
        "root_enc_password": os.environ["OMARCHY_PASS_HASH"],
        "users": [
            {
                "enc_password": os.environ["OMARCHY_PASS_HASH"],
                "groups": [],
                "sudo": True,
                "username": os.environ["OMARCHY_USERNAME"],
            }
        ],
    }
    (cidata / "user_credentials.json").write_text(json.dumps(user_creds, indent=4) + "\n")
PY

if [[ -n "$SSH_KEY" ]]; then
  printf '%s\n' "$SSH_KEY" > "${CIDATA_DIR}/authorized_keys"
fi

if [[ -n "$TAILSCALE_KEY" ]]; then
  printf '%s\n' "$TAILSCALE_KEY" > "${CIDATA_DIR}/tailscale_authkey"
fi

if (( AUTO_TINY == 1 )); then
  cat > "${CIDATA_DIR}/meta-data" <<EOF
instance-id: omarchy-tiny-${HOSTNAME}
local-hostname: ${HOSTNAME}
EOF

  target_user=""
  [[ "$MODE" == "unattended" ]] && target_user="$USERNAME"

  watcher_script=$(cat <<WATCHER
#!/bin/bash
set -u
TARGET_USER="${target_user}"
INSTALL_MODE="${MODE}"
TARGET_ROOT="\${OMARCHY_TINY_WATCHER_ROOT:-/mnt}"
STATE_JSON="\${OMARCHY_TINY_WATCHER_STATE:-/run/omarchy-install/state.json}"
OEM_DIR="\${OMARCHY_TINY_WATCHER_OEM_DIR:-/usr/share/omarchy-iso/oem/scripts}"
LOG="\${OMARCHY_TINY_WATCHER_LOG:-/var/log/omarchy-tiny-arm.log}"
MAX_TICKS="\${OMARCHY_TINY_WATCHER_MAX_TICKS:-4500}"

log() { printf '[%s] %s\n' "\$(date -u +%H:%M:%S)" "\$*" >>"\$LOG" 2>/dev/null || true; }
log "Watcher started (mode=\$INSTALL_MODE, user=\${TARGET_USER:-deferred})"

if [[ "\$INSTALL_MODE" == "deferred" ]]; then
  mkdir -p "\$OEM_DIR" 2>/dev/null || true
  cat <<'OEMEOF' >"\$OEM_DIR/99-arm-omarchy-tiny.sh"
#!/bin/bash
set -euo pipefail
mkdir -p /etc/skel/.local/state/omarchy
touch /etc/skel/.local/state/omarchy/tiny
chmod 0755 /etc/skel/.local /etc/skel/.local/state /etc/skel/.local/state/omarchy
chmod 0644 /etc/skel/.local/state/omarchy/tiny
OEMEOF
  chmod 0755 "\$OEM_DIR/99-arm-omarchy-tiny.sh" 2>/dev/null || true
fi

arm_skel_done=0
arm_user_done=0

for ((i=0; i<MAX_TICKS; i++)); do
  if [[ -d "\$TARGET_ROOT/etc/skel" ]]; then
    if [[ ! -f "\$TARGET_ROOT/etc/skel/.local/state/omarchy/tiny" ]]; then
      mkdir -p "\$TARGET_ROOT/etc/skel/.local/state/omarchy" 2>/dev/null || true
      touch "\$TARGET_ROOT/etc/skel/.local/state/omarchy/tiny" 2>/dev/null || true
      chmod 0755 "\$TARGET_ROOT/etc/skel/.local" "\$TARGET_ROOT/etc/skel/.local/state" "\$TARGET_ROOT/etc/skel/.local/state/omarchy" 2>/dev/null || true
      chmod 0644 "\$TARGET_ROOT/etc/skel/.local/state/omarchy/tiny" 2>/dev/null || true
      if [[ -f "\$TARGET_ROOT/etc/skel/.local/state/omarchy/tiny" ]]; then
        arm_skel_done=1
        log "Armed \$TARGET_ROOT/etc/skel/.local/state/omarchy/tiny"
      fi
    else
      arm_skel_done=1
    fi
  fi

  if [[ -n "\$TARGET_USER" && -d "\$TARGET_ROOT/home/\$TARGET_USER" && -f "\$TARGET_ROOT/etc/passwd" ]]; then
    entry=\$(awk -F: -v u="\$TARGET_USER" '\$1 == u { print \$3 ":" \$4; exit }' "\$TARGET_ROOT/etc/passwd" 2>/dev/null || true)
    if [[ -n "\$entry" ]]; then
      state_dir="\$TARGET_ROOT/home/\$TARGET_USER/.local/state/omarchy"
      if [[ ! -f "\$state_dir/tiny" ]]; then
        mkdir -p "\$state_dir" 2>/dev/null || true
        touch "\$state_dir/tiny" 2>/dev/null || true
        chown -R "\$entry" "\$TARGET_ROOT/home/\$TARGET_USER/.local" 2>/dev/null || true
        if [[ -f "\$state_dir/tiny" ]]; then
          arm_user_done=1
          log "Armed \$state_dir/tiny (owner \$entry)"
        fi
      else
        arm_user_done=1
      fi
    fi
  fi

  if [[ -f "\$STATE_JSON" ]]; then
    finished=\$(grep -o '"finished_at":[^,}]*' "\$STATE_JSON" 2>/dev/null || true)
    if [[ -n "\$finished" && "\$finished" != *null* ]]; then
      if (( arm_skel_done == 1 )) && [[ -z "\$TARGET_USER" || "\$arm_user_done" -eq 1 ]]; then
        log "Installer finished and Omarchy Tiny is armed."
        break
      fi
    fi
  fi
  sleep 0.2
done
WATCHER
)

  watcher_b64=$(printf '%s\n' "$watcher_script" | base64 | tr -d '\n')
  cat > "${CIDATA_DIR}/user-data" <<EOF
#cloud-config
bootcmd:
  - [ bash, -c, "echo '${watcher_b64}' | base64 -d >/run/arm-omarchy-tiny.sh && chmod 0755 /run/arm-omarchy-tiny.sh && (systemd-run --unit=arm-omarchy-tiny --collect /bin/bash /run/arm-omarchy-tiny.sh || nohup /run/arm-omarchy-tiny.sh >/dev/null 2>&1 &)" ]
EOF
fi

# qemu-guest-agent: `qm set --agent 1` only exposes the virtio-serial channel;
# stock Omarchy ships no agent, so `qm guest cmd/exec` fails until it is
# installed in the guest. Install it on first boot so host tooling just works.
if (( GUEST_AGENT == 1 )); then
  if [[ ! -f "${CIDATA_DIR}/user-data" ]]; then
    printf '#cloud-config\n' > "${CIDATA_DIR}/user-data"
  fi
  cat >> "${CIDATA_DIR}/user-data" <<'EOF'
runcmd:
  - [ bash, -c, "pacman -S --noconfirm --needed qemu-guest-agent spice-vdagent && systemctl enable --now qemu-guest-agent" ]
EOF
fi

if (( DIR_ONLY == 1 )); then
  echo "Generated cidata directory: $CIDATA_DIR"
  exit 0
fi

if command -v genisoimage >/dev/null 2>&1; then
  genisoimage -quiet -output "$OUTPUT" -volid cidata -joliet -rock "$CIDATA_DIR"
elif command -v mkisofs >/dev/null 2>&1; then
  mkisofs -quiet -output "$OUTPUT" -volid cidata -joliet -rock "$CIDATA_DIR"
elif command -v xorriso >/dev/null 2>&1; then
  xorriso -as mkisofs -quiet -output "$OUTPUT" -volid cidata -joliet -rock "$CIDATA_DIR"
else
  echo "Error: need genisoimage, mkisofs, or xorriso to create ISO (or pass --dir-only)." >&2
  exit 1
fi

chmod 0600 "$OUTPUT"
echo "Built cidata ISO: $OUTPUT"
