#!/usr/bin/env bash
# reap-stale-procs.sh — kill the leaked processes that exhaust the Hermes
# container's PID budget: orphaned browsers, Xvfb, serveo/ssh tunnels, dead
# hermes-snap wrappers.
#
# Raising pids.max without this just buys a bigger bucket to fill.
#
# Run on the HOST that runs the Hermes container.
#
#   sudo bash reap-stale-procs.sh              # list what it WOULD kill
#   sudo bash reap-stale-procs.sh --kill       # actually kill
#   sudo bash reap-stale-procs.sh --install    # systemd timer, every 15 min
#   sudo bash reap-stale-procs.sh --uninstall
#
# Env:
#   CONTAINER=hermes   container name if autodetect picks wrong
#   MAX_AGE=1800       seconds; only processes OLDER than this are candidates
#   WARN_PCT=80        warn when pids.current exceeds this % of pids.max

set -uo pipefail

MAX_AGE="${MAX_AGE:-1800}"
WARN_PCT="${WARN_PCT:-80}"
ACTION=list

for a in "$@"; do
  case "$a" in
    --kill)      ACTION=kill ;;
    --install)   ACTION=install ;;
    --uninstall) ACTION=uninstall ;;
    --dry-run|-n) ACTION=list ;;
    -h|--help)   sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLD=$'\e[1m'; RST=$'\e[0m'
say()  { printf '\n%s==>%s %s\n' "$BLD" "$RST" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %s!%s %s\n' "$YLW" "$RST" "$*"; }
die()  { printf '%sFATAL:%s %s\n' "$RED" "$RST" "$*" >&2; exit 1; }

UNIT=/etc/systemd/system/hermes-reaper.service
TIMER=/etc/systemd/system/hermes-reaper.timer
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# ─────────────────────────────────────────── install / uninstall
if [ "$ACTION" = install ]; then
  [ "$(id -u)" -eq 0 ] || die "must run as root"
  cat > "$UNIT" <<UNITEOF
[Unit]
Description=Reap stale browser/tunnel processes in the Hermes container
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
Environment=MAX_AGE=${MAX_AGE}
ExecStart=/bin/bash ${SELF} --kill
UNITEOF
  cat > "$TIMER" <<'TIMEREOF'
[Unit]
Description=Run the Hermes process reaper every 15 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
AccuracySec=1min

[Install]
WantedBy=timers.target
TIMEREOF
  systemctl daemon-reload
  systemctl enable --now hermes-reaper.timer
  ok "installed — runs every 15 min"
  echo "  status:  systemctl status hermes-reaper.timer"
  echo "  logs:    journalctl -u hermes-reaper.service"
  exit 0
fi

if [ "$ACTION" = uninstall ]; then
  [ "$(id -u)" -eq 0 ] || die "must run as root"
  systemctl disable --now hermes-reaper.timer 2>/dev/null
  rm -f "$UNIT" "$TIMER"
  systemctl daemon-reload
  ok "removed"
  exit 0
fi

# ─────────────────────────────────────────── locate container
command -v docker >/dev/null 2>&1 || die "docker not found — run this on the container HOST"
docker info >/dev/null 2>&1 || die "cannot reach the docker daemon"

if [ -z "${CONTAINER:-}" ]; then
  CONTAINER=$(docker ps --format '{{.Names}}' | grep -iE 'hermes' | grep -viE 'dashboard' | head -1)
fi
[ -n "${CONTAINER:-}" ] || die "no running 'hermes' container. Set CONTAINER=<name>."
CID=$(docker inspect "$CONTAINER" --format '{{.Id}}')

# ─────────────────────────────────────────── budget
say "PID budget for $CONTAINER"
for d in "/sys/fs/cgroup/system.slice/docker-${CID}.scope" "/sys/fs/cgroup/docker/${CID}" \
         "/sys/fs/cgroup/pids/docker/${CID}"; do
  if [ -f "$d/pids.current" ]; then
    CUR=$(cat "$d/pids.current"); MAX=$(cat "$d/pids.max" 2>/dev/null)
    printf '  %s / %s' "$CUR" "$MAX"
    if [ "$MAX" != "max" ] && [ -n "$MAX" ]; then
      PCT=$(( CUR * 100 / MAX ))
      printf '  (%s%%)\n' "$PCT"
      [ "$PCT" -ge "$WARN_PCT" ] && warn "over ${WARN_PCT}% — exhaustion is imminent"
    else
      printf '  (unlimited)\n'
    fi
    break
  fi
done

# ─────────────────────────────────────────── find candidates
# Orphaned GUI/browser/tunnel processes older than MAX_AGE. PID 1 is never a
# candidate, and anything younger than MAX_AGE is assumed to be in active use.
say "Stale candidates (older than $((MAX_AGE/60)) min)"

CANDIDATES=$(docker exec "$CONTAINER" sh -c "
  ps -eo pid,ppid,etimes,comm,args 2>/dev/null |
  awk -v age=$MAX_AGE '
    NR==1 { next }
    \$1 == 1 { next }                              # never PID 1
    \$3 < age { next }                             # too young to be stale
    {
      line = tolower(\$0)
      if (line ~ /brave|chromium|chrome|xvfb|x11vnc|fluxbox/ ||
          line ~ /serveo|ssh -r|ssh -n -r|autossh/ ||
          line ~ /hermes-snap|defunct/)
        print \$1, \$3, \$4
    }'
" 2>/dev/null)

if [ -z "$CANDIDATES" ]; then
  ok "nothing stale"
else
  printf '  %-8s %-10s %s\n' PID AGE COMMAND
  echo "$CANDIDATES" | while read -r pid age comm; do
    printf '  %-8s %-10s %s\n' "$pid" "$(printf '%dm' $((age/60)))" "$comm"
  done
fi

# ─────────────────────────────────────────── zombies
say "Zombies"
ZC=$(docker exec "$CONTAINER" sh -c "ps -eo stat 2>/dev/null | grep -c '^Z'" 2>/dev/null || echo 0)
if [ "${ZC:-0}" -gt 0 ] 2>/dev/null; then
  warn "$ZC zombie(s). These CANNOT be killed — only reaped by an init process."
  warn "Fix permanently: add 'init: true' to the compose service and recreate."
  warn "  (docker's --init runs tini as PID 1, which reaps orphans automatically)"
else
  ok "none"
fi

# ─────────────────────────────────────────── act
if [ "$ACTION" = list ]; then
  echo
  echo "  Listing only. Re-run with --kill to act, or --install for a 15-min timer."
  exit 0
fi

if [ -n "$CANDIDATES" ]; then
  say "Killing"
  echo "$CANDIDATES" | while read -r pid age comm; do
    if docker exec "$CONTAINER" kill -TERM "$pid" 2>/dev/null; then
      echo "  TERM $pid ($comm)"
    fi
  done
  sleep 5
  echo "$CANDIDATES" | while read -r pid age comm; do
    if docker exec "$CONTAINER" kill -0 "$pid" 2>/dev/null; then
      docker exec "$CONTAINER" kill -KILL "$pid" 2>/dev/null && echo "  KILL $pid ($comm)"
    fi
  done
  ok "done"
else
  ok "nothing to kill"
fi
