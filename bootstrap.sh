#!/usr/bin/env bash
# Stage a one-time Talos boot on a disposable Ubuntu host.
set -euo pipefail
set +x
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
[[ ${EUID} == 0 ]] || die "Run with sudo"
image= disk= ip_config=
while (($#)); do
  case "$1" in
    --image) image=${2:?}; shift 2 ;;
    --disk) disk=${2:?}; shift 2 ;;
    --ip-config) ip_config=${2:?}; shift 2 ;;
    *) die "Unknown argument" ;;
  esac
done
[[ "$image" =~ ^harbor[.]ligastavok[.]tech/experiments/talos-k8s-kubevirt/boot-metal@sha256:[a-f0-9]{64}$ ]] || die "Invalid pinned Harbor image"
[[ -z "$ip_config" || "$ip_config" =~ ^ip=[a-zA-Z0-9:._-]+$ ]] || die "Invalid initial network configuration"
[[ "$disk" =~ ^/dev/[a-zA-Z0-9_-]+$ && -b "$disk" ]] || die "Expected a whole block device"
[[ "$(lsblk -dn -o TYPE "$disk")" == disk ]] || die "Target must be a whole disk"
for cmd in python3 sha256sum grub-probe grub-mkrelpath update-grub grub-reboot findmnt lsblk install; do
  command -v "$cmd" >/dev/null || die "Missing $cmd"
done
root=$(findmnt -n -o SOURCE /)
[[ "$root" == /dev/* ]] || die "Root is not a local disk"
echo "Root: $root; Talos installation target: $disk"
lsblk -o NAME,SIZE,TYPE,SERIAL,MOUNTPOINTS
[[ -r /dev/tty ]] || die "Interactive console required"
printf 'Paste the short-lived enrollment token: ' >/dev/tty
IFS= read -r -s token </dev/tty
printf '\n' >/dev/tty
[[ "$token" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Invalid token"
printf 'Type STAGE to reboot into Talos on the selected disk: ' >/dev/tty
IFS= read -r confirm </dev/tty
[[ "$confirm" == STAGE ]] || die "Cancelled"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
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
install -m 600 "$tmp/initramfs.xz" /boot/talos-initramfs.xz
uuid=$(grub-probe --target=fs_uuid /boot/talos-kernel)
kernel=$(grub-mkrelpath /boot/talos-kernel)
initrd=$(grub-mkrelpath /boot/talos-initramfs.xz)
[[ "$uuid" =~ ^[a-zA-Z0-9-]+$ && "$kernel" =~ ^/[a-zA-Z0-9/_.-]+$ && "$initrd" =~ ^/[a-zA-Z0-9/_.-]+$ ]] || die "Unexpected GRUB paths"
cat > /etc/grub.d/42_talos_bootstrap <<EOF
#!/bin/sh
exec tail -n +3 "\$0"
menuentry "Talos bootstrap" --id talos-bootstrap {
  search --no-floppy --fs-uuid --set=root $uuid
  linux $kernel $ip_config talos.platform=metal console=tty0 console=ttyS0 slab_nomerge pti=on talos.config=https://talos-enroll.ligastavok.tech/v1/enroll/$token
  initrd $initrd
}
EOF
chmod 700 /etc/grub.d/42_talos_bootstrap
update-grub >/dev/null
chmod 600 /boot/grub/grub.cfg
grub-reboot talos-bootstrap
unset token
echo "Rebooting into Talos."
systemctl reboot
