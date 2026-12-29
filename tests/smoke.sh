#!/bin/bash
# shellcheck disable=SC2015,SC2001  # "check && ok || bad" is intended here: ok() always succeeds
# Smoke tests against a pretend cluster (tests/mock: fake ha-manager, pvecm, pvesr, ssh, ...).
# No Proxmox needed. Run: tests/smoke.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$ROOT/tests/mock:$PATH" PHT_TEST=1 PHT_DETACHED=1
pass=0 fail=0

ok()   { pass=$((pass + 1)); echo "ok   $1"; }
bad()  { fail=$((fail + 1)); echo "FAIL $1"; [[ -n "${OUT:-}" ]] && echo "$OUT" | sed 's/^/     | /'; }
has()  { grep -qF -- "$2" <<<"$1"; }
calls() { cat "$MOCK_DIR/calls" 2>/dev/null; }

# cluster <self> <node...>: a fresh, healthy pretend cluster with those members (IPs 10.9.9.N)
cluster() {
  MOCK_DIR="$(mktemp -d)"; export MOCK_DIR MOCK_SELF="$1"; shift
  export PHT_PVE_DIR="$MOCK_DIR/pve" PHT_BOOT_DIR="$MOCK_DIR/boot" PHT_CONFIG="$MOCK_DIR/conf"
  mkdir -p "$PHT_PVE_DIR" "$PHT_BOOT_DIR"
  local i=0 n members="" ha="quorum OK"$'\n'"master $1 (active, now)"
  : >"$MOCK_DIR/pvecm-nodes"
  for n in "$@"; do
    i=$((i + 1))
    members+="\"$n\": { \"id\": $i, \"online\": 1, \"ip\": \"10.9.9.$i\"},"
    printf '%10s %10s %s%s\n' "$i" 1 "$n" "$([[ $n == "$MOCK_SELF" ]] && echo ' (local)')" >>"$MOCK_DIR/pvecm-nodes"
    ha+=$'\n'"lrm $n (active, now)"
  done
  sed -i '1i Membership information\n----------------------\n    Nodeid      Votes Name' "$MOCK_DIR/pvecm-nodes"
  echo "{\"nodename\": \"$MOCK_SELF\", \"version\": 7, \"cluster\": { \"name\": \"lab\", \"nodes\": $#, \"quorate\": 1 }, \"nodelist\": { ${members%,} } }" >"$PHT_PVE_DIR/.members"
  printf 'ha: shutdown_policy=migrate\n' >"$PHT_PVE_DIR/datacenter.cfg"
  printf 'Quorate:          Yes\nExpected votes:   %s\nTotal votes:      %s\n' "$#" "$#" >"$MOCK_DIR/pvecm-status"
  echo "$ha" >"$MOCK_DIR/ha"
  : >"$MOCK_DIR/calls"
  touch "$PHT_BOOT_DIR/vmlinuz-7.0.14-33-pve"
  printf 'LOG="%s"\nQUIET_HOURS=""\nRETURN_DELAY=0\nHEALTH_TIMEOUT=0\n' "$MOCK_DIR/log" >"$PHT_CONFIG"
}
svc()  { echo "service $1 ($2, ${3:-started})" >>"$MOCK_DIR/ha"; }
conf() { echo "$1" >>"$PHT_CONFIG"; }
run()  { OUT="$("$ROOT/bin/$1" "${@:2}" 2>&1)"; RC=$?; }

# ---------------------------------------------------------------- basics
for t in pve-safe-reboot pve-ha-return pve-rolling-update; do
  run "$t" --version; [[ $RC == 0 ]] && has "$OUT" "$t 1." && ok "$t --version" || bad "$t --version"
  run "$t" --help;    [[ $RC == 0 ]] && has "$OUT" "Usage" && ok "$t --help" || bad "$t --help"
  run "$t" --bogus;   [[ $RC == 2 ]] && ok "$t rejects unknown options" || bad "$t rejects unknown options"
done

cluster pve1 pve1 pve2
conf 'COLOUR=blue'
run pve-safe-reboot; [[ $RC == 1 ]] && has "$OUT" "unknown setting COLOUR" && ok "config: unknown key refused" || bad "config: unknown key refused"
cluster pve1 pve1 pve2
conf 'PINNED="vm:100"'
run pve-safe-reboot; [[ $RC == 1 ]] && has "$OUT" "must look like vm:100=nodename" && ok "config: bad PINNED refused" || bad "config: bad PINNED refused"
cluster pve1 pve1 pve2
conf 'echo pwned > /tmp/pht-pwned'
run pve-safe-reboot; [[ $RC == 1 && ! -e /tmp/pht-pwned ]] && ok "config is parsed, never executed" || bad "config is parsed, never executed"

# ---------------------------------------------------------------- pve-safe-reboot
# The v1 bug: "(pve1," must never match "(pve10,".
cluster pve1 pve1 pve10
conf 'PINNED="vm:100=pve1"'; svc vm:100 pve10
run pve-safe-reboot
[[ $RC == 0 ]] && ! has "$OUT" "relocating" && has "$OUT" "would: reboot pve1" && ok "safe-reboot: pve10's guest is not mistaken for pve1's" || bad "safe-reboot: pve10's guest is not mistaken for pve1's"

cluster pve1 pve1 pve2 pve3
conf 'PINNED="vm:100=pve1"'; svc vm:100 pve1; svc ct:200 pve1
run pve-safe-reboot
[[ $RC == 0 ]] && has "$OUT" "would: relocating vm:100 -> pve2" && ! grep -Eq 'crm-command|systemctl|apt-get' < <(calls) && ok "safe-reboot dry run: plans, changes nothing" || bad "safe-reboot dry run: plans, changes nothing"

run pve-safe-reboot --apply
c="$(calls)"
[[ $RC == 0 ]] && has "$c" "ha-manager crm-command relocate vm:100 pve2" && has "$c" "systemctl reboot" \
  && [[ "$(grep -n relocate <<<"$c" | cut -d: -f1)" -lt "$(grep -n 'systemctl reboot' <<<"$c" | cut -d: -f1)" ]] \
  && ok "safe-reboot --apply: moves the pinned VM first, then reboots" || bad "safe-reboot --apply: moves the pinned VM first, then reboots"

cluster pve1 pve1 pve2 pve3
conf 'PINNED="vm:100=pve1"'; conf 'PARK_NODE="pve3"'; svc vm:100 pve1
run pve-safe-reboot --apply
has "$(calls)" "relocate vm:100 pve3" && ok "safe-reboot: PARK_NODE is honoured" || bad "safe-reboot: PARK_NODE is honoured"

cluster pve1 pve1 pve2
svc vm:101 pve2 migrate
run pve-safe-reboot --apply
[[ $RC == 1 ]] && has "$OUT" "not healthy" && ! has "$(calls)" "reboot" && ok "safe-reboot: refuses while HA is moving something" || bad "safe-reboot: refuses while HA is moving something"
run pve-safe-reboot --apply --force
[[ $RC == 0 ]] && has "$(calls)" "systemctl reboot" && ok "safe-reboot: --force overrides" || bad "safe-reboot: --force overrides"

cluster pve1 pve1 pve2
sed -i 's/^Total votes:.*/Total votes:      1/' "$MOCK_DIR/pvecm-status"
run pve-safe-reboot --apply
[[ $RC == 1 ]] && has "$OUT" "not every cluster member is online" && ok "safe-reboot: refuses with a member offline" || bad "safe-reboot: refuses with a member offline"

# ---------------------------------------------------------------- pve-ha-return
cluster pve1 pve1 pve2
conf 'PINNED="vm:100=pve1 vm:120=pve2"'; svc vm:100 pve2; svc vm:120 pve2
run pve-ha-return --apply
c="$(calls)"
[[ $RC == 0 ]] && has "$c" "relocate vm:100 pve1" && ! has "$c" "vm:120" && ok "ha-return: brings home only this node's pinned VM" || bad "ha-return: brings home only this node's pinned VM"
run pve-ha-return --apply
[[ $RC == 0 ]] && has "$OUT" "already home" && [[ $(grep -c relocate "$MOCK_DIR/calls") == 1 ]] && ok "ha-return: idempotent" || bad "ha-return: idempotent"

cluster pve3 pve1 pve2 pve3
conf 'PINNED="vm:100=pve1"'
run pve-ha-return --apply
[[ $RC == 0 ]] && has "$OUT" "nothing pinned to pve3" && ok "ha-return: nothing to do on other nodes" || bad "ha-return: nothing to do on other nodes"

cluster pve1 pve1 pve2
conf 'PINNED="vm:100=pve1"'; conf 'RETURN_TIMEOUT=30'; svc vm:100 pve2 stopped
run pve-ha-return --apply
[[ $RC == 1 ]] && ! has "$(calls)" relocate && has "$OUT" "not ready" && ok "ha-return: leaves a stopped VM alone and gives up" || bad "ha-return: leaves a stopped VM alone and gives up"

# ---------------------------------------------------------------- pve-rolling-update
cluster pve1 pve1 pve2 pve3
run pve-rolling-update
[[ $RC == 0 ]] && has "$OUT" "order: pve2 pve3 pve1" && ! grep -Eq 'crm-command|systemctl|apt-get' < <(calls) && ok "rolling dry run: local node last, nothing changed" || bad "rolling dry run: local node last, nothing changed"

cluster pve2 pve1 pve2 pve3
conf 'NODES="pve3 pve2 pve1"'
run pve-rolling-update
has "$OUT" "order: pve3 pve1 pve2" && ok "rolling: NODES order kept, local node moved last" || bad "rolling: NODES order kept, local node moved last"

cluster pve1 pve1 pve2
conf 'NODES="pve1 pve9"'
run pve-rolling-update
[[ $RC == 1 ]] && has "$OUT" "isn't a cluster member" && ok "rolling: unknown node in NODES refused" || bad "rolling: unknown node in NODES refused"

cluster pve1 pve1 pve2
conf 'QUIET_HOURS="00-24"'
run pve-rolling-update
[[ $RC == 1 ]] && has "$OUT" "QUIET_HOURS" && ok "rolling: refuses inside QUIET_HOURS" || bad "rolling: refuses inside QUIET_HOURS"

cluster pve1 pve1 pve2
MOCK_SSH_DOWN="10.9.9.2" run pve-rolling-update
[[ $RC == 1 ]] && has "$OUT" "can't ssh to root@pve2" && ok "rolling: checks SSH to every node first" || bad "rolling: checks SSH to every node first"

cluster pve1 pve1 pve2
MOCK_VZDUMP=1 run pve-rolling-update --apply
[[ $RC == 1 ]] && has "$OUT" "backup" && ! has "$(calls)" "apt-get" && ok "rolling: stops while a backup runs" || bad "rolling: stops while a backup runs"

cluster pve1 pve1 pve2
echo "100-0      Yes        local/pve1       2026-12-17_08:00:00  pending    3.1       1         error" >"$MOCK_DIR/pvesr"
run pve-rolling-update --apply
[[ $RC == 1 ]] && has "$OUT" "replication not OK" && ! has "$(calls)" "apt-get" && ok "rolling: stops on a replication error" || bad "rolling: stops on a replication error"

cluster pve1 pve1 pve2 pve3
conf 'PINNED="vm:100=pve2"'; svc vm:100 pve2; svc ct:200 pve3
run pve-rolling-update --apply
c="$(calls)"
[[ $RC == 0 ]] && has "$c" "apt-get [10.9.9.2] update -q" && has "$c" "apt-get [10.9.9.3] update -q" && ! has "$c" "systemctl reboot" \
  && has "$OUT" "no new kernel" && ok "rolling --apply: upgrades every node, no reboot without a new kernel" || bad "rolling --apply: upgrades every node, no reboot without a new kernel"

cluster pve1 pve1 pve2 pve3
conf 'PINNED="vm:100=pve2"'; svc vm:100 pve2; svc ct:200 pve3
touch "$PHT_BOOT_DIR/vmlinuz-7.0.15-1-pve"
run pve-rolling-update --apply
c="$(calls)"
line() { grep -nF -- "$1" <<<"$c" | head -1 | cut -d: -f1; }
if [[ $RC == 0 ]] && has "$c" "systemctl [10.9.9.2] reboot" && has "$c" "systemctl [10.9.9.3] reboot" && grep -qx "systemctl reboot" <<<"$c" \
   && (( $(line "relocate vm:100 pve1") < $(line "systemctl [10.9.9.2] reboot") )) \
   && (( $(line "systemctl [10.9.9.2] reboot") < $(line "relocate vm:100 pve2") )) \
   && (( $(line "relocate vm:100 pve2") < $(line "apt-get [10.9.9.3] update") )) \
   && (( $(line "systemctl [10.9.9.3] reboot") < $(grep -nx "systemctl reboot" <<<"$c" | cut -d: -f1) )); then
  ok "rolling --apply with a new kernel: park pinned VM, reboot, bring it home, next node, local node last"
else bad "rolling --apply with a new kernel: park pinned VM, reboot, bring it home, next node, local node last"; echo "$c" | sed 's/^/     c| /'; fi

# A node that moves its guests first still answers for a while after "reboot": that is not "back online".
cluster pve1 pve1 pve2 pve3
touch "$PHT_BOOT_DIR/vmlinuz-7.0.15-1-pve"
MOCK_SLOW=5 run pve-rolling-update --apply
c="$(calls)"
[[ $RC == 0 ]] && has "$OUT" "pve2 done: running kernel 7.0.15-1-pve" \
  && (( $(line "restarted 10.9.9.2") < $(line "apt-get [10.9.9.3] update") )) \
  && ok "rolling: waits for the real restart, not for a node that still answers" || bad "rolling: waits for the real restart, not for a node that still answers"

cluster pve1 pve1 pve2 pve3
conf 'REBOOT_TIMEOUT=60'
touch "$PHT_BOOT_DIR/vmlinuz-7.0.15-1-pve"
MOCK_SLOW=999 run pve-rolling-update --apply
[[ $RC == 1 ]] && has "$OUT" "pve2 restarted and back online" && ! has "$(calls)" "apt-get [10.9.9.3]" && ok "rolling: stops if a node never restarts" || bad "rolling: stops if a node never restarts"

cluster pve1 pve1 pve2 pve3
touch "$PHT_BOOT_DIR/vmlinuz-7.0.15-1-pve"
MOCK_OLD_KERNEL=1 run pve-rolling-update --apply
[[ $RC == 1 ]] && has "$OUT" "not into its newest kernel" && ! has "$(calls)" "apt-get [10.9.9.3]" && ok "rolling: stops if a node comes back with the old kernel" || bad "rolling: stops if a node comes back with the old kernel"

cluster pve1 pve1 pve2
PHT_DETACHED="" run pve-rolling-update --apply
c="$(calls)"
[[ $RC == 0 ]] && has "$c" "systemd-run" && has "$c" "PHT_DETACHED=1" && has "$OUT" "close this window" && ! has "$c" "apt-get" && ok "rolling --apply: runs as a systemd unit" || bad "rolling --apply: runs as a systemd unit"
MOCK_RUNNING=1 PHT_DETACHED="" run pve-rolling-update --apply
[[ $RC == 1 ]] && has "$OUT" "already running" && ok "rolling --apply: refuses to run twice" || bad "rolling --apply: refuses to run twice"

cluster pve1 pve1 pve2
conf 'REBOOT="never"'
touch "$PHT_BOOT_DIR/vmlinuz-7.0.15-1-pve"
run pve-rolling-update --apply
! has "$(calls)" "reboot" && ok "rolling: REBOOT=never never reboots" || bad "rolling: REBOOT=never never reboots"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
