# KVM8 — PID exhaustion / resource starvation audit + fix

**Scope:** the Hostinger **KVM 8** box (8 vCPU / 32 GB RAM / NVMe, **no GPU**) running
Ollama + Open WebUI in Docker, serving the Hermes agent on KVM2 over WireGuard
(`10.10.0.1:11434`).

> **What was and wasn't verified.** This session had no network path or credentials
> to KVM8 — nothing here is a reading of your live box. It is a static analysis of
> the stack as described in your `ollama-remote-backend`, `hermes-ollama-integration`
> and `wireguard-vps-bridge` skills, plus the hardware profile of the KVM 8 plan.
> Run `audit-kvm8.sh` and paste the output to confirm which findings are live.
> Finding 1 below follows from the documented config alone and needs no confirmation.

---

## TL;DR

The PID limit is very likely a **symptom, not the disease**. The documented config
asks for roughly **2–3× more RAM than the box has**, so Ollama gets OOM-killed,
Docker restarts it, and the restart loop churns threads until something hits a task
ceiling. Fixing PID limits alone will not make Hermes work — it will just change
which error you see.

Three things to change, in order:

1. **Cap Ollama's concurrency** (`OLLAMA_NUM_PARALLEL=1`, `OLLAMA_MAX_LOADED_MODELS=1`) — this is the memory fix.
2. **Bound every container** (`pids_limit`, `mem_limit`) so a runaway can't take down sshd.
3. **Drop to a model this hardware can actually run.** A 32B model on 8 CPU cores is not viable regardless of memory.

---

## Finding 1 — the memory arithmetic does not close (root cause)

Your skills pin `OLLAMA_CONTEXT_LENGTH=65536` (correct — Hermes refuses to start
below 64,000) and recommend `qwen2.5-coder:32b`. On a 32 GB box those two are
mutually exclusive.

KV cache is `2 (K+V) × layers × kv_heads × head_dim × bytes_per_element` per token,
and it is allocated **per parallel slot, per loaded model** — not once.

For `qwen2.5-coder:32b` (64 layers, 8 KV heads, head_dim 128, f16):

```
2 × 64 × 8 × 128 × 2 bytes  =  262,144 B  =  256 KiB per token
256 KiB × 65,536 tokens     =  16 GiB     per parallel slot
```

Add ~20 GiB of Q4_K_M weights:

| Config | KV cache | + weights | Total | vs 32 GB |
| --- | --- | --- | --- | --- |
| `NUM_PARALLEL=1` | 16 GiB | 20 GiB | **36 GiB** | over |
| `NUM_PARALLEL=4` (Ollama's auto-pick) | 64 GiB | 20 GiB | **84 GiB** | far over |
| `MAX_LOADED_MODELS=3` (CPU default) | ×3 runners | | **hopeless** | |

**Neither default fits.** Ollama auto-selects `NUM_PARALLEL` up to 4 and
`MAX_LOADED_MODELS=3` on CPU, and your compose sets neither — so you are on the
worst row of that table. The result is an OOM kill during model load or first long
prompt, a `restart: unless-stopped` respawn, and a loop.

*(Sizes are close approximations — Ollama also allocates compute/graph buffers, and
exact quant sizes vary by a few percent. The conclusion is not marginal.)*

**Fix:** `docker-compose.kvm8.yml` sets `NUM_PARALLEL=1`, `MAX_LOADED_MODELS=1`,
`KEEP_ALIVE=5m`, and enables `OLLAMA_FLASH_ATTENTION=1` +
`OLLAMA_KV_CACHE_TYPE=q8_0`, which halves KV bytes/token (16 GiB → 8 GiB at 64K).

Confirm in the audit output: `exitcode=137` or `oomkilled=true` on the ollama
container, a climbing `RestartCount`, and `oom-kill` lines in the journal.

---

## Finding 2 — nothing is bounded, so the blast radius is the whole host

Docker's default `PidsLimit` is **unlimited**, and your compose sets no
`pids_limit`, `mem_limit`, or `cpus`. Consequences:

- A thrashing Ollama competes with **sshd and wg0** for memory and tasks. When the
  host runs out, you get `fork: Resource temporarily unavailable` and **cannot SSH
  in to fix it** — which is what "something eating up" usually feels like from outside.
- The OOM killer picks by heuristic score, not by culprit. It may kill Open WebUI,
  or the Docker daemon, rather than the runner that caused the pressure.

Where the task ceiling actually comes from — the effective limit is the **smallest**
of these, and the audit script prints all four:

| Layer | Typical default | Notes |
| --- | --- | --- |
| `kernel.pid_max` | 32768 on Ubuntu | host-wide |
| systemd `DefaultTasksMax` | **15% of pid_max ≈ 4915** | applies per unit/scope — the usual real ceiling |
| `docker.service TasksMax` | `infinity` upstream | but container scopes inherit `DefaultTasksMax` under the systemd cgroup driver |
| container `pids_limit` | unlimited | you have not set it |

The cgroup pids controller counts **threads, not processes**. CPU-only Ollama runs
one thread per core per runner plus Go runtime threads, so the count climbs faster
than `docker ps` suggests.

**Fix (host side), only if the audit shows a low ceiling:**

```bash
# raise the host ceilings
sudo tee /etc/sysctl.d/99-pids.conf >/dev/null <<'EOF'
kernel.pid_max = 4194304
kernel.threads-max = 512000
EOF
sudo sysctl --system

# stop systemd capping each container scope at 15%
sudo mkdir -p /etc/systemd/system.conf.d
sudo tee /etc/systemd/system.conf.d/tasksmax.conf >/dev/null <<'EOF'
[Manager]
DefaultTasksMax=infinity
EOF

sudo mkdir -p /etc/systemd/system/docker.service.d
sudo tee /etc/systemd/system/docker.service.d/tasksmax.conf >/dev/null <<'EOF'
[Service]
TasksMax=infinity
EOF

sudo systemctl daemon-reload && sudo systemctl restart docker
```

Raising the host ceiling **without** the per-container `pids_limit` from
`docker-compose.kvm8.yml` makes things worse, not better — you remove the brake
without fixing the runaway. Apply both or neither.

---

## Finding 3 — a 32B model on 8 CPU cores is not viable at any memory setting

This box has **no GPU**. Rough CPU-only throughput at Q4 on 8 vCPU:

| Model | ~Speed | Weights + KV @64K (q8_0) | Verdict |
| --- | --- | --- | --- |
| `qwen2.5-coder:32b` | **<1 tok/s** | 20 + 8 = 28 GiB | unusable — minutes per agent step |
| `qwen2.5-coder:14b` | 2–4 tok/s | 9 + 6 = 15 GiB | marginal |
| **`qwen2.5-coder:7b`** | **6–10 tok/s** | 4.7 + 1.8 = ~7 GiB | **recommended** |

A Hermes tool loop emits hundreds of tokens per step across many steps. At <1 tok/s
every step takes minutes and the agent will look "broken" even with a green
healthcheck and a healthy tunnel.

```bash
curl http://10.10.0.1:11434/api/pull -d '{"model":"qwen2.5-coder:7b"}'
# then on KVM2:  hermes model   → set default to qwen2.5-coder:7b
```

Keep `OLLAMA_CONTEXT_LENGTH=65536` — Hermes needs it, and at 7B it is cheap.

Your `ollama-remote-backend` skill's model table is written for a 24–48 GB **GPU**
box. On this host the escalation rule inverts: if a small model emits prose instead
of tool calls, the answer is a better-at-tool-calling small model
(`qwen3-coder`-family, `mistral-small` if it fits), not a bigger one. Consider
noting the CPU-only constraint in that skill so the table isn't read as advice for
this hardware.

---

## Order of operations

**The short version:** `sudo bash apply-fix.sh --dry-run` then `sudo bash apply-fix.sh`.
That script does everything below, idempotently, with backups and rollback. The
manual sequence is kept here for when you want to do it by hand or understand it.

```bash
# 1. audit first — capture the "before" state
sudo bash audit-kvm8.sh | tee kvm8-audit-before.txt

# 2. host ceilings (only if step 1 showed a low DefaultTasksMax / pid_max)
#    ...commands from Finding 2...

# 3. swap in the bounded compose
cd /path/to/your/stack
cp docker-compose.yml docker-compose.yml.bak      # keep a rollback
cp /path/to/docker-compose.kvm8.yml docker-compose.yml

# 4. wg0 BEFORE the stack — the tunnel-IP bind fails otherwise
sudo wg-quick up wg0 2>/dev/null || sudo systemctl restart wg-quick@wg0
ip -brief addr show wg0

docker compose up -d

# 5. pull the right-sized model
curl http://10.10.0.1:11434/api/pull -d '{"model":"qwen2.5-coder:7b"}'

# 6. verify
sudo bash audit-kvm8.sh | tee kvm8-audit-after.txt
```

**Verify from KVM2** (this is what "Hermes works" actually means):

```bash
ping -c3 10.10.0.1
curl http://10.10.0.1:11434/api/tags        # model listed?
curl http://10.10.0.1:11434/api/ps          # loaded, and how much RAM?
hermes doctor
hermes chat -q "Reply with the single word OK"
```

Success looks like: `pids.current` flat under `pids.max`, `RestartCount` stable,
no new `oom-kill` lines, and `hermes chat` answering in seconds rather than minutes.

---

## If it still fails after all three fixes

| Symptom | Look at |
| --- | --- |
| HTTP 404 on every Hermes call | `base_url` missing `/v1` — `hermes-ollama-integration` failure mode 1 |
| Connection refused / timeout | tunnel; `wg show` handshake age, then `wireguard-vps-bridge` |
| Hermes won't start, context error | Ollama serving <64K — check `OLLAMA_CONTEXT_LENGTH` actually landed (`docker exec ollama env`) |
| `cannot assign requested address` on `docker compose up` | wg0 came up after the stack — restart the stack |
| Still OOM at 7B | something else on the box; check the audit's top-RSS table |

Rollback is `cp docker-compose.yml.bak docker-compose.yml && docker compose up -d`.
The named volumes are untouched by any of this, so models and Open WebUI data survive.
