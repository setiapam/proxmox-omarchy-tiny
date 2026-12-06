#!/usr/bin/env bash

# ==============================================================================
# post-install-guest.sh - Run INSIDE the Omarchy VM on Proxmox VE
#
# Installs Proxmox VM integrations not bundled in stock Omarchy:
#   - qemu-guest-agent (IP reporting, graceful shutdown, fs-freeze for backups)
#   - spice-vdagent    (optional clipboard & dynamic resize when using SPICE)
# Ensures persistent Omarchy Tiny mode is armed (`~/.local/state/omarchy/tiny`).
# ==============================================================================

set -Eeuo pipefail

if [[ $EUID -eq 0 ]]; then
  echo "Please run this script as your normal Omarchy user (not root); sudo will be prompted when needed." >&2
  exit 1
fi

echo "==> Installing qemu-guest-agent and spice-vdagent..."
sudo pacman -S --needed --noconfirm qemu-guest-agent spice-vdagent

echo "==> Enabling qemu-guest-agent.service..."
sudo systemctl enable --now qemu-guest-agent.service

echo "==> Checking Omarchy Tiny state..."
TINY_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/tiny"
mkdir -p "$(dirname "$TINY_STATE")"
touch "$TINY_STATE"

if command -v omarchy >/dev/null 2>&1; then
  omarchy system tiny status || true
else
  echo "Tiny state armed at: $TINY_STATE"
fi

echo ""
echo "Done! Proxmox QEMU Guest Agent is active and Omarchy Tiny is armed for every boot."
echo ""
echo "Optional next steps:"
echo "  • Headless reboot without typing LUKS passphrase every boot:"
echo "      omarchy-setup-security-passwordless-login"
echo "  • Remote desktop streaming via Moonlight (especially with GPU passthrough):"
echo "      omarchy-install-service-sunshine"
echo "  • Switch back to full Omarchy desktop anytime:"
echo "      omarchy system tiny off"
