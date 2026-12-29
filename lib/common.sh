# shellcheck shell=bash
# shellcheck disable=SC2034  # settings and PHT_VERSION are used by the tools that source this
# proxmox-ha-tools: shared helpers. Sourced by the tools in bin/, never run on its own.
#
# Everything that reads cluster state parses one line at a time and matches node and resource
# names EXACTLY ("(pve1," never matches "(pve10,"). Every function uses `local` variables: an
# earlier version of these scripts rebooted the same node three times because a loop variable
# leaked out of a helper.

PHT_VERSION="1.1.0"
PHT_CONFIG="${PHT_CONFIG:-/etc/proxmox-ha-tools.conf}"
PVE_DIR="${PHT_PVE_DIR:-/etc/pve}"          # overridable for tests only
BOOT_DIR="${PHT_BOOT_DIR:-/boot}"           # overridable for tests only

# ---------------------------------------------------------------- settings (defaults)
PINNED=""            # "vm:100=pve1 vm:120=pve2": HA resources that can't live-migrate, and their home node
PARK_NODE=""         # where pinned resources wait during a reboot (empty = first other online node)
RETURN_DELAY=60      # seconds a node must be up before a pinned resource returns to it
RETURN_TIMEOUT=600   # pve-ha-return gives up after this many seconds
MOVE_TIMEOUT=300     # seconds to wait for one relocation
QUIET_HOURS="00-06"  # pve-rolling-update refuses to start in this window (backups); empty = off
NODES=""             # update order for pve-rolling-update; empty = all members, the local node last
HEALTH_TIMEOUT=600   # how long to wait for a healthy cluster before giving up
REBOOT_TIMEOUT=900   # how long a node may take to come back after a reboot
SETTLE_SECONDS=120   # pause after each node so replication can catch up
REBOOT="auto"        # auto = only when a newer kernel was installed; always; never
LOG="/var/log/proxmox-ha-tools.log"

APPLY=0
SELF="$(hostname)"

# ---------------------------------------------------------------- output
log() {
  local line
  line="$(date '+%F %T') $*"
  echo "$line"
  { echo "$line" >>"$LOG"; } 2>/dev/null || true
}
die() { log "STOP: $*"; exit 1; }
plan() { log "[dry-run] would: $*"; }

# act <description> <command...>: run it with --apply, otherwise only say what would happen
act() {
  local what="$1"; shift
  if (( APPLY )); then log "$what"; "$@"; else plan "${what#"${what%%[! ]*}"}"; fi
}

# ---------------------------------------------------------------- config (parsed, never sourced)
load_config() {
  local file="${1:-$PHT_CONFIG}" key val line n=0
  [[ -r "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%%#*}"
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    if [[ ! "$line" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
      die "$file line $n: expected KEY=value"
    fi
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    val="${val%"${val##*[![:space:]]}"}"                     # trim right
    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
    case "$key" in
      PINNED|PARK_NODE|QUIET_HOURS|NODES|REBOOT|LOG) printf -v "$key" '%s' "$val" ;;
      RETURN_DELAY|RETURN_TIMEOUT|MOVE_TIMEOUT|HEALTH_TIMEOUT|REBOOT_TIMEOUT|SETTLE_SECONDS)
        [[ "$val" =~ ^[0-9]+$ ]] || die "$file line $n: $key must be a number of seconds"
        printf -v "$key" '%s' "$val" ;;
      *) die "$file line $n: unknown setting $key" ;;
    esac
  done <"$file"
  case "$REBOOT" in auto|always|never) ;; *) die "REBOOT must be auto, always or never" ;; esac
  local p
  for p in $PINNED; do
    [[ "$p" =~ ^(vm|ct):[0-9]+=[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "PINNED entry '$p' must look like vm:100=nodename"
  done
}

# pinned_home <sid>: the home node configured for a pinned resource (empty if not pinned)
pinned_home() {
  local p
  for p in $PINNED; do [[ "${p%%=*}" == "$1" ]] && { echo "${p#*=}"; return 0; }; done
  return 0
}
pinned_ids() { local p; for p in $PINNED; do echo "${p%%=*}"; done; }

# ---------------------------------------------------------------- cluster state
# All names are compared as whole fields, never with a substring grep.
svc_node()  { ha-manager status | awk -v s="$1" '$1 == "service" && $2 == s { n = $3; sub(/^\(/, "", n); sub(/,$/, "", n); print n; exit }'; }
svc_state() { ha-manager status | awk -v s="$1" '$1 == "service" && $2 == s { st = $4; sub(/\)$/, "", st); print st; exit }'; }
lrm_state() { ha-manager status | awk -v n="$1" '$1 == "lrm" && $2 == n { st = $3; sub(/^\(/, "", st); sub(/,$/, "", st); print st; exit }'; }

# HA resources that are moving or broken (requested stopped/ignored/disabled ones are settled).
unsettled() {
  ha-manager status | awk '$1 == "service" { st = $4; sub(/\)$/, "", st);
    if (st != "started" && st != "stopped" && st != "ignored" && st != "disabled") print $2 " " $3 " " st }'
}

quorate() { pvecm status | grep -Eq '^[[:space:]]*Quorate:[[:space:]]+Yes'; }
votes()   { pvecm status | awk -F: -v k="$1" '{ key = $1; sub(/^[[:space:]]+/, "", key) } key == k { gsub(/[[:space:]]/, "", $2); print $2; exit }'; }
all_members_online() { local t e; t="$(votes 'Total votes')"; e="$(votes 'Expected votes')"; [[ -n "$t" && "$t" == "$e" ]]; }

# cluster_nodes: every member listed by `pvecm nodes` (name column), in node-id order
cluster_nodes() { pvecm nodes | awk '$1 ~ /^[0-9]+$/ && NF >= 3 { print $3 }'; }

# node_ip <node>: from the cluster's own member list (node names don't always resolve in DNS)
node_ip() { sed -n "s/.*\"$1\": {[^}]*\"ip\": \"\([^\"]*\)\".*/\1/p" "$PVE_DIR/.members"; }

# on <node> <command>: run on a node the way Proxmox itself connects (IP + per-node host key)
on() {
  local n="$1"; shift
  if [[ "$n" == "$SELF" ]]; then bash -c "$*"; return; fi
  local ip
  ip="$(node_ip "$n")"
  [[ -n "$ip" ]] || { log "  no IP for node $n in $PVE_DIR/.members"; return 255; }
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o HostKeyAlias="$n" \
      -o UserKnownHostsFile="$PVE_DIR/nodes/$n/ssh_known_hosts" "root@$ip" "$*"
}

# replication_ok <node>: every storage replication job on that node reports OK (no pvesr = fine)
replication_ok() {
  command -v pvesr >/dev/null 2>&1 || return 0
  ! on "$1" "pvesr status 2>/dev/null | tail -n +2 | awk 'NF && \$NF != \"OK\"' | grep -q ."
}

# healthy [quiet]: quorum, every member online, every HA resource settled, replication OK
healthy() {
  local quiet="${1:-}" n bad
  quorate || { [[ -n "$quiet" ]] || log "  - no quorum"; return 1; }
  all_members_online || { [[ -n "$quiet" ]] || log "  - not every cluster member is online"; return 1; }
  bad="$(unsettled)"
  [[ -z "$bad" ]] || { [[ -n "$quiet" ]] || log "  - HA resources not settled: $(echo "$bad" | tr '\n' ';')"; return 1; }
  while read -r n; do
    replication_ok "$n" || { [[ -n "$quiet" ]] || log "  - replication not OK on $n"; return 1; }
  done < <(cluster_nodes)
  return 0
}

# wait_for <seconds> <description> <command...>: poll every 10 s
wait_for() {   # checks at least once, even with a 0 timeout
  local t="$1" d="$2" i
  shift 2
  for ((i = 0; ; i += 10)); do
    "$@" && return 0
    (( i >= t )) && break
    sleep 10
  done
  die "timeout after ${t}s waiting for: $d"
}

# park_target <node-being-emptied>: where pinned resources go while that node reboots
park_target() {
  local leaving="$1" n st
  if [[ -n "$PARK_NODE" && "$PARK_NODE" != "$leaving" ]]; then echo "$PARK_NODE"; return 0; fi
  while read -r n; do
    [[ "$n" == "$leaving" ]] && continue
    st="$(lrm_state "$n")"
    [[ "$st" == "active" || "$st" == "idle" ]] && { echo "$n"; return 0; }
  done < <(cluster_nodes)
  return 1
}

_on_node_started() { [[ "$(svc_node "$1")" == "$2" && "$(svc_state "$1")" == "started" ]]; }

# move <sid> <target>: relocate (stop/start) and wait until it runs there
move() {
  local sid="$1" tgt="$2"
  [[ "$(svc_node "$sid")" == "$tgt" ]] && return 0
  act "  relocating $sid -> $tgt (stop/start; short downtime)" ha-manager crm-command relocate "$sid" "$tgt"
  (( APPLY )) || return 0
  wait_for "$MOVE_TIMEOUT" "$sid started on $tgt" _on_node_started "$sid" "$tgt"
  log "  $sid is running on $tgt"
}

# evacuate_pinned <node>: move every pinned resource currently on <node> somewhere else
evacuate_pinned() {
  local node="$1" sid tgt
  while read -r sid; do
    [[ -n "$sid" && "$(svc_node "$sid")" == "$node" ]] || continue
    tgt="$(park_target "$node")" || die "no other online node to park $sid on"
    move "$sid" "$tgt"
  done < <(pinned_ids)
}

# migrate_policy_ok: HA moves guests away on a reboot only with shutdown_policy=migrate
migrate_policy_ok() { grep -Eq '^ha:.*shutdown_policy=migrate' "$PVE_DIR/datacenter.cfg" 2>/dev/null; }

# needs_reboot <node>: a newer PVE kernel is installed than the one running
needs_reboot() {
  on "$1" "r=\$(uname -r); n=\$(ls -1 $BOOT_DIR/vmlinuz-*-pve 2>/dev/null | sed 's#.*/vmlinuz-##' | sort -V | tail -1); [ -n \"\$n\" ] && [ \"\$r\" != \"\$n\" ]"
}

# boot_id <node>: a random id that the kernel makes at every boot, so a new one proves a real restart
boot_id() { on "$1" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null; }

in_quiet_hours() {
  [[ "$QUIET_HOURS" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] || return 1
  local from=$((10#${BASH_REMATCH[1]})) to=$((10#${BASH_REMATCH[2]})) h
  h=$((10#$(date +%H)))
  if (( from <= to )); then (( h >= from && h < to )); else (( h >= from || h < to )); fi
}

need_root() { (( APPLY == 0 )) || [[ $EUID -eq 0 || -n "${PHT_TEST:-}" ]] || die "run as root (or without --apply for a dry run)"; }
