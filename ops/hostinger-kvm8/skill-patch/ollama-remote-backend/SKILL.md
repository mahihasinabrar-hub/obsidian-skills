---
name: ollama-remote-backend
description: Manage the Ollama inference server on KVM8 — Docker config, context length, model management via REST API, model selection by task, and security. Use this skill whenever the task involves Ollama, pulling/deleting/listing models, choosing which model to use for a job, slow or failing inference, context window errors, VRAM, or the Open WebUI instance on KVM8. Also use when any model produces prose instead of tool calls.
---

# Ollama Remote Backend (KVM8)

Ollama runs in Docker on KVM8, reachable from KVM2 ONLY via the WireGuard tunnel at `http://10.10.0.1:11434`.

## Hardware reality — read before choosing a model

KVM8 is a **Hostinger KVM 8: 8 vCPU / 32 GB RAM / NVMe, and NO GPU.** All inference
is CPU-only. This single fact drives every sizing decision below. Confirm it before
trusting the tables here — `nproc`, `free -g`, and `docker info | grep -i runtime`.

## Canonical docker-compose (KVM8)
```yaml
services:
  ollama:
    image: ollama/ollama:latest
    environment:
      - OLLAMA_HOST=0.0.0.0:11434
      - OLLAMA_CONTEXT_LENGTH=65536   # CRITICAL — Hermes needs ≥64k
      # --- concurrency: MUST be set explicitly. See the KV-cache math below. ---
      - OLLAMA_MAX_LOADED_MODELS=1    # default is 3 on CPU — each is a full KV cache
      - OLLAMA_NUM_PARALLEL=1         # Ollama auto-picks up to 4; KV scales linearly
      - OLLAMA_KEEP_ALIVE=5m          # unload idle models and reclaim their KV cache
      - OLLAMA_FLASH_ATTENTION=1      # required for the next line
      - OLLAMA_KV_CACHE_TYPE=q8_0     # halves KV-cache bytes/token
      - OMP_NUM_THREADS=6             # leave cores for host, sshd, wg0
    pids_limit: 512                   # a runaway must not exhaust host tasks
    mem_limit: 24g                    # OOM-kill the offender, not a random victim
    cpus: 6.0
    ports:
      - "10.10.0.1:11434:11434"       # tunnel IP ONLY, never 0.0.0.0
    volumes:
      - ollama:/root/.ollama
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
    restart: unless-stopped
volumes:
  ollama:
```

**Never publish this stack without `pids_limit` and `mem_limit`.** Docker's default
PID limit is unlimited. An unbounded Ollama that starts thrashing competes with sshd
for tasks and memory, and you get `fork: Resource temporarily unavailable` — locked
out of the box while it is on fire.

## The context-length trap (most common failure)
Ollama defaults to a small context (often 4096). The Hermes agent **refuses to start with anything under 64,000 tokens** for agent/tool use, and the OpenAI-compatible API **cannot set context from the client side**. Fix server-side only: `OLLAMA_CONTEXT_LENGTH=65536` env var, or a Modelfile with `PARAMETER num_ctx 65536`. If Hermes errors at startup about context, this is why.

## The KV-cache trap (the expensive one)

`OLLAMA_CONTEXT_LENGTH=65536` is not free, and its cost is **per parallel slot, per
loaded model** — not once. Before pulling any model, do this arithmetic:

```
KV bytes/token = 2 (K+V) × n_layers × n_kv_heads × head_dim × bytes_per_element
total KV       = KV bytes/token × context_length × NUM_PARALLEL × MAX_LOADED_MODELS
```

Worked example — `qwen2.5-coder:32b` (64 layers, 8 KV heads, head_dim 128, f16) at 64K:

```
2 × 64 × 8 × 128 × 2  = 256 KiB per token
256 KiB × 65,536      = 16 GiB  per parallel slot
+ ~20 GiB Q4_K_M weights
                      = 36 GiB at NUM_PARALLEL=1  → over 32 GB
                      = 84 GiB at NUM_PARALLEL=4  → the Ollama default
```

That is why the concurrency vars above are mandatory rather than optional. Leaving
them unset on this box produces an OOM kill on model load, a `restart: unless-stopped`
respawn, and a loop that looks like a PID leak.

## Model selection — CPU-only, 32 GB

Weights and KV are both at Q4 / q8_0 KV respectively, at 64K context, NUM_PARALLEL=1.
Speeds are rough single-stream estimates on 8 vCPU; measure on the box.

| Task | Model | ~Speed | RAM | Verdict |
|---|---|---|---|---|
| **Default for Hermes** | `qwen2.5-coder:7b` | 6–10 tok/s | ~7 GB | **safe, start here** |
| Agentic tool loops | `qwen3-coder:30b` (A3B MoE, ~3B active) | 8–15 tok/s | ~22 GB | best fit if it holds — MoE, so speed tracks *active* params. Tight on RAM; verify before committing |
| Stronger dense coding | `qwen2.5-coder:14b` | 2–4 tok/s | ~15 GB | marginal for agent loops |
| Fast routing / cheap calls | `llama3.2:3b`, `qwen2.5:1.5b` | 20+ tok/s | ~3 GB | |
| Embeddings (memory/RAG) | `nomic-embed-text` | — | <1 GB | |
| Dense 32B / 70B anything | — | **<1 tok/s** | over budget | **do not** — minutes per agent step |

**Escalation rule (inverted vs. GPU hosts):** if a model emits prose instead of tool
calls, do NOT reach for a bigger dense model — on CPU that trades a wrong answer for
no answer. Move sideways to a model trained for tool calling at the same size
(`qwen3-coder` family, `mistral-small:24b` if RAM allows). Only if tool loops *time
out* rather than misbehave, raise `HERMES_STREAM_READ_TIMEOUT` on the Hermes side.

If you genuinely need a 32B+ dense model, the answer is a GPU host, not a bigger
Hostinger CPU plan.

## Model management via REST API (from KVM2)
```bash
curl http://10.10.0.1:11434/api/tags          # list installed models
curl http://10.10.0.1:11434/api/ps            # running models + memory use
curl http://10.10.0.1:11434/api/pull -d '{"model":"qwen2.5-coder:7b"}'
curl -X DELETE http://10.10.0.1:11434/api/delete -d '{"model":"old-model"}'
curl http://10.10.0.1:11434/api/show -d '{"model":"qwen2.5-coder:7b"}'
```
OpenAI-compatible surface: `/v1/chat/completions`, `/v1/models`, `/v1/embeddings`. Streaming = NDJSON with `"stream": true`.

`/api/ps` is the fastest health check: it shows what is loaded and how much memory it
is holding. If `size` there is close to `mem_limit`, you are one long prompt from an
OOM kill. Unused models are dead weight on a 32 GB box — `/api/delete` them.

## Security (non-negotiable)
Ollama has NO authentication. Cisco Talos (Sept 2025) found 1,100+ exposed Ollama servers in ~10 minutes; Trend Micro reported 10,000+. Anyone who reaches port 11434 can use the models, the hardware, and pull/delete models. Therefore:
- Bind published port to `10.10.0.1` (tunnel) only — verify with `ss -tlnp | grep 11434` and an external port scan
- DOCKER-USER drop rule on eth0 for 11434 (see wireguard-vps-bridge skill)
- Open WebUI on KVM8 keeps working independently; it talks to Ollama over the local Docker network and is the human chat surface. Put it behind a reverse proxy + SSL if exposed publicly.

## When it breaks
Run the audit in `ops/hostinger-kvm8/audit-kvm8.sh` — it covers all four task
ceilings, cgroup `pids.current` vs `pids.max`, OOM/fork-failure history, per-container
restart codes, and Ollama runner memory. `apply-fix.sh` next to it applies the
bounded config in one command with automatic rollback.

Quick triage:

| Symptom | Cause |
|---|---|
| exit code 137, climbing `RestartCount` | OOM — redo the KV-cache arithmetic above |
| `fork: Resource temporarily unavailable` on the host | task exhaustion; unbounded container |
| HTTP 404 from Hermes | `base_url` missing the `/v1` suffix |
| Connection refused / timeout | tunnel — see wireguard-vps-bridge |
| Correct but glacially slow | model too large for CPU; see the table above |
