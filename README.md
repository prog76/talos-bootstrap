# Talos bootstrap

Generic Ubuntu boot staging experiment. Requires root, GRUB, curl, a trusted per-node HTTPS Talos machine configuration URL and an interactive console.

Download and inspect the script before running it. The configuration URL is written into the root-only GRUB configuration and the kernel command line. Use a short-lived, single-use URL and restrict access to host diagnostics. The server must authenticate the node and serve a machine configuration with the verified installation disk, pinned installer and cluster identity.

This script stages a one-time boot and does not reboot automatically. Check disk selection and enrollment before reboot. The script does not implement the enrollment service or cluster bootstrap.

Talos 1.12.1 NoCloud DRBD schematic assets are pinned by SHA-256. The metal platform is selected for configuration URL delivery.
