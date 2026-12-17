# Changelog

## [1.0.0] - 2026-12-17
First public release, generalised from the scripts that run a 3-node home lab cluster.
- `pve-safe-reboot`: move pinned (non-migratable) HA resources away, then reboot.
- `pve-ha-return` + `pve-ha-return.service`: bring pinned resources home after boot.
- `pve-rolling-update`: health-checked, one-node-at-a-time cluster updates; reboots only for a newer kernel.
- Dry run by default (`--apply` to act), config file parsed (never sourced), exact node-name matching.
- ShellCheck + 33 smoke tests against a pretend cluster in CI.
