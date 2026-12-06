# Proxmox VE — Omarchy Tiny VM Installer

A Proxmox VE helper script (styled after [community-scripts.org](https://community-scripts.org/)) that creates an **[Omarchy Linux](https://github.com/omacom/omarchy)** Virtual Machine configured to **automatically boot into Omarchy Tiny** — Omarchy's lean Hyprland session (~350 MB idle RAM vs ~2.5–3 GB for the full desktop).

## Quick Start (Proxmox VE Host Shell)

Run directly on your **Proxmox VE host** as `root`:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/setiapam/proxmox-omarchy-tiny/main/vm/omarchy-tiny-vm.sh)"
```

> Always review remote scripts before running them as root on your hypervisor.

## Features

- **Community-Scripts-Style Wizard (`whiptail`)**: Quick **Default Settings** or full **Advanced Settings** (VMID, hostname, CPU model/cores, RAM, disk size/cache, VGA adapter, TPM 2.0, serial console, bridge/VLAN/MTU/MAC).
- **Dynamic Latest ISO Resolution**: Automatically discovers the latest official `omarchy-*-x86.iso` from `omarchy.org` (with fallback to `v4.6.0`), caches it on your chosen Proxmox ISO storage, and supports download resume (`curl -C -`).
- **Auto-Boot into Omarchy Tiny**:
  - Generates a NoCloud `cidata.iso` containing Omarchy's official unattended install files (`user_configuration.json`, `user_credentials.json` or `defer-provisioning`, optional `authorized_keys` & `tailscale_authkey`) **plus** a `cloud-init` `bootcmd` hook.
  - Because Omarchy's live ISO runs Arch `releng` `cloud-init` while `omarchy-cidata-load` reads only its own config files, the hook arms:
    - `/etc/skel/.local/state/omarchy/tiny` (inherited by all newly created accounts, including first-boot OOBE)
    - `/home/<user>/.local/state/omarchy/tiny` (persistent Tiny flag read by `omarchy-system-tiny take` on every login)
  - No custom ISO rebuild needed, and you can still switch back to the full desktop anytime with `omarchy system tiny off`.
- **Three Install Modes**:
  1. **`unattended` (Recommended)**: Fully automated install + SSH/Tailscale optional setup + auto-boot into Omarchy Tiny.
  2. **`deferred`**: Automated disk install without storing credentials in `cidata.iso` (`defer-provisioning`); first boot runs Omarchy OOBE and lands in Omarchy Tiny.
  3. **`interactive`**: Boots the standard Omarchy ISO with no `cidata.iso`; run `omarchy system tiny on` after installing.

## Default VM Profile (Tuned for Omarchy Tiny)

| Setting | Default | Notes |
|---|---|---|
| Machine / BIOS | `q35` / `OVMF` (UEFI) | Secure Boot OFF during install (`pre-enrolled-keys=0`); enable later via `omarchy-boot-secure` |
| CPU | `4` cores (`host`) | Recommended for KVM + Wayland performance |
| RAM | `4096 MiB` (4 GB) | Omarchy Tiny idles at ~350 MiB (minimum 2048 MiB) |
| Disk | `40 GiB` | `virtio-scsi-single`, `discard=on,iothread=1,ssd=1` (Btrfs + LUKS2 + Snapper) |
| Display (VGA) | `virtio` | Advanced mode also offers `virtio-gl` (VirGL), `qxl`, `std` |
| TPM 2.0 | Enabled | Virtual `tpmstate0` (`v2.0`) ready for Secure Boot / TPM2 unlock |
| Serial Console | Disabled | Preserves graphical LUKS unlock splash under OVMF |

## Post-Install Steps

1. **Security Cleanup (Unattended mode)** — `cidata.iso` contains your LUKS passphrase and password hash. Detach and delete it right after installation completes:
   ```bash
   qm set <VMID> --ide3 none && rm -f /var/lib/vz/template/iso/omarchy-cidata-<VMID>.iso
   ```
2. **Install Proxmox Guest Agent (inside the VM)** — stock Omarchy does not bundle `qemu-guest-agent` or `spice-vdagent`:
   ```bash
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/setiapam/proxmox-omarchy-tiny/main/scripts/post-install-guest.sh)"
   ```
3. **Toggle Tiny vs. Full Desktop (inside the VM)**:
   ```bash
   omarchy system tiny status   # Check current & next-boot mode
   omarchy system tiny off      # Reboot into full Omarchy desktop
   omarchy system tiny on       # Reboot back into Omarchy Tiny
   ```

## Proxmox VM Constraints & Tips

- **LUKS Full-Disk Encryption**: Every Omarchy install is encrypted. By default, every reboot requires entering the disk passphrase in the Proxmox console. For headless/remote VMs that must reboot unattended, run `omarchy-setup-security-passwordless-login` inside the VM after first boot (note: this stores an unlock key in the initramfs).
- **VirGL (`virtio-gl`) Acceleration**: If you choose `virtio-gl` in Advanced Settings, make sure `libgl1` and `libegl1` are installed on the Proxmox host (`apt install libgl1 libegl1`) and connect with **SPICE**.
- **Remote Desktop UX**: Proxmox noVNC works for setup, but for daily desktop use prefer **SPICE**, **Sunshine + Moonlight** (`omarchy-install-service-sunshine`), or **SSH / Tailscale**.
- **ISO Storage Space**: The official Omarchy x86 ISO is **~6.0 GiB** because it includes a full offline package mirror.
- **Why VM instead of LXC?**: Omarchy relies on full-disk LUKS2 encryption, Btrfs + Snapper bootable snapshots (`systemd-boot`/`Limine`), Wayland/Hyprland KMS/DRM (`greetd` + UWSM), `ufw-docker`, and kernel-level services — none of which fit an unprivileged LXC container.

## Standalone `cidata.iso` Builder

You can also generate `cidata.iso` independently (e.g. for Packer, Terraform, or custom `qm` setups):

```bash
./scripts/build-cidata.sh \
  --output ./cidata.iso \
  --hostname omarchy-tiny \
  --disk-gb 40 \
  --username omarchy \
  --password 'changeme' \
  --timezone Asia/Jakarta \
  --ssh-key @~/.ssh/id_ed25519.pub
```

## Repository Layout

- [`vm/omarchy-tiny-vm.sh`](vm/omarchy-tiny-vm.sh) — Self-contained Proxmox VE interactive VM installer script.
- [`scripts/build-cidata.sh`](scripts/build-cidata.sh) — Standalone CLI generator for Omarchy unattended + Tiny `cidata.iso`.
- [`scripts/post-install-guest.sh`](scripts/post-install-guest.sh) — Guest-side helper to install `qemu-guest-agent` & `spice-vdagent` and verify Tiny state.
- [`tests/test-build-cidata.sh`](tests/test-build-cidata.sh) — Automated test suite validating JSON schemas, partition math, and the Tiny auto-arm watcher.

## License

MIT — see [LICENSE](LICENSE).
