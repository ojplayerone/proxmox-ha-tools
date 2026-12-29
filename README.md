# proxmox-ha-tools

[![CI](https://github.com/ojplayerone/proxmox-ha-tools/actions/workflows/ci.yml/badge.svg)](https://github.com/ojplayerone/proxmox-ha-tools/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Proxmox VE 8 | 9](https://img.shields.io/badge/Proxmox%20VE-8%20%7C%209-E57000?logo=proxmox&logoColor=white)

**Reboot and update a Proxmox VE HA cluster without babysitting it.** Three small Bash tools for the parts Proxmox HA leaves to you:

| Tool | What it does |
|---|---|
| `pve-safe-reboot` | Reboots this node, after moving the guests that **can't live-migrate** (GPU/iGPU/USB passthrough) to another node and checking they run there. |
| `pve-ha-return` | At boot (systemd unit), brings those guests back to their home node once it's a healthy cluster member again. |
| `pve-rolling-update` | Updates the whole cluster from any node, **one node at a time**: health checks, `apt dist-upgrade`, reboot only when a newer kernel was installed, wait until everything is back, then the next node. The node you run it on goes last. |

> **⚠️ Every tool is a dry run unless you add `--apply`.** Run it without `--apply` first and read the plan. These tools reboot hypervisors.

Born in a home lab with a 3-node cluster, where one VM has the Intel iGPU passed through for hardware transcoding. HA with `shutdown_policy=migrate` happily live-migrates everything else on a reboot, but that VM can only move by stop/start, so a plain `reboot` just stopped it.

## Why not just `reboot`?

- **Passthrough guests stop.** HA can't live-migrate a VM with a PCI device, so on a node reboot it simply stops. `pve-safe-reboot` relocates it first (a few seconds of downtime instead of "until someone notices").
- **They don't come back.** You usually turn HA failback off for such a VM so it doesn't bounce around, which means it stays on the other node forever. `pve-ha-return` brings it home.
- **Updating N nodes by hand is where mistakes happen:** rebooting a node while another is still rejoining, during a replication run, or in the middle of the nightly backup. `pve-rolling-update` refuses all of those.

## Safety rails

These are the lessons from the scripts this grew out of. Each one has a test in `tests/smoke.sh`.

- **Dry run by default.** Nothing changes without `--apply`.
- **Exact name matching.** Cluster state is parsed field by field, so node `pve1` never matches `pve10` (the first version grepped for `(pve1` and would have).
- **Healthy cluster before every step:** quorum, every member online, every HA resource settled (not migrating/recovering/in error), storage replication OK on every node, and no `vzdump` running. It waits up to `HEALTH_TIMEOUT`, then **stops** rather than carrying on.
- **One node at a time.** It waits until a rebooted node is back, every member is online and every HA resource is settled before it touches the next one, then pauses so replication can catch up.
- **Reboot only when needed.** With `REBOOT=auto` a node reboots only if a newer `*-pve` kernel is installed than the one running.
- **Pre-flight checks:** non-interactive SSH to every node, and a refusal to start inside `QUIET_HOURS` (your backup/prune/GC window).
- **The config is parsed, never `source`d**, and unknown keys or malformed values stop the tool.
- **`local` everywhere.** An early version rebooted the same node three times because a loop variable leaked out of a helper function.

## Requirements

- Proxmox VE 8 or 9 with HA (`ha-manager`) and a quorate cluster (3+ nodes, or 2 + QDevice).
- Guests on shared or replicated storage, so HA can actually move them.
- `ha: shutdown_policy=migrate` in `/etc/pve/datacenter.cfg` (Datacenter → Options → HA Settings). The tools warn if it's missing.
- Root SSH between nodes, as set up by Proxmox itself (the tools connect the way Proxmox does: node IP from the cluster member list, host key from `/etc/pve/nodes/<node>/ssh_known_hosts`).

## Install (on every node)

```bash
git clone https://github.com/ojplayerone/proxmox-ha-tools.git
cd proxmox-ha-tools
./install.sh                          # as root
nano /etc/proxmox-ha-tools.conf       # see below; keep it identical on every node
```

If you set `PINNED`, enable the return service on the node(s) named there:

```bash
systemctl enable pve-ha-return.service
```

Recommended for a pinned VM: an HA rule with **failback off** for it (`failback 0`), so HA leaves it alone and `pve-ha-return` decides when it goes home.

## Configure

`/etc/proxmox-ha-tools.conf` (all optional; defaults shown):

```ini
PINNED=""               # "vm:100=pve1 vm:120=pve2": guests that can't live-migrate, and their home node
PARK_NODE=""            # where they wait during a reboot; empty = the first other online node
RETURN_DELAY=60         # seconds the home node must be up before they return
RETURN_TIMEOUT=600      # pve-ha-return gives up after this
QUIET_HOURS="00-06"     # pve-rolling-update won't start in this window; empty = off
NODES=""                # update order, e.g. "pve2 pve3 pve1"; empty = all members (local node last)
REBOOT="auto"           # auto (only after a kernel update), always, never
HEALTH_TIMEOUT=600      # wait this long for a healthy cluster, then stop
REBOOT_TIMEOUT=900      # how long a node may take to come back
SETTLE_SECONDS=120      # pause after each node (replication)
MOVE_TIMEOUT=300        # how long one relocation may take
LOG="/var/log/proxmox-ha-tools.log"
```

## Use

```bash
pve-safe-reboot                # show the plan
pve-safe-reboot --apply        # move pinned guests away, then reboot this node
pve-safe-reboot --apply --force   # ...even if the cluster isn't fully healthy (you'd better know why)

pve-ha-return                  # what would come home to this node
pve-ha-return --apply          # bring them home now (the service does this at boot)

pve-rolling-update             # plan for the whole cluster
pve-rolling-update --apply     # do it in the background; stops at the first problem, closing the window is fine
```

Everything is logged to the terminal and to `LOG`.

Example dry run on a 3-node cluster, run on `pve1`, with `PINNED="vm:100=pve2"`:

```text
===== pve-rolling-update on pve1 (order: pve2 pve3 pve1, reboot=auto, apply=0) =====
--- pve2 ---
[dry-run] would: upgrade pve2 (14 packages listed as upgradable; ...)
  a newer kernel is installed: reboot needed
[dry-run] would: relocating vm:100 -> pve1 (stop/start; short downtime)
[dry-run] would: reboot pve2, wait for it (up to 900s), bring its pinned resources home, pause 120s
--- pve3 ---
...
Dry run only. Run again with --apply to do it.
```

## If something goes wrong

- **It stopped with "STOP: ..."**: that's the point. Nothing after that step ran. Fix the cause (the message says what), then run it again: finished nodes are skipped quickly because there's nothing left to upgrade and no newer kernel.
- **A pinned guest didn't come back:** `journalctl -u pve-ha-return`, then `pve-ha-return --apply` by hand, or `ha-manager crm-command relocate vm:100 <node>`.
- **You ran it on the wrong node or want to abort:** Ctrl+C between steps is safe. A node that is already rebooting finishes rebooting; HA takes care of its guests.

## Test

No cluster needed: `tests/smoke.sh` runs every tool against a pretend cluster (fake `ha-manager`, `pvecm`, `pvesr`, `ssh`, `systemctl`, `apt-get` in `tests/mock/`) and checks both the plans and the exact order of what `--apply` would do. CI runs it together with ShellCheck on every push.

Still: try the dry run on your own cluster, then `pve-safe-reboot --apply` on one node during a quiet hour, before you trust `pve-rolling-update --apply`.

## Uninstall

```bash
./uninstall.sh      # on each node; keeps /etc/proxmox-ha-tools.conf and the log
```

## License

MIT. No warranty: read the dry run before you `--apply`.
