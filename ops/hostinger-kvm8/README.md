# ops/hostinger-kvm8

Fixes for the two **separate** resource problems behind the Hermes agent failures.

**Unrelated to the Obsidian skills in this repo** — it lives here only because this
was the repository attached to the session. Move it to an infra repo when there is one.

---

## Run it now (one paste)

```bash
sudo bash -c 'cd /tmp && rm -rf kvm8fix && \
  git clone -q -b claude/hostinger-kvm-docker-pid-limit-odnyvj \
    https://github.com/mahihasinabrar-hub/obsidian-skills.git kvm8fix && \
  cd kvm8fix/ops/hostinger-kvm8 && bash fix-hermes-pids.sh --dry-run'
```

That only diagnoses. Drop `--dry-run` to apply.

**You may not need a shell for this.** If the Docker socket is mounted into the
Hermes container (`-v /var/run/docker.sock:/var/run/docker.sock`), Hermes can run
the whole thing itself from Telegram — the scripts read the target container
through the docker API, not through their own `/sys/fs/cgroup`, so they work from
a sibling container. Check with:

```bash
docker inspect hermes --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' | grep docker.sock
```

If that prints a path, paste the block above to Hermes instead of running it yourself.

---

## Which problem do you have?

| | Problem A | Problem B |
| --- | --- | --- |
| **Host** | KVM8 (Ollama box) | KVM2 / wherever the Hermes container runs |
| **Symptom** | Ollama OOM-killed, restart loop, exit 137 | `can't start new thread`, fork errors |
| **Cause** | KV cache × concurrency > 32 GB RAM | container `pids.max=256` + leaked processes |
| **Fix** | `apply-fix.sh` | `fix-hermes-pids.sh` + `reap-stale-procs.sh` |

They are independent. **If Hermes now uses `ollama-cloud` / `kimi-k2.7-code:cloud`,
Problem A is dormant** for that workflow — inference happens off your hardware — but
it will bite again the moment you point Hermes back at local KVM8 inference.

---

## Problem B — Hermes container PID cap (the live one)

Run on the **host** that runs the Hermes container, as root:

```bash
sudo bash fix-hermes-pids.sh --dry-run   # diagnose: where does 256 come from?
sudo bash fix-hermes-pids.sh             # raise to 4096, live, no restart
sudo bash reap-stale-procs.sh            # list leaked processes
sudo bash reap-stale-procs.sh --install  # reaper timer, every 15 min
```

**No restart is needed to raise the cap.** `docker update --pids-limit` applies to the
running cgroup immediately, so the Hermes session survives. Only `--with-init` (which
adds a zombie-reaping PID 1) requires a recreate.

`pids.max=256` is **not** a Docker default — Docker ships unlimited. Something set it
explicitly, and `--dry-run` tells you which of the three possible sources it was:
the container's own config, `default-pids-limit` in `/etc/docker/daemon.json`, or an
inherited parent cgroup. Only the last one is potentially outside your control.

Raising the cap without running the reaper only buys a bigger bucket. The leak —
orphaned Brave/Xvfb, serveo tunnels, unreaped zombies — is what fills it. Zombies in
particular cannot be killed at all; they need `init: true` on the service.

## Problem A — Ollama memory on KVM8

```bash
sudo bash apply-fix.sh --dry-run
sudo bash apply-fix.sh
```

See `RUNBOOK.md` for the KV-cache arithmetic. Short version: at
`OLLAMA_CONTEXT_LENGTH=65536`, a 32B model needs 16 GiB of KV cache *per parallel
slot* on top of ~20 GiB of weights, and Ollama auto-picks up to 4 slots and 3 loaded
models unless told otherwise.

---

## Files

| File | Host | What it is |
| --- | --- | --- |
| `fix-hermes-pids.sh` | Hermes host | Raise the container PID cap live, find where the cap came from, persist to compose. |
| `reap-stale-procs.sh` | Hermes host | Kill leaked browsers/tunnels; install a 15-min timer. Lists by default, `--kill` to act. |
| `apply-fix.sh` | KVM8 | One-command Ollama memory/PID fix with rollback. |
| `audit-kvm8.sh` | KVM8 | Read-only diagnostic. |
| `docker-compose.kvm8.yml` | KVM8 | The bounded compose `apply-fix.sh` installs. |
| `RUNBOOK.md` | — | Root-cause analysis and arithmetic for Problem A. |
| `skill-patch/ollama-remote-backend/SKILL.md` | — | Corrected skill (see below). |

Every script supports `--dry-run` and is safe to run repeatedly.

## The skill patch

The `ollama-remote-backend` skill's canonical compose omits `OLLAMA_NUM_PARALLEL`
and `OLLAMA_MAX_LOADED_MODELS`, and its model table assumes a 24–48 GB GPU box.
Following it on a CPU-only 32 GB host is what produced Problem A. Fix the skill or
the next rebuild reintroduces it:

```bash
cp -r skill-patch/ollama-remote-backend ~/.hermes/skills/
cp -r skill-patch/ollama-remote-backend ~/.claude/skills/
```
