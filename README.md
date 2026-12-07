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
- **Safe by Default**:
  - `--finalize <vmid>` / `--wait`: detaches the installer ISO + cidata, pins the boot order to the disk and deletes the credentials file, so a later restart can never silently reinstall the VM.
  - ISO integrity check (ISO9660 `CD001` magic) rejects truncated 6 GiB downloads before they become a mystery installer failure.
  - `qemu-guest-agent` installed and enabled on first boot (`--no-guest-agent` to opt out), so `qm guest cmd/exec` works immediately.

## Default VM Profile (Tuned for Omarchy Tiny)

| Setting | Default | Notes |
|---|---|---|
| Machine / BIOS | `q35` / `OVMF` (UEFI) | Secure Boot OFF during install (`pre-enrolled-keys=0`); enable later via `omarchy-boot-secure` |
| CPU | `4` cores (`host`) | Recommended for KVM + Wayland performance |
| RAM | `8192 MiB` (8 GB) | Tiny idles at ~350 MiB; 8 GB leaves headroom for Gradle/Flutter/Docker (minimum 2048 MiB, wizard warns below 8192) |
| Disk | `40 GiB` | `virtio-scsi-single`, `discard=on,iothread=1,ssd=1` (Btrfs + LUKS2 + Snapper) |
| Display (VGA) | `std` | Standard VGA renders in the Proxmox console. `virtio`/`virtio-gl` are **SPICE-only** — they show `Display output is not active` in noVNC and hide the installer/LUKS prompt |
| TPM 2.0 | Enabled | Virtual `tpmstate0` (`v2.0`) ready for Secure Boot / TPM2 unlock |
| Serial Console | Disabled | Preserves graphical LUKS unlock splash under OVMF |

## Post-Install Steps

0. **Detach the installer ISO as soon as the install finishes (mandatory).** With the ISO still attached and boot order `scsi0;ide2`, a plain power-cycle re-enters the unattended installer, which **overwrites the ESP** — the VM then dies with `BdsDxe: failed to load Boot0004 "UEFI QEMU QEMU HARDDISK": Not Found` / `No bootable option or device was found`. Finalize in one idempotent step:
   ```bash
   # detaches ide2 (installer ISO) + ide3 (cidata), pins boot order to scsi0, deletes cidata
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/setiapam/proxmox-omarchy-tiny/main/vm/omarchy-tiny-vm.sh)" --finalize <VMID>
   ```
   Or run the installer with `--wait`: it polls the guest agent and finalizes automatically once the install completes.

1. **Security Cleanup (Unattended mode)** — `cidata.iso` contains your LUKS passphrase and password hash. The `--finalize` step above already deletes it; if you clean up manually, detach **both** CD-ROMs:
   ```bash
   qm set <VMID> --ide2 none --ide3 none --boot 'order=scsi0'
   rm -f /var/lib/vz/template/iso/omarchy-cidata-<VMID>.iso
   ```
2. **Proxmox Guest Agent** — installed and enabled automatically on first boot (`runcmd` in `cidata.iso`), so `qm guest cmd <VMID> ping` works out of the box. Opt out with `--no-guest-agent` in `build-cidata.sh`, or run the helper manually if you disabled it:
   ```bash
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/setiapam/proxmox-omarchy-tiny/main/scripts/post-install-guest.sh)"
   ```
3. **Toggle Tiny vs. Full Desktop (inside the VM)**:
   ```bash
   omarchy system tiny status   # Check current & next-boot mode
   omarchy system tiny off      # Reboot into full Omarchy desktop
   omarchy system tiny on       # Reboot back into Omarchy Tiny
   ```

## Growing the Disk

Omarchy formats the root as **Btrfs inside LUKS2 with `sector_size=4096`**. Resizing the volume in Proxmox and then running the "obvious" commands is enough to lock yourself out:

```text
parted /dev/sda resizepart 2 100%
device-mapper: reload ioctl on ... failed: Invalid argument
The device size is not multiple of the requested sector size.
```

If the partition does not end on a multiple of 4096 bytes, dm-crypt refuses to load the mapping and the machine drops to the LUKS prompt forever — while the passphrase itself is still valid (`cryptsetup open --test-passphrase` returns 0). Nothing is corrupted.

Use the helper instead, which does the alignment arithmetic, resizes the mapping and grows the filesystem:

```bash
# after increasing the disk size in Proxmox (Hardware -> Hard Disk -> Resize)
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/setiapam/proxmox-omarchy-tiny/main/scripts/resize-disk.sh)"
```

## Proxmox VM Constraints & Tips

- **Console shows `Display output is not active`**: you are using `virtio`/`virtio-gl` VGA, which has no scanout for Proxmox noVNC (web *and* mobile). Switch with `qm set <VMID> --vga std` — this also becomes the installer default.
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
- [`scripts/resize-disk.sh`](scripts/resize-disk.sh) — Guest-side helper to grow the LUKS2 (`sector_size=4096`) + Btrfs root after enlarging the VM disk.
- [`scripts/post-install-guest.sh`](scripts/post-install-guest.sh) — Guest-side helper to install `qemu-guest-agent` & `spice-vdagent` and verify Tiny state.
- [`tests/test-build-cidata.sh`](tests/test-build-cidata.sh) — Automated test suite validating JSON schemas, partition math, and the Tiny auto-arm watcher.

## License

MIT — see [LICENSE](LICENSE).
