#!/bin/bash
# Remove proxmox-ha-tools from THIS node. Keeps /etc/proxmox-ha-tools.conf and the log.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root (./uninstall.sh)"; exit 1; }
systemctl disable pve-ha-return.service 2>/dev/null || true
rm -f /etc/systemd/system/pve-ha-return.service
rm -f /usr/local/sbin/pve-safe-reboot /usr/local/sbin/pve-ha-return /usr/local/sbin/pve-rolling-update
rm -rf /usr/local/lib/proxmox-ha-tools
systemctl daemon-reload
echo "Removed. Left in place: /etc/proxmox-ha-tools.conf and the log file (delete them yourself if you like)."
