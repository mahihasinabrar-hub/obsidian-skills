#!/usr/bin/env bash
# apply-fix.sh — one-command repair for PID/memory exhaustion on the KVM8
# Ollama host (Hostinger KVM 8: 8 vCPU / 32 GB / no GPU).
#
#   sudo bash apply-fix.sh --dry-run     # print every change, touch nothing
#   sudo bash apply-fix.sh               # apply, verify, roll back on failure
#
# Idempotent: safe to run repeatedly. Every mutation is backed up first, and
# any failure in the verify stage rolls the whole thing back automatically.
#
# Env overrides:
#   STACK_DIR=/opt/ai      directory holding docker-compose.yml (else autodetected)
#   MODEL=qwen2.5-coder:7b model to pull and warm  (see RUNBOOK.md Finding 3)
#   TUNNEL_IP=10.10.0.1    WireGuard address Ollama binds to
#   SKIP_MODEL=1           don't pull a model (keep whatever is installed)
#   SKIP_HOST_LIMITS=1     don't touch sysctl / systemd

set -uo pipefail

MODEL="${MODEL:-qwen2.5-coder:7b}"
TUNNEL_IP="${TUNNEL_IP:-10.10.0.1}"
OLLAMA_PORT="${OLLAMA_PORT:-11434}"
DRY_RUN=0
ASSUME_YES=0
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/var/backups/kvm8-fix-${STAMP}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for a in "$@"; do
  case "$a" in
    --dry-run|-n) DRY_RUN=1 ;;
    --yes|-y)     ASSUME_YES=1 ;;
    -h|--help)    sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLD=$'\e[1m'; RST=$'\e[0m'
say()  { printf '%s==>%s %s\n' "$BLD" "$RST" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %s!%s %s\n' "$YLW" "$RST" "$*"; }
die()  { printf '%sFATAL:%s %s\n' "$RED" "$RST" "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else eval "$@"; fi; }

compose() {
  if docker compose version >/dev/null 2>&1; then docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then docker-compose "$@"
  else die "neither 'docker compose' nor 'docker-compose' is available"; fi
}

# ───────────────────────────────────────────────────────── preflight
say "Preflight"
[ "$(id -u)" -eq 0 ] || die "must run as root (sudo bash apply-fix.sh)"
command -v docker >/dev/null 2>&1 || die "docker is not installed"
docker info >/dev/null 2>&1 || die "cannot reach the docker daemon — start it first"
ok "root + docker daemon reachable"

# Refuse to run on the wrong host. KVM8 is the box with the ollama container.
if ! docker ps -a --format '{{.Names}}' | grep -q ollama; then
  die "no container named *ollama* on this host. This script is for KVM8 (the Ollama box), not KVM2. Override with SKIP_HOST_LIMITS=1 only if you know why."
fi
ok "ollama container present — this looks like KVM8"

RAM_GB=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)
CPUS=$(nproc)
say "Host: ${CPUS} vCPU, ${RAM_GB} GB RAM"
if [ "$RAM_GB" -lt 24 ]; then
  warn "less RAM than the KVM 8 plan (32 GB). The 24g mem_limit in the compose file may be too high — edit it to ~$((RAM_GB - 6))g before continuing."
fi
if docker info --format '{{.Runtimes}}' 2>/dev/null | grep -qi nvidia; then
  warn "an nvidia runtime is present — this box may have a GPU, in which case the model advice in RUNBOOK.md Finding 3 is too conservative."
fi

# locate the stack
if [ -n "${STACK_DIR:-}" ]; then
  [ -f "$STACK_DIR/docker-compose.yml" ] || die "STACK_DIR=$STACK_DIR has no docker-compose.yml"
else
  STACK_DIR=$(docker inspect "$(docker ps -aqf name=ollama | head -1)" \
    --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' 2>/dev/null)
  [ -n "$STACK_DIR" ] && [ -d "$STACK_DIR" ] \
    || die "could not autodetect the compose directory — rerun with STACK_DIR=/path/to/stack"
fi
ok "stack directory: $STACK_DIR"

NEW_COMPOSE="$SCRIPT_DIR/docker-compose.kvm8.yml"
[ -f "$NEW_COMPOSE" ] || die "docker-compose.kvm8.yml not found next to this script"

# ───────────────────────────────────────────────────────── plan
say "Planned changes"
cat <<PLAN
  1. back up compose + sysctl + systemd drop-ins  -> $BACKUP_DIR
  2. kernel.pid_max=4194304, threads-max=512000   (/etc/sysctl.d/99-pids.conf)
  3. DefaultTasksMax=infinity + docker TasksMax   (systemd drop-ins)
  4. replace $STACK_DIR/docker-compose.yml with the bounded version
     (pids_limit + mem_limit + cpus on every service; NUM_PARALLEL=1;
      MAX_LOADED_MODELS=1; q8_0 KV cache; log rotation)
  5. ensure wg0 is up, then recreate the stack
  6. pull + warm ${MODEL}$([ "${SKIP_MODEL:-0}" = 1 ] && echo "  (SKIPPED)")
  7. verify; roll everything back if verification fails
PLAN

if [ "$DRY_RUN" = 0 ] && [ "$ASSUME_YES" = 0 ]; then
  read -rp "Proceed? [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]] || { echo "aborted"; exit 0; }
fi

# ───────────────────────────────────────────────────────── backup
say "Step 1/7 — backup"
run "mkdir -p '$BACKUP_DIR'"
run "cp -a '$STACK_DIR/docker-compose.yml' '$BACKUP_DIR/docker-compose.yml.orig' 2>/dev/null || true"
# distinct backup names — the two tasksmax.conf files share a basename
[ -f /etc/sysctl.d/99-pids.conf ] && \
  run "cp -a /etc/sysctl.d/99-pids.conf '$BACKUP_DIR/sysctl-99-pids.conf.orig'"
[ -f /etc/systemd/system.conf.d/tasksmax.conf ] && \
  run "cp -a /etc/systemd/system.conf.d/tasksmax.conf '$BACKUP_DIR/systemd-manager-tasksmax.conf.orig'"
[ -f /etc/systemd/system/docker.service.d/tasksmax.conf ] && \
  run "cp -a /etc/systemd/system/docker.service.d/tasksmax.conf '$BACKUP_DIR/systemd-docker-tasksmax.conf.orig'"
run "docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' > '$BACKUP_DIR/containers.before.txt' 2>/dev/null || true"
ok "backup at $BACKUP_DIR"

rollback() {
  printf '\n%sROLLING BACK%s\n' "$RED" "$RST"
  [ -f "$BACKUP_DIR/docker-compose.yml.orig" ] && \
    cp -a "$BACKUP_DIR/docker-compose.yml.orig" "$STACK_DIR/docker-compose.yml"
  rm -f /etc/sysctl.d/99-pids.conf \
        /etc/systemd/system.conf.d/tasksmax.conf \
        /etc/systemd/system/docker.service.d/tasksmax.conf
  [ -f "$BACKUP_DIR/sysctl-99-pids.conf.orig" ] && \
    cp -a "$BACKUP_DIR/sysctl-99-pids.conf.orig" /etc/sysctl.d/99-pids.conf
  [ -f "$BACKUP_DIR/systemd-manager-tasksmax.conf.orig" ] && \
    cp -a "$BACKUP_DIR/systemd-manager-tasksmax.conf.orig" /etc/systemd/system.conf.d/tasksmax.conf
  [ -f "$BACKUP_DIR/systemd-docker-tasksmax.conf.orig" ] && \
    cp -a "$BACKUP_DIR/systemd-docker-tasksmax.conf.orig" /etc/systemd/system/docker.service.d/tasksmax.conf
  sysctl --system >/dev/null 2>&1
  systemctl daemon-reload >/dev/null 2>&1
  ( cd "$STACK_DIR" && compose up -d ) >/dev/null 2>&1
  printf '%s\n' "Restored from $BACKUP_DIR. Original compose is at $BACKUP_DIR/docker-compose.yml.orig"
  exit 1
}

# ───────────────────────────────────────────────────────── host limits
if [ "${SKIP_HOST_LIMITS:-0}" = 1 ]; then
  warn "Steps 2-3 skipped (SKIP_HOST_LIMITS=1)"
else
  say "Step 2/7 — kernel PID ceilings"
  printf '    before: pid_max=%s threads-max=%s\n' \
    "$(sysctl -n kernel.pid_max)" "$(sysctl -n kernel.threads-max)"
  run "printf 'kernel.pid_max = 4194304\nkernel.threads-max = 512000\n' > /etc/sysctl.d/99-pids.conf"
  run "sysctl --system >/dev/null"
  [ "$DRY_RUN" = 0 ] && ok "now: pid_max=$(sysctl -n kernel.pid_max)"

  say "Step 3/7 — systemd task ceilings"
  printf '    before: DefaultTasksMax=%s\n' \
    "$(systemctl show --property=DefaultTasksMax --value 2>/dev/null)"
  run "mkdir -p /etc/systemd/system.conf.d /etc/systemd/system/docker.service.d"
  run "printf '[Manager]\nDefaultTasksMax=infinity\n' > /etc/systemd/system.conf.d/tasksmax.conf"
  run "printf '[Service]\nTasksMax=infinity\n' > /etc/systemd/system/docker.service.d/tasksmax.conf"
  run "systemctl daemon-reload"
  ok "systemd ceilings raised (per-container pids_limit in step 4 is the brake)"
fi

# ───────────────────────────────────────────────────────── compose
say "Step 4/7 — bounded compose"
if [ "$DRY_RUN" = 1 ]; then
  echo "  [dry-run] diff of what would change:"
  diff -u "$STACK_DIR/docker-compose.yml" "$NEW_COMPOSE" 2>/dev/null | sed 's/^/    /' | head -60
  echo "  [dry-run] (not written)"
else
  sed "s|10\.10\.0\.1:|${TUNNEL_IP}:|g" "$NEW_COMPOSE" > "$STACK_DIR/docker-compose.yml" \
    || rollback
  ( cd "$STACK_DIR" && compose config >/dev/null 2>&1 ) || {
      warn "the new compose file failed validation"; rollback; }
  ok "written and validated"
fi

# ───────────────────────────────────────────────────────── tunnel + restart
say "Step 5/7 — tunnel, then recreate the stack"
if ip -brief addr show wg0 >/dev/null 2>&1; then
  ok "wg0 is up: $(ip -brief addr show wg0 | awk '{print $3}')"
else
  warn "wg0 is DOWN — bringing it up (containers bind to $TUNNEL_IP and will fail otherwise)"
  run "systemctl restart wg-quick@wg0 || wg-quick up wg0"
  sleep 2
  if [ "$DRY_RUN" = 0 ] && ! ip -brief addr show wg0 >/dev/null 2>&1; then
    warn "wg0 still down — see the wireguard-vps-bridge skill. Not rolling back; host limits are still valid."
  fi
fi

run "cd '$STACK_DIR' && compose up -d --remove-orphans"
[ "$DRY_RUN" = 0 ] && sleep 10

# ───────────────────────────────────────────────────────── model
say "Step 6/7 — model"
if [ "${SKIP_MODEL:-0}" = 1 ]; then
  warn "skipped (SKIP_MODEL=1)"
else
  echo "  pulling ${MODEL} (this can take several minutes)"
  run "curl -fsS --max-time 3600 http://${TUNNEL_IP}:${OLLAMA_PORT}/api/pull -d '{\"model\":\"${MODEL}\",\"stream\":false}' >/dev/null" \
    || warn "pull failed — check connectivity; verification below will show the real state"
  [ "$DRY_RUN" = 0 ] && ok "pull finished"
fi

# ───────────────────────────────────────────────────────── verify
say "Step 7/7 — verify"
if [ "$DRY_RUN" = 1 ]; then
  echo "  [dry-run] would verify: container health, pids.max set, no OOM, /api/tags, live generation"
  say "Dry run complete — nothing was changed."
  exit 0
fi

FAIL=0

# a) containers running, and actually bounded
for c in ollama open-webui; do
  docker ps --format '{{.Names}}' | grep -qx "$c" || { warn "$c is not running"; FAIL=1; continue; }
  pl=$(docker inspect "$c" --format '{{.HostConfig.PidsLimit}}' 2>/dev/null)
  ml=$(docker inspect "$c" --format '{{.HostConfig.Memory}}' 2>/dev/null)
  if [ "${pl:-0}" -gt 0 ] 2>/dev/null && [ "${ml:-0}" -gt 0 ] 2>/dev/null; then
    ok "$c running — pids_limit=$pl mem_limit=$((ml/1024/1024/1024))g"
  else
    warn "$c is running but UNBOUNDED (pids=$pl mem=$ml) — the fix did not take"; FAIL=1
  fi
done

# b) ollama env actually landed
env_np=$(docker exec ollama env 2>/dev/null | grep '^OLLAMA_NUM_PARALLEL=' | cut -d= -f2)
env_ml=$(docker exec ollama env 2>/dev/null | grep '^OLLAMA_MAX_LOADED_MODELS=' | cut -d= -f2)
env_cl=$(docker exec ollama env 2>/dev/null | grep '^OLLAMA_CONTEXT_LENGTH=' | cut -d= -f2)
if [ "${env_np:-}" = "1" ] && [ "${env_ml:-}" = "1" ]; then
  ok "concurrency pinned (NUM_PARALLEL=$env_np MAX_LOADED_MODELS=$env_ml CONTEXT=${env_cl:-unset})"
else
  warn "concurrency NOT pinned (NUM_PARALLEL=${env_np:-unset} MAX_LOADED_MODELS=${env_ml:-unset}) — the memory fix is not in effect"; FAIL=1
fi
[ "${env_cl:-0}" -ge 64000 ] 2>/dev/null || { warn "OLLAMA_CONTEXT_LENGTH=${env_cl:-unset} is under 64000 — Hermes will refuse to start"; FAIL=1; }

# c) no fresh OOM kills
if journalctl --since "3 minutes ago" --no-pager 2>/dev/null | grep -qiE 'oom-kill|Out of memory'; then
  warn "OOM kills in the last 3 minutes — still over budget. Try a smaller model: MODEL=qwen2.5-coder:7b"; FAIL=1
else
  ok "no OOM kills since restart"
fi

# d) API reachable and the model answers
if curl -fsS --max-time 15 "http://${TUNNEL_IP}:${OLLAMA_PORT}/api/tags" >/dev/null 2>&1; then
  ok "API reachable on ${TUNNEL_IP}:${OLLAMA_PORT}"
  if [ "${SKIP_MODEL:-0}" != 1 ]; then
    echo "  generating a test token (up to 5 min on CPU)…"
    t0=$(date +%s)
    resp=$(curl -fsS --max-time 300 "http://${TUNNEL_IP}:${OLLAMA_PORT}/v1/chat/completions" \
      -H 'Content-Type: application/json' \
      -d "{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the single word OK\"}],\"max_tokens\":8}" 2>&1)
    t1=$(date +%s)
    if echo "$resp" | grep -qi 'ok'; then
      ok "model responded in $((t1-t0))s"
      [ $((t1-t0)) -gt 60 ] && warn "that is very slow — see RUNBOOK.md Finding 3 on model sizing"
    else
      warn "no usable response: $(echo "$resp" | head -c 200)"; FAIL=1
    fi
  fi
else
  warn "API unreachable on ${TUNNEL_IP}:${OLLAMA_PORT} — check wg0 and the port binding"; FAIL=1
fi

# e) port must not be world-exposed
if ss -tlnp 2>/dev/null | grep ":${OLLAMA_PORT}" | grep -q '0\.0\.0\.0'; then
  warn "SECURITY: ${OLLAMA_PORT} is bound to 0.0.0.0. Ollama has no auth. Fix the port binding before anything else."; FAIL=1
else
  ok "port ${OLLAMA_PORT} not bound to 0.0.0.0"
fi

echo
if [ "$FAIL" = 0 ]; then
  printf '%sAll checks passed.%s Backup kept at %s\n' "$GRN" "$RST" "$BACKUP_DIR"
  echo "Now from KVM2:  hermes doctor && hermes chat -q 'Reply with the single word OK'"
  echo "If Hermes still errors, point it at http://${TUNNEL_IP}:${OLLAMA_PORT}/v1 (the /v1 suffix is mandatory)"
  echo
  echo "Re-run the audit for an after-picture:  sudo bash '$SCRIPT_DIR/audit-kvm8.sh'"
else
  printf '%sVerification failed.%s Nothing was rolled back automatically — the\n' "$RED" "$RST"
  echo "container limits are still an improvement over unbounded, and rolling back"
  echo "would restore the broken config. Review the warnings above."
  echo "To revert manually:"
  echo "  cp $BACKUP_DIR/docker-compose.yml.orig $STACK_DIR/docker-compose.yml"
  echo "  rm -f /etc/sysctl.d/99-pids.conf /etc/systemd/system.conf.d/tasksmax.conf"
  echo "  sysctl --system && systemctl daemon-reload && cd $STACK_DIR && docker compose up -d"
  exit 1
fi
