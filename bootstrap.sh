#!/usr/bin/env bash
# Run only on a disposable Ubuntu host from its provider console.
set -euo pipefail
set +x
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die "Run with sudo"
revision=${1:-} node=${2:-}
[[ "$revision" =~ ^[a-f0-9]{40}$ && "$node" =~ ^cp-[123]$ ]] || die "Expected Git commit and node name"
[[ -r /dev/tty ]] || die "An interactive console is required"
if ! command -v age >/dev/null || ! command -v podman >/dev/null; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq age podman
fi
for cmd in curl python3 netplan podman age grub-probe grub-mkrelpath update-grub grub-reboot lsblk findmnt systemd-run; do
  command -v "$cmd" >/dev/null || die "Missing $cmd"
done
tmp=$(mktemp -d /run/talos-bootstrap.XXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
curl -fsSL --retry 3 "https://raw.githubusercontent.com/prog76/talos-bootstrap/$revision/$node.age" -o "$tmp/payload.age"
printf 'Paste the private age key for %s: ' "$node" >/dev/tty
IFS= read -r -s key </dev/tty
printf '\n' >/dev/tty
printf '%s\n' "$key" | age --decrypt -i /dev/stdin -o "$tmp/payload.json" "$tmp/payload.age" || die "Decryption failed"
unset key
python3 - "$tmp" "$node" <<'PYTHON'
import ipaddress, json, pathlib, re, sys
p = pathlib.Path(sys.argv[1])
data = json.loads((p / "payload.json").read_text())
assert data["name"] == sys.argv[2], "Node mismatch"
disk = data["disk"]
assert re.fullmatch(r"/dev/[a-zA-Z0-9_-]+", disk), "Invalid disk"
image = data["boot_image"]
assert re.fullmatch(r"harbor\.ligastavok\.tech/experiments/talos-k8s-kubevirt/boot-metal@sha256:[a-f0-9]{64}", image), "Invalid boot image"
n = data["network"]
iface = n["interface"]
assert re.fullmatch(r"[a-zA-Z0-9_-]{1,15}", iface), "Invalid interface"
if n["mode"] == "dhcp":
    config = {"dhcp4": True}
elif n["mode"] == "static":
    address = str(ipaddress.IPv4Interface(n["address"]))
    gateway = str(ipaddress.IPv4Address(n["gateway"]))
    dns = [str(ipaddress.ip_address(x)) for x in n["dns"]]
    config = {"dhcp4": False, "addresses": [address],
              "routes": [{"to": "default", "via": gateway}],
              "nameservers": {"addresses": dns}}
else:
    raise ValueError("Unsupported network mode")
(p / "netplan.json").write_text(json.dumps({"network": {"version": 2, "ethernets": {iface: config}}}))
(p / "config.yaml").write_text(data["config"])
(p / "disk").write_text(disk)
(p / "image").write_text(image)
PYTHON
disk=$(cat "$tmp/disk")
image=$(cat "$tmp/image")
[[ -b "$disk" && "$(lsblk -dn -o TYPE "$disk")" == disk ]] || die "Target is not a whole disk"
root=$(findmnt -n -o SOURCE /)
lsblk -sn -o PATH "$root" | grep -Fxq "$disk" || die "Target does not contain Ubuntu root"
echo "Ubuntu root: $root; Talos will overwrite $disk"
lsblk -o NAME,SIZE,TYPE,SERIAL,MOUNTPOINTS
printf 'Type STAGE to configure networking and install Talos: ' >/dev/tty
IFS= read -r confirm </dev/tty
[[ "$confirm" == STAGE ]] || die "Cancelled"
# The experiment uses one Ethernet interface. Keep a rollback timer until
# internal HTTPS is reachable through the new configuration.
backup=/var/lib/talos-bootstrap/netplan-backup
[[ ! -e "$backup" ]] || die "Previous Netplan backup exists; inspect it first"
mkdir -p "$backup"
cp -a /etc/netplan/. "$backup/"
cat > /var/lib/talos-bootstrap/restore-netplan <<'RESTORE'
#!/bin/sh
set -eu
find /etc/netplan -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) -delete
cp -a /var/lib/talos-bootstrap/netplan-backup/. /etc/netplan/
netplan apply
RESTORE
chmod 700 /var/lib/talos-bootstrap/restore-netplan
systemd-run --quiet --unit=talos-netplan-rollback --on-active=180s /var/lib/talos-bootstrap/restore-netplan
find /etc/netplan -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) -delete
install -m 600 "$tmp/netplan.json" /etc/netplan/99-talos-bootstrap.yaml
if ! netplan generate || ! netplan apply; then
  /var/lib/talos-bootstrap/restore-netplan
  systemctl stop talos-netplan-rollback.timer || true
  die "Netplan failed; restored previous configuration"
fi
status=$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' https://harbor.ligastavok.tech/v2/ || true)
if [[ "$status" != 200 && "$status" != 401 ]]; then
  /var/lib/talos-bootstrap/restore-netplan
  systemctl stop talos-netplan-rollback.timer || true
  die "Harbor unreachable; restored previous configuration"
fi
systemctl stop talos-netplan-rollback.timer
rm -rf -- /var/lib/talos-bootstrap/netplan-backup
rm -f -- /var/lib/talos-bootstrap/restore-netplan
cat > "$tmp/build.py" <<'PYTHON'
"""Build the Talos embedded-config extension for the pinned imager.

Talos 1.12.1's built-in --embedded-config-path sets a SELinux xattr that
fails on Ubuntu hosts without SELinux. The extension layout follows the
upstream imager's BuildEmbeddedConfigExtension, without that xattr.
"""
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile

config = Path(sys.argv[1]).read_bytes()
manifest = json.dumps({
    "version": "v1alpha1",
    "metadata": {
        "name": "embedded-config",
        "version": hashlib.sha256(config).hexdigest(),
        "author": "Imager",
        "description": "Virtual extension which embeds the machine configuration.",
        "compatibility": {"talos": {"version": ">= 1.0.0"}},
    },
}).encode()
with tarfile.open(sys.argv[2], "w") as archive:
    for path in ("rootfs", "rootfs/usr", "rootfs/usr/local", "rootfs/usr/local/etc", "rootfs/usr/local/etc/talos"):
        info = tarfile.TarInfo(path)
        info.type = tarfile.DIRTYPE
        info.mode = 0o755
        archive.addfile(info)
    for path, data, mode in (("manifest.yaml", manifest, 0o644),
                             ("rootfs/usr/local/etc/talos/config.yaml", config, 0o000)):
        info = tarfile.TarInfo(path)
        info.mode = mode
        info.size = len(data)
        archive.addfile(info, io.BytesIO(data))
profile = {
    "arch": "amd64", "platform": "metal", "version": "v1.12.1", "secureboot": False,
    "input": {"systemExtensions": [
        {"imageRef": "harbor.ligastavok.tech/experiments/talos-k8s-kubevirt/extension-drbd@sha256:2c0dc35d5f3e1ac23de6eeee5554d9da010ac848a733a538c9568a9ccc782d86"},
        {"imageRef": "harbor.ligastavok.tech/experiments/talos-k8s-kubevirt/extension-qemu-guest-agent@sha256:b2843f69e3cd31ba813c1164f290ebbfddd239d53b3a0eeb19eb2f91fec6fed7"},
        {"tarballPath": "/work/extension.tar"},
    ]},
    "output": {"kind": "initramfs", "outFormat": "raw"},
}
Path(sys.argv[3]).write_text(json.dumps(profile))
PYTHON
python3 "$tmp/build.py" "$tmp/config.yaml" "$tmp/extension.tar" "$tmp/profile.json"
# The pinned imager creates a Talos initramfs containing the config and DRBD.
# Its diagnostic output may contain configuration details.
podman run --rm -i --network host --security-opt label=disable \
  -v "$tmp:/work:rw" -v "$tmp:/out:rw" \
  harbor.ligastavok.tech/experiments/talos-k8s-kubevirt/imager@sha256:e6420153b96e96f015bba63f5176382b8f45832b549ac74b34c9cc26deb08c2c - \
  < "$tmp/profile.json" >/dev/null 2>&1 || die "Talos imager failed"
[[ -s "$tmp/initramfs-metal-amd64.xz" ]] || die "Missing initramfs"
# Pull the single-layer scratch image by digest. Harbor permits anonymous
# pulls for the experiments project. Verify manifest, layer and file hashes.
python3 - "$image" "$tmp" <<'PYTHON'
import hashlib, json, pathlib, re, sys, tarfile
from urllib.parse import urlparse
from urllib.request import Request, HTTPRedirectHandler, build_opener
from urllib.error import HTTPError

class SafeRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urlparse(newurl).scheme != "https":
            raise ValueError("Insecure redirect")
        out = super().redirect_request(req, fp, code, msg, headers, newurl)
        if urlparse(req.full_url).netloc != urlparse(newurl).netloc:
            out.remove_header("Authorization")
        return out

http = build_opener(SafeRedirect())
image, tmp = sys.argv[1:]
repo, digest = image.removeprefix("harbor.ligastavok.tech/").split("@")
base = "https://harbor.ligastavok.tech/v2/" + repo
accept = "application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
def fetch(url, headers=None):
    return http.open(Request(url, headers=headers or {}), timeout=120)
try:
    fetch(base + "/manifests/" + digest, {"Accept": accept}).close()
    auth = {}
except HTTPError as exc:
    if exc.code != 401:
        raise
    challenge = exc.headers.get("WWW-Authenticate", "")
    match = re.fullmatch(r'Bearer realm="(https://[^"]+)",service="([^"]+)",scope="([^"]+)"', challenge)
    if not match or urlparse(match[1]).netloc != "harbor.ligastavok.tech":
        raise ValueError("Unexpected registry authentication challenge")
    from urllib.parse import urlencode
    with fetch(match[1] + "?" + urlencode({"service": match[2], "scope": "repository:" + repo + ":pull"})) as resp:
        token = json.load(resp)["token"]
    auth = {"Authorization": "Bearer " + token}
with fetch(base + "/manifests/" + digest, {**auth, "Accept": accept}) as resp:
    manifest = resp.read()
assert "sha256:" + hashlib.sha256(manifest).hexdigest() == digest, "Manifest digest"
layers = json.loads(manifest)["layers"]
assert len(layers) == 1, "Expected scratch image with one layer"
layer = layers[0]["digest"]
assert re.fullmatch(r"sha256:[a-f0-9]{64}", layer)
archive = pathlib.Path(tmp) / "layer.tar"
hash_ = hashlib.sha256()
with fetch(base + "/blobs/" + layer, auth) as resp, archive.open("wb") as out:
    while chunk := resp.read(1024 * 1024):
        hash_.update(chunk)
        out.write(chunk)
assert "sha256:" + hash_.hexdigest() == layer, "Layer digest"
expected = {
    "boot/kernel": "aeb98a5055add99ef0004bfe40f2f28e6e394c9ab6e4e333f72bbb57e9fcb464",
    "boot/initramfs.xz": "23ad5455425424cb20c88bf0d88c4c54846f52d0fa06115c8b75784906ce8640",
}
with tarfile.open(archive, "r:*") as tar:
    seen = set()
    for member in tar:
        name = member.name.removeprefix("./").lstrip("/")
        if name not in expected:
            continue
        assert member.isfile() and name not in seen and member.size < 1024**3
        data = tar.extractfile(member).read()
        assert hashlib.sha256(data).hexdigest() == expected[name], "Boot asset digest"
        (pathlib.Path(tmp) / pathlib.Path(name).name).write_bytes(data)
        seen.add(name)
    assert seen == set(expected), "Missing boot assets"
PYTHON

install -m 600 "$tmp/kernel" /boot/talos-kernel
install -m 600 "$tmp/initramfs-metal-amd64.xz" /boot/talos-initramfs.xz
uuid=$(grub-probe --target=fs_uuid /boot/talos-kernel)
kernel=$(grub-mkrelpath /boot/talos-kernel)
initrd=$(grub-mkrelpath /boot/talos-initramfs.xz)
[[ "$uuid" =~ ^[a-zA-Z0-9-]+$ && "$kernel" =~ ^/[a-zA-Z0-9/_.-]+$ && "$initrd" =~ ^/[a-zA-Z0-9/_.-]+$ ]] || die "Unexpected GRUB paths"
cat > /etc/grub.d/42_talos_bootstrap <<EOF
#!/bin/sh
exec tail -n +3 "\$0"
menuentry "Talos bootstrap" --id talos-bootstrap {
  search --no-floppy --fs-uuid --set=root $uuid
  linux $kernel talos.platform=metal console=tty0 console=ttyS0 slab_nomerge pti=on
  initrd $initrd
}
EOF
chmod 700 /etc/grub.d/42_talos_bootstrap
update-grub >/dev/null
chmod 600 /boot/grub/grub.cfg
grub-reboot talos-bootstrap
echo "Rebooting into Talos."
systemctl reboot
