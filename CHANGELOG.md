# Changelog

## [1.1.0] - 2026-12-29
Two problems found on a real cluster:
- Fixed: `pve-rolling-update` could take a node for "back online" while it was still moving its guests away, before it had
  restarted at all. It now compares the boot id from before and after, and stops if the node comes back with an old kernel.
- `pve-rolling-update --apply` runs as a systemd unit, so closing the terminal no longer stops it halfway. The web shell of
  Proxmox VE closes when the node that serves the page restarts. The window follows the log, and a second start is refused.

## [1.0.0] - 2026-12-17
First public release, generalised from the scripts that run a 3-node home lab cluster.
- `pve-safe-reboot`: move pinned (non-migratable) HA resources away, then reboot.
- `pve-ha-return` + `pve-ha-return.service`: bring pinned resources home after boot.
- `pve-rolling-update`: health-checked, one-node-at-a-time cluster updates; reboots only for a newer kernel.
- Dry run by default (`--apply` to act), config file parsed (never sourced), exact node-name matching.
- ShellCheck + 33 smoke tests against a pretend cluster in CI.
