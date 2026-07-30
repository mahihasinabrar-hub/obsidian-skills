#!/usr/bin/env bash
# fix-hermes-pids.sh — raise the Hermes CONTAINER's PID cap and stop the leak.
#
# Run this on the HOST that runs the Hermes container (KVM2), as root.
# NOT the same problem as apply-fix.sh, which fixes Ollama's memory on KVM8.
#
#   sudo bash fix-hermes-pids.sh --dry-run    # diagnose only, change nothing
#   sudo bash fix-hermes-pids.sh              # raise the cap live, then persist
#
# The cap is raised with `docker update`, which applies to the running cgroup
# immediately — no restart, no lost session. (The agent report claiming the
# container "must be restarted" is wrong about that.) Only --with-init needs
# a recreate.
#
# Env:
#   TARGET=4096        new pids limit
#   CONTAINER=hermes   container name, if autodetect picks wrong
#   WITH_INIT=1        also recreate with --init to reap zombies (DOWNTIME)

set -uo pipefail

TARGET="${TARGET:-4096}"
DRY_RUN=0
for a in "$@"; do
  case "$a" in
    --dry-run|-n)  DRY_RUN=1 ;;
    --with-init)   WITH_INIT=1 ;;
    -h|--help)     sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLD=$'\e[1m'; RST=$'\e[0m'
say()  { printf '\n%s==>%s %s\n' "$BLD" "$RST" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %s!%s %s\n' "$YLW" "$RST" "$*"; }
die()  { printf '%sFATAL:%s %s\n' "$RED" "$RST" "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else eval "$@"; fi; }

[ "$(id -u)" -eq 0 ] || die "must run as root"
command -v docker >/dev/null 2>&1 || die "docker not installed — are you on the container host?"
docker info >/dev/null 2>&1 || die "cannot reach the docker daemon. If you are INSIDE the Hermes container, that is the problem: this script must run on the HOST."

# ─────────────────────────────────────────── locate the container
say "Locating the Hermes container"
if [ -z "${CONTAINER:-}" ]; then
  CONTAINER=$(docker ps --format '{{.Names}}' | grep -iE 'hermes' | grep -viE 'dashboard|gateway-ui' | head -1)
  [ -z "$CONTAINER" ] && CONTAINER=$(docker ps --format '{{.Names}}\t{{.Image}}' | grep -i hermes | head -1 | cut -f1)
fi
[ -n "$CONTAINER" ] || die "no running container matching 'hermes'. Set CONTAINER=<name>. (docker ps -a to list)"
CID=$(docker inspect "$CONTAINER" --format '{{.Id}}' 2>/dev/null) || die "cannot inspect $CONTAINER"
ok "container: $CONTAINER  (${CID:0:12})"

cgroup_file() {  # $1 = filename, echoes first match
  for d in "/sys/fs/cgroup/system.slice/docker-${CID}.scope" \
           "/sys/fs/cgroup/docker/${CID}" \
           "/sys/fs/cgroup/pids/docker/${CID}" \
           "/sys/fs/cgroup/pids/system.slice/docker-${CID}.scope"; do
    [ -f "$d/$1" ] && { echo "$d/$1"; return 0; }
  done
  return 1
}

# pids_val <pids.max|pids.current> — authoritative read that works whether this
# script runs on the true host OR inside a sibling/agent container that only has
# the docker socket mounted (where /sys/fs/cgroup shows OUR cgroup, not the
# target's). Host cgroup first: it needs no fork, so it still works when the
# target container is at its PID ceiling and `docker exec` itself would fail.
pids_val() {
  local f v
  if f=$(cgroup_file "$1"); then cat "$f"; return 0; fi
  v=$(docker exec "$CONTAINER" sh -c "cat /sys/fs/cgroup/$1 2>/dev/null || cat /sys/fs/cgroup/pids/$1 2>/dev/null" 2>/dev/null)
  [ -n "$v" ] && { echo "$v"; return 0; }
  echo "?"; return 1
}

# ─────────────────────────────────────────── where does 256 come from?
say "Diagnosing the source of the cap"

HC=$(docker inspect "$CONTAINER" --format '{{.HostConfig.PidsLimit}}' 2>/dev/null)
printf '  HostConfig.PidsLimit      : %s\n' "${HC:-unset}"

DEF=$(grep -oE '"default-pids-limit"[[:space:]]*:[[:space:]]*[0-9-]+' /etc/docker/daemon.json 2>/dev/null | grep -oE '[0-9-]+$')
printf '  daemon.json default       : %s\n' "${DEF:-not set}"

PMAX=$(pids_val pids.max)
PCUR=$(pids_val pids.current)
SRC=$(cgroup_file pids.max >/dev/null 2>&1 && echo "host cgroup" || echo "via docker exec")
printf '  cgroup pids.max           : %s   (read: %s)\n' "$PMAX" "$SRC"
printf '  cgroup pids.current       : %s\n' "$PCUR"

echo
if [ "${HC:-0}" -gt 0 ] 2>/dev/null; then
  ok "SOURCE: set explicitly on this container (compose pids_limit / --pids-limit). Fixable here."
elif [ -n "${DEF:-}" ] && [ "${DEF:-0}" -gt 0 ] 2>/dev/null; then
  warn "SOURCE: the docker daemon's default-pids-limit=$DEF in /etc/docker/daemon.json."
  warn "        Raising it there affects every container; this script still fixes THIS one."
elif [ "$PMAX" != "max" ] && [ "$PMAX" != "?" ]; then
  warn "SOURCE: inherited from a parent cgroup/slice, not from this container's own config."
  warn "        Check: systemd-cgls -u docker.service, and TasksMax on the parent slice."
  warn "        If this host is itself a managed/nested container, the cap may be outside your control."
else
  ok "no explicit cap found on this container"
fi

# ─────────────────────────────────────────── what is eating them
say "Top PID/thread consumers inside the container"
docker top "$CONTAINER" -eo nlwp,pid,etime,comm --sort=-nlwp 2>/dev/null | head -12 \
  || docker exec "$CONTAINER" ps -eo nlwp,pid,etime,comm --sort=-nlwp 2>/dev/null | head -12 \
  || warn "cannot enumerate — container may already be out of PIDs (that is itself the symptom)"

echo
echo "  -- zombies (unreaped children; these consume PIDs forever) --"
Z=$(docker exec "$CONTAINER" sh -c "ps -eo stat,pid,comm 2>/dev/null | awk '\$1 ~ /Z/'" 2>/dev/null)
if [ -n "$Z" ]; then
  echo "$Z" | sed 's/^/    /'
  warn "zombies present → PID 1 is not reaping. Rerun with --with-init (needs a recreate)."
else
  echo "    none"
fi

echo
echo "  -- known leakers from the agent report --"
for pat in brave chrome chromium Xvfb serveo ssh playwright node; do
  n=$(docker exec "$CONTAINER" sh -c "ps -eo comm,args 2>/dev/null | grep -ci '[${pat:0:1}]${pat:1}'" 2>/dev/null || echo 0)
  [ "${n:-0}" -gt 0 ] 2>/dev/null && printf '    %-12s %s process(es)\n' "$pat" "$n"
done

# ─────────────────────────────────────────── raise the cap, live
say "Raising the cap to $TARGET (live — no restart, session preserved)"
if [ "$PMAX" = "$TARGET" ]; then
  ok "already $TARGET — nothing to do"
else
  run "docker update --pids-limit $TARGET '$CONTAINER'"
  if [ "$DRY_RUN" = 0 ]; then
    sleep 1
    NEW=$(pids_val pids.max)
    if [ "$NEW" = "$TARGET" ] || [ "$NEW" = "max" ]; then
      ok "cgroup pids.max is now $NEW"
    else
      warn "cgroup still reports '$NEW' — docker update did not take."
      warn "The cap is being imposed from OUTSIDE this container's config."
      warn "Recreate instead:  cd <stack> && docker compose up -d --force-recreate hermes"
      warn "with 'pids_limit: $TARGET' in the service. If that also fails, the host itself is capped."
    fi
  fi
fi

# ─────────────────────────────────────────── persist
say "Persisting to compose (docker update alone is lost on next 'compose up')"
WD=$(docker inspect "$CONTAINER" --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' 2>/dev/null)
SVC=$(docker inspect "$CONTAINER" --format '{{ index .Config.Labels "com.docker.compose.service" }}' 2>/dev/null)
if [ -n "$WD" ] && [ -f "$WD/docker-compose.yml" ]; then
  ok "compose file: $WD/docker-compose.yml  (service: ${SVC:-?})"
  if grep -qE '^[[:space:]]*pids_limit:' "$WD/docker-compose.yml"; then
    echo "  current: $(grep -E '^[[:space:]]*pids_limit:' "$WD/docker-compose.yml" | sed 's/^ *//')"
    run "cp -a '$WD/docker-compose.yml' '$WD/docker-compose.yml.bak-\$(date +%s)'"
    run "sed -i -E 's/^([[:space:]]*)pids_limit:[[:space:]]*[0-9]+/\\1pids_limit: $TARGET/' '$WD/docker-compose.yml'"
    ok "updated in place (backup alongside)"
  else
    warn "no pids_limit key found. Add this under the '${SVC:-hermes}' service manually:"
    echo "        pids_limit: $TARGET"
    echo "        init: true            # reap zombies"
  fi
else
  warn "not a compose-managed container (or working_dir label missing)."
  warn "If you started it with 'docker run', add --pids-limit $TARGET --init to that command."
fi

# ─────────────────────────────────────────── optional: init
if [ "${WITH_INIT:-0}" = 1 ]; then
  say "Recreating with --init (THIS RESTARTS HERMES)"
  if [ -n "$WD" ] && [ -f "$WD/docker-compose.yml" ]; then
    grep -qE '^[[:space:]]*init:[[:space:]]*true' "$WD/docker-compose.yml" \
      || warn "add 'init: true' to the ${SVC:-hermes} service first — not editing structure automatically"
    run "cd '$WD' && docker compose up -d --force-recreate ${SVC:-}"
  else
    warn "cannot recreate automatically — not compose-managed"
  fi
fi

# ─────────────────────────────────────────── result
say "Result"
FINAL=$(pids_val pids.max)
CURN=$(pids_val pids.current)
printf '  pids.current / pids.max = %s / %s\n' "$CURN" "$FINAL"
if [ "$DRY_RUN" = 1 ]; then
  echo "  (dry run — nothing changed)"
elif [ "$FINAL" = "$TARGET" ] || [ "$FINAL" = "max" ]; then
  printf '  %sCap raised.%s Verify from the Hermes side:\n' "$GRN" "$RST"
  echo "    docker exec $CONTAINER sh -c 'cat /sys/fs/cgroup/pids.max'"
  echo "    docker exec $CONTAINER hermes doctor"
  echo
  echo "  Then retry the thing that failed:"
  echo "    hermes chat -q 'Run skill fetch_animated_crm_dashboards'"
  echo
  echo "  Install the leak reaper so this does not refill:  bash reap-stale-procs.sh --install"
else
  printf '  %sCap NOT raised.%s See the warnings above.\n' "$RED" "$RST"
  exit 1
fi
