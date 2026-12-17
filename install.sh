#!/bin/bash
# Install or update proxmox-ha-tools on THIS node (run as root from a clone of the repo).
# Run it on every node of the cluster.
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" -eq 0 ] || { echo "run as root (./install.sh)"; exit 1; }
command -v ha-manager >/dev/null || { echo "ha-manager not found: this is meant for Proxmox VE nodes"; exit 1; }
install -d -m 0755 /usr/local/lib/proxmox-ha-tools
install -m 0644 lib/common.sh /usr/local/lib/proxmox-ha-tools/common.sh
install -m 0755 bin/pve-safe-reboot bin/pve-ha-return bin/pve-rolling-update /usr/local/sbin/
install -m 0644 systemd/pve-ha-return.service /etc/systemd/system/
if [ ! -e /etc/proxmox-ha-tools.conf ]; then
  install -m 0644 proxmox-ha-tools.conf.example /etc/proxmox-ha-tools.conf
  echo "Created /etc/proxmox-ha-tools.conf: set PINNED if you have guests that can't live-migrate."
else
  echo "Kept your /etc/proxmox-ha-tools.conf"
fi
systemctl daemon-reload
echo "Installed $(/usr/local/sbin/pve-rolling-update --version)."
echo "If PINNED is set: systemctl enable pve-ha-return.service   (on the node(s) named in PINNED)"
echo "Try a dry run first: pve-rolling-update"
