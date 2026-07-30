#!/usr/bin/env bash
# audit-kvm8.sh — read-only diagnostic for PID/task exhaustion and resource
# starvation on the KVM8 Ollama host (Hostinger KVM 8: 8 vCPU / 32 GB / no GPU).
#
# Changes nothing. Safe to run on a sick box.
#
#   curl -fsSL <raw-url>/audit-kvm8.sh -o audit-kvm8.sh
#   sudo bash audit-kvm8.sh | tee kvm8-audit-$(date +%F-%H%M).txt
#
# Paste the output back to Claude for a precise diagnosis.

set -uo pipefail

TUNNEL_IP="${TUNNEL_IP:-10.10.0.1}"
OLLAMA_PORT="${OLLAMA_PORT:-11434}"

hr()  { printf '\n══════ %s ══════\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------- host basics
hr "HOST"
uname -a
have lsb_release && lsb_release -d 2>/dev/null
echo "uptime: $(uptime)"
echo "vCPU: $(nproc)"

hr "MEMORY / SWAP"
free -h
echo
echo "-- swap devices --"
swapon --show 2>/dev/null || echo "(no swap configured)"
echo
echo "-- overcommit --"
for k in vm.overcommit_memory vm.overcommit_ratio vm.swappiness; do
  printf '%s = %s\n' "$k" "$(sysctl -n $k 2>/dev/null)"
done

# ------------------------------------------------------- PID / task ceilings
hr "PID + TASK CEILINGS  (the actual limit is the SMALLEST of these)"
printf 'kernel.pid_max      = %s\n' "$(sysctl -n kernel.pid_max 2>/dev/null)"
printf 'kernel.threads-max  = %s\n' "$(sysctl -n kernel.threads-max 2>/dev/null)"
printf 'current procs       = %s\n' "$(ps -eLf --no-headers 2>/dev/null | wc -l)"
printf '  (that count is THREADS — cgroup pids controller counts threads, not processes)\n'
echo
echo "-- systemd DefaultTasksMax (applies to every unit that does not override it) --"
systemctl show --property=DefaultTasksMax 2>/dev/null || echo "(systemctl unavailable)"
grep -rEs '^\s*(DefaultTasksMax|TasksMax)' /etc/systemd/system.conf /etc/systemd/system.conf.d/ 2>/dev/null \
  || echo "(no explicit DefaultTasksMax override in /etc/systemd)"
echo
echo "-- TasksMax on the container runtime units --"
for u in docker.service containerd.service; do
  printf '%-20s ' "$u"
  systemctl show "$u" --property=TasksMax --value 2>/dev/null || echo "?"
done
echo
echo "-- ulimits for this shell (root) --"
ulimit -a 2>/dev/null | grep -Ei 'process|file|lock' || true

# ---------------------------------------------------------------- docker view
hr "DOCKER DAEMON"
if ! have docker; then
  echo "docker not installed / not on PATH — stopping docker section"
else
  docker version --format 'client {{.Client.Version}} / server {{.Server.Version}}' 2>/dev/null \
    || echo "cannot reach docker daemon (is it running?)"
  echo
  echo "-- cgroup driver + version --"
  docker info --format 'CgroupDriver={{.CgroupDriver}} CgroupVersion={{.CgroupVersion}} Runtime={{.DefaultRuntime}}' 2>/dev/null
  echo
  echo "-- daemon.json --"
  cat /etc/docker/daemon.json 2>/dev/null || echo "(no /etc/docker/daemon.json — all defaults in effect)"

  hr "CONTAINERS: live PID + memory usage"
  docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null
  echo
  echo "-- docker stats (single sample; PIDS column is the number to watch) --"
  timeout 25 docker stats --no-stream \
    --format 'table {{.Name}}\t{{.PIDs}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.CPUPerc}}' 2>/dev/null \
    || echo "(no stats — daemon unreachable, or wedged. If the daemon is running, a wedged stats call is itself a symptom of task exhaustion.)"

  hr "CONTAINERS: configured limits + restart/exit history"
  for c in $(docker ps -aq 2>/dev/null); do
    docker inspect "$c" --format '
name          : {{.Name}}
  state       : {{.State.Status}}  exitcode={{.State.ExitCode}}  oomkilled={{.State.OOMKilled}}
  restarts    : {{.RestartCount}}   policy={{.HostConfig.RestartPolicy.Name}}
  PidsLimit   : {{.HostConfig.PidsLimit}}   (0 or -1 = UNLIMITED)
  Memory      : {{.HostConfig.Memory}} bytes  (0 = UNLIMITED)
  NanoCpus    : {{.HostConfig.NanoCpus}}
  Ulimits     : {{.HostConfig.Ulimits}}' 2>/dev/null
  done
  echo
  echo "NOTE: exitcode 137 = SIGKILL, almost always the OOM killer or a memory limit."

  hr "CONTAINERS: cgroup pids.current vs pids.max (the real ceiling)"
  for c in $(docker ps -q 2>/dev/null); do
    name=$(docker inspect "$c" --format '{{.Name}}' 2>/dev/null | tr -d '/')
    found=0
    for p in \
      "/sys/fs/cgroup/system.slice/docker-${c}*.scope" \
      "/sys/fs/cgroup/docker/${c}*" \
      "/sys/fs/cgroup/pids/docker/${c}*" \
      "/sys/fs/cgroup/pids/system.slice/docker-${c}*.scope"; do
      for d in $p; do
        [ -d "$d" ] || continue
        cur=$(cat "$d/pids.current" 2>/dev/null)
        max=$(cat "$d/pids.max" 2>/dev/null)
        [ -n "${cur:-}" ] && { printf '%-24s pids.current=%-8s pids.max=%s\n' "$name" "$cur" "${max:-?}"; found=1; }
      done
    done
    [ "$found" = 0 ] && printf '%-24s (cgroup path not found — check driver above)\n' "$name"
  done
fi

# ---------------------------------------------------- what is actually eating
hr "TOP 15 PROCESSES BY THREAD COUNT  (thread count == PID/task consumption)"
ps -eo nlwp,pid,ppid,rss,etime,comm,args --sort=-nlwp --no-headers 2>/dev/null \
  | head -15 | awk '{printf "%-6s %-8s rss=%-10s %s\n", $1, $2, $4, substr($0, index($0,$6))}'

hr "TOP 10 PROCESSES BY RSS"
ps -eo rss,pid,comm,args --sort=-rss --no-headers 2>/dev/null | head -10 \
  | awk '{printf "%8.1f MB  pid=%-8s %s\n", $1/1024, $2, substr($0, index($0,$3))}'

hr "ZOMBIES / DEFUNCT (leaked PIDs never reaped)"
z=$(ps -eo stat,pid,ppid,comm --no-headers 2>/dev/null | awk '$1 ~ /Z/')
[ -n "$z" ] && echo "$z" || echo "none — good"

hr "FORK FAILURES + OOM KILLS (last 24h)"
if have journalctl; then
  journalctl --since "24 hours ago" --no-pager 2>/dev/null \
    | grep -iE 'out of memory|oom-kill|killed process|cannot fork|fork: retry|resource temporarily unavailable|pids controller|task limit|Too many open files' \
    | tail -40 || echo "(none found)"
else
  dmesg 2>/dev/null | grep -iE 'oom|killed process|cannot fork' | tail -40 || echo "(dmesg unavailable)"
fi

# -------------------------------------------------------------------- ollama
hr "OLLAMA STATE"
if have docker && docker ps --format '{{.Names}}' 2>/dev/null | grep -q ollama; then
  oc=$(docker ps --format '{{.Names}}' | grep ollama | head -1)
  echo "-- effective env inside '$oc' --"
  docker exec "$oc" env 2>/dev/null | grep -E '^(OLLAMA|OMP|GOMAXPROCS|CUDA)' | sort \
    || echo "(cannot exec — container may be unhealthy)"
  echo
  echo "-- runner processes (one per loaded model; each holds its own KV cache) --"
  ps -eo nlwp,pid,rss,args --no-headers 2>/dev/null | grep -E '[o]llama' \
    | awk '{printf "threads=%-5s pid=%-8s rss=%8.1fMB  %s\n", $1, $2, $3/1024, substr($0, index($0,$4))}' \
    || echo "(no ollama processes visible from host)"
  echo
  echo "-- last 30 log lines --"
  docker logs --tail 30 "$oc" 2>&1 | sed 's/^/  /'
else
  echo "(no running container with 'ollama' in the name)"
fi

echo
echo "-- loaded models + memory (/api/ps) --"
curl -sS --max-time 10 "http://${TUNNEL_IP}:${OLLAMA_PORT}/api/ps" 2>&1 | head -40 \
  || echo "(unreachable on ${TUNNEL_IP}:${OLLAMA_PORT})"
echo
echo "-- installed models (/api/tags, names + sizes) --"
curl -sS --max-time 10 "http://${TUNNEL_IP}:${OLLAMA_PORT}/api/tags" 2>/dev/null \
  | tr ',' '\n' | grep -E '"(name|size|parameter_size|quantization_level)"' | head -60 \
  || echo "(unreachable)"

# ------------------------------------------------------------------ tunnel
hr "TUNNEL + PORT BINDING"
have wg && wg show 2>/dev/null || echo "(wg not installed or no interfaces)"
echo
echo "-- listeners on ${OLLAMA_PORT} (must be bound to ${TUNNEL_IP}, never 0.0.0.0) --"
ss -tlnp 2>/dev/null | grep -E ":${OLLAMA_PORT}|:8080|:9119" || echo "(none)"

hr "DISK (a full disk shows up as fork/exec failures too)"
df -h / /var/lib/docker 2>/dev/null | sort -u
echo
echo "-- docker space usage --"
have docker && docker system df 2>/dev/null

hr "AUDIT COMPLETE"
echo "Paste this whole output back for diagnosis."
