---
description: Open a /duo planning session — sets up artifacts, drafts initial PLAN.md, and yields back for multi-turn refinement. This is the start of a planning discussion. Run /duo-act to commit and execute, or /duo-abandon to cancel.
---

# /duo-plan — open a planning session

You are running the **duo** pipeline. `/duo-plan` opens a multi-turn planning session: it does setup, drafts an initial `PLAN.md`, and **yields control back** to the operator for refinement. Refinement happens across subsequent normal turns until the operator runs `/duo-act` (commit + execute) or `/duo-abandon` (cancel). Plan approval is via natural-language operator signal — no tool call is involved.

There is no Phase 0 RESEARCH (use `/brain` if you need formal interrogation). There is no Reviewer.

> **Setup runs immediately.** The single setup command in § Setup is `/duo` lifecycle management, not a project-code edit. It MUST run at the start of this response, before any exploration. Skipping it means `.duo-inflight` is never written, `/duo` mode never activates, and no badge appears.

Use `/duo` when the task is simple enough that a plan + execute is sufficient, and you don't need a review loop.

## When to use /duo vs /brain

| Situation | Use |
|---|---|
| Simple, well-scoped, ≤ 10 steps, low blast-radius | `/duo` |
| Multi-file refactor, architecture change, anything where review matters | `/brain` |


## Prerequisites

1. **Permission mode.** octmux's permission mode (Shift-TAB cycles `ask` / `allow` / `deny`) is the operator's tool-approval posture for Actor's execution phase after `/duo-act`. `ask` (yellow, default) is recommended for supervised review; `allow` (green) for trusted plans. `deny` (red) is incompatible with `/duo-act` (would reject Actor's `subagent` dispatch). No prerequisite to check or enforce — set the mode you want, then proceed.
2. **Bypass-flattens-down caveat.** If the operator is on permission mode `allow` (green), Actor's tool calls run uninterrupted. Document but do not refuse — this is the operator's choice. Subagent frontmatter `permissions:` rules still take precedence: an action denied by an agent's `permissions:` block cannot be authorised by any permission mode.
3. **SoHoAI reachability (ADVISORY only — never blocks).** Run `~/.config/opencode/scripts/preflight-sohoai.sh` once during Setup (Bun probe, NOT curl; even a probe from an iTerm2-launched shell can fail if the Local Network grant is stale). Exit 1 → emit a single-line advisory that Actor on `sohoai/*` will fail with `FailedToOpenSocket` (Local Network privacy for the server's launch context — `docs/design.md` KP-3) before the operator invests in a plan. Exit 0/2 → proceed silently.

## Setup — per-invocation session directory + housekeeping

Before drafting, open the session: create the per-invocation session directory, write the `.duo-inflight` marker and the status-line badge state, and reap session dirs past the retention window. All of this lives in one script, `session-setup.sh`.

Run **exactly this one command** via `Bash`, verbatim, as a single call. Do **not** inline, shorten, reorder or re-implement any of its steps yourself. Skipping a step (the harness session sidecar, the marker) leaves the session half-opened and the badge wrong.

Replace `<task description>` with the operator's task text. The script strips single quotes and truncates the title itself. If the text contains a single quote, wrap it as `'...'\''...'`.

```bash
bash "$HOME/.config/opencode/scripts/session-setup.sh" duo '<task description>'
```

Act on the output, by its first line:

- `SETUP_FAILED: <msg>` → **stop now**; report the message verbatim. Nothing was created, or the partial marker was removed. Do not repair or hand-write the markers. A typical cause under the anthropic profile is an empty `tier_*` (run `./deploy.sh --tiers anthropic`).
- `LIVE: <dir>` or `STALE: <dir>` lines (one per unfinished session; there may be several) → another /brain or /duo session exists in this project, and **nothing has been created**. Go to § Setup branching below.
- `SETUP_OK` → proceed. If an `ADVISORY:` line follows, relay it to the operator. Capture the `session_dir=...` line and the `profile=` and `tier_*` lines, and print `session_dir=...` to the operator. Use the captured literal `session_dir` path wherever this command later writes `<SESSION_DIR>`. Setup exports no env var; nothing from it persists into later Bash calls.

### Setup branching — another session exists

Each `LIVE:` / `STALE:` line names one unfinished session dir. `LIVE` means its OpenCode session is still running, or cannot be inspected at all. `STALE` means its session is idle past the 30-minute window, archived, or missing. Handle the lines in this order. Use the OpenCode `question` tool for every operator prompt.

1. **Each `STALE:` line.** Ask:

```
question tool invocation:
  questions:
    - question: "Session <dir> has no running OpenCode session. Finalise it as abandoned now?"
      header: "Stale session"
      multiple: false
      options:
        - label: "Yes, finalise"
          description: "Run orchestra-cleanup.sh on that session with outcome=abandoned"
        - label: "No, leave it"
          description: "Keep it as declined; it still blocks this session"
```

   - Yes → derive the mode from the inflight marker in that dir, then run the cleanup script on it:
     ```bash
     if [ -f "<dir>/.brain-inflight" ]; then M=brain; else M=duo; fi
     ~/.config/opencode/scripts/orchestra-cleanup.sh "<dir>" "$M" abandoned
     ```
   - No → treat as declined and go on to item 2.

2. **Any `LIVE:` line, or any `STALE:` line the operator declined.** Ask, naming every such dir in the question:

```
question tool invocation:
  questions:
    - question: "Another /brain or /duo session is live in this project (<dir>). Run this session in an isolated git worktree, or abort?"
      header: "Session conflict"
      multiple: false
      options:
        - label: "Worktree"
          description: "Create a git worktree of this project on a new branch and run this session there. The main checkout is not touched."
        - label: "Abort"
          description: "Stop now. Nothing has been created by this run."
```

   - **Worktree** → run steps a–d below, in order. Nothing has been created by this run before step b.
   - **Abort** → stop and report the dirs. Nothing has been created by this run.

   **Worktree steps** (the current directory is the main checkout at this point):

   a. Run exactly this, as one `Bash` call:
      ```bash
      bash "$HOME/.config/opencode/scripts/orchestra-worktree-create.sh" duo
      ```
      - `WORKTREE_FAILED: <msg>` → **stop now**; report the message verbatim.
      - `WORKTREE_OK` → followed by `worktree_path=...` and `branch=...`. Capture both literal values. If `WARN_UNCOMMITTED:` lines follow, relay them to the operator: uncommitted main-checkout changes are **not** in the worktree.

   b. Re-run the setup command from § Setup with the worktree as the project root, as one `Bash` call (same `duo` mode and task text):
      ```bash
      OPENCODE_PROJECT_DIR="<worktree_path>" bash "$HOME/.config/opencode/scripts/session-setup.sh" duo '<task description>'
      ```
      Setup takes the project from `OPENCODE_PROJECT_DIR` and compares it against each session's `.project-dir`, so the main checkout's live session is not reported. Expect `SETUP_OK`. Any other first line → stop and report it verbatim. Capture the `session_dir=...` line.

   c. Call `orchestra_enter_worktree` with `path=<worktree_path>`. Call it after step b so the session dir exists for the sidecars. Its result must start with `Session moved to worktree:` and contain no `WARN:` line. A `WARN:` line (for example `WARN: no session dir with .oc-session-id=...`) or a tool error → **stop and report** it verbatim. The session dir and its marker already exist; the operator can finalise them with `/duo-abandon`. The move takes effect at the next step boundary: until the result is confirmed, use absolute paths under `<worktree_path>` for every `Bash` call and file write.

   d. Print `session_dir=...`, `worktree_path=...` and `branch=...` to the operator. The worktree merge (or keep / remove) is offered in `/duo-act` or `/duo-abandon`, which read the sidecars from the session dir.

3. **Only when every `STALE:` line was finalised and no `LIVE:` line exists.** Re-run the identical setup command (same mode and task text) once, as a single `Bash` call, and expect `SETUP_OK`. Any other first line → stop and report it verbatim. Do not loop: a second conflict is reported, not prompted again.

If the `question` tool errors or is unavailable, ask the same question in prose and wait for an unambiguous reply.

**Profile advisory (ADVISORY only — never blocks).** If Setup printed `profile=anthropic`, emit one line before drafting: "ℹ️ /duo-plan on the anthropic profile: Sonnet 5 is recommended for planning (advisory; not enforced). `/model <tier_planner>` to switch if desired." Then proceed. `/duo-plan` drafts the plan inline in this response and dispatches no subagent, so it has no `model:` dispatch line; the profile's Actor model is applied in `/duo-act`.

Capture the `session_dir=...` value from the Setup output. Use this literal path in `<SESSION_DIR>/PLAN.md` writes during this turn and any refinement turns. Setup exports no env var, so nothing carries the path into later Bash calls.

---

## Phase 1 — Initial plan draft (this turn only)

Work with the operator interactively to produce a *first* draft of the plan in
**this same response**. Read files, propose an approach, optionally ask one or
two clarifying questions before drafting.

When the initial plan is drafted, write it with this structure:

1. **Intent** — one line: what will be true when done.
2. **Steps** — numbered, imperative, each executable by Actor as a single edit or shell command.
3. **Expected outcome per step** — one line each.
4. **Doc impact** — which project docs need updating; include as numbered steps if any.
5. **Risks / unknowns** — anything you couldn't verify by reading.
6. **Out of scope** — the hard fence Actor must not cross.

**Keep it tight:** if more than ~10 steps, recommend `/brain` instead and offer to abandon this session.

Persist via atomic-rename:

```bash
cat > "<SESSION_DIR>/PLAN.md.tmp" <<'EOF'
[full plan text]
EOF
mv -f "<SESSION_DIR>/PLAN.md.tmp" "<SESSION_DIR>/PLAN.md"
```

---

## Yield back to the operator

After persisting the initial `PLAN.md`, end the response with a clear handoff message, for example:

> Plan drafted at `<SESSION_DIR>/PLAN.md`.
>
> Refine the plan across subsequent turns — give me feedback and I'll iterate on `PLAN.md` in place. When you're ready:
>
> - Run `/duo-act` to commit the plan and dispatch Actor.
> - Run `/duo-abandon` to cancel this session and clear the badge.

Stop here. The next operator turn will be either a refinement message, `/duo-act`, or `/duo-abandon`.

---

## Refinement turns (no slash command)

These happen between `/duo-plan` and `/duo-act`/`/duo-abandon`. The operator types feedback; you re-read `${SESSION_DIR}/PLAN.md`, integrate the feedback, and rewrite it via the same atomic-rename pattern. Multi-turn refinement is the natural OC conversation pattern — no slash command is needed to drive it, and no tool call is involved.

At the start of each refinement turn, locate the active session by running:

```bash
OPENCODE_PROJECT_DIR="$(realpath "${OPENCODE_PROJECT_DIR:-$(pwd)}" 2>/dev/null || echo "${OPENCODE_PROJECT_DIR:-$(pwd)}")"
SESSIONS_ROOT="${HOME}/.config/opencode/orchestra/sessions"
ACTIVE_INFLIGHT="$(find "$SESSIONS_ROOT" -mindepth 2 -maxdepth 2 -name '.duo-inflight' 2>/dev/null | head -1)"
if [ -z "$ACTIVE_INFLIGHT" ]; then
  echo "NO_SESSION: no active /duo session — run /duo-plan first."
  exit 0
fi
SESSION_DIR="$(dirname "$ACTIVE_INFLIGHT")"
echo "session_dir=${SESSION_DIR}"
```

If the output starts with `NO_SESSION:`, tell the operator there is no active session and stop. Otherwise, use the captured `session_dir=...` value as the literal path for reading and rewriting `PLAN.md`.

Do **not** finalise the plan or dispatch Actor during refinement. That's `/duo-act`'s job.

---

## What this command does NOT do

- ❌ Dispatch Actor (that's `/duo-act`).
- ❌ Write `.outcome` or run telemetry (that's `/duo-act` or `/duo-abandon`).
- ❌ Spawn `claude -p` subprocesses or use `run-tier.sh`.
- ❌ Have a Phase 0 RESEARCH stage (use `/brain`).
- ❌ Have a Reviewer (use `/brain`).
- ❌ Auto-commit or auto-push.

$ARGUMENTS
