---
title: "OpenCode Orchestra — three-tier Brain/Planner/Actor pattern over OpenCode"
created_at: 20260424-000000
created_by: OpenCode (Claude Opus 4.7, 1M context)
updated_by: Claude Code (Haiku 5.5 via /brain Actor)
updated_at: 2026-12-01--12-05
context: >
  Reference architecture for OpenCode Orchestra — a three-tier orchestration
  pattern layered on OpenCode using native subagents. The design supports
  fully autonomous review loops and operates across multiple machines via NFS.
  This is the summary document; for implementation history and deferred items,
  see design-history.md, resources.md, and TODO.md.
---

# OpenCode Orchestra

A three-tier orchestration system for OpenCode: **Brain** delegates reasoning, implementation, and review across **Planner**, **Actor**, and **Reviewer** tiers using OpenCode's native `subagent` tool for subagent dispatch (v2; see §v1/v2 API and octmux co-location). Tier-to-model assignment is declared in `config/orchestra-tiers.yaml` (the SSOT); a summary appears in the Agents table below. Single global install at `~/.config/opencode/`; usable from any project.

## Intro

OpenCode Orchestra solves the cost/capability trade-off for multi-step code work. A single powerful Brain (Anthropic Opus 5.5) orchestrates cheaper specialized tiers: a read-only Planner for structured reasoning, a write-capable Actor for implementation, and a read-only Reviewer for quality gates. The project name's `--non-Anthropic` suffix refers to the **worker tier** — Planner, Actor, and Actor-Heavy run on SoHoAI flat-rate; Reviewer runs on Anthropic Sonnet (per-token) for per-tier cost attribution; Brain itself runs on Anthropic Opus 5.5 because the orchestrator's job (interrogation, planning, dispatch, review judgment) benefits from Anthropic's strongest reasoning model. The key design choice: **Option B — native OpenCode subagents, not separate processes** — which keeps the architecture simple and preserves permission modes and plan-approval gates.

## Slash commands vs subagents

Two distinct kinds of `.md` file in this repo, deployed to two different OpenCode-canonical directories. Conflating them is a common source of confusion, so the distinction is stated explicitly here.

| Kind | Source | Deployed to | Invoked by | Has model/tools frontmatter? | Purpose |
|---|---|---|---|---|---|
| **Slash command** | `commands/*.md` | `~/.config/opencode/commands/` | Operator typing `/name` | No (it's a prompt template) | Operator-facing entry point; the body becomes the parent (Brain) session's prompt |
| **Subagent** | `agents/*.md` | `~/.config/opencode/agents/` | Parent calling `Task` tool with `subagent_type: name` | **Yes** — per-agent model and tool permissions | Dispatchable worker with isolated context, its own model, its own tool permissions |

**Slash commands (`commands/*.md`):** `brain.md`, `brain-abandon.md`, `duo-plan.md`, `duo-act.md`, `duo-abandon.md`. These are pipeline orchestrators — operator-facing entry points whose body becomes Brain's instructions. They are not "workers"; they coordinate work by dispatching subagents via the `Task` tool.

**Subagents (`agents/*.md`):** `planner.md` (model: `sohoai/minimax-m3`, read-only tools), `actor.md` (model: `sohoai/glm-5.3-flash`, Edit/Write/Bash), `actor-heavy.md` (model: `sohoai/glm-5.3`, Edit/Write/Bash), `reviewer.md` (model: `anthropic/claude-sonnet-5-5`, read-only tools). Each has frontmatter that declares its model and tool permissions; OpenCode enforces both at dispatch time.

**Brain is neither.** Brain *is* the parent OpenCode session that executes `/brain` (or `/duo-act`). It runs on Anthropic Opus 5.5. Brain cannot be implemented as a subagent because Phase 0 of `/brain` is multi-turn interactive interrogation with the operator, and OpenCode subagents are single-dispatch units (they cannot have multi-turn dialog with the operator). The orchestration logic in `commands/brain.md` is therefore intentionally in `commands/`, not `agents/`.

**Auxiliary directory:** `agents-md-block/orchestra-guard.md` is yet a third thing — a markdown block injected by `deploy.sh` into `~/.config/opencode/AGENTS.md` between sentinels, to remind Brain about pipeline rules on every turn. Not a subagent, not a slash command — a project-instruction snippet.

Use it when you want code changes reviewed before landing, or when you want to isolate reasoning from implementation for cost control.

## How to use it

### Interactive conversation (default)

Talk to Brain normally. Brain delegates to Planner/Actor/Reviewer as needed. No forced pipeline. Example: "explain the SoHoAI routing architecture" — Brain reads files and answers directly.

### /duo — lightweight (Brain plans, Actor executes), session-bracketed

`/duo` is a three-command session-bracketed pipeline. `/duo-plan <task>` opens a planning session (sets up the session_dir, drafts an initial `PLAN.md`, and yields back). The operator then refines the plan across as many turns as needed. `/duo-act` dispatches Actor after operator approval and runs cleanup + telemetry. `/duo-abandon` cancels the active session cleanly. No Reviewer. Example: "add a docstring to rag_engine/search.py::search_rag" — low risk, no review needed.

Workflow: (1) Launch a OpenCode session (any model works for `/duo`; `anthropic/claude-sonnet-5-5` recommended). (2) Set octmux permission mode (Shift-TAB) to `allow` for low-risk tasks. (3) `/duo-plan <task>`. (4) Refine across turns until the plan is right. (5) `/duo-act` to execute (or `/duo-abandon` to cancel); Operator approves via natural-language reply, then Actor runs uninterrupted.

### /brain — full pipeline (Opus orchestrates, cap-3 review loop)

Type `/brain <task>`. Opus runs Phase 0 (RESEARCH, inline — interrogates you across as many turns as needed), then Phase 1 (PLAN via Planner), Phase 2 (IMPLEMENT via Actor, one step at a time), Phase 3 (REVIEW via Reviewer, loop up to 3 times). Example: "refactor the SoHoAI LiteLLM routing to support a new provider" — high-risk, multi-step, needs review loop.

`/brain-abandon` cancels the active /brain session cleanly at any point — writes `.outcome=abandoned`, removes the inflight marker, runs T2 telemetry, and clears the badge. The cleanup block also runs automatically on Phase 0 abandonment ("never mind", "drop it"), Phase 1 outright rejection at the plan-approval gate, and Phase 3 BLOCK verdict — so every exit path bounds the T2 telemetry window.

When NOT to use /brain: simple tasks with ≤5 steps, low blast radius. Use /duo instead.

## How the workflow works

### Agents

> Summary of `config/orchestra-tiers.yaml` (the SSOT). Run `scripts/check-tiers.py` to verify alignment.

| Agent | Model | File | Tools | Role |
|---|---|---|---|---|
| **Brain** | Anthropic Opus 5.5 recommended (any model permitted; advisory only) | — (main session) | all | Orchestrates; surfaces plan for operator approval (G2). Strictly speaking Brain is not an "agent" — it's the parent session itself; included here as the top of the tier hierarchy. |
| **Planner** | `sohoai/minimax-m3` | `~/.config/opencode/agents/planner.md` | Read, Grep, Glob, WebFetch, TodoWrite (read-only) | Decomposes task into numbered plan; Brain persists to PLAN.md |
| **Actor** | `sohoai/glm-5.3-flash` | `~/.config/opencode/agents/actor.md` | Read, Edit, Write, Bash, Grep, Glob (+ denies on rm -rf, git push) | Executes one step per invocation; self-persists TASKS.json via atomic-rename |
| **Actor** (heavy) | `sohoai/glm-5.3` | `~/.config/opencode/agents/actor-heavy.md` | Read, Edit, Write, Bash, Grep, Glob (+ denies on rm -rf, git push) | Complex multi-file refactors; triggered by `[tier — heavy]` step annotations |
| **Reviewer** | `anthropic/claude-sonnet-5-5` (v8.4.4+; Sonnet 4.6 since v7.3.5) | `~/.config/opencode/agents/reviewer.md` | Read, Grep, Glob, TodoWrite (read-only) | Reviews diff against PLAN.md; returns PASS / FIX / BLOCK. Model changed from `sohoai/kimi-k2.7` in v7.3.5 to enable per-tier cost tracking and marginal-attribution. |
| **Researcher** | `anthropic/claude-haiku-5-5` | `~/.config/opencode/agents/researcher.md` | Read, Grep, Glob, Bash, WebFetch, TodoWrite (read-only + Bash for probes) | Phase 0 factual verification; returns VERDICT/EVIDENCE/CAVEATS with file:line citations |
| **Researcher** (deep) | `anthropic/claude-sonnet-5-5` | `~/.config/opencode/agents/researcher-deep.md` | Read, Grep, Glob, Bash, WebFetch, TodoWrite (read-only + Bash for probes) | Escalation tier for multi-file reasoning, subtle event interleaving, or runtime probes; triggered by Brain's escalation policy |

> **Tools column (superseded in v8.7.0).** The Tools column lists the pre-v8.7.0 Claude-Code-style `tools:` declarations. Those keys were inert on OpenCode v1 and v2, so before v8.7.0 Planner, Reviewer and Researchers were never read-only. The enforced rules are in §Agent permission model (v2). Dispatch wording in this document (`Task` tool, `subagent_type`) describes v1; on v2 the tool is `subagent` with `agent: <name>`.

### Model requirements

| Command | Minimum | Recommended | Enforcement |
|---|---|---|---|
| `/brain` | none | Anthropic Opus 5.5 | **Advisory only** — Brain emits a one-line notice on non-Opus models and continues. Any model is permitted. |
| `/duo` | none | anthropic/claude-sonnet-5-5 | Advisory only — Brain warns and continues |

The check happens immediately after Phase 0 Setup runs. It is LLM-enforced: Brain reads `${OPENCODE_ORCHESTRA_SESSION_DIR}/.oc-current-model`, a `<providerID>/<model.id>` sidecar Setup Bash writes from OC's live `/session.model` field. This is the authoritative current model — OC updates it on `/model` swap, so the advisory is immune to mid-session model-swap staleness. Fallback: if `.oc-current-model` is empty (OC HTTP unreachable at Setup time), Brain falls back to reading "The exact model ID is…" from its system context (legacy mechanism, retained for resilience). That fallback path may report a stale model after a mid-session `/model` swap, since OC does not re-render the system prompt on swap — it is the best signal available when the live source is missing.

**Why Anthropic Opus 5.5 is recommended for `/brain`.** Brain's job is multi-turn interrogation, plan reasoning over a large session context, dispatch decisions, and review judgment across the cap-3 loop. These all reward strong reasoning, and the cost is small (Brain is one session per pipeline, not per step). The pipeline subagents — Planner, Actor, and Actor-Heavy — run on SoHoAI flat-rate models; Reviewer runs on Anthropic Sonnet (per-token) to enable per-tier cost tracking. Their work is per-step and narrow-context, benefiting more from cost efficiency than from incremental reasoning quality.

**Deliberate deviation from `claude-orchestra`.** The upstream `claude-orchestra` project enforces this as a hard gate (STOPs on Haiku, older Sonnet, or non-Anthropic models). `oconona` deliberately downgrades the check to advisory only — the operator's model choice is final, and any model can drive `/brain`. The recommendation is preserved (notice emitted on non-Opus) but never blocks.

**Exception since v8.9.0: the `anthropic` tier profile.** Under `active_profile: anthropic` the `/brain` check is a hard gate, enforced by `scripts/session-setup.sh` (see "Anthropic tier profile and CC-parity orchestra" below). `/duo` stays advisory under both profiles. The default profile is unchanged.

### Sequential Phase Architecture & gates

| Phase | Gate before | Policy | Mechanism |
|---|---|---|---|
| 0 RESEARCH | PLAN | skip | Brain interrogates operator inline (Brain only, not separate agent) |
| 1 PLAN | IMPLEMENT | **approve (required)** | **Operator approves via the `question` tool (Approve / Revise / Abandon), since v8.9.0** |
| 2 IMPLEMENT | REVIEW | follow permission mode | Standard OpenCode approval UX per tool |
| 3 REVIEW | LOOP/DONE | **auto-loop, cap 3** | Brain counts; surfaces PASS/FIX/BLOCK verdict |

RESEARCH is led by Brain (operator dialogue) and verified by Phase 0 `researcher` / `researcher-deep` dispatches that confirm load-bearing factual claims with file:line evidence. The previous v1 design (no dedicated Researcher; Brain + built-in `Explore`) was superseded in Stage 8 (v8.2.0) — see `docs/Stage8.md`.

### Autonomy presets

Two presets fully wired in v1; third is a stub:

| Preset | Permission mode | Review loop | When to use |
|---|---|---|---|
| `default` | default (per-edit prompts) | auto-loop cap 3 | all interactive work; user reviews each edit |
| `acceptEdits` | allow (green) (no prompts) | auto-loop cap 3 | low-risk tasks; full automation of edits |
| `auto` (v2 stub) | allow (green) | checkpoint commits + CROSS-CHECK + test gate | unattended runs; NOT implemented in v1 |

No `/orchestra-mode` command in v1 (`auto` is deferred to v2).

## Design details

### Session-state publisher (v2 plugin)

**Dead-hook finding.** Until v8.7.0 this section described five `settings.json` hooks dispatching to `scripts/orchestra-hook.sh`. They never ran. OpenCode does not read hooks from `settings.json`: neither v2.0.28 nor v1 (`dev`) has any `settings.json`, `PreToolUse`, `SubagentStop`, `PreCompact` or `Stop` hook handling. The effects that depended on them were never produced: the `invocations.log` start/end records, the `brain-state.md` PreCompact snapshot, the Stop-hook safety net, and the status-line "Active subagent role" signal. Session cleanup has always depended on the commands' own cleanup blocks. v8.7.0 deletes `scripts/orchestra-hook.sh` and `config/settings-hooks.json`. `deploy.sh` removes the orphaned hook entries from `~/.config/opencode/settings.json` on each deploy.

**Replacement: `plugins/oconona.js`.** The publisher is an OpenCode v2 local plugin, deployed to `~/.config/opencode/plugins/oconona.js`. It has a default export `{id: "oconona", setup(ctx)}` and imports only `node:` builtins, so there is no npm install step. In `setup` it registers an `execute.after` tool hook. For each completed `shell` call, the hook:

1. Finds the orchestra session dir under `~/.config/opencode/orchestra/sessions/*/` whose `.oc-session-id` equals the event's `sessionID`. No match means the hook is inert.
2. Derives state from that dir: mode and title from `.brain-inflight` or `.duo-inflight`, outcome from `.outcome`, parser warnings from `telemetry.json`.
3. If the state changed, or an active run's `updatedAt` is due, read-modify-writes `metadata.orchestra` on the harness session via `ctx.session.get` and `ctx.session.update`. Other metadata keys are preserved.

The hook acts only on completed `shell` calls, so a state change reaches the badge at the next shell call. It never throws; failures are logged and swallowed.

**Published contract** (ACKed with octmux 15.4.1, `fe6c7a5`). Key `metadata.orchestra` on the harness session:

```
{ version: 1,
  mode: "brain" | "duo",
  title: string,                       // badge text, truncated to 48 characters
  active: boolean,
  updatedAt: number,                   // epoch milliseconds
  parserWarnings?: [{code, message}],
  outcome?: "pass" | "fix-loop" | "block" | "abandoned" }
```

- `active: true` on the first publish after a marker appears; `updatedAt` is refreshed at most hourly while active.
- Rewritten whenever `title`, `parserWarnings` or `active` changes.
- Final write: `active: false`, `outcome`, final `parserWarnings`.
- The key is never removed once set. Child sessions are never written.

**v1.** The plugin is loaded only by the v2 server. On v1 the sidecars remain the only orchestra state, and there is no metadata badge (see §v1/v2 API and octmux co-location).

### Status line

The OpenCode status line is extended by `status-line/orchestra-block.sh`, injected into `~/.config/opencode/scripts/status-line.sh` at deploy time via the `# ORCHESTRA_BLOCK_START` / `# ORCHESTRA_BLOCK_END` sentinels.

#### What it displays

The orchestra block produces a **full status line layout** (not just a badge). It replaces the OC-native progress bar and token-count fields and inserts its own fields immediately after the model name:

```
model | ctx ▓▓▓▓░░░░░░░░░░░░░░░░ 21% 210K/1M | ΣT$X.YZ | ◆ project | ⎇ branch | [♪ badge]
```

Fields injected by the orchestra block:

**`ctx`** — context window utilization (always shown). Colored 20-cell bar (1 cell = 5%), percentage, and token usage. Example: `ctx ▓▓░░░░░░░░░░░░░░░░░░ 12% 24K/200K` (green). Color thresholds:
- **Green**: < 50% utilization
- **Yellow**: 50–79% utilization
- **Orange**: ≥ 80% utilization

The utilization denominator is looked up from `context-windows.yaml` per model ID, with fallback to OpenCode's native `context_window.context_window_size`. Model ID normalization strips `[1m]`, `[200k]`, and date suffixes before lookup. Models with `[1m]` in their ID force a 1,000,000 denominator.

**`ΣT$X.YZ`** — accumulated running cost (always shown, including `ΣT$0.00` from the very first render so the display is visibly live from session start). The `Σ` prefix marks the value as a cumulative total across the session (orchestra subagents + native residual). Source:
- **All sessions**: OC SQLite `session.cost` for the captured `OC_SESSION_ID`. See `docs/pre-Stage7--opencode-redesign.md` for the redesign rationale; v7.1–v7.3 will implement this path.

**`♪ badge`** — orchestra session badge (shown only during active /duo or /brain sessions, or when a subagent is running). Symmetric format (v7.5+): `♪ orchestra -> <title> -> <mode> [-> <subagent>]`. Mode segment always present.

| Condition | Badge |
|---|---|
| `/duo` session active (one) | `♪ orchestra -> <title> -> duo` |
| `/duo` session active (one) + subagent running | `♪ orchestra -> <title> -> duo -> <subagent>` |
| `/duo` sessions active (many, rare) | `♪ orchestra -> #N -> duo` |
| `/brain` session active | `♪ orchestra -> <title> -> brain` |
| `/brain` session active + subagent running | `♪ orchestra -> <title> -> brain -> <subagent>` |
| Subagent running (no /brain or /duo context) | `♪ orchestra -> <subagent>` |
| No orchestra activity | *(nothing — orchestra block is silent for badge)* |

#### When it updates

The status line script is called by OpenCode on each render tick — after every model turn and when tool calls are shown in the UI. **The active-subagent indicator (`▶ stage`) appears in real-time**: the `PreToolUse(Agent)` hook writes the `start` event to `invocations.log` *before* the Task tool executes, so the indicator is already present by the time the subagent begins running. **Dead (v8.7.0 finding):** that hook never executes, so this indicator has never appeared (see §Session-state publisher).

#### Data sources

| Signal | Source | Written by |
|---|---|---|
| `/duo` title and inflight state | `${SESSION_DIR}/.duo-inflight` | `/duo-plan` command setup |
| `/brain` title and mode | `~/.config/opencode/orchestra/state.env` (`ORCHESTRA_MODE=brain`, `ORCHESTRA_TITLE=…`) | `/brain` command setup |
| `/brain` inflight marker (session-discovery for `/brain-abandon` and explicit CMD-classification by Stop-hook) | `${SESSION_DIR}/.brain-inflight` | `/brain` command setup |
| Active subagent role | **Never functional.** Intended source was `~/.config/opencode/orchestra/invocations.log` (`subagent` field from last `start` event with no matching `end`). Not repaired in v8.7.0; see §Session-state publisher. | `orchestra-hook.sh start` (PreToolUse) — never executed by OpenCode |
| Live cost | OC SQLite `session.cost` (via `scripts/oc-db.py`, v7.1) | OpenCode runtime |

#### Amendment 2026-05-29--07-54 — octmux status-line cost source (from octmux /brain session)

> **Context:** The following amendment was produced during a `/brain` session in the octmux repo
> (session `20260529T075453Z-2939750`) and records architectural decisions that affect the
> Data sources table above. See also `docs/Stage7.md` v7.5 amendment and octmux `docs/Stage8.md`.

The standalone-OC status line (row "Live cost" in the table above) reads cost from OC's SQLite
`session.cost` column via `scripts/oc-db.py` — a live, sub-second-accurate source. octmux cannot
use the same path for a structurally different reason: `telemetry.json` — the cross-repo contract
defined in `docs/Stage7.md` — is written only at orchestra session **cleanup**, not during the
session. This means `telemetry.json` is stale (or absent) for any active session; an octmux
aggregator that reads it would display the cost of the *previous* session rather than the live one.

The octmux `/brain` session (Stage 8) therefore chose **Option A: OC SDK direct**. `CostAggregator`
(new file `octmux/src/cost-aggregator.ts`) calls `client.session.messages({ path: { id: sessionID } })`
and sums `AssistantMessage.cost` for the active session, then calls `client.session.children()` and
accumulates per-child costs. This is symmetric with standalone-OC behaviour: both read live cost from
the same underlying data (OC's session rows), they simply use different access paths (HTTP SDK vs.
direct SQLite). For completed sessions, both paths arrive at the same dollar value. They differ only
for in-flight work, where octmux's HTTP poll is live and `telemetry.json` is stale.

Implementation details:
- **Cadence:** 5-second poll. No SSE subscription in this iteration.
- **Scope:** octmux reads cost only for the OC session it is directly attached to (the session
  established on startup). Child sessions (subagent `Task` dispatches) are enumerated one level deep
  via `client.session.children()`.
- **No `telemetry.json` reads.** octmux does not glob `~/.config/opencode/orchestra/sessions/*/telemetry.json`.
- **No `oc-db.py` coupling.** octmux is a pure HTTP API consumer; it does not link against, invoke,
  or depend on oconona's Python scripts. The two repos share only the inflight-marker filesystem
  convention and the `state.env` schema (for the orchestra badge, also in Stage 8).

**Cross-references:** `docs/Stage7.md` v7.5 amendment (2026-05-29--07-54) · octmux `docs/Stage8.md`.

**Note (v7.5, 2026-06-03):** The C-α contract is now fully documented in `docs/Stage7.5--implementation-details.md` (commit eb540aa). That document supersedes octmux Stage8.md §C-α and §Stage indicator. The octmux refactor — revising octmux's `docs/Stage8.md` against this contract — is a future, unnumbered, separate `/brain` cycle.

#### ctx segment implementation details

The ctx segment uses `scripts/ctx-segment.sh` which reads `context-windows.yaml` from `~/.config/opencode/orchestra/`. Model ID normalisation strips `[1m]`, `[200k]`, and `-YYYYMMDD` suffixes before lookup. If the original ID contains `[1m]`, the denominator is forced to 1,000,000 regardless of the map entry.

Bar: 20 cells, each representing 5% of the context window (filled `▓`, empty `░`). Prior to 2026-05-12 the bar was 10 cells at 10% each; prior to 2026-05-11 it was 8 cells at 12.5% each.

Token formatting: values ≥ 1,000,000 show as `XM` (e.g., `1.2M`), values ≥ 1,000 show as `XK`, otherwise raw `XK`.

Model ID lookup in `context-windows.yaml` uses:
- Primary: exact `model.id` match
- Fallback: `display_name` (lowercase, hyphenated, sans parentheses)

#### Deploy / portability

`status-line/orchestra-block.sh` is a **portable standalone snippet** — it defines its own color variables so it can be dropped into any host status-line script. `deploy.sh` strips the old block and re-injects the current source whenever the two diverge, making status-line updates idempotent.

### NFS / cross-machine

All state at `~/.config/opencode/` is shared via NFS symlink (`~/.config/opencode → /mnt/nfs/Florian/Gin-AI/.claude`), so agents and config are instantly visible on all Debian hosts.

Per-project state (`PLAN.md`, `TASKS.json`, logs) lives at `${OPENCODE_PROJECT_DIR}/.opencode/orchestra/sessions/<UTC-timestamp>-<PID>/` — per-invocation isolation.

Concurrency safety via hostname + PID + timestamp stamping in log lines; atomic-rename for state files; no lock sentinel in v1.

### File inventory

**Global (~/.config/opencode/):**
```
agents/
  planner.md, actor.md, actor-heavy.md, reviewer.md
commands/
  brain.md, brain-abandon.md
  duo-plan.md, duo-act.md, duo-abandon.md
   plugins/
     oconona.js  (v8.7.0+; OpenCode v2 session-metadata publisher)
   scripts/
     ctx-segment.sh, oc-db.py
   orchestra/
     oconona-config.yaml, context-windows.yaml
  invocations.log (append-only)
AGENTS.md  (sentinel-bracketed orchestra-guard block injected by deploy.sh
            from agents-md-block/orchestra-guard.md in the repo)
```

**Global (~/.config/opencode/orchestra/) — shared across all projects:**
```
sessions/
  <UTC-ts>-<PID>/
    PLAN.md, TASKS.json, review-comments.md
    .duo-inflight          (present during /duo planning phase + execution; removed by /duo-act or /duo-abandon)
    .brain-inflight        (present throughout /brain Phase 0/1/2/3; removed by cleanup block or /brain-abandon)
    .project-dir           (sidecar: project_dir for attribution; written by commands at session start)
    .oc-session-id         (sidecar: OC session ID from ${OC_SESSION_ID} env var; enables telemetry.json generation at cleanup)
    .parent-snapshot-start (sidecar: OC parent cost+tokens snapshot at session start; v7.5+)
    .parent-snapshot-end   (sidecar: OC parent cost+tokens snapshot at session end; v7.5+)
    .last-logfile          (sidecar: hook start writes logfile path; end reads+deletes)
    .outcome               (pass | block | partial | abandoned)
    telemetry.json         (per-session OC-SQLite record, written at cleanup; full shape in `docs/Stage7.md` §Cross-repo contract)
    logs/
      <stage>-<UTC-ts>-<HOST>-<PID>.log  (auto-deleted after 30 days)
state.env          (ORCHESTRA_MODE + ORCHESTRA_TITLE, append-only)
invocations.log    (subagent start/end events, append-only)
brain-state.md     (pre-compact snapshot)
```

### Cost model — SoHoAI flat-rate

Costs vary by tier:

- **Brain** (Anthropic Opus 5.5): most expensive; receives every subagent's return. Per-token Anthropic pricing. Mitigated by prompt caching. (A `PreCompact` state-save hook was described here until v8.7.0; it never ran, see §Session-state publisher.) Cost dominates a typical session.
- **Planner** (sohoai/minimax-m3): called once per plan. $0 marginal cost (flat-rate SoHoAI).
- **Actor** (sohoai/glm-5.3-flash or sohoai/glm-5.3 if heavy): called once per step. $0 marginal cost (flat-rate SoHoAI).
- **Reviewer** (anthropic/claude-sonnet-5-5): called once per review (up to 3 per step). Per-token Anthropic pricing (enables per-tier cost tracking).
- **Researcher** (anthropic/claude-haiku-5-5): called 0–N times during Phase 0 for factual verification. Per-token Anthropic Haiku pricing (cheap; Haiku is the lowest-cost Anthropic tier). Counter exposed as `researcher_dispatches` in `telemetry.json` (Stage 8).
- **Researcher-deep** (anthropic/claude-sonnet-5-5): escalation tier for hard verifications; rare. Per-token Anthropic Sonnet pricing (same as Reviewer).

Rule of thumb: use `/brain` for tasks where the review loop actually earns the Brain overhead (architecture, multi-file refactors). Use `/duo` for simple, low-risk tasks. The zero-marginal-cost subagents make both pipelines economically viable even with repeated review iterations.

### Disabling and troubleshooting

**Global disable (publisher only)**: `mv ~/.config/opencode/plugins/oconona.js{,.bak}`, then restart the server (`systemctl --user restart opencode-v2-server.service` on Linux; `~/.local/bin/opencode service restart` on macOS). OpenCode loads only `plugins/*.js`, so the `.bak` copy is inert. Commands and agents keep working without the badge.

**Full uninstall**: `rm -rf ~/.config/opencode/agents/{planner,actor,actor-heavy,reviewer,researcher,researcher-deep}.md ~/.config/opencode/commands/{brain,brain-abandon,duo-plan,duo-act,duo-abandon}.md ~/.config/opencode/plugins/oconona.js ~/.config/opencode/orchestra/`. No `settings.json` edit is needed: v8.7.0+ deploys strip the old hook entries, and OpenCode never read them. (The previous paths used singular `agent/` and `command/`, which `deploy.sh` does not install to.)

Quick-ref troubleshooting:

| Symptom | Likely cause | Check |
|---|---|---|
| Status-line badge doesn't appear | `oconona-config.yaml` missing or `cwd` unset in status-line input | `ls ~/.config/opencode/orchestra/oconona-config.yaml`; run `status-line.sh` manually with test JSON |
| `PLAN.md` garbled | Atomic-rename not used — direct write instead | Inspect for `.tmp` sibling; check Planner prompt |
| `/brain` command unrecognised | `~/.config/opencode/commands/brain.md` missing or malformed | `/help` lists commands; inspect file frontmatter |
| `.last-logfile.*` files accumulating in `orchestra/` | Old bug: sidecar used PID of hook process so `end` could never find and delete `start`'s file | Fixed: sidecar now lives in session dir (shared path for start and end); stale files auto-cleaned after 120 min at hook startup |
| `logs/*.log` growing unbounded | No rotation | Auto-rotated at hook startup: files older than 30 days deleted |

### Deviations from canonical OpenCode

Aligned with canonical:
- Subagent definitions (`.opencode/agent/*.md` with frontmatter)
- Local plugins (`plugins/*.js`, default export `{id, setup}`), loaded by OpenCode v2's local-plugin loader with no npm install step. (Until v8.7.0 this bullet listed `settings.json` hooks, which OpenCode never read.)
- Slash commands (`.opencode/command/*.md`)

Deliberate deviations:
- **Custom state dir `.opencode/orchestra/`** — pragmatic co-location with other OpenCode config.
- **Per-invocation subdirs** — isolation and lazy cleanup (30-day retention).
- **Atomic-rename pattern** — POSIX standard, documented in prompts, not enforced at hook level.
- **SoHoAI-routed worker models** — `sohoai/minimax-m3`, `sohoai/glm-5.3-flash`, `sohoai/glm-5.3` (routing stability governed by §Multi-model routing).

### Live feed limitations

No live feed exists. The v1 design assumed tool-call hooks, which never executed (see §Session-state publisher). Even working hooks would capture only *what the subagent is doing* (Edit/Write/Bash calls), **not** *why* (thinking blocks) or *what it sees* (tool results). Full live feed would require a OpenCode streaming hook (not available in v1) or subagents running as separate `claude -p` processes (Option A, rejected in favor of simplicity).

See design-history.md §13.3 for three potential approaches to close the gap.

---

## Telemetry

### Rationale

Multi-tier orchestration has a non-obvious cost structure. Brain (Anthropic Opus 5.5) dominates by token volume — it re-sends its full context every turn (cached after the first hit, but still billed at the cache-read rate of the most expensive model) and receives all subagent returns. Planner (sohoai/minimax-m3) runs once per plan. Reviewer (anthropic/claude-sonnet-5) runs once per review (up to 3 per step). Actor (sohoai/glm-5.3-flash) is called once per step and may iterate. Without measurement, cost/quality trade-offs are guesses: which tier to change? which phase to skip? does the built-in `Explore` subagent justify a dedicated cheaper Researcher agent? Telemetry makes those decisions data-driven (see `TODO.md §0` for the full decision-gate framework).

Every `/brain` and `/duo` run is instrumented at cleanup by `scripts/telemetry-summarize.{sh,py}`, invoked from each command's cleanup block.

OC-native SQLite telemetry shipped in v7.1–v7.3. See §OC SQLite schema below and `docs/Stage7.md` §Architecture for the full rationale.

### OC SQLite schema

OpenCode's native SQLite database (`~/.local/share/opencode/opencode.db`) stores session metadata and cost information. The v7.3 orchestration layer reads from this database directly via `scripts/oc-db.py` — a lightweight, read-only Python helper that queries session and child-session rows without invoking an HTTP API.

**Database location:** `~/.local/share/opencode/opencode.db` (WAL mode, local NVMe)

**Key `session` columns used by oconona:**
- `id` — stable session identifier (set at session creation)
- `cost` — accumulated cost in USD (float, pre-computed by OC)
- `tokens_input` — cumulative input tokens
- `tokens_output` — cumulative output tokens
- `model` — model ID (JSON in some versions)
- `agent` — agent type (for subagent sessions; NULL for Brain sessions)
- `parent_id` — parent session ID (NULL for Brain, set for subagent Task dispatches)
- `time_created` — session start timestamp
- `time_updated` — last update timestamp
- `time_archived` — session completion timestamp (NULL observed for all sessions tested; present in schema)

**Per-tier breakdown:** A query `WHERE parent_id = <brain_session_id>` returns one row per subagent dispatch (Planner, Actor, Reviewer, Actor-Heavy), each with its own `agent`, `model`, `cost`, and `tokens_*` populated by the OC daemon at session-create time. Brain session itself has `parent_id = NULL`.

**Sidecar glue point:** `.oc-session-id` file written by `/brain` and `/duo-plan` setup contains the OC session ID string. At cleanup, telemetry generation and status-line cost reading both use this sidecar to query the correct OC session row, ensuring attribution stays aligned across the session lifecycle.

**Design rationale:**
- **Read-only SQLite direct** — no HTTP API dependency, no rate-limit exposure, sub-millisecond access
- **Cost pre-computed** — OC computes cost centrally; oconona simply reads it
- **Schema coupling localised to `scripts/oc-db.py`** — single file encapsulates OC DB queries; if the schema drifts, one edit point
- **`time_archived` dual-check** — hypothesis testing in v7.2–v7.3 confirmed: `time_archived` remains NULL even for completed sessions (OC marks completion via cost presence + time_updated advancement, not via `time_archived`)

### Per-tier cost interpretation

**Typical tier proportions:**

These are historical examples from the Anthropic-only era. For current non-Anthropic deployments, see the SoHoAI flat-rate cost model (§Cost model — SoHoAI flat-rate) and per-tier breakdown command (`telemetry-report.sh --tier`).

**Sample tier proportions from historical /brain sessions:**

| Session type | Brain | Planner | Actor | Reviewer |
|---|---|---|---|---|
| `/brain` | variable | ~13% | ~8% | ~13% |
| `/duo` | ~60% | — | ~40% | — |

Models: Brain (Anthropic Opus 5.5), Planner (sohoai/minimax-m3), Actor (sohoai/glm-5.3-flash, or sohoai/glm-5.3 for heavy steps), Reviewer (anthropic/claude-sonnet-5). SoHoAI subagents operate under flat-rate pricing (marginal cost = $0); Anthropic tiers (Brain, Reviewer) are per-token pricing.

Brain's tier dominance is what remains **after** prompt caching has already taken ~86% off Brain's bill — the proportions in the table are post-cache. Three multipliers stack to keep Brain on top: **model rate** (Brain pays per-token Anthropic pricing; subagents run on SoHoAI flat-rate), **context size** (Brain re-sends the whole session every turn; subagents get a fresh, scoped prompt), and **turn count** (Brain runs every user message + every dispatch round-trip; subagents are one-shot). Caching only attacks the first multiplier. To shift the proportions further: trim context (`/compact`, smaller inlined artifacts) or downgrade the Brain model.

The `--tier` flag on `telemetry-report.sh` reads per-session `telemetry.json` files (located via the `session_dir` field in the global log) to produce a per-tier breakdown for each session, then a cumulative totals table across all sessions — the primary tool for answering "which tier is driving my costs overall?".

**Sample `--tier` output:**

> Example output below is from pre-v7.3.5 (Brain on Kimi K2.7, Reviewer on Kimi K2.7). Current assignments (v8.4.4+): Brain = anthropic/claude-opus-5-5, Reviewer = anthropic/claude-sonnet-5-5, Actor (heavy) = sohoai/glm-5.3.

```
  2026-05-20  brain   560s  outcome=pass  total=~$0.02
    Tier         Model                        Tokens   %tok      Cost   %cost
    -----------------------------------------------------------------------
    brain        sohoai/kimi-k2.7    1,322,163  68.5%  ~$0.0200 100.0%
    planner      sohoai/glm-5.1         92,598   4.8%  ~$0.0000   0.0%
    actor        sohoai/qwen3-coder-next 425,531  22.0%  ~$0.0000   0.0%
    reviewer     sohoai/kimi-k2.7       89,658   4.6%  ~$0.0000   0.0%
    -----------------------------------------------------------------------
    TOTAL                                 1,929,950          ~$0.0200

--- Cumulative totals (3 session(s)) ---
  Tier         Model                        Tokens   %tok        Cost   %cost
  --------------------------------------------------------------------------
  brain        sohoai/kimi-k2.7    2,009,402  69.3%    ~$0.0600 100.0%
  planner      sohoai/glm-5.1         92,598   3.2%    ~$0.0000   0.0%
  actor        sohoai/qwen3-coder-next 709,827  24.5%    ~$0.0000   0.0%
  reviewer     sohoai/kimi-k2.7       89,658   3.1%    ~$0.0000   0.0%
  --------------------------------------------------------------------------
  TOTAL                                 2,901,485          ~$0.0600
```

### Rate sources and verification

Model costs are centralized in `scripts/model-rates.yaml` (v7.3.5+), keyed by provider-qualified model IDs (e.g., `"anthropic/claude-opus-5-5"`, `"sohoai/glm-5.3"`). Anthropic rates are derived from public pricing (https://www.anthropic.com/pricing/claude) and verified quarterly. SoHoAI models run on flat-rate subscription ($0 marginal cost). Cache write costs are **TTL-parameterised** — separate tiers for 5-minute (ephemeral, default) and 1-hour (extended, commented out) cache retention.

Per-tier cost validation is performed by `scripts/verify-cost-rates.py` (v7.3.5+), integrated as Check D in `smoke-test.sh`. It detects rate drift > 1% between stored session costs (from OC's SQLite) and rate-based calculation (from `model-rates.yaml`). See `docs/Stage7-3-5--token-accounting-for-hybrid-orchestra.md §Cache TTL parameterisation` for details on the TTL model.

**Decision gates** (see `TODO.md §0` for thresholds and sample-size requirements):

1. **Researcher agent** — implement only if `Explore` dispatches account for > 15% of session cost.
2. **Planner model** — downgrade to a cheaper model only if `planner_replans` rate is low and Planner cost fraction is measurable.
3. **1-hour TTL caching** — activate per-tier when TTL-miss rate exceeds 33%.
4. **Reviewer skip** — only if FIX-verdict rate drops below 10% over ≥ 50 sessions (quality risk).
5. **Opus vs Sonnet for Brain** — compare `regret_flag` rate at different model tiers once sufficient data exists.

---

## Multi-model routing (SoHoAI graduated rollout)

### Rationale: from marginal cost to flat-rate pricing

Prior to May 2026, multi-model routing in the orchestra was rejected based on a per-token marginal cost model: switching from Sonnet to a cheaper tier would save money linearly. The analysis assumed all cost differences flowed to the operator. Under that assumption, tiering complexity was not justified.

Ollama Cloud Pro changed the equation: it operates on a **flat-rate subscription model** rather than per-token billing. This means the marginal cost of a Planner replan or an Actor redo is now zero (within the subscription cap), while the **quality risk** of using an untested model remains real. The decision matrix inverted: we now optimize for **quality and capability per subscription dollar**, not token efficiency.

Reference: [Design history & amendments](design-history.md) §Amendment 2026-05-10 — this section documents the decision; see `design-history.md` for the historical context.

### Model assignments and tier annotations

| Role | Model | Trigger |
|---|---|---|
| Planner (normal) | `sohoai/minimax-m3` | all inputs |
| Actor (default) | `sohoai/glm-5.3-flash` | all steps unless marked heavy |
| Actor (heavy) | `sohoai/glm-5.3` | `[tier — heavy]` annotation in PLAN.md step |
| Reviewer | `anthropic/claude-sonnet-5-5` | all reviews (v7.3.5+; enables per-tier cost tracking; Sonnet 5 since v8.4.4) |

**Brain** is recommended on Anthropic Opus 5.5 (advisory only — any model permitted; see §Model requirements above). `/duo` is unconstrained and recommends `anthropic/claude-sonnet-5-5` (advisory only); any model works for `/duo`.

### Step-level tier annotations

Plan steps may be tagged with optional `[tier — …]` annotations (em-dash U+2014 as separator) to override tier defaults:

- `[tier — default]` — use default tier (GLM-5.3-Flash for Actor). Usually omitted.
- `[tier — heavy]` — use heavy tier (GLM-5.3 for Actor; Sonnet stays for Reviewer). Used for complex multi-file refactors, architectural changes, or security-sensitive code.

Format: annotation appears on the same line as the step heading (e.g., `### 5. Refactor X [tier — heavy]`). Brain's PLAN parser confirms the annotation exists before dispatching the heavy-tier subagent; if malformed or missing, the step runs at default tier.

**Why em-dash, not colon-space:** the legacy form `[tier: heavy]` was a YAML flow-context trap when it appeared in an unquoted agent-frontmatter scalar (e.g. `description:` field). OpenCode's `git_worktree` agent-resolution path is strict about that parse error and silently nulls the affected fields (`model`, `description`, `tools`), causing the subagent to fall back to the parent session's model. See § "Known platform issues" below for the full case study. Em-dash sidesteps the issue and renders identically in plain prose.

### Alias stability contract

OpenCode's SoHoAI provider exposes models as `sohoai/<key>` (e.g. `sohoai/minimax-m3`, `sohoai/glm-5.3-flash`, `sohoai/glm-5.3`) per the `provider.sohoai.models` block in `~/.config/opencode/opencode.json`. These keys are **stable across deployments** within the SoHoAI domain (as of 2026-05-11, per handoff §1). If the upstream routing changes (e.g., DeepSeek → Claude 3.7), SoHoAI commits to rotating the proxy entry, not swapping backends silently. Updates will be documented in the design-history.md amendment chain.

Without this contract, cost + quality tracking would drift silently between deployments.

### Reviewer is now Claude Sonnet (v7.3.5+, Sonnet 5 since v8.4.4)

Starting in v7.3.5, Reviewer operates on Anthropic Sonnet to enable per-tier cost tracking and marginal-attribution for hybrid-orchestra sessions. Prior versions used `sohoai/kimi-k2.7` (flat-rate SoHoAI). Rationale for revert to Anthropic:
- **Per-tier accounting**: Reviewer cost is now separately tracked and attributed in telemetry (see `docs/Stage7-3-5--token-accounting-for-hybrid-orchestra.md §Marginal-attribution methodology`).
- **Quality**: Sonnet provides consistent code review capability and enables accurate comparison across `/brain` (orchestrated) and `/duo` (interactive) workflows.
- **Cost visibility**: moving to Anthropic per-token pricing for Reviewer allows the operator to make informed tier-selection decisions and measure the review loop's ROI.

The model within the Sonnet tier has moved forward as Anthropic released new generations: `anthropic/claude-sonnet-4-6` at the original v7.3.5 cutover, `anthropic/claude-sonnet-5` as of v8.4.4 (this update). Researcher-deep tracks the same tier and moved on the same schedule.

### Cross-reference

- Agents table (this document, §How the workflow works): file paths and role descriptions.
- design-history.md §Amendment 2026-05-10: historical context, operator caveats, deferred follow-ups.
- TODO.md §10b–10f: deferred items (GLM-5.1 second-pass, 429 fallback, PLAN schema validator, 30 KB threshold automation, max_tokens knob).
- Handoff §1: SoHoAI alias stability contract.
- Handoff §3: max_tokens ≥ 500 requirement for reasoning models.

---

## Anthropic tier profile and CC-parity orchestra (v8.9.0)

v8.9.0 ports the claude-orchestra (Claude Code) safety behaviours to OpenCode v2 and adds a deploy-selectable Anthropic tier profile. Everything here is live on OpenCode 2.4.3 (the Mac desktop server) unless marked otherwise. Evidence: `docs/Stage8--Changelog.md` v8.9.0 and the Phase 0 / live-verification notes kept in the orchestra session directory.

### Tier profiles

- **Where.** `config/orchestra-tiers.yaml` has a top-level `profiles:` map. `default` is the SoHoAI-first assignment and is unchanged. `anthropic` routes planner, reviewer and researcher-deep to `amazon-bedrock-eu/eu.anthropic.claude-sonnet-5-5`, actor and researcher to `…claude-haiku-5-5`, and recommends Brain on `…claude-opus-5-5` with `enforcement: hard`. Actor-heavy is not used under this profile.
- **Selection.** `config/oconona-config.yaml` carries `active_profile: default | anthropic` in the repo copy. `./deploy.sh --tiers <name>` writes that key into the DEPLOYED copy under `~/.config/opencode/orchestra/` only. A plain `./deploy.sh` resets the deployed copy to `default`, which is the rollback path.
- **Mechanism (Option A).** The commands read the active profile's tier map at Setup (`scripts/session-setup.sh` emits `profile=` and `tier_<name>=` lines) and pass the model as a runtime `model:` override on every `subagent` dispatch. `agents/*.md` are never edited per profile. Under `anthropic`, `[tier — heavy]` is ignored and every Actor step runs on the Actor tier model.
- **Known consequence (operator decision: keep).** A `subagent` call that omits `model:` under the `anthropic` profile falls back to the agent frontmatter default (`sohoai/glm-5.3-flash` for actor), which is unreachable on the Mac, so the call fails loudly. This was observed once in live testing (an ad hoc subagent without `model:`). It is accepted, not silently worked around.
- **Audit.** `scripts/check-tiers.py --profile <name>`. Frontmatter equality with `agents/*.md` applies to `default` only. For `anthropic`, the script hard-fails on a missing rate, context-window entry or `amazon-bedrock-eu` provider model. `deploy.sh` audits the profile being deployed, so `--tiers anthropic` does not fail on SoHoAI-only checks.
- **Pricing assumption.** `scripts/model-rates.yaml` (Bedrock EU block, around line 186) assumes Bedrock EU list prices equal the direct Anthropic list prices. This is unverified against an EU invoice. Revisit if the operator's bill differs.
- **Default-profile checks on other hosts.** On a host whose `opencode.json` has no SoHoAI or direct-Anthropic provider entries (this Mac's live file uses the `providers{}` shape), the `default` audit hard-fails. This predates v8.9.0. It does not affect `--tiers anthropic`.

### Model gates

| Profile | `/brain` | `/duo` |
|---|---|---|
| `default` | Advisory (unchanged) | Advisory |
| `anthropic` | **Hard gate** in `session-setup.sh` (`MODEL_GATE`): Opus 5+ passes; Sonnet 5+ passes with an `ADVISORY:` line; anything else, or an unresolvable model, prints `SETUP_FAILED` and creates nothing | Advisory (Sonnet 5 recommended, not enforced) |

The gate accepts both spellings: `anthropic/claude-<family>-<N>` and `amazon-bedrock*/(eu.|us.|au.|global.)anthropic.claude-<family>-<N>`. It is read-only and runs before any session directory, sidecar or inflight marker is created, so a gate failure leaves no state. The empty-tier check (`tier_*` empty under `anthropic`) runs first and fails the same way.

### Session setup and LIVE / STALE

`scripts/session-setup.sh <brain|duo> '<title>'` replaces the inline Setup bash that `brain.md` and `duo-plan.md` each carried. Its order is: session id and live model (read-only), tier profile (read-only), preflight gates, detection, creation.

Output is one of:

- `LIVE: <session_dir>` / `STALE: <session_dir>`, one line per unfinished `/brain` or `/duo` session of THIS project (its `.project-dir` matches). Nothing is created or cleaned up. The command asks the operator (question tool): STALE offers finalisation through `orchestra-cleanup.sh <dir> abandoned` and then a re-run. LIVE offers a worktree or abort.
- `SETUP_OK` followed by `session_dir`, `retention_days` and the profile and tier lines.
- `SETUP_FAILED: <message>` for a gate or invariant failure.

**Liveness rule** (`scripts/lib/liveness.sh`, `orchestra_classify_marker`). The signal is the OC session row in `~/.local/share/opencode/opencode.db`, read through `scripts/oc-db.py session-state <id>`. Columns used: `time_busy` (a run started), `time_idle` plus `idle_outcome` (`succeeded`, `failed` or `interrupted`; the run ended), `time_archived` (archived or deleted), and `time_updated`.

- LIVE: the row is RUNNING (busy and not idle), at any age. Or it is IDLE or UNKNOWN (pre-state-column database) and `time_updated` is within 30 minutes (`SESSION_STALE_WINDOW_MS`). Or the session cannot be inspected at all (DB missing or locked, schema error, interpreter absent).
- STALE: no `.oc-session-id`, row MISSING from a readable DB, row ARCHIVED, or IDLE or UNKNOWN beyond the window.

An unreadable DB is LIVE, never STALE: the operator is never offered finalisation of a session that could not be inspected.

This is **weaker than the Claude Code PID check** for idle sessions. A Brain session waiting between turns looks IDLE, so it becomes STALE after 30 minutes of inactivity even if the operator is still at the terminal. The check is therefore a prompt, not proof. The question gate is the backstop.

### CC-parity mapping

| claude-orchestra (Claude Code) | oconona (OpenCode v2) | Notes |
|---|---|---|
| `AskUserQuestion` | `question` tool (`questions[]{question, header, options[{label, description}], multiple}`) | Rendered by octmux as QuestionModal. Live: PASS (LIVE1 P-question). |
| `ExitPlanMode` (plan approval) | `question` gate: Approve / Revise / Abandon in `brain.md` (Phase 1); `/duo-act` is its own approval; plus the plugin edit guard | Plan approval is a gate, not a permission mode. |
| `EnterWorktree` / `ExitWorktree` | `orchestra_enter_worktree` / `orchestra_exit_worktree` plugin tools, both via `session.move` | Enter writes the sidecars. Exit accepts `action: "keep"` only and never deletes. Enter is refused for subagents. |
| `settings.json` hooks | Plugin hooks in `plugins/oconona.js`: `tool.execute.before` (edit guard), `tool.execute.after` (badge publish on completed shell calls), event subscription (orphan events) | OpenCode has no settings hooks for this. |
| `Task` (subagent dispatch) | `subagent` tool with `agent:` and a `model:` override | See Tier profiles. |

### Worktree isolation and merge

**Flow.** `setup` finds a LIVE session of this project. The operator picks Worktree (or Abort). Then:

1. `scripts/orchestra-worktree-create.sh <brain|duo>` runs from the MAIN checkout. Worktrees live at `<project>/.opencode/worktrees/<name>` on a new branch created at main HEAD. It warns (but does not refuse) when main has uncommitted changes; those changes are NOT in the worktree.
2. `session-setup.sh` runs again with `OPENCODE_PROJECT_DIR` set to the worktree.
3. `orchestra_enter_worktree {path}` moves the session into the worktree (`session.move`) and writes the sidecars.

**Sidecars** (in the global session dir; written by the enter tool; read by the merge script):

- `.worktree-path`: REQUIRED. The linked worktree. Without it the merge refuses (`MERGE_FAILED`).
- `.worktree-branch`: optional. Must equal the worktree's current branch.
- `.main-checkout`: optional. Must equal the root derived from the worktree's git common dir.

**Merge.** At cleanup, the command runs a dirty-main pre-check before offering the merge: `git -C <main> status --porcelain -- . ':(exclude).opencode/worktrees'`. Then, on an explicit Yes, `scripts/orchestra-worktree-merge.sh <session_dir>` commits the worktree, then merges. Outcomes, by first line:

- `MERGED:` (exit 0). Main has the merge commit.
- `REFUSED_DIRTY:` (exit 2). Main has uncommitted changes. Nothing changed.
- `CONFLICT_ABORTED:` (exit 3). The merge is aborted and main restored.
- `MERGE_FAILED:` for a missing or inconsistent sidecar or a non-linked worktree.

The script never uses `--force` or `-D`. Keep and remove are separate operator decisions; a worktree and its branch are kept after any non-MERGED outcome.

**Known merge gotcha.** A worktree branch that tracks generated files (here `__pycache__/*.pyc`) conflicts with main, and the merge aborts with `CONFLICT_ABORTED`. Fix it in the worktree first: untrack the files and take main's `.gitignore`, then re-run the merge. This was hit in live E2E (`E2E.md`, B-merge retry).

**Live status.** The worktree flow ran end to end in the live E2E (Scenario B, octmux): create, enter, Actor edit in the worktree only, merge refused as dirty, then `MERGED` after the fix above. `orchestra_exit_worktree` was not separately exercised live.

### Plugin edit guard

`plugins/oconona.js`, `tool.execute.before`. While `.brain-inflight` or `.duo-inflight` exists in the session dir whose `.oc-session-id` matches the calling session:

- The TOP-LEVEL session may not change project files with `edit`, `write`, `patch`, `apply_patch` or `multiedit`.
- Writes whose target resolves inside that session dir (`RESEARCH.md`, `PLAN.md`, `TASKS.json`, `review-comments.md`, `.outcome`, and so on) are allowed. Symlinks are resolved.
- Subagent sessions (a `parentID` is set) are never blocked. This is how Actor and Reviewer keep working.
- `bash` is NOT blocked. It cannot be policed by name, and the CC guard does not block it either.
- Any internal error fails OPEN and is logged. A patch whose target list cannot be read is denied.

**Live behaviour (verified, OC 2.4.3).** The denial is visible to the model as a tool error, and the turn continues. The denial text is `oconona: /brain|/duo is active — …`, not a literal token. Scenario C of the E2E (guard during `/brain`) was skipped; the guard was verified with LIVE1 P1 instead.

### Orphan events and check-orphans

- **Orphan events (best effort).** Subscribed at plugin load. `session.deleted`, `session.execution.failed` and `session.execution.interrupted` for a session that owns an inflight marker are appended as one line each to `<session dir>/.orphan-events`. Nothing is cleaned up automatically. The subscription's iterable shape was not confirmed live; treat the file as best-effort evidence.
- **`scripts/check-orphans.sh`** (bash 3.2, port of the CC check). It has one leg: a filesystem walk for `bfs` and `find` processes. The CC `shell-snapshots` leg was DROPPED: the OC shell tool sets `OPENCODE_SESSION_ID` in each command's environment, but macOS `ps -E` shows environments only for non-Apple binaries, so the marker is invisible for `sleep`, `bash` and `find`. It can be re-added when a process-tree check from the `opencode-cli serve` pid is verified.

### Cleanup

`scripts/orchestra-cleanup.sh` has two forms:

- `orchestra-cleanup.sh <session_dir> <outcome>`: the command is detected from the inflight marker, or from the `.command` sidecar when the marker is already gone. If both markers exist, it refuses.
- `orchestra-cleanup.sh <session_dir> <command> <outcome>`: the legacy explicit form. Still supported.

When `.worktree-path` exists, cleanup first writes `worktree-final.diff` (`git diff HEAD` of the worktree plus untracked files). Failures go to `.cleanup-error` and never stop the cleanup. The worktree sidecars are never changed here.

Caveat: a re-run of the 2-arg form re-summarises the live OC session in `.oc-session-id`, so telemetry counts later dispatches in that session too. This is expected for an OC-DB-sourced summary.

### Session-dir files added in v8.9.0

`.command`, `.orphan-events`, `.worktree-path`, `.worktree-branch`, `.main-checkout`, `worktree-final.diff`, `.cleanup-error`, `.cleanup-in-progress`. See `docs/oconona--provider-contract-details.md`.

### Live verification (OC 2.4.3, Mac, anthropic profile)

- **Primitives (Phase 0, read-only).** `question`, `session.move`, the worktree API, `subagent` with `model:`, the five `session.execution.*` and `session.deleted` events, and the Bedrock EU Anthropic 5.5 entries all present in the live server.
- **Deploy.** `./deploy.sh --tiers anthropic` deployed and the OC service restarted cleanly (the port is unchanged).
- **Verified live.** The question tool; the guard denial with the turn continuing; `/brain` end to end (setup, planner, plan approval, actor, reviewer PASS, telemetry, badge clears); the worktree flow through the merge (after the fix above).
- **Not verified live.** Subagent rows appearing under the badge. The Actor finished too fast to observe in most runs, and in the rows run (51 captures) the subagent row never rendered, although the start and end events were received. This is an octmux rendering issue, tracked in octmux `docs/TODO.md` (entry 2026-12-01--12-00). Descendant permission prompts were not seen.

### Rollback

Back up before any change. The backup from this release, `/tmp/oc-config-backup-20261130T205338Z`, is in `/tmp` and will not survive a reboot.

- **Revert the tier profile only.** `./deploy.sh --tiers default`, then restart the OC service. Note: on this Mac the default profile's models (SoHoAI, direct-Anthropic) are not available, so default-profile subagents will fail. Use this only on a host where they are.
- **Full removal.** Stop octmux sessions first. Copy `~/.config/opencode/orchestra/sessions` somewhere safe if you want the session history. Then remove the deployed files and restart the server:

  ```
  rm -rf ~/.config/opencode/{agents,commands,scripts,plugins,orchestra}
  rm -f ~/.config/opencode/AGENTS.md   # deploy.sh creates it empty when absent, then injects the orchestra-guard block
  "$HOME/Library/Application Support/ai.opencode.desktop/cli/2.4.3-arm64/opencode-cli" service restart
  ```

  The `rm -rf` line deletes the orchestra session directories (PLAN.md, TASKS.json, telemetry.json). Take that copy first.
- **Session history caveat.** OpenCode's own session database (`~/.local/share/opencode/opencode.db`) is not touched by any of the above. Old sessions keep their parent and child records, and removing the plugin does not remove them. Pruning them is a separate, manual step.

### Known issues

- **Subagent rows not rendered under the octmux badge** (see Live verification). Tracked in octmux `docs/TODO.md`.
- **`preflight-sohoai.sh` is referenced but never invoked.** `commands/brain.md` Prerequisites #4 says it runs during Setup. The script exists in the repo (`scripts/preflight-sohoai.sh`), but `deploy.sh` does not ship it and no command calls it, so the deployed tree lacks it. Pre-existing. It is advisory, so it does not block; the reference should be removed or the script wired in.
- **Descendant permission prompts** were not observed in the live runs. Not verified.

## Known platform issues

This section documents OpenCode platform behaviours that have caused real regressions in oconona deployments, with the workarounds we ship. These are NOT bugs we own — they are properties of the OC daemon we run against — but they have shaped our defensive posture (`deploy.sh` H1 lint, em-dash tier convention, etc.). Capture them here so future maintainers can recognise the symptoms quickly.

### KP-1 — Silent agent-frontmatter parse failure (`model: null` fallback)

**Symptom.** A subagent dispatched via the `Task` tool silently runs on the parent session's model instead of the model declared in its `agents/<name>.md` frontmatter. The status line shows the wrong model. The provider gateway logs zero calls for the configured backend. The OC `/agent` HTTP endpoint reports the agent with `"model": null`, `"description": null`, and a truncated `permission` list (no `Read`/`Edit`/`Write`/`Bash` entries from the frontmatter `tools:` block).

**Root cause.** OpenCode catches YAML parse exceptions when loading agent frontmatter and proceeds with the offending fields set to `null` — no warning, no log. When dispatch resolves `model: null`, OC falls back to the parent session's model. The most common trigger is an unquoted `[key: value]` substring inside a plain YAML scalar: the `[` opens a flow context and the subsequent `: ` is interpreted as a mapping-value separator within that flow. Both PyYAML and js-yaml throw `ScannerError: mapping values are not allowed here`.

**The v8.4.0 case.** The substring `[tier: heavy]` lived in `agents/actor-heavy.md`'s `description:` field from the bootstrap commit on 2026-05-20 — latent for 19 days. It manifested only when a `[tier — heavy]` step was actually dispatched AND the session ran from a `project_directory` of type `git_worktree`. The same poison was silently tolerated on `project_directory.type='main'`. See KP-2 for the directory-type divergence.

**Mitigations shipped.**
- `agents/actor-heavy.md` line 3 description double-quoted and `[tier: heavy]` rephrased (v8.4.0 commit `ad15404`).
- Repo-wide em-dash convention for tier tags: `[tier — heavy]` instead of `[tier: heavy]` everywhere (v8.4.1). Em-dash is YAML-safe in any context.
- `deploy.sh` § H1 — pre-deploy YAML frontmatter lint with PyYAML; `die`s on parse exception or any null field in `name`/`description`/`model`/`tools` (v8.4.0).
- `deploy.sh` § H2 — post-restart `/agent` endpoint polling (v8.4.0). Currently noisy: it iterates all agents in the response and warns on built-in OC agents that legitimately have `model: null` (`build`, `compaction`, `summary`, `title`, `explore`, `general`, `plan`). Treated as cosmetic — the H1 lint is the load-bearing check.

**Author-time discipline.** No unquoted `[key: value]` substrings in agent-frontmatter scalars. Prefer the em-dash form for tag-like syntax. Quote the whole scalar if uncertain.

### KP-2 — `main` vs `git_worktree` project_directory divergence

**Symptom.** Identical OC daemon, identical deployed `agents/*.md` files, identical session content. A subagent dispatched from a `project_directory.type='main'` working tree resolves correctly; the same subagent dispatched from a `project_directory.type='git_worktree'` working tree falls back to the parent model (i.e. exhibits KP-1).

**Root cause (empirical, not source-confirmed).** OC's agent-resolution code path differs by `project_directory.type`. The `main` path is lax about YAML parse errors in agent frontmatter; the `git_worktree` path is strict and silently nulls the affected fields. The exact divergence in OC's TypeScript source has not been read; we accepted the empirical observation (100% correlation across 10+ historical sessions in `~/.local/share/opencode/opencode.db`) and made the application-layer fix in KP-1 instead.

**Trigger event.** OC auto-registers a new `project_directory` row of type `git_worktree` the first time a session is opened in a git worktree subdir of an already-registered `main` project. Inspect via `sqlite3 ~/.local/share/opencode/opencode.db "SELECT * FROM project_directory;"`. The flip happens silently at session creation, no operator action required.

**Mitigation.** The em-dash convention + H1 lint (see KP-1) make user-authored frontmatter robust regardless of which OC code path is taken. We do not try to patch around the divergence itself.

### KP-3 — `FailedToOpenSocket` to SoHoAI while `curl` works (macOS Local Network privacy)

**Symptom.** Subagents on `sohoai/*` (e.g. Planner `sohoai/minimax-m3`) fail instantly (6–82 ms) with `provider.transport: FailedToOpenSocket: Was there a typo in the url or port?`, while `curl http://192.168.1.93:8000/proxy/v1/models` from the same shell returns 200. Not model-specific (`glm-5.3-flash` fails identically); not a timeout.

**Root cause (partly confirmed).** Bun's label hides the real errno, `EHOSTUNREACH`. Node, Python (even `/usr/bin/python3`) and Bun all fail with EHOSTUNREACH/"No route to host" to every LAN host (192.168.1.93 proxy, 192.168.1.95 NucBox), while `curl` and `nc` succeed and anything run as root over ssh succeeds. That is the macOS Local Network privacy signature (enforced per *responsible process*; verify with `ssh root@<host> launchctl procinfo <pid>` → `responsible path`). A server started over ssh has `sshd-keygen-wrapper` as responsible process and no grant. **However**, shells whose responsible process is iTerm2 (including the tmux server) also fail while iTerm2 shows Local Network enabled — i.e. the grant can be present in System Settings yet not honored (stale after an OS/app update or toggled while running). A passing launch-context check is therefore necessary but not sufficient: always run the Bun probe.

**Mitigations.**
- `scripts/preflight-sohoai.sh` — Bun-based probe (curl is not representative); advisory hook in `/brain` and `/duo-plan` Prerequisites.
- Start `opencode serve --service` from a responsible process that holds a *working* grant (iTerm2/OpenCode.app; not ssh). If the probe still fails there, toggle iTerm2 off/on under Privacy & Security → Local Network and quit/relaunch iTerm2. A restart is password-safe: the service password is persisted in `~/.config/opencode/service.json` (mtime unchanged across restarts) and octmux's `oc-*.password` mirrors it — back up `service.json` before restarting anyway.
- Fallback for ssh/tmux-launched servers: loopback relay (root LaunchDaemon `127.0.0.1:18000 → 192.168.1.93:8000`) and a per-machine `sohoai.options.baseURL` override. Avoid port 8000 on loopback (opencode v2 auto-probes it as vLLM).

### KP-4 — Anthropic reasoning renders empty in octmux's thinking pane (`thinking.display` defaults to `omitted`)

**Symptom.** Anthropic models (e.g. `claude-opus-5`, `claude-opus-5-5`, `claude-sonnet-5-5`, `claude-haiku-5-5`) produce reasoning, but the octmux thinking pane is empty. In `~/.local/share/opencode/opencode.db`, `session_message` rows with `type = 'reasoning'` exist but have `text = ""`.

**Root cause.** Anthropic's API defaults `thinking.display` to `"omitted"`, so reasoning blocks come back without text. OpenCode v2.0.28 forwards the setting unchanged from `provider.anthropic.options.thinking`; it does not supply a summarised default of its own.

**Fix.** Set the provider-level option in `~/.config/opencode/opencode.json` (JSONC):

```jsonc
"provider": { "anthropic": { "options": {
  "thinking": { "type": "adaptive", "display": "summarized" }
} } }
```

Required on both hosts (Linux and macOS); see the v8.8.0 changelog entry for the rollout.

**Detection.** `deploy.sh` §6b reads `opencode.json`, strips JSONC comments, and checks `provider.anthropic.options.thinking.display`. A missing key or an unparseable file is a `warn`, not a `die`: the deploy still completes, and the warning points here.

**Model-compatibility caution.** The provider-level `adaptive`/`summarized` setting is not supported by every Anthropic model. Pre-4.6 models (e.g. `claude-haiku-4-5`) return a 400 under it. v8.8.0 removes `claude-haiku-4-5` from both hosts' `opencode.json` (whitelist, `provider.anthropic.models`, and `provider.sohoai.models`). Do not re-add a pre-4.6 Anthropic model under the `anthropic` provider without a per-model override `thinking: {"type": "disabled"}`.

**Config-key and catalogue notes (OpenCode v2).**
- v2 ignores provider `whitelist`/`blacklist` (legacy v1 keys, dropped during normalization: `opencode` core `src/config/normalize.ts:53,570-572`). They are inert; do not rely on them to hide models.
- Removing a model from `opencode.json` does not hide a models.dev catalogue model (`models-dev.ts:245` enables all of them). To hide one, set per-model `"status": "deprecated"` (v1 `provider` block shape, `migrate.ts:241`) or `"disabled": true` (v2 `providers` shape).
- `Model.small` prefers the newest-released model in a family (`model.ts:222-224`), so with `claude-haiku-5-5` present the built-in `claude-haiku-4-5` is not auto-selected. Choosing it by hand returns a 400 under the provider-level adaptive thinking setting. Operator-accepted (2026-10-14 addendum).

**Verifying the fix.** In `octmux --multi-window`, send an Anthropic model (e.g. Opus 5.5) a plain task that needs reasoning, such as: "A clock gains 3 minutes every hour. It was set correctly at 08:00 on Monday. On Tuesday, when the clock first shows 14:00, what is the real time?" (answer 12:34). Watch the thinking window, or check `session_message` reasoning parts for non-empty text.
- Do **not** word the prompt as a request to capture, extract or display the model's thinking. Anthropic's `reasoning_extraction` refusal classifier (active on Fable 5.1, Opus 5.5 and Opus 5) declines such meta-prompts. On 2026-10-14 all three refused one, which looked like a fix failure but was not.
- Adaptive thinking may legitimately skip thinking on easy prompts. Zero reasoning parts (as opposed to reasoning parts with empty text) is therefore inconclusive, not a regression. Seen with Sonnet 5.5 on 2026-10-14.
- Mechanism: OpenCode maps `@ai-sdk/anthropic` to its native Anthropic protocol (`core/src/aisdk-native.ts:62` → `packages/ai/src/protocols/anthropic-messages.ts`). Named variants already send display `"summarized"` (`core/src/variant.ts:29`), but the default variant sends no thinking param. That is why the provider-level setting is needed.

---

## Agent permission model (v2)

Subagents are declared with native v2 frontmatter keys in `agents/*.md`: `description`, `model`, `mode: subagent`, `permissions`. `name` and `tools:` are not native keys; the agent id comes from the filename. Source references below are to the OpenCode v2.0.28 tag (`026b106bc5`), paths under `packages/`.

- **`mode: subagent` is required.** The `subagent` tool refuses any agent whose resolved mode is `primary` ("Agent X cannot run as a subagent", `core/src/tool/plugin/subagent.ts:136-137`). A file containing any non-native key is decoded by the legacy v1 path, which defaults `mode` to `primary` (`core/src/config/plugin/agent.ts:186`). Before v8.7.0 all six agents were in that state, so `/brain` could not dispatch a single subagent on v2. `deploy.sh` §0b lint rejects a missing `mode: subagent`, and the §12 post-restart check asserts it for every user agent.
- **Rules are an array of `{action, resource, effect}`**, with `effect` one of `allow`, `deny` or `ask`. Evaluation is **last match wins**, after an implicit `*:* allow` baseline (`core/src/permission.ts:87-96`). A leading `"*"` deny closes everything, and later allow rules re-open specific actions. Quote `"*"` in YAML; a bare `*` is a YAML alias indicator.
- **`external_directory`** gates reads and edits outside the project directory (`core/src/file-access.ts:93-123`). Session-dir files live under `~/.config/opencode/orchestra/`, outside the repo, so agents that read them need an explicit `external_directory` allow.
- **`ask`** prompts the operator instead of denying outright.

Per-agent rule sets (v8.7.0):

| Agent | Allowed actions | Other rules |
|---|---|---|
| Planner | read, grep, glob, webfetch | deny `*`; `read` on `*.env` and `*.env.*` asks; `*.env.example` allowed; deny `subagent`; `external_directory` allow |
| Reviewer | read, grep, glob, shell | deny `*`; `shell` on `git commit*` and `git push*` **asks**; env reads ask; deny `subagent`; `external_directory` allow |
| Researcher, Researcher-deep | read, grep, glob, shell, webfetch, websearch | deny `*`; env reads ask; deny `subagent`; `external_directory` allow |
| Actor, Actor-heavy | all (implicit allow) | deny `subagent` only (no recursion) |

Notes:
- The `shell` permission matches the parsed command text, so the `git commit*` and `git push*` globs match command strings.
- **Unverified:** how an `ask` effect behaves in a non-interactive subagent dispatch. Low severity, since these agents rarely read `.env` files.

**Behaviour change, stated plainly.** Before v8.7.0, Planner, Reviewer, Researcher and Researcher-deep were never read-only. Their `tools:` declarations used Claude-Code names (`Read`, `Edit`, `Bash`, ...). OpenCode does not case-fold permission names and matches them case-sensitively (`core/src/v1/config/permission.ts:11-17`, `util/wildcard.ts:13`). Those rules matched nothing, so effective access was the default `*:* allow`, on v1 and v2 alike. v8.7.0 enforces the rule sets above. Reviewer's git rules are the one intended restriction on a write-capable action, and they prompt rather than block.

## Service unit and platforms

- **Linux (this host).** User unit `opencode-v2-server.service` (`~/.config/systemd/user/`). ExecStart is `%h/.opencode/bin/opencode serve --port ${OPENCODE_PORT} --hostname 0.0.0.0`, with `OPENCODE_PORT` defaulting to 4096. `EnvironmentFile=-%h/.config/opencode/opencode-server.env` supplies `OPENCODE_SERVER_PASSWORD`. The former unit `opencode-server.service` is retired. `deploy.sh` reads the password and port from that env file for the §12 check, using `grep` and never `source`.
- **macOS (desktop app).** There is no systemd or launchd unit. The server is the OpenCode desktop app's bundled CLI, `~/Library/Application Support/ai.opencode.desktop/cli/<version>/opencode-cli serve --service`. It is restartable with the scriptable `~/.local/bin/opencode service restart`, and `opencode service status` reports the listening address (e.g. `http://0.0.0.0:49374`). A restart drops any octmux session attached to the server. The password is in `~/.config/opencode/service.json` (key `password`). `deploy.sh` §12 still skips the live agent check on macOS because it does not read the port from there; that skip is a candidate for revisiting. `deploy.sh` §11 does not restart the macOS server, so the operator runs `~/.local/bin/opencode service restart` after a deploy. On macOS `~/.config/opencode` is a local directory, not NFS.
- **Python venv, per platform.** Linux uses `~/Gin-AI/.Gin-AI-python-3.12`; macOS uses `~/.python-3.12`. Scripts and commands select the path with `uname -s`.
- **Auth.** v2 always requires HTTP Basic auth (user `opencode`), with no localhost exemption. Credentials are never placed on argv: `deploy.sh` writes a `curl -K` config file (mode 0600), removed on exit.

## v1/v2 API and octmux co-location

- **Session id.** On v2 the `shell` tool exports `OPENCODE_SESSION_ID` (`core/src/tool/plugin/shell.ts:213-216`). Commands prefer it. The v1 `curl localhost:${OPENCODE_PORT}/session` lookup remains only as a fallback for when the variable is unset.
- **Telemetry DB.** `scripts/oc-db.py` and `scripts/native-session-report.py` read table `session_v2`, falling back to legacy `session`. Model is parsed from v2's JSON shape `{id, providerID, variant}`. The `/brain` live-model advisory reads `session_v2.model` for the session id.
- **Post-restart verification.** `deploy.sh` §12 calls authenticated `GET /api/agent`. The v1 unauthenticated `/agent` call was removed.
- **v1 limitations.** v1 has no metadata badge, and the plugin is not loaded on v1. v1 keeps the sidecars and the legacy fallbacks above; otherwise v1 is unsupported.
- **Dispatch wording.** `Task` tool and `subagent_type` references in this document describe v1. v2 uses `subagent` with `agent: <name>`.
- **octmux co-location (closed).** octmux (API-only client since 15.4 `4962c17`, amended 15.4.1 `fe6c7a5`) reads no files under `~/.config/opencode`. On v2 it reads only `metadata.orchestra` on the harness session and ignores sessions with a `parentID` (octmux repo: `src/backend/v2-orchestra.ts:64-83`, `src/backend/v2.ts:699`). oconona writes only that key, only on the harness session, and never writes child sessions. The two therefore share one host with no write conflict. octmux code was not touched.

## See also

- [Design history & amendments](design-history.md) — implementation record, experimental detours, v1 validation, historical amendments
- [Resources & references](resources.md) — consulted sources, disregarded third-party claims
- [TODO & deferred items](TODO.md) — v2 stubs, optimization opportunities, open questions
