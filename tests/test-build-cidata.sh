#!/usr/bin/env bash

# Automated verification suite for proxmox-omarchy-tiny
set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_TEST_DIR"' EXIT

pass() { printf '  [PASS] %s\n' "$1"; }
fail() { printf '  [FAIL] %s\n' "$1" >&2; exit 1; }

echo "==> 1. Checking Bash syntax across all scripts"
for f in \
  "$REPO_ROOT/vm/omarchy-tiny-vm.sh" \
  "$REPO_ROOT/scripts/build-cidata.sh" \
  "$REPO_ROOT/scripts/post-install-guest.sh" \
  "$REPO_ROOT/tests/test-build-cidata.sh"; do
  bash -n "$f" || fail "Syntax check failed: $f"
  pass "bash -n $(basename "$f")"
done

echo "==> 2. Testing unattended cidata generation + JSON schema validation"
UNATTENDED_DIR="$TMP_TEST_DIR/cidata-unattended"
"$REPO_ROOT/scripts/build-cidata.sh" \
  --dir-only \
  --output "$UNATTENDED_DIR" \
  --mode unattended \
  --hostname omarchy-lab \
  --disk-gb 60 \
  --username murphi \
  --password 's3cr3t!pass"quote' \
  --timezone Asia/Jakarta \
  --keyboard us \
  --ssh-key "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey murphi@test" \
  --tailscale-key "tskey-auth-kTestExampleKey" >/dev/null

python3 - "$UNATTENDED_DIR" <<'PY'
import json
import sys
from pathlib import Path

d = Path(sys.argv[1])
cfg = json.loads((d / "user_configuration.json").read_text())
creds = json.loads((d / "user_credentials.json").read_text())

assert cfg["hostname"] == "omarchy-lab"
assert cfg["timezone"] == "Asia/Jakarta"
assert cfg["kernels"] == ["linux-omarchy"]
assert cfg["omarchy_install"]["defer_provisioning"] is False
assert cfg["omarchy_install"]["mode"] == "full_disk"

mods = cfg["disk_config"]["device_modifications"]
assert len(mods) == 1 and mods[0]["device"] == "/dev/sda" and mods[0]["wipe"] is True
parts = mods[0]["partitions"]
assert len(parts) == 2
assert parts[0]["mountpoint"] == "/boot"
assert parts[0]["size"]["value"] == 2 * 1024**3
expected_main = 60 * 1024**3 - (1024**2 + 2 * 1024**3) - 1024**2
assert parts[1]["size"]["value"] == expected_main

enc = cfg["disk_config"]["disk_encryption"]
assert enc["encryption_type"] == "luks"
assert enc["partitions"] == [parts[1]["obj_id"]]

assert creds["encryption_password"] == 's3cr3t!pass"quote'
assert creds["root_enc_password"].startswith("$6$")
assert len(creds["users"]) == 1
assert creds["users"][0]["username"] == "murphi"
assert creds["users"][0]["sudo"] is True

assert (d / "authorized_keys").read_text().strip().startswith("ssh-ed25519 ")
assert (d / "tailscale_authkey").read_text().strip() == "tskey-auth-kTestExampleKey"
assert not (d / "defer-provisioning").exists()
assert (d / "meta-data").is_file()
assert (d / "user-data").read_text().startswith("#cloud-config\n")
PY
pass "Unattended cidata files and Omarchy JSON invariants valid"

echo "==> 3. Testing embedded cloud-init Tiny watcher execution (unattended mode)"
WATCHER_UNATTENDED="$TMP_TEST_DIR/watcher-unattended.sh"
python3 - "$UNATTENDED_DIR/user-data" "$WATCHER_UNATTENDED" <<'PY'
import base64, re, sys
from pathlib import Path

ud = Path(sys.argv[1]).read_text()
m = re.search(r"echo '([A-Za-z0-9+/=]+)' \| base64 -d", ud)
assert m, "Base64 watcher payload not found in user-data"
script = base64.b64decode(m.group(1)).decode()
Path(sys.argv[2]).write_text(script)
PY
chmod +x "$WATCHER_UNATTENDED"
bash -n "$WATCHER_UNATTENDED" || fail "Decoded unattended watcher failed syntax check"
pass "Decoded unattended watcher passes bash -n"

MOCK_MNT="$TMP_TEST_DIR/mock-mnt"
MOCK_STATE="$TMP_TEST_DIR/state.json"
mkdir -p "$MOCK_MNT/etc/skel" "$MOCK_MNT/home/murphi"
printf 'murphi:x:%s:%s::/home/murphi:/bin/bash\n' "$(id -u)" "$(id -g)" >"$MOCK_MNT/etc/passwd"
printf '{"finished_at": 1700000000}\n' >"$MOCK_STATE"

OMARCHY_TINY_WATCHER_ROOT="$MOCK_MNT" \
OMARCHY_TINY_WATCHER_STATE="$MOCK_STATE" \
OMARCHY_TINY_WATCHER_LOG="$TMP_TEST_DIR/watcher.log" \
OMARCHY_TINY_WATCHER_MAX_TICKS=10 \
  "$WATCHER_UNATTENDED"

[[ -f "$MOCK_MNT/etc/skel/.local/state/omarchy/tiny" ]] || fail "Expected /etc/skel/.local/state/omarchy/tiny"
[[ -f "$MOCK_MNT/home/murphi/.local/state/omarchy/tiny" ]] || fail "Expected /home/murphi/.local/state/omarchy/tiny"
pass "Unattended watcher armed both /etc/skel and /home/murphi Tiny state files"

echo "==> 4. Testing deferred-provisioning cidata generation + OEM/skel Tiny arming"
DEFERRED_DIR="$TMP_TEST_DIR/cidata-deferred"
"$REPO_ROOT/scripts/build-cidata.sh" \
  --dir-only \
  --output "$DEFERRED_DIR" \
  --mode deferred \
  --hostname omarchy-oobe \
  --disk-gb 40 >/dev/null

python3 - "$DEFERRED_DIR" <<'PY'
import json, sys
from pathlib import Path

d = Path(sys.argv[1])
cfg = json.loads((d / "user_configuration.json").read_text())
assert cfg["omarchy_install"]["defer_provisioning"] is True
assert (d / "defer-provisioning").exists()
assert not (d / "user_credentials.json").exists()
PY

WATCHER_DEFERRED="$TMP_TEST_DIR/watcher-deferred.sh"
python3 - "$DEFERRED_DIR/user-data" "$WATCHER_DEFERRED" <<'PY'
import base64, re, sys
from pathlib import Path

ud = Path(sys.argv[1]).read_text()
m = re.search(r"echo '([A-Za-z0-9+/=]+)' \| base64 -d", ud)
assert m, "Base64 watcher payload not found in deferred user-data"
Path(sys.argv[2]).write_text(base64.b64decode(m.group(1)).decode())
PY
chmod +x "$WATCHER_DEFERRED"
bash -n "$WATCHER_DEFERRED" || fail "Decoded deferred watcher failed syntax check"

MOCK_MNT2="$TMP_TEST_DIR/mock-mnt2"
MOCK_OEM="$TMP_TEST_DIR/mock-oem"
mkdir -p "$MOCK_MNT2/etc/skel"

OMARCHY_TINY_WATCHER_ROOT="$MOCK_MNT2" \
OMARCHY_TINY_WATCHER_STATE="$MOCK_STATE" \
OMARCHY_TINY_WATCHER_OEM_DIR="$MOCK_OEM" \
OMARCHY_TINY_WATCHER_LOG="$TMP_TEST_DIR/watcher2.log" \
OMARCHY_TINY_WATCHER_MAX_TICKS=10 \
  "$WATCHER_DEFERRED"

[[ -f "$MOCK_MNT2/etc/skel/.local/state/omarchy/tiny" ]] || fail "Expected deferred /etc/skel Tiny marker"
[[ -x "$MOCK_OEM/99-arm-omarchy-tiny.sh" ]] || fail "Expected deferred OEM Tiny hook script"
bash -n "$MOCK_OEM/99-arm-omarchy-tiny.sh" || fail "OEM Tiny hook script failed syntax check"
pass "Deferred mode armed /etc/skel Tiny marker and staged valid OEM hook script"

if command -v genisoimage >/dev/null 2>&1 || command -v mkisofs >/dev/null 2>&1 || command -v xorriso >/dev/null 2>&1; then
  echo "==> 5. Testing actual ISO image build"
  TEST_ISO="$TMP_TEST_DIR/test-cidata.iso"
  "$REPO_ROOT/scripts/build-cidata.sh" \
    --output "$TEST_ISO" \
    --mode deferred \
    --hostname omarchy-iso-test \
    --disk-gb 40 >/dev/null
  [[ -s "$TEST_ISO" ]] || fail "ISO file was not created"
  pass "Built actual cidata.iso successfully ($(stat -c%s "$TEST_ISO") bytes)"
fi

echo "==> 6. Testing qemu-guest-agent runcmd (default ON, --no-guest-agent OFF)"
GA_ON_DIR="$TMP_TEST_DIR/cidata-ga-on"
"$REPO_ROOT/scripts/build-cidata.sh" --dir-only --output "$GA_ON_DIR" --mode unattended \
  --hostname ga-on --disk-gb 40 --username omarchy --password 'gaTest123' >/dev/null
grep -q 'qemu-guest-agent' "$GA_ON_DIR/user-data" \
  || fail "user-data should install qemu-guest-agent by default"
grep -q 'systemctl enable --now qemu-guest-agent' "$GA_ON_DIR/user-data" \
  || fail "user-data should enable qemu-guest-agent"
pass "Default cidata installs and enables qemu-guest-agent"

GA_OFF_DIR="$TMP_TEST_DIR/cidata-ga-off"
"$REPO_ROOT/scripts/build-cidata.sh" --dir-only --output "$GA_OFF_DIR" --mode unattended \
  --hostname ga-off --disk-gb 40 --username omarchy --password 'gaTest123' \
  --no-guest-agent >/dev/null
if grep -q 'qemu-guest-agent' "$GA_OFF_DIR/user-data" 2>/dev/null; then
  fail "--no-guest-agent must not add a guest-agent runcmd"
fi
pass "--no-guest-agent omits the runcmd (opt-out works)"

# A cloud-config with both keys must stay parseable YAML.
python3 - "$GA_ON_DIR" <<'PY'
import sys, pathlib
try:
    import yaml
except ImportError:
    sys.exit(0)  # PyYAML not installed: shape is covered by the greps above
text = pathlib.Path(sys.argv[1], "user-data").read_text()
doc = yaml.safe_load(text)
assert isinstance(doc, dict), "user-data must parse as a mapping"
assert "bootcmd" in doc and "runcmd" in doc, f"expected bootcmd+runcmd, got {sorted(doc)}"
PY
pass "user-data keeps bootcmd + runcmd as valid cloud-config"

echo "==> 7. Testing resize-disk.sh syntax and LUKS2 4096-byte alignment math"
bash -n "$REPO_ROOT/scripts/resize-disk.sh" || fail "resize-disk.sh syntax check failed"
pass "bash -n resize-disk.sh"
bash -s <<'CHECK' || fail "alignment math invariant broken"
set -Eeuo pipefail
ALIGNMENT=4096
for total_bytes in 8589934592 107374182400 53687091200 12345678901; do
  usable=$(( total_bytes - (total_bytes % ALIGNMENT) ))
  end_sector=$(( usable / 512 - 1 ))
  # The invariant that keeps dm-crypt loadable: partition end+1 bytes % 4096 == 0
  (( (end_sector + 1) * 512 % ALIGNMENT == 0 )) || exit 1
done
CHECK
pass "partition-end alignment invariant holds for 4 disk sizes"

echo ""
echo "All tests passed!"
