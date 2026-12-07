#!/usr/bin/env bash

# ==============================================================================
# Omarchy Tiny VM - Proxmox VE Helper Script
# Creates an Omarchy Linux VM on Proxmox VE configured to auto-boot into
# Omarchy Tiny (lean Hyprland session, ~350 MB idle RAM).
#
# Inspired by community-scripts/ProxmoxVE (https://community-scripts.org/)
# License: MIT
# Repo: https://github.com/setiapam/proxmox-omarchy-tiny
# ==============================================================================

set -Eeuo pipefail
shopt -s inherit_errexit

APP="Omarchy Tiny"
DEFAULT_OMARCHY_VERSION="4.6.0"
OMARCHY_SITE_URL="https://omarchy.org/"
OMARCHY_ISO_FALLBACK_URL="https://iso.omarchy.org/omarchy-${DEFAULT_OMARCHY_VERSION}-x86.iso"
MIN_ISO_BYTES=$((2 * 1024 * 1024 * 1024)) # ~6.0 GiB official offline ISO

# Colors (community-scripts palette)
RD=$(echo "\033[01;31m")
YW=$(echo "\033[33m")
GN=$(echo "\033[1;92m")
BL=$(echo "\033[36m")
DGN=$(echo "\033[32m")
BGN=$(echo "\033[4;92m")
BOLD=$(echo "\033[1m")
CL=$(echo "\033[m")
TAB="  "
CM="${TAB}✔️${TAB}${CL}"
CROSS="${TAB}✖️${TAB}${CL}"
INFO="${TAB}💡${TAB}${CL}"

TEMP_DIR=""
CIDATA_ISO_PATH=""
VMID=""

cleanup() {
  local exit_code=$?
  if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
    rm -rf "$TEMP_DIR"
  fi
  exit "$exit_code"
}

error_handler() {
  local line="$1"
  local cmd="$2"
  echo -e "\n${CROSS}${RD}Error on line ${line}: ${cmd}${CL}" >&2
}

trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT

header_info() {
  clear 2>/dev/null || true
  cat <<"EOF"
   ____                              __            _______
  / __ \____ ___  ____ _____________/ /_  __  __  /_  __(_)___  __  __
 / / / / __ `__ \/ __ `/ ___/ ___/ __ \/ / / /     / / / / __ \/ / / /
/ /_/ / / / / / / /_/ / /  / /__/ / / / /_/ /     / / / / / / / /_/ /
\____/_/ /_/ /_/\__,_/_/   \___/_/ /_/\__, /     /_/ /_/_/ /_/\__, /
                                     /____/                  /____/
              Proxmox VE VM Installer (Auto-Boot Tiny)
EOF
}

msg_info() {
  echo -ne " ${YW}⏳ $1...${CL}"
}

msg_ok() {
  echo -e "\r\033[K${CM}${GN}$1${CL}"
}

msg_warn() {
  echo -e "\r\033[K${INFO}${YW}$1${CL}"
}

msg_error() {
  echo -e "\r\033[K${CROSS}${RD}$1${CL}" >&2
}

die() {
  msg_error "$1"
  exit 1
}

preflight_checks() {
  if [[ $EUID -ne 0 ]]; then
    die "This script must be run as root on a Proxmox VE host."
  fi
  if [[ "$(uname -m)" != "x86_64" ]]; then
    die "Unsupported host architecture: $(uname -m). Omarchy x86 ISO requires x86_64."
  fi
  for cmd in qm pvesm pvesh whiptail curl openssl python3; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd (run this on a Proxmox VE host)."
  done
}

ensure_iso_builder() {
  if command -v genisoimage >/dev/null 2>&1; then
    ISO_BUILDER="genisoimage"
    return 0
  elif command -v mkisofs >/dev/null 2>&1; then
    ISO_BUILDER="mkisofs"
    return 0
  elif command -v xorriso >/dev/null 2>&1; then
    ISO_BUILDER="xorriso"
    return 0
  fi

  if whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "INSTALL DEPENDENCY" \
    --yesno "Building the unattended cidata.iso requires 'genisoimage' (or xorriso), which is not installed.\n\nInstall 'genisoimage' via apt now?" 12 64; then
    msg_info "Installing genisoimage"
    apt-get update -qq >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq genisoimage >/dev/null 2>&1
    msg_ok "Installed genisoimage"
    ISO_BUILDER="genisoimage"
  else
    die "Cannot build cidata.iso without genisoimage, mkisofs, or xorriso."
  fi
}

get_valid_nextid() {
  local try_id
  try_id=$(pvesh get /cluster/nextid 2>/dev/null || echo 100)
  while qm status "$try_id" >/dev/null 2>&1 || pct status "$try_id" >/dev/null 2>&1; do
    try_id=$((try_id + 1))
  done
  echo "$try_id"
}

gen_mac() {
  printf '02:%s\n' "$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')"
}

# Defaults tuned for Omarchy Tiny (~350 MB idle RAM, Wayland/Hyprland)
default_settings() {
  VMID=$(get_valid_nextid)
  HN="omarchy-tiny"
  MACHINE="q35"
  CPU_TYPE="host"
  CORE_COUNT="4"
  RAM_SIZE="8192"
  DISK_SIZE="40"
  DISK_CACHE="none"
  VGA_TYPE="std"
  ENABLE_TPM="yes"
  ENABLE_SERIAL="no"
  ENABLE_GUEST_AGENT="yes"
  WAIT_FOR_INSTALL="no"
  BRG="vmbr0"
  MAC=$(gen_mac)
  VLAN=""
  MTU=""
  START_VM="yes"
  ONBOOT="0"
  INSTALL_MODE="unattended"
  AUTO_TINY="yes"
  OMARCHY_USER="omarchy"
  OMARCHY_PASS=""
  OMARCHY_TZ="UTC"
  OMARCHY_KB="us"
  OMARCHY_LANG="en"
  SSH_PUBKEY=""
  TAILSCALE_AUTHKEY=""
  METHOD="default"
}

echo_settings_summary() {
  echo -e "\n${INFO}${BOLD}${GN}Selected VM Settings (${METHOD}):${CL}"
  echo -e "${TAB}VM ID:          ${BL}${VMID}${CL}"
  echo -e "${TAB}Hostname:       ${BL}${HN}${CL}"
  echo -e "${TAB}Install Mode:   ${BL}${INSTALL_MODE}${CL} (Auto-boot Tiny: ${BL}${AUTO_TINY}${CL})"
  echo -e "${TAB}Machine / BIOS: ${BL}${MACHINE} / OVMF (UEFI, Secure Boot OFF for install)${CL}"
  echo -e "${TAB}CPU:            ${BL}${CORE_COUNT} cores (${CPU_TYPE})${CL}"
  echo -e "${TAB}RAM:            ${BL}${RAM_SIZE} MiB${CL}"
  echo -e "${TAB}Disk:           ${BL}${DISK_SIZE} GiB (virtio-scsi-single, discard=on, iothread=1)${CL}"
  echo -e "${TAB}Display (VGA):  ${BL}${VGA_TYPE}${CL}"
  echo -e "${TAB}TPM 2.0:        ${BL}${ENABLE_TPM}${CL}"
  echo -e "${TAB}Serial Console: ${BL}${ENABLE_SERIAL}${CL}"
  echo -e "${TAB}Network:        ${BL}${BRG} (MAC: ${MAC}${VLAN:+, VLAN: $VLAN}${MTU:+, MTU: $MTU})${CL}"
  echo -e "${TAB}Start VM:       ${BL}${START_VM}${CL}\n"
}

prompt_install_mode_and_account() {
  INSTALL_MODE=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "INSTALL MODE" \
    --radiolist "Choose how Omarchy should be installed:\n(Use Space to select, Enter to confirm)" 16 78 3 \
    "unattended"  "Unattended cidata + Auto-boot Omarchy Tiny (Recommended)" ON \
    "deferred"    "Unattended disk + First-boot OOBE + Auto-boot Tiny (no creds in ISO)" OFF \
    "interactive" "Standard Omarchy ISO only (manual wizard in console)" OFF \
    3>&1 1>&2 2>&3) || die "User cancelled."

  if [[ "$INSTALL_MODE" == "interactive" ]]; then
    AUTO_TINY="manual"
    return 0
  fi

  AUTO_TINY="yes"

  if [[ "$INSTALL_MODE" == "unattended" ]]; then
    while true; do
      OMARCHY_USER=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
        --title "OMARCHY USERNAME" \
        --inputbox "Enter the Linux username to create (lowercase letters, digits, - or _):" 10 64 "$OMARCHY_USER" \
        3>&1 1>&2 2>&3) || die "User cancelled."
      if [[ "$OMARCHY_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$OMARCHY_USER" != "root" ]]; then
        break
      fi
      whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
        --title "INVALID USERNAME" \
        --msgbox "Username must start with a lowercase letter or underscore, contain only [a-z0-9_-], and not be 'root'." 10 64
    done

    local pass1 pass2
    while true; do
      pass1=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
        --title "LOGIN & LUKS DISK PASSWORD" \
        --passwordbox "Enter password for user '${OMARCHY_USER}' and LUKS full-disk encryption (min 4 chars):" 11 68 \
        3>&1 1>&2 2>&3) || die "User cancelled."
      if (( ${#pass1} < 4 )); then
        whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
          --title "PASSWORD TOO SHORT" \
          --msgbox "Password must be at least 4 characters." 8 54
        continue
      fi
      pass2=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
        --title "CONFIRM PASSWORD" \
        --passwordbox "Re-enter the password to confirm:" 10 64 \
        3>&1 1>&2 2>&3) || die "User cancelled."
      if [[ "$pass1" == "$pass2" ]]; then
        OMARCHY_PASS="$pass1"
        break
      fi
      whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
        --title "PASSWORD MISMATCH" \
        --msgbox "Passwords did not match. Please try again." 8 54
    done

    local host_tz
    host_tz=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo "UTC")
    [[ -n "$host_tz" ]] || host_tz="UTC"
    OMARCHY_TZ=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
      --title "TIMEZONE" \
      --inputbox "Enter IANA timezone (e.g. Asia/Jakarta, UTC, America/New_York):" 10 64 "$host_tz" \
      3>&1 1>&2 2>&3) || die "User cancelled."
    [[ -n "$OMARCHY_TZ" ]] || OMARCHY_TZ="UTC"

    OMARCHY_KB=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
      --title "KEYBOARD LAYOUT" \
      --inputbox "Enter console/XKB keyboard layout (e.g. us, gb, de):" 10 64 "$OMARCHY_KB" \
      3>&1 1>&2 2>&3) || die "User cancelled."
    [[ -n "$OMARCHY_KB" ]] || OMARCHY_KB="us"
  fi

  SSH_PUBKEY=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "SSH PUBLIC KEY (OPTIONAL)" \
    --inputbox "Paste an SSH public key (ssh-ed25519 / ssh-rsa ...) to auto-enable sshd and open UFW port 22.\nLeave blank to skip:" 12 72 "" \
    3>&1 1>&2 2>&3) || die "User cancelled."

  TAILSCALE_AUTHKEY=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "TAILSCALE AUTH KEY (OPTIONAL)" \
    --passwordbox "Paste a Tailscale auth key (tskey-auth-...) to auto-join your tailnet on first boot.\nLeave blank to skip:" 12 72 "" \
    3>&1 1>&2 2>&3) || die "User cancelled."
}

advanced_settings() {
  METHOD="advanced"

  while true; do
    VMID=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
      --title "VIRTUAL MACHINE ID" \
      --inputbox "Set Virtual Machine ID:" 9 58 "$VMID" \
      3>&1 1>&2 2>&3) || die "User cancelled."
    if [[ "$VMID" =~ ^[0-9]+$ ]] && (( VMID >= 100 && VMID <= 999999999 )) && ! qm status "$VMID" >/dev/null 2>&1 && ! pct status "$VMID" >/dev/null 2>&1; then
      break
    fi
    whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
      --title "INVALID VMID" \
      --msgbox "VMID '${VMID}' is invalid or already in use." 8 54
  done

  HN=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "HOSTNAME" \
    --inputbox "Set Hostname:" 9 58 "$HN" \
    3>&1 1>&2 2>&3) || die "User cancelled."
  HN=$(echo "${HN// /-}" | tr '[:upper:]' '[:lower:]')
  [[ -n "$HN" ]] || HN="omarchy-tiny"

  DISK_SIZE=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "DISK SIZE (GiB)" \
    --inputbox "Set Disk Size in GiB (Minimum 40 GiB recommended for Omarchy + Btrfs snapshots):" 10 68 "$DISK_SIZE" \
    3>&1 1>&2 2>&3) || die "User cancelled."
  DISK_SIZE="${DISK_SIZE%G}"
  [[ "$DISK_SIZE" =~ ^[0-9]+$ ]] && (( DISK_SIZE >= 20 )) || die "Disk size must be an integer >= 20 GiB."

  DISK_CACHE=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "DISK CACHE" \
    --radiolist "Choose Disk Cache mode:" 12 60 2 \
    "none" "None (Default, safest)" ON \
    "writethrough" "Write Through" OFF \
    3>&1 1>&2 2>&3) || die "User cancelled."

  CPU_TYPE=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "CPU MODEL" \
    --radiolist "Choose CPU Model:" 12 64 2 \
    "host" "Host (Recommended for KVM performance & Wayland)" ON \
    "x86-64-v2-AES" "x86-64-v2-AES (Better live migration)" OFF \
    3>&1 1>&2 2>&3) || die "User cancelled."

  CORE_COUNT=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "CPU CORES" \
    --inputbox "Allocate CPU Cores:" 9 58 "$CORE_COUNT" \
    3>&1 1>&2 2>&3) || die "User cancelled."
  [[ "$CORE_COUNT" =~ ^[0-9]+$ ]] && (( CORE_COUNT >= 1 )) || die "CPU cores must be >= 1."

  RAM_SIZE=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "ALLOCATE RAM (MiB)" \
    --inputbox "Allocate RAM in MiB.\n\nTiny idles at ~350 MiB, but development work (Gradle/Flutter/Docker) needs headroom:\n  8192 MiB recommended · 4096 MiB minimum for Tiny-only use" 13 72 "$RAM_SIZE" \
    3>&1 1>&2 2>&3) || die "User cancelled."
  [[ "$RAM_SIZE" =~ ^[0-9]+$ ]] && (( RAM_SIZE >= 2048 )) || die "RAM must be >= 2048 MiB."
  if (( RAM_SIZE < 8192 )); then
    msg_warn "RAM ${RAM_SIZE} MiB is below the 8192 MiB recommendation — language-server and Gradle builds may thrash swap and appear to hang."
  fi

  VGA_TYPE=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "DISPLAY / VGA ADAPTER" \
    --radiolist "Choose Display Adapter:\n\nNOTE: Proxmox noVNC (web + mobile console) has NO virtio scanout. With 'virtio' or\n'virtio-gl' the console shows \"Display output is not active\" and you cannot see the\ninstaller or the LUKS prompt. Pick those ONLY if you connect with SPICE." 18 76 4 \
    "std"       "Standard VGA (works in Proxmox noVNC — recommended)" ON \
    "virtio"    "VirtIO-GPU (SPICE only — blank console in Proxmox web UI)" OFF \
    "virtio-gl" "VirGL 3D accel (SPICE only; needs host GPU render node)" OFF \
    "qxl"       "SPICE (QXL)" OFF \
    3>&1 1>&2 2>&3) || die "User cancelled."

  if whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "TPM 2.0" \
    --yesno "Attach a virtual TPM 2.0 device? (Recommended by Omarchy for Secure Boot / TPM2 unlock)" 10 66; then
    ENABLE_TPM="yes"
  else
    ENABLE_TPM="no"
  fi

  if whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "SERIAL CONSOLE" \
    --defaultno \
    --yesno "Attach a serial0 socket?\nNote: Leaving this OFF preserves Omarchy's graphical LUKS unlock splash in OVMF." 11 68; then
    ENABLE_SERIAL="yes"
  else
    ENABLE_SERIAL="no"
  fi

  BRG=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "NETWORK BRIDGE" \
    --inputbox "Set Network Bridge:" 9 58 "$BRG" \
    3>&1 1>&2 2>&3) || die "User cancelled."
  [[ -n "$BRG" ]] || BRG="vmbr0"

  MAC=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "MAC ADDRESS" \
    --inputbox "Set MAC Address:" 9 58 "$MAC" \
    3>&1 1>&2 2>&3) || die "User cancelled."
  [[ -n "$MAC" ]] || MAC=$(gen_mac)

  VLAN=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "VLAN TAG" \
    --inputbox "Set VLAN tag (leave blank for none):" 9 58 "" \
    3>&1 1>&2 2>&3) || die "User cancelled."

  MTU=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "INTERFACE MTU" \
    --inputbox "Set Interface MTU (leave blank for default):" 9 58 "" \
    3>&1 1>&2 2>&3) || die "User cancelled."

  if whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "START VM ON CREATION" \
    --yesno "Start the VM automatically after creation?" 9 58; then
    START_VM="yes"
  else
    START_VM="no"
  fi
}

select_storage() {
  local content_type="$1"
  local title="$2"
  local prompt="$3"
  local -a menu_items=()
  local storage type avail

  while read -r storage type _ _ _ avail _; do
    menu_items+=("$storage" "${type} (${avail} free)" "OFF")
  done < <(pvesm status -content "$content_type" 2>/dev/null | awk 'NR>1 && $3=="active" {
    avail_gb = sprintf("%.1f GiB", $6 / 1048576);
    print $1, $2, $3, $4, $5, avail_gb, $7
  }')

  if (( ${#menu_items[@]} == 0 )); then
    die "No active Proxmox storage found supporting content type '${content_type}'."
  fi

  if (( ${#menu_items[@]} == 3 )); then
    echo "${menu_items[0]}"
    return 0
  fi

  menu_items[2]="ON"
  local selected
  selected=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "$title" \
    --radiolist "$prompt" 16 68 6 \
    "${menu_items[@]}" \
    3>&1 1>&2 2>&3) || die "User cancelled."
  echo "$selected"
}

discover_latest_omarchy_iso() {
  local discovered=""
  discovered=$(curl -fsSL --max-time 15 "$OMARCHY_SITE_URL" 2>/dev/null \
    | grep -oE 'https://iso\.omarchy\.org/omarchy-[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?-x86\.iso' \
    | head -n 1 || true)

  if [[ -n "$discovered" ]]; then
    OMARCHY_ISO_URL="$discovered"
  else
    OMARCHY_ISO_URL="$OMARCHY_ISO_FALLBACK_URL"
  fi
  OMARCHY_ISO_FILENAME="${OMARCHY_ISO_URL##*/}"
}

download_omarchy_iso() {
  local iso_path="$1"
  local tmp_path="${iso_path}.part"

  if [[ -f "$iso_path" ]]; then
    local existing_size
    existing_size=$(stat -c%s "$iso_path" 2>/dev/null || echo 0)
    if (( existing_size >= MIN_ISO_BYTES )); then
      msg_ok "Using cached ISO: ${BL}${iso_path}${CL}"
      return 0
    fi
    msg_warn "Cached ISO appears incomplete (${existing_size} bytes); re-downloading"
    rm -f "$iso_path"
  fi

  msg_info "Downloading ${OMARCHY_ISO_FILENAME} (~6.0 GiB, supports resume)"
  echo ""
  curl -fL --retry 3 --retry-delay 3 -C - --progress-bar -o "$tmp_path" "$OMARCHY_ISO_URL" \
    || die "Failed to download Omarchy ISO from ${OMARCHY_ISO_URL}"

  local downloaded_size
  downloaded_size=$(stat -c%s "$tmp_path" 2>/dev/null || echo 0)
  if (( downloaded_size < MIN_ISO_BYTES )); then
    rm -f "$tmp_path"
    die "Downloaded ISO is unexpectedly small (${downloaded_size} bytes). Check network/URL: ${OMARCHY_ISO_URL}"
  fi

  # Integrity sanity: every ISO9660 image carries "CD001" at offset 0x8001.
  # A truncated 6 GiB download otherwise only shows up as a mysterious
  # installer failure inside the VM, with no hint about the real cause.
  local iso_magic
  iso_magic=$(dd if="$tmp_path" bs=1 skip=32769 count=5 status=none 2>/dev/null || true)
  if [[ "$iso_magic" != "CD001" ]]; then
    rm -f "$tmp_path"
    die "Downloaded file is not a valid ISO9660 image (magic '${iso_magic:-none}' != 'CD001'). Re-run the script to retry the download."
  fi

  mv -f "$tmp_path" "$iso_path"
  msg_ok "Downloaded Omarchy ISO to ${BL}${iso_path}${CL}"
}

build_cidata_iso() {
  local out_iso="$1"
  local cidata_dir="${TEMP_DIR}/cidata"
  mkdir -p "$cidata_dir"

  local pass_hash=""
  if [[ "$INSTALL_MODE" == "unattended" ]]; then
    pass_hash=$(openssl passwd -6 -stdin <<<"$OMARCHY_PASS")
  fi

  # Generate user_configuration.json and user_credentials.json (or defer-provisioning)
  # matching Omarchy's official configurator / orchestrator schema.
  OMARCHY_DISK_GB="$DISK_SIZE" \
  OMARCHY_HOSTNAME="$HN" \
  OMARCHY_TIMEZONE="$OMARCHY_TZ" \
  OMARCHY_KEYBOARD="$OMARCHY_KB" \
  OMARCHY_LANGUAGE="$OMARCHY_LANG" \
  OMARCHY_MODE="$INSTALL_MODE" \
  OMARCHY_USERNAME="$OMARCHY_USER" \
  OMARCHY_PASSWORD="$OMARCHY_PASS" \
  OMARCHY_PASS_HASH="$pass_hash" \
  CIDATA_DIR="$cidata_dir" \
  python3 - <<'PY'
import json
import os
from pathlib import Path

cidata = Path(os.environ["CIDATA_DIR"])
disk_gb = int(os.environ["OMARCHY_DISK_GB"])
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

if main_size <= 8 * gib:
    raise SystemExit("Disk size too small for Omarchy root partition.")

disk_encryption = {
    "encryption_type": "luks",
    "lvm_volumes": [],
    "iter_time": 2000,
    "partitions": ["8c2c2b92-1070-455d-b76a-56263bab24aa"],
}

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
                "device": "/dev/sda",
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
        "disk_encryption": disk_encryption,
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
    username = os.environ["OMARCHY_USERNAME"]
    password = os.environ["OMARCHY_PASSWORD"]
    pass_hash = os.environ["OMARCHY_PASS_HASH"]
    user_creds = {
        "encryption_password": password,
        "root_enc_password": pass_hash,
        "users": [
            {
                "enc_password": pass_hash,
                "groups": [],
                "sudo": True,
                "username": username,
            }
        ],
    }
    (cidata / "user_credentials.json").write_text(json.dumps(user_creds, indent=4) + "\n")
PY

  if [[ -n "$SSH_PUBKEY" ]]; then
    printf '%s\n' "$SSH_PUBKEY" > "${cidata_dir}/authorized_keys"
  fi

  if [[ -n "$TAILSCALE_AUTHKEY" ]]; then
    printf '%s\n' "$TAILSCALE_AUTHKEY" > "${cidata_dir}/tailscale_authkey"
  fi

  # Cloud-init NoCloud payload on the SAME cidata volume.
  # Omarchy's live ISO runs Arch releng cloud-init, while omarchy-cidata-load
  # ignores meta-data/user-data. bootcmd spawns a lightweight watcher that arms
  # Omarchy Tiny (~/.local/state/omarchy/tiny and /etc/skel/.local/state/omarchy/tiny)
  # directly inside the installed target before the installer reboots.
  cat > "${cidata_dir}/meta-data" <<EOF
instance-id: omarchy-tiny-vm-${VMID}
local-hostname: ${HN}
EOF

  local target_user=""
  [[ "$INSTALL_MODE" == "unattended" ]] && target_user="$OMARCHY_USER"

  local watcher_script watcher_b64
  watcher_script=$(cat <<WATCHER
#!/bin/bash
set -u
TARGET_USER="${target_user}"
INSTALL_MODE="${INSTALL_MODE}"
TARGET_ROOT="\${OMARCHY_TINY_WATCHER_ROOT:-/mnt}"
STATE_JSON="\${OMARCHY_TINY_WATCHER_STATE:-/run/omarchy-install/state.json}"
OEM_DIR="\${OMARCHY_TINY_WATCHER_OEM_DIR:-/usr/share/omarchy-iso/oem/scripts}"
LOG="\${OMARCHY_TINY_WATCHER_LOG:-/var/log/omarchy-tiny-arm.log}"
MAX_TICKS="\${OMARCHY_TINY_WATCHER_MAX_TICKS:-4500}"

log() { printf '[%s] %s\n' "\$(date -u +%H:%M:%S)" "\$*" >>"\$LOG" 2>/dev/null || true; }
log "Watcher started (mode=\$INSTALL_MODE, user=\${TARGET_USER:-deferred})"

# For deferred-provisioning installs, also stage an OEM hook script in case
# the orchestrator has not evaluated oem_scripts yet.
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

  cat > "${cidata_dir}/user-data" <<EOF
#cloud-config
bootcmd:
  - [ bash, -c, "echo '${watcher_b64}' | base64 -d >/run/arm-omarchy-tiny.sh && chmod 0755 /run/arm-omarchy-tiny.sh && (systemd-run --unit=arm-omarchy-tiny --collect /bin/bash /run/arm-omarchy-tiny.sh || nohup /run/arm-omarchy-tiny.sh >/dev/null 2>&1 &)" ]
EOF

  # `--agent 1` only exposes the virtio-serial channel; stock Omarchy ships no
  # qemu-guest-agent, so without this `qm guest cmd/exec` fails forever.
  if [[ "$ENABLE_GUEST_AGENT" == "yes" ]]; then
    cat >> "${cidata_dir}/user-data" <<'EOF'
runcmd:
  - [ bash, -c, "pacman -S --noconfirm --needed qemu-guest-agent spice-vdagent && systemctl enable --now qemu-guest-agent" ]
EOF
  fi

  local tmp_iso="${TEMP_DIR}/cidata.iso"
  case "$ISO_BUILDER" in
    genisoimage)
      genisoimage -quiet -output "$tmp_iso" -volid cidata -joliet -rock "$cidata_dir"
      ;;
    mkisofs)
      mkisofs -quiet -output "$tmp_iso" -volid cidata -joliet -rock "$cidata_dir"
      ;;
    xorriso)
      xorriso -as mkisofs -quiet -output "$tmp_iso" -volid cidata -joliet -rock "$cidata_dir"
      ;;
    *)
      die "No supported ISO builder available."
      ;;
  esac

  install -m 0600 "$tmp_iso" "$out_iso"
}

create_vm() {
  local disk_storage="$1"
  local iso_storage="$2"
  local omarchy_iso_vol="${iso_storage}:iso/${OMARCHY_ISO_FILENAME}"

  local cache_opt=""
  [[ "$DISK_CACHE" != "none" ]] && cache_opt="cache=${DISK_CACHE},"

  local net_opts="virtio,bridge=${BRG},macaddr=${MAC}"
  [[ -n "$VLAN" ]] && net_opts+=",tag=${VLAN}"
  [[ -n "$MTU" ]] && net_opts+=",mtu=${MTU}"

  local -a qm_args=(
    "$VMID"
    --name "$HN"
    --tags "omarchy;omarchy-tiny;community-script"
    --ostype l26
    --machine "$MACHINE"
    --bios ovmf
    --cpu "$CPU_TYPE"
    --cores "$CORE_COUNT"
    --memory "$RAM_SIZE"
    --agent 1
    --tablet 0
    --localtime 1
    --onboot "$ONBOOT"
    --scsihw virtio-scsi-single
    --net0 "$net_opts"
    --vga "$VGA_TYPE"
    --efidisk0 "${disk_storage}:1,efitype=4m,pre-enrolled-keys=0"
    --scsi0 "${disk_storage}:${DISK_SIZE},${cache_opt}discard=on,iothread=1,ssd=1"
    --ide2 "${omarchy_iso_vol},media=cdrom"
    --boot "order=scsi0;ide2"
  )

  if [[ "$ENABLE_TPM" == "yes" ]]; then
    qm_args+=(--tpmstate0 "${disk_storage}:1,version=v2.0")
  fi

  if [[ "$ENABLE_SERIAL" == "yes" ]]; then
    qm_args+=(--serial0 socket)
  fi

  if [[ "$INSTALL_MODE" != "interactive" ]]; then
    local cidata_filename="omarchy-cidata-${VMID}.iso"
    qm_args+=(--ide3 "${iso_storage}:iso/${cidata_filename},media=cdrom")
  fi

  msg_info "Creating ${APP} VM (ID: ${VMID})"
  qm create "${qm_args[@]}" >/dev/null

  local description
  description=$(cat <<EOF
<div align='center'>
  <h2>Omarchy Tiny VM</h2>
  <p><b>Mode:</b> ${INSTALL_MODE} | <b>Auto-boot Tiny:</b> ${AUTO_TINY}</p>
  <p>Toggle Tiny inside guest: <code>omarchy system tiny status | off | on</code></p>
</div>
EOF
)
  qm set "$VMID" --description "$description" >/dev/null 2>&1 || true
  msg_ok "Created ${APP} VM ${BL}(${HN}, ID ${VMID})${CL}"
}

# Detach installer ISO + cidata, pin boot order to the disk and delete the
# credential-bearing cidata file. Idempotent: safe to run repeatedly.
#
# Why this exists: with `--boot "order=scsi0;ide2"` and the ISO still attached,
# a plain power-cycle BEFORE cleanup re-enters the unattended installer and
# overwrites the ESP. The VM then dies with:
#   BdsDxe: failed to load Boot0004 "UEFI QEMU QEMU HARDDISK": Not Found
#   BdsDxe: No bootable option or device was found.
finalize_vm() {
  local vmid="${1:-}"
  [[ -n "$vmid" ]] || die "Usage: $0 --finalize <vmid>"
  qm status "$vmid" >/dev/null 2>&1 || die "VM ${vmid} does not exist."

  local cidata_vol cidata_path
  cidata_vol=$(qm config "$vmid" | sed -n 's/^ide3: \([^,]*\).*/\1/p')
  qm set "$vmid" --ide2 none --ide3 none --boot "order=scsi0" >/dev/null
  msg_ok "VM ${vmid}: installer ISO + cidata detached, boot order pinned to scsi0"

  if [[ -n "$cidata_vol" ]]; then
    cidata_path=$(pvesm path "$cidata_vol" 2>/dev/null || true)
    if [[ -n "$cidata_path" && -f "$cidata_path" ]]; then
      rm -f "$cidata_path"
      msg_ok "Removed cidata ISO (it contained your credentials): ${BL}${cidata_path}${CL}"
    fi
  fi
  echo -e "${TAB}If the VM is still running the installer, reboot it now."
}

# Poll the guest agent (installed by the cidata runcmd) as the "install is done"
# signal, then finalize automatically.
wait_for_install_and_finalize() {
  local vmid="$1" waited=0 limit=1800
  msg_info "Waiting for the unattended install to finish (polling the guest agent, max 30 min)"
  while (( waited < limit )); do
    if qm guest cmd "$vmid" ping >/dev/null 2>&1; then
      msg_ok "Guest agent answered after ${waited}s — install finished"
      finalize_vm "$vmid"
      return 0
    fi
    sleep 15
    waited=$((waited + 15))
    msg_info "  ... ${waited}s elapsed (watch the installer in the Proxmox console)"
  done
  msg_warn "Timed out after $((limit / 60)) min. When the install finishes, run: $0 --finalize ${vmid}"
  return 1
}

main() {
  # Non-interactive subcommand: clean up an already-installed VM.
  if [[ "${1:-}" == "--finalize" ]]; then
    TEMP_DIR=$(mktemp -d)
    finalize_vm "${2:-}"
    exit 0
  fi
  local wait_requested=0
  if [[ "${1:-}" == "--wait" ]]; then wait_requested=1; fi

  header_info
  preflight_checks

  TEMP_DIR=$(mktemp -d)
  default_settings
  [[ "$wait_requested" == "1" ]] && WAIT_FOR_INSTALL="yes"

  if ! whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "${APP^^} VM" \
    --yesno "This will create a new ${APP} Virtual Machine on Proxmox VE.\n\nDefaults (optimized for Omarchy Tiny):\n• 4 CPU Cores (host)  • 8 GB RAM (Tiny idles ~350 MB; 8 GB leaves room for builds)\n• 40 GB Disk (VirtIO-SCSI)  • UEFI (OVMF) + q35 + TPM 2.0\n• Standard VGA (visible in the Proxmox console)  • Auto-boot into Omarchy Tiny\n\nProceed?" 16 70; then
    echo -e "\n${CROSS}${YW}Cancelled by user.${CL}"
    exit 0
  fi

  local choice
  choice=$(whiptail --backtitle "Proxmox VE Helper Script — ${APP}" \
    --title "SETTINGS" \
    --radiolist "Use Default Settings or customize?" 11 64 2 \
    "default"  "Use Default Settings (Quick)" ON \
    "advanced" "Advanced Settings (Customize CPU/RAM/Disk/VGA/Net)" OFF \
    3>&1 1>&2 2>&3) || die "User cancelled."

  if [[ "$choice" == "advanced" ]]; then
    advanced_settings
  fi

  prompt_install_mode_and_account

  if [[ "$INSTALL_MODE" != "interactive" ]]; then
    ensure_iso_builder
  fi

  local disk_storage iso_storage
  disk_storage=$(select_storage "images" "VM DISK STORAGE" "Select storage pool for the VM disk (40+ GiB):")
  iso_storage=$(select_storage "iso" "ISO STORAGE" "Select storage pool to cache the Omarchy ISO (~6.0 GiB):")

  echo_settings_summary

  msg_info "Discovering latest Omarchy x86 ISO URL"
  discover_latest_omarchy_iso
  msg_ok "Resolved ISO: ${BL}${OMARCHY_ISO_URL}${CL}"

  local iso_path
  iso_path=$(pvesm path "${iso_storage}:iso/${OMARCHY_ISO_FILENAME}")
  mkdir -p "$(dirname "$iso_path")"
  download_omarchy_iso "$iso_path"

  if [[ "$INSTALL_MODE" != "interactive" ]]; then
    local cidata_filename="omarchy-cidata-${VMID}.iso"
    CIDATA_ISO_PATH=$(pvesm path "${iso_storage}:iso/${cidata_filename}")
    msg_info "Building unattended cidata.iso (with Omarchy Tiny auto-boot)"
    build_cidata_iso "$CIDATA_ISO_PATH"
    msg_ok "Built cidata ISO at ${BL}${CIDATA_ISO_PATH}${CL}"
  fi

  create_vm "$disk_storage" "$iso_storage"

  if [[ "$START_VM" == "yes" ]]; then
    msg_info "Starting ${APP} VM (${VMID})"
    qm start "$VMID" >/dev/null
    msg_ok "Started ${APP} VM (${VMID})"
  fi

  if [[ "$WAIT_FOR_INSTALL" == "yes" && "$START_VM" == "yes" && "$INSTALL_MODE" != "interactive" ]]; then
    wait_for_install_and_finalize "$VMID" || true
  fi

  echo -e "\n${INFO}${BOLD}${GN}${APP} VM Configuration Summary:${CL}"
  echo -e "${TAB}${DGN}VM ID:        ${BGN}${VMID}${CL}"
  echo -e "${TAB}${DGN}Hostname:     ${BGN}${HN}${CL}"
  echo -e "${TAB}${DGN}Install Mode: ${BGN}${INSTALL_MODE}${CL} (Auto-boot Tiny: ${BGN}${AUTO_TINY}${CL})"
  echo -e "${TAB}${DGN}Disk Storage: ${BGN}${disk_storage}${CL} (${DISK_SIZE} GiB)"
  echo -e "${TAB}${DGN}Omarchy ISO:  ${BGN}${iso_storage}:iso/${OMARCHY_ISO_FILENAME}${CL}"

  echo -e "\n${INFO}${BOLD}${YW}Next Steps:${CL}"
  if [[ "$INSTALL_MODE" == "unattended" ]]; then
    echo -e "${TAB}1. Open the VM Console in Proxmox to watch the unattended install complete (~1-3 min)."
    echo -e "${TAB}2. After automatic reboot, enter your LUKS disk passphrase at the boot prompt."
    echo -e "${TAB}3. The VM will auto-login straight into ${BOLD}Omarchy Tiny${CL} (Super+Space for Tiny launcher)."
    echo -e "${TAB}4. ${RD}MANDATORY once the install finishes${CL} — this detaches the installer ISO (${RD}skipping it lets a plain restart silently reinstall and wipe the ESP${CL}), detaches cidata.iso, pins the boot order to the disk and deletes the credentials file:"
    echo -e "${TAB}   ${BL}qm set ${VMID} --ide2 none --ide3 none --boot 'order=scsi0' && rm -f '${CIDATA_ISO_PATH}'${CL}"
    echo -e "${TAB}   or, with this script saved locally: ${BL}$0 --finalize ${VMID}${CL}"
  elif [[ "$INSTALL_MODE" == "deferred" ]]; then
    echo -e "${TAB}1. Open the VM Console: the disk installs automatically and reboots."
    echo -e "${TAB}2. On first boot, complete the Omarchy OOBE (pick keyboard, username, and password)."
    echo -e "${TAB}3. Your new account will automatically boot into ${BOLD}Omarchy Tiny${CL}."
    echo -e "${TAB}4. ${RD}MANDATORY once the install finishes${CL} — detach the installer ISO + cidata (a plain restart before this silently reinstalls):"
    echo -e "${TAB}   ${BL}qm set ${VMID} --ide2 none --ide3 none --boot 'order=scsi0' && rm -f '${CIDATA_ISO_PATH}'${CL}"
    echo -e "${TAB}   or, with this script saved locally: ${BL}$0 --finalize ${VMID}${CL}"
  else
    echo -e "${TAB}1. Open the VM Console and complete the Omarchy installer wizard."
    echo -e "${TAB}2. After booting into Omarchy, enable persistent Tiny mode:"
    echo -e "${TAB}   ${BL}omarchy system tiny on${CL}"
  fi

  echo -e "\n${INFO}${BOLD}${GN}Useful Guest Commands:${CL}"
  echo -e "${TAB}• Check Tiny status:         ${BL}omarchy system tiny status${CL}"
  echo -e "${TAB}• Switch to full desktop:    ${BL}omarchy system tiny off${CL}"
  echo -e "${TAB}• Install QEMU Guest Agent:  ${BL}sudo pacman -S --noconfirm qemu-guest-agent && sudo systemctl enable --now qemu-guest-agent${CL}"
  echo -e "${TAB}• Headless auto-unlock LUKS: ${BL}omarchy-setup-security-passwordless-login${CL} (trade-off: stores key in initramfs)\n"
}

main "$@"
