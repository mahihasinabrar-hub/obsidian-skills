# ops/hostinger-kvm8

Fix for PID/memory exhaustion on the KVM8 Ollama host that backs the Hermes agent.

**This is unrelated to the Obsidian skills in this repo.** It lives here only
because this was the repository attached to the session where the work was done.
Move it to the Hermes/infra repo when there is one.

## Do this

On **KVM8**, as root:

```bash
git clone <this-repo> && cd ops/hostinger-kvm8

sudo bash apply-fix.sh --dry-run    # prints every change, touches nothing
sudo bash apply-fix.sh              # applies, verifies, rolls back on failure
```

`--dry-run` is genuinely non-mutating (verified). The real run backs up everything
it touches to `/var/backups/kvm8-fix-<timestamp>/` first.

Then from **KVM2**:

```bash
hermes doctor && hermes chat -q "Reply with the single word OK"
```

## Files

| File | What it is |
| --- | --- |
| `apply-fix.sh` | **One-command fix.** Idempotent, backs up, verifies, rolls back. |
| `RUNBOOK.md` | Root-cause analysis and the arithmetic. Read if you want the why. |
| `audit-kvm8.sh` | Read-only diagnostic. Changes nothing. Run it for a before/after. |
| `docker-compose.kvm8.yml` | The bounded compose `apply-fix.sh` installs. |
| `skill-patch/ollama-remote-backend/SKILL.md` | Corrected skill — see below. |

## The skill patch matters

The `ollama-remote-backend` skill's canonical compose **omits
`OLLAMA_NUM_PARALLEL` and `OLLAMA_MAX_LOADED_MODELS`**, and its model table is
written for a 24–48 GB GPU box. Following it on this CPU-only 32 GB host is what
produced the OOM/restart loop in the first place. Fixing the server without
fixing the skill means the next rebuild reintroduces the bug:

```bash
cp -r skill-patch/ollama-remote-backend ~/.hermes/skills/
# and wherever your Claude skills live, e.g. ~/.claude/skills/
```

## Options

```bash
sudo MODEL=qwen3-coder:30b bash apply-fix.sh   # different model
sudo SKIP_MODEL=1 bash apply-fix.sh            # keep installed models
sudo SKIP_HOST_LIMITS=1 bash apply-fix.sh      # containers only, no sysctl/systemd
sudo STACK_DIR=/opt/ai bash apply-fix.sh       # if autodetect fails
```
