# ops/hostinger-kvm8

Infrastructure notes for the KVM8 Ollama host that backs the Hermes agent.

**This is unrelated to the Obsidian skills in this repo.** It lives here only
because this was the repository attached to the session where the work was done.
It should be moved to the Hermes/infra repo — or into the `ollama-remote-backend`
skill — when there is one.

| File | What it is |
| --- | --- |
| `RUNBOOK.md` | Root-cause analysis and the fixes. **Start here.** |
| `audit-kvm8.sh` | Read-only diagnostic. Changes nothing. Run on KVM8, paste the output. |
| `docker-compose.kvm8.yml` | Replacement compose with PID/memory bounds and Ollama concurrency caps. |

```bash
sudo bash audit-kvm8.sh | tee kvm8-audit-$(date +%F-%H%M).txt
```
