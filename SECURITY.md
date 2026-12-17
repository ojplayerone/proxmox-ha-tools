# Security policy

## Supported versions

Only the latest release receives fixes.

## Reporting a vulnerability

Please **do not open a public issue** for security problems.

Report privately through GitHub: **Security** tab → **Report a vulnerability**. Include the version, what you found and steps to reproduce. You should get a reply within 7 days.

## Scope

proxmox-ha-tools runs as root on your own servers and changes system state (it relocates HA resources, upgrades packages and reboots nodes). It reads its settings from a root-owned config file, which is parsed, never executed. Keep that file writable by root only.
