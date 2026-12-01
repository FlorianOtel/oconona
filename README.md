---
title: "oconona (OpenCode Orchestra non-Anthropic) — README"
created_at: 2026-05-20--18-34
created_by: unknown (pre-frontmatter; frontmatter added by Claude Code (Haiku 5.5 via /brain Actor))
updated_by: Claude Code (Haiku 5.5 via /brain Actor)
updated_at: 2026-12-01--12-12
context: >
  Project README for oconona, the OpenCode orchestra (Brain / Planner / Actor / Reviewer
  tiers). Frontmatter added on 2026-12-01 by the v8.9.0 docs step, which also added the
  anthropic tier profile, the --tiers deploy flag and the new /brain and /duo behaviour.
  The created_at value is the first git commit of this file, a placeholder for the
  file's creation time. Design detail is in docs/design.md.
---

# oconona (OpenCode Orchestra non-Anthropic)

A three-tier agent orchestration layer for [OpenCode](https://opencode.ai) that routes tasks across model tiers by complexity, adds a structured PLAN → IMPLEMENT → REVIEW pipeline, and provides live visibility into each tier's work via tmux windows. Designed to be as idiomatic as possible and work identically in both terminal (tmux) and VSCode OpenCode extension environments.

## Model tiers

| Tier | Model | Fallback | Role |
|---|---|---|---|
| **Brain** | Your main session, **Anthropic Opus 5.5 recommended** (any model permitted) | — (main session) | Orchestrates, delegates, approves |
| **Planner** | `sohoai/minimax-m3` | — | Decomposes tasks into numbered, reviewable plans |
| **Actor** | `sohoai/glm-5.3-flash` | `sohoai/glm-5.3` for `[tier — heavy]` steps | Executes individual plan steps; scoped, fast, cheap |
| **Reviewer** | `anthropic/claude-sonnet-5-5` | — | Reviews Actor's output; emits PASS / FIX / BLOCK verdicts |
| **Researcher** | `anthropic/claude-haiku-5-5` | `anthropic/claude-sonnet-5-5` (`researcher-deep`) | Verifies factual claims about code/runtime during Phase 0; returns VERDICT: TRUE/FALSE/UNCLEAR with file:line evidence |
| **Researcher-deep** | `anthropic/claude-sonnet-5-5` | — | Escalation tier for multi-file reasoning, subtle event interleaving, or runtime probes |

> Tier-to-model assignment is declared in `config/orchestra-tiers.yaml` (the SSOT). Run `scripts/check-tiers.py` to verify alignment.

### Tier profiles (v8.9.0)

`config/orchestra-tiers.yaml` has two profiles. The `default` profile is the table above. The `anthropic` profile runs every tier on Amazon Bedrock EU Anthropic 5.5:

| Tier | `default` | `anthropic` (`amazon-bedrock-eu/eu.anthropic.claude-*-5-5`) |
|---|---|---|
| Brain | Opus 5.5, advisory | Opus 5.5, **hard gate** (`/brain` stops unless Opus or Sonnet 5+) |
| Planner, Reviewer, Researcher-deep | as above | Sonnet 5.5 |
| Actor, Researcher | as above | Haiku 5.5 (`[tier — heavy]` ignored) |
| `/duo` | advisory (Sonnet 5 recommended) | advisory (Sonnet 5 recommended) |

- **Select:** `./deploy.sh --tiers anthropic` writes the profile into the deployed `~/.config/opencode/orchestra/oconona-config.yaml`. `./deploy.sh --tiers default`, or a plain `./deploy.sh`, reverts it.
- **Mechanism:** under a profile, the commands pass the profile's model on every subagent dispatch. `agents/*.md` are not edited per profile. A subagent call without a model override fails under `anthropic`, by design.
- **Rollback and removal:** see `docs/design.md` (Anthropic tier profile, Rollback).

### Orchestra behaviour (v8.9.0)

- **Unfinished sessions.** `/brain` and `/duo` run `scripts/session-setup.sh` first. If another unfinished session of this project is still live, the command asks whether to use a git worktree or abort. A stale one is offered for finalisation.
- **Worktrees.** A worktree session merges back only after an explicit yes. A dirty main checkout or a conflict stops the merge, and the worktree and branch are kept.
- **Edit guard.** While a `/brain` or `/duo` run is in flight, the top-level session cannot edit project files. Subagents and the session's own artefacts are not affected.

The project name's "non-Anthropic" refers to the **worker tier** (Planner / Actor / Reviewer / Actor-Heavy). Brain itself runs on Anthropic Opus 5.5 — the orchestrator's job (multi-turn interrogation, plan reasoning, dispatch decisions, review judgment) benefits from Anthropic's strongest reasoning model. The non-Anthropic workers are where the cost savings come from.

## Slash commands vs subagents

Two distinct kinds of `.md` file in this repo, deployed to two different canonical OpenCode directories — easy to conflate, important to keep separate:

| Kind | Source | Deployed to | Invoked by | Purpose |
|---|---|---|---|---|
| **Slash command** | `commands/*.md` | `~/.config/opencode/commands/` | Operator typing `/name` | Operator-facing entry point; the body becomes Brain's prompt |
| **Subagent** | `agents/*.md` | `~/.config/opencode/agents/` | Parent calling the `Task` tool with `subagent_type: name` | Dispatchable worker with isolated context, its own model, its own tool permissions |

`/brain`, `/duo-plan`, `/duo-act`, `/duo-abandon`, `/brain-abandon` are **slash commands** — operator-facing pipeline orchestrators. They dispatch the agents; they are not workers themselves.

`planner`, `actor`, `actor-heavy`, `reviewer`, `researcher`, `researcher-deep` are **subagents** — each has frontmatter declaring its model (different per tier) and its tool permissions (Planner, Reviewer, Researcher, Researcher-deep read-only or read-only-plus-Bash; Actor has Edit/Write/Bash).

**Brain is neither.** Brain *is* the parent OpenCode session that ran `/brain`. It cannot be implemented as a subagent because Phase 0 of `/brain` is multi-turn interactive interrogation with the operator, and OpenCode subagents are single-dispatch (no back-and-forth with the operator).

## Pipelines

Two invocation styles depending on how much structure the task warrants:

### `/brain` — full pipeline

```
PLAN → [G2 approval] → IMPLEMENT + REVIEW loop (cap 3) → VERIFY + doc/memory update
```

Planner drafts a numbered plan; Brain surfaces it for your approval via natural-language reply; Actor executes each step; Reviewer reviews each step with up to 3 fix iterations; Brain does a doc-delta check and memory update on completion.

Use for: multi-file refactors, architecture changes, anything where a review loop matters.

### `/duo-plan` / `/duo-act` / `/duo-abandon` — lightweight, session-bracketed

```
/duo-plan <task>  →  refinement turns (multi-turn interactive refinement)  →  /duo-act
                                                                            ├→ [G2 approval]
                                                                            └→ Execute all steps (Actor, auto)
                                                                            or
                                                                            /duo-abandon → cancel cleanly
```

`/duo-plan` opens a planning session (sets up artifacts, drafts the initial `PLAN.md`, then yields back). You refine the plan across as many turns as needed using OpenCode's native interactive refinement. `/duo-act` dispatches Actor subagent after operator approval and runs cleanup + telemetry. `/duo-abandon` cancels the session cleanly (writes `.outcome=abandoned`, runs T2, clears the badge). No review tier, no loop.

Splitting plan-approval into an explicit `/duo-act` (rather than committing the plan immediately) makes mid-plan refinement first-class and keeps telemetry attribution correct.

Use for: simple, well-scoped tasks (≤ 10 steps) where the plan is clear enough to trust unreviewed execution.

## Prerequisites

- [OpenCode](https://docs.anthropic.com/en/docs/claude-code) installed and configured
- `jq` (for the deploy script's `settings.json` cleanup)
- `tmux` (optional — for per-stage windows; falls back to logfile-only without it)
- `bash` 5+

## Install

```bash
git clone https://github.com/FlorianOtel/opencode-orchestra--non-Anthropic
cd opencode-orchestra--non-Anthropic
./deploy.sh
```

`deploy.sh` is idempotent — safe to re-run after any change in the repo.

```bash
./deploy.sh            # install / update to ~/.config/opencode/
./deploy.sh --dry-run  # preview what would change without writing
./deploy.sh --diff     # show unified diff of every file that would change
```

It copies `agents/`, `commands/`, `scripts/`, `plugins/`, and `config/` to `~/.config/opencode/`, then:

1. Installs the session-metadata plugin `plugins/oconona.js` to `~/.config/opencode/plugins/`. It also removes orchestra hook entries that earlier deploys merged into `~/.config/opencode/settings.json`; OpenCode never read those hooks. Other `settings.json` entries are untouched. See [docs/design.md](docs/design.md) §Session-state publisher.
2. Patches `~/.config/opencode/scripts/status-line.sh` to add orchestra state indicators (if you have one; skipped otherwise)
3. (v7.5beta) Sessions are stored globally at `~/.config/opencode/orchestra/`; no project-local gitignore entry is needed.

## Development workflow (dogfooding)

Source files live in `agents/` and `commands/` at the repo root. OpenCode running
in this directory has **no** project-level agents or commands — it uses `~/.config/opencode/`
exclusively. Deploying to the local project is a conscious, explicit step, not automatic.

```
opencode-orchestra--non-Anthropic/ (agents/, commands/, scripts/, config/)   ← edit source here
        │
        │  ./deploy.sh   (explicit step — nothing deploys automatically)
        ▼
~/.config/opencode/  (agents, commands, plugins, config — shared NFS, all machines)
```

```bash
# Typical development cycle:
# 1. Edit agents/planner.md, commands/brain.md, etc.
# 2. Commit
git add agents/ commands/ && git commit -m "..."
# 3. Deploy
./deploy.sh
# 4. Push
git push
```

**No silent shadowing.** Working in this repo does not activate any dev version of
the orchestra automatically. Changes only take effect after an explicit deploy.

## Usage

```
# 1. Set octmux permission mode with Shift-TAB (ask / allow / deny)

# 2. Choose a pipeline
/brain        implement the X feature       — full pipeline
/duo-plan    add a docstring to function Y — open a lightweight session (multi-turn refinement)
/duo-act                                   — commit the plan and execute (after refining)
/duo-abandon                                — cancel the active session
```

Orchestra is globally on once installed — no per-project setup needed. Each project's runtime state (PLAN.md, TASKS.json, logs) is written to `~/.config/opencode/orchestra/` and is globally gitignored.

## Status line

If you use a custom `status-line.sh`, `deploy.sh` appends orchestra indicators automatically. If you don't, the block is available standalone at `status-line/orchestra-block.sh`.

Status line shows (when orchestra is installed):

```
✦ Sonnet 4.6 | ctx ▓▓░░░░░░░░ 20% 40K/200K | Σ$0.15 | ◆ MyProject | ⎇ main | ♪ orchestra
                     ▲                         ▲                                     ▲
                 ctx bar                    cost                            orchestra badge

♪ orchestra -> plan <title>       — /duo-plan session active, planning in progress
♪ orchestra -> plan <title> ▶ implement   — /duo-act has dispatched Actor
♪ orchestra -> brain <title> ▶ phase0       — Brain in Phase 0 interrogation
```

## Updating

After iterating on files directly in `~/.config/opencode/`:

```bash
cd opencode-orchestra
./collect.sh        # sync live files back to repo
git diff            # review
git add -p          # stage selectively
git commit -m '...'
git push
```

After pulling new changes from the repo:

```bash
./deploy.sh
```

## Cross-machine deployment

If `~/.config/opencode/` is shared across machines (e.g. via an NFS-mounted home directory or a symlinked dotfiles store), installed files are immediately available everywhere with no further action. On any machine where `~/.config/opencode/` is local, run `./deploy.sh` to install from the repo.

## Files

`.opencode/` is entirely runtime (gitignored). Source files live at the repo root
and are deployed explicitly — no automatic shadowing.

```
opencode-orchestra--non-Anthropic/
├── agents/
│   ├── planner.md         — writes numbered plan to PLAN.md
│   ├── actor.md           — executes one scoped step
│   ├── actor-heavy.md     — heavy-tier actor (complex refactors, algorithmic work)
│   └── reviewer.md        — reviews diff, emits PASS/FIX/BLOCK
├── commands/
│   ├── brain.md           /brain slash command           — full pipeline (Phase 0 inline + Planner/Actor/Reviewer subagents)
│   ├── brain-abandon.md   /brain-abandon slash command   — cancel the active /brain session, run cleanup + telemetry
│   ├── duo-plan.md       /duo-plan slash command       — open a /duo planning session (multi-turn refinement)
│   ├── duo-act.md        /duo-act slash command        — commit plan, dispatch Actor, cleanup
│   └── duo-abandon.md     /duo-abandon slash command     — cancel the active /duo session, run cleanup + telemetry
├── plugins/
│   └── oconona.js             OpenCode v2 plugin: publishes orchestra session metadata
├── scripts/
│   ├── ctx-segment.sh         Status-line context-window bar renderer
│   └── oc-db.py               Read-only OpenCode SQLite helper (session_v2 / session)
├── status-line/
│   └── orchestra-block.sh     Orchestra additions for status-line.sh
├── config/
│   ├── oconona-config.yaml            Global orchestra configuration
│   └── context-windows.yaml   Model context window sizes (denominator for status-line ctx bar)
├── docs/
│   ├── design.md              Full design reference (architecture, decisions, TO DOs)
│   ├── design-history.md      Design session notes and change log
│   ├── architecture-decisions.md     Phase 0 architecture decisions (inherited from opencode-orchestra)
│   └── resources.md           Implementation reference and deployment checklist
├── deploy.sh                  Install / update to ~/.config/opencode/
└── collect.sh                 Sync changes from ~/.config/opencode/ back to repo
```

## Architecture

Full architecture, gate policy (G1–G7), autonomy presets (`default` / `acceptEdits` / `auto`), NFS/cross-machine concurrency notes, tmux window naming, and v2 auto-mode spec are in [docs/design.md](docs/design.md).

## v2 roadmap

`/brain --mode auto` (fully unattended PLAN → IMPLEMENT → REVIEW → CROSS-CHECK → FINALIZE) is documented but not yet implemented. See the TO DO section at the end of [docs/design.md](docs/design.md) for the 10 design decisions that need to be resolved before building it.
