---
title: "OpenCode Orchestra — project instructions (AGENTS.md)"
created_at: 2026-05-20--22-58
created_by: unknown (pre-frontmatter; frontmatter added by Claude Code (Haiku 5.5 via /brain Actor))
updated_by: Claude Code (Haiku 5.5 via /brain Actor)
updated_at: 2026-12-01--12-14
context: >
  Project instructions for agents working in the oconona repository. Frontmatter added on
  2026-12-01 by the v8.9.0 docs step. The created_at value is the first git commit of this
  file, a placeholder for the file's creation time. The v8.9.0 step also documents the
  anthropic tier profile, the --tiers deploy flag, the hard /brain gate under that profile,
  and the new layout files (session-setup, liveness, worktree scripts, check-orphans).
---

# OpenCode Orchestra — project instructions

## Project workflows

```bash
./deploy.sh          # deploy to ~/.config/opencode/ (system-wide, all machines via NFS)
./collect.sh         # sync ~/.config/opencode/ changes back to repo before committing
```

## Brain and /duo model recommendations

**`/brain`** (the parent OpenCode session running the full pipeline) is recommended to run on **Anthropic Opus 5.5 (`anthropic/claude-opus-5-5`)**. The project name `--non-Anthropic` refers to the **worker tier** only (Planner / Actor / Reviewer / Actor-Heavy); Brain itself benefits from Anthropic's strongest reasoning model because the orchestrator's job (interrogation, planning, dispatch, review judgment) rewards strong reasoning. `/brain` emits an **advisory only** when Brain is not on Opus 5 — it does **not** enforce under the `default` profile. Any model is permitted (deliberate deviation from `claude-orchestra`, which hard-gates this check).

**Exception — `anthropic` tier profile (v8.9.0).** With `active_profile: anthropic` (set by `./deploy.sh --tiers anthropic`), `/brain` is a **hard gate** in `scripts/session-setup.sh`: Opus 5+ passes, Sonnet 5+ passes with an advisory line, anything else (or an unreadable model) stops at Setup with `SETUP_FAILED` and creates no state. `/duo` stays advisory under both profiles. Do not weaken the gate in commands; change it in `session-setup.sh`.

**`/duo`** (the lightweight session-bracketed pipeline running `/duo-plan` → `/duo-act`) is recommended to run on **`anthropic/claude-sonnet-5-5`** (v8.4.4+). No Reviewer is dispatched in `/duo`, so the Brain-tier choice carries more weight on plan quality; Sonnet 5 provides the best balance of reasoning quality and token cost for interactive planning turns. `/duo` is **advisory only** — any model is permitted.

**Phase 0 verification** is hardened in Stage 8 (v8.2.0+): Brain dispatches `researcher` (`anthropic/claude-haiku-5-5`) for default verification of factual claims about code/runtime/SDK behaviour, and `researcher-deep` (`anthropic/claude-sonnet-5-5`) for escalations requiring multi-file reasoning, subtle event interleaving, or runtime probes. Researchers return `VERDICT: TRUE | FALSE | UNCLEAR` with `file:line` evidence. See `commands/brain.md` Phase 0 § Researcher dispatch for the contract.

## Layout

`commands/` and `agents/` are two distinct OpenCode artefacts — easy to conflate, important to keep separate:
- **`commands/*.md`** → operator-facing slash commands (deployed to `~/.config/opencode/commands/`). Invoked by the operator typing `/name`. The body becomes Brain's prompt.
- **`agents/*.md`** → dispatchable subagents (deployed to `~/.config/opencode/agents/`). Invoked by Brain via the `subagent` tool with `agent: name` (v1 legacy: `task` tool with `subagent_type`). Each has frontmatter declaring its model and tool permissions.

- `agents/` — planner (sohoai/minimax-m3, read-only), actor (sohoai/glm-5.3-flash), actor-heavy (sohoai/glm-5.3), reviewer (anthropic/claude-sonnet-5-5 as of v8.4.4, read-only), researcher (anthropic/claude-haiku-5-5, Phase 0 verifier, read-only + Bash), researcher-deep (anthropic/claude-sonnet-5-5, escalation verifier, read-only + Bash)
- `config/orchestra-tiers.yaml` — SSOT for tier→model assignment, with `profiles:` (`default`, `anthropic`); verified at deploy time by `scripts/check-tiers.py --profile <name>`
- `scripts/session-setup.sh` — the single Setup block for `/brain` and `/duo` (model gate, LIVE/STALE detection, session creation); `scripts/lib/liveness.sh` classifies sessions
- `scripts/orchestra-worktree-create.sh`, `scripts/orchestra-worktree-merge.sh` — worktree isolation for a second live session; `plugins/oconona.js` provides `orchestra_enter_worktree` / `orchestra_exit_worktree` and the edit guard
- `scripts/check-orphans.sh` — finds `bfs`/`find` processes left behind by a subagent
- `commands/` — /brain (full pipeline: Phase 0 inline + 3 subagents) + /brain-abandon (explicit cancel); /duo-plan, /duo-act, /duo-abandon (lightweight session-bracketed pipeline: Brain plans interactively across multiple turns, Actor acts after /duo-act)
- `plugins/oconona.js` — OpenCode v2 plugin; publishes orchestra session metadata through the v2 API (deployed to `~/.config/opencode/plugins/`)
- `scripts/ctx-segment.sh` — status-line context-window bar renderer
- `scripts/oc-db.py` — read-only OC SQLite helper (new in v7.1)
- `scripts/session-report.{sh,py}` — unified cost report (orchestra sessions)
- `config/oconona-config.yaml` — global orchestra defaults
- `docs/design.md`    — full architecture reference

## Do not commit

- `.opencode/` — entirely runtime (orchestra state, local-deploy artifacts); gitignored

## Smoke tests (v7.3+)

After any /duo or /brain run:

```bash
./scripts/smoke-test.sh   # 3 OC-native checks: sidecar, DB row, telemetry.json
```

Check cost report:

```bash
~/.config/opencode/scripts/session-report.py --last 5
```

Check ctx segment (no OC restart needed):

```bash
~/.config/opencode/scripts/ctx-segment.sh 12 24000 1000000 sohoai/glm-5.3
```
