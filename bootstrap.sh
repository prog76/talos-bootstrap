#!/usr/bin/env bash
# Stage a one-time Talos boot from Ubuntu. Run as root on a disposable host.
set -euo pipefail
set +x
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
[[ ${EUID} == 0 ]] || die "Run with sudo"
for cmd in curl sha256sum grub-probe grub-mkrelpath update-grub grub-reboot findmnt lsblk; do
  command -v "$cmd" >/dev/null || die "Missing $cmd"
done
root=$(findmnt -n -o SOURCE /)
[[ "$root" == /dev/* ]] || die "Root is not a local disk"
echo "Current root: $root"
lsblk -o NAME,SIZE,TYPE,SERIAL,MOUNTPOINTS
[[ -r /dev/tty ]] || die "Interactive console required"
printf 'HTTPS one-time Talos configuration URL: ' >/dev/tty
IFS= read -r -s config_url </dev/tty
printf '\n' >/dev/tty
[[ "$config_url" =~ ^https://[a-zA-Z0-9._:/-]+$ ]] || die "Invalid HTTPS URL"
printf 'Type STAGE to prepare the next boot: ' >/dev/tty
IFS= read -r confirm </dev/tty
[[ "$confirm" == STAGE ]] || die "Cancelled"
base=https://factory.talos.dev/image/9994bbd63cb127e263b1957d85575054f9fceaa6d08c0609c5813134284f147d/v1.12.1
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
curl -fsSL --retry 3 "$base/kernel-amd64" -o "$tmp/kernel"
curl -fsSL --retry 3 "$base/initramfs-amd64.xz" -o "$tmp/initramfs"
echo "aeb98a5055add99ef0004bfe40f2f28e6e394c9ab6e4e333f72bbb57e9fcb464  $tmp/kernel" | sha256sum -c -
echo "23ad5455425424cb20c88bf0d88c4c54846f52d0fa06115c8b75784906ce8640  $tmp/initramfs" | sha256sum -c -
install -m 600 "$tmp/kernel" /boot/talos-kernel
install -m 600 "$tmp/initramfs" /boot/talos-initramfs.xz
uuid=$(grub-probe --target=fs_uuid /boot/talos-kernel)
kernel=$(grub-mkrelpath /boot/talos-kernel)
initrd=$(grub-mkrelpath /boot/talos-initramfs.xz)
[[ "$uuid" =~ ^[a-zA-Z0-9-]+$ && "$kernel" =~ ^/[a-zA-Z0-9/_.-]+$ && "$initrd" =~ ^/[a-zA-Z0-9/_.-]+$ ]] || die "Unexpected GRUB paths"
cat > /etc/grub.d/42_talos_bootstrap <<EOF
#!/bin/sh
exec tail -n +3 "\$0"
menuentry "Talos bootstrap" --id talos-bootstrap {
  search --no-floppy --fs-uuid --set=root $uuid
  linux $kernel talos.platform=metal console=tty0 console=ttyS0 slab_nomerge pti=on talos.config=$config_url
  initrd $initrd
}
EOF
chmod 700 /etc/grub.d/42_talos_bootstrap
update-grub >/dev/null
chmod 600 /boot/grub/grub.cfg
grub-reboot talos-bootstrap
unset config_url
echo "One-time Talos boot staged. Verify enrollment and reboot manually."
