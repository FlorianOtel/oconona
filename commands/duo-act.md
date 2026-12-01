---
description: Commit the active /duo plan and execute — the /duo-act invocation itself is the approval signal. Dispatches Actor immediately; any text after /duo-act is treated as a last-minute plan amendment. Refuses if no active /duo session.
---

# /duo-act — commit the active /duo plan and execute

You are running the **duo** pipeline's commit-and-execute step. `/duo-act` finalises the active /duo planning session: the invocation itself is the approval signal. Read `PLAN.md`, apply any inline amendments (text after `/duo-act`), dispatch the Actor subagent, then run cleanup + telemetry.

If no /duo session is active (no `.duo-inflight` in any session subdir), refuse and tell the operator to run `/duo-plan` first.

## Prerequisites

1. **Permission mode.** octmux's permission mode (Shift-TAB cycles `ask` / `allow` / `deny`) determines how Actor's tool calls (`filesystem` edit/write, `bash`) will surface: `ask` (yellow) — modal per call; `allow` (green) — auto-allow; `deny` (red) — auto-reject. `deny` is incompatible with `/duo-act` (Actor's `subagent` dispatch would be rejected). Switch with Shift-TAB before approving, or anytime during execution.
2. **An active /duo session exists.** Verified below.

## Locate the active session

Run via `Bash`:

```bash
OPENCODE_PROJECT_DIR="$(realpath "${OPENCODE_PROJECT_DIR:-$(pwd)}" 2>/dev/null || echo "${OPENCODE_PROJECT_DIR:-$(pwd)}")"
SESSIONS_ROOT="${HOME}/.config/opencode/orchestra/sessions"
ACTIVE_INFLIGHT=""
ACTIVE_COUNT=0
if [ -d "$SESSIONS_ROOT" ]; then
  while IFS= read -r path; do
    [ -z "$path" ] && continue
    ACTIVE_INFLIGHT="$path"
    ACTIVE_COUNT=$((ACTIVE_COUNT + 1))
  done < <(find "$SESSIONS_ROOT" -mindepth 2 -maxdepth 2 -name '.duo-inflight' 2>/dev/null)
fi
if [ -z "$ACTIVE_INFLIGHT" ]; then
  echo "NO_SESSION: no active /duo session — run /duo-plan first."
  exit 0
fi
if [ "$ACTIVE_COUNT" -gt 1 ]; then
  echo "WARN: multiple active /duo sessions found; using the first encountered."
fi
SESSION_DIR="$(dirname "$ACTIVE_INFLIGHT")"
echo "session_dir=${SESSION_DIR}"
```

If the output starts with `NO_SESSION:`, **stop now** — print the message to the operator and end. Do not dispatch Actor.

Capture the `session_dir=...` value; use it as the literal path for the rest of this command.

## Read PLAN.md

Read `<SESSION_DIR>/PLAN.md`. If it does not exist (e.g. `/duo-plan` was interrupted), stop and tell the operator the session is malformed; suggest `/duo-abandon`.

## Last-minute amendments

The operator's `/duo-act` message is the approval signal — **no separate confirmation prompt is needed**. Dispatch Actor immediately after reading the plan.

**Exception — inline amendments:** if the operator wrote anything after `/duo-act` (e.g. `/duo-act also make sure X` or `/duo-act skip step 3`), treat that text as a last-minute amendment to the plan before dispatching:

1. Re-read `PLAN.md`.
2. Integrate the amendment. If the intent is clear, apply it silently and proceed. If ambiguous or potentially destructive, stop and ask one targeted clarifying question before continuing.
3. Rewrite `PLAN.md` via atomic-rename with the amended content.
4. Then dispatch Actor with the updated plan.

Do **not** ask for approval when no amendment text is present — the invocation itself is sufficient.

---

## Phase 3 — Execute (subagent tool → Actor subagent)

Before dispatching, read the tier profile from the deployed config (Bash). Keep this block identical to the one in `brain.md` and `duo-plan.md`:

```bash
_CFG_DIR="${HOME}/.config/opencode/orchestra"
_pv() {
  awk -v p="${1}" -v sec="${2}" -v k="${3}" -v f="${4}" '
    /^profiles:/ { inp = 1; next }
    inp && /^[^ #]/ { inp = 0 }
    inp && sub("^  [A-Za-z0-9_-]+:", "&") { inprof = sub("^  " p ":", "&"); insec = 0; next }
    inprof && sub("^    " sec ":", "&") { insec = 1; next }
    inprof && sub("^    [A-Za-z-]+:", "&") { insec = 0; next }
    inprof && insec && sub("^      " k ":", "&") {
      sub("^.*" f ":[ \t]*", ""); sub("[ \t,}].*$", ""); print; exit
    }
  ' "${_CFG_DIR}/orchestra-tiers.yaml" 2>/dev/null
}
PROFILE="$(awk '/^active_profile:/ { sub(/^active_profile:[ \t]*/, ""); sub(/[ \t]*#.*$/, ""); print; exit }' "${_CFG_DIR}/oconona-config.yaml" 2>/dev/null)"
case "${PROFILE:-default}" in
  default|anthropic) ;;
  *) PROFILE="default" ;;
esac
PROFILE="${PROFILE:-default}"
echo "profile=${PROFILE}"
echo "tier_actor=$(_pv "$PROFILE" tiers actor model)"
```

Dispatch Actor via the `subagent` tool with `agent: actor` (v1 legacy: `task` tool with `subagent_type`):

```
subagent tool invocation:
  agent: actor
  model: <tier_actor — ONLY if profile=anthropic; if profile=default OMIT this line>
  description: <one-liner describing the execution>
  prompt: |
    <see the list below>
```

Under `profile=anthropic`, `tier_actor` must be non-empty; if it is empty, stop and tell the operator to run `./deploy.sh --tiers anthropic` rather than dispatching without the override. Prompt includes:

- The literal session directory path (`<SESSION_DIR>`).
- The full plan text from `PLAN.md`.
- An instruction to update `TASKS.json` in the session dir as steps complete.
- An instruction to return one of `ready_for_review | blocked | partial`.
- An instruction to include a diff summary in the final message.

Actor returns when:

- All steps complete: status `ready_for_review`, with diff summary. Show the diff to the operator.
- Blocked on a step: status `blocked: <reason>`. Surface to operator. Do not auto-retry. Decide whether to revise the plan and re-run, or abandon.
- Partial: status `partial: <details>`. Usually means dispatch Actor again for the remainder, possibly after operator clarification.

Map Actor's return to a cleanup `outcome`:

| Actor return | outcome |
|---|---|
| `ready_for_review` | `pass` |
| `blocked: …` | `block` |
| `partial: …` | `partial` |

### Interim results — a completion notice is not a completion

An Actor's completion notice can say that the agent stopped with background work of its own still running. The result is then **partial**, and its row stays listed until that work exits.

- **Treat the result as interim.** Do NOT record the Actor's report as a finished step in `TASKS.json` or in the summary. Re-check the step yourself (the diff and the test output) before reporting it done.
- **Run `check-orphans.sh`** (deployed at `~/.config/opencode/scripts/check-orphans.sh`; report only). Do not pass `--kill` from inside a run; the operator decides.
- **Establish what is still running before you stop anything.** OpenCode has no `ListAgents` and no `TaskStop`. Check the subagent rows in octmux for this run first. If an Actor must be ended, ask the operator.

---

## Phase 4 — Cleanup + telemetry

Run the cleanup script — it owns the full sequence in the correct order:
`.outcome` → end-snapshot → inflight removal → telemetry-summarise → post-verify.

```bash
~/.config/opencode/scripts/orchestra-cleanup.sh "<SESSION_DIR>" duo "<outcome: pass | block | partial>"
```

### Worktree session — merge offer

A session is a worktree session **iff** `<SESSION_DIR>/.worktree-path` exists (written by `orchestra_enter_worktree` in /duo-plan's Setup step c). If not, skip this subsection. Otherwise read the three sidecars in one `Bash` call and state them to the operator (do not guess):

```bash
for f in .worktree-path .worktree-branch .main-checkout; do printf '%s=' "$f"; head -n 1 "<SESSION_DIR>/$f" 2>/dev/null; echo; done
```

- `worktree_path` = `.worktree-path`; `branch` = `.worktree-branch`; `main` = `.main-checkout`.

The cleanup script above does not touch these sidecars. The merge is offered for every duo outcome (pass, block or partial), because Actor may have left edits in the worktree in any of them; the merge script commits whatever is pending and refuses a dirty main checkout.

Pre-check before offering the merge. Check the main checkout for uncommitted changes, using the same pathspec the merge script uses:

```bash
git -C "<main>" status --porcelain -- . ':(exclude).opencode/worktrees'
```

- Output non-empty: tell the operator the main checkout has uncommitted changes, list them verbatim, and say the merge would be refused. Do NOT offer the merge. Ask (`question` tool) "Main checkout has uncommitted changes. What now?" with options "Keep the worktree for now" / "I've cleaned main — retry check". "Keep the worktree for now" → go to step 3, then step 5. "I've cleaned main — retry check" → run the status check again: clean → continue with step 1; still dirty → list the changes again and repeat this question.
- Output empty: continue with step 1.

1. Ask the operator (`question` tool): "Commit this session's changes on branch `<branch>` and merge into the main checkout `<main>`?" Options: "Yes, commit and merge" / "No, keep the worktree".
2. Yes → run exactly `bash "$HOME/.config/opencode/scripts/orchestra-worktree-merge.sh" "<SESSION_DIR>"` and report its full output. Its first line is `MERGED:` (exit 0), `REFUSED_DIRTY:` (exit 2), `CONFLICT_ABORTED:` (exit 3) or `MERGE_FAILED:` (exit 4).
3. In every worktree case, yes or no, call `orchestra_exit_worktree` with `action: "keep"`. It moves the session back to the main checkout and keeps the worktree on disk. If it reports the session is already in the main checkout, say so and continue.
4. Only if step 2 printed `MERGED:` — run these from the main checkout as **separate** single `Bash` calls, never with `--force` or `-D`:
   - `git -C "<main>" worktree remove "<worktree_path>"`
   - `git -C "<main>" branch -d "<branch>"`

   Report each result verbatim. If git refuses, keep what remains and say so.
5. Otherwise (operator said no, or `REFUSED_DIRTY:`, `CONFLICT_ABORTED:`, `MERGE_FAILED:`) keep the worktree and branch. Print `worktree_path`, `branch`, and what to run later: the merge command in step 2, then the two commands in step 4.

If the `question` tool errors or is unavailable, ask the same question in prose and wait for an unambiguous reply.

---

## Final summary

Print to the operator:

- Session dir path.
- Files changed (from Actor's diff summary).
- Tests run (if Actor chose to run any).
- Anything to verify manually.

Do **not** commit, push, or open a PR unless explicitly asked. The one exception is the worktree merge offer in Phase 4: for a worktree session only, the operator's "yes" to it is the explicit ask.

---

## What this command does NOT do

- ❌ Open a new /duo session (that's `/duo-plan`).
- ❌ Cancel without executing (that's `/duo-abandon`).
- ❌ Spawn `claude -p` subprocesses or use `run-tier.sh`.
- ❌ Have a Reviewer (use `/brain` for that).
- ❌ Auto-commit or auto-push.
- ❌ Run multiple parallel Actor invocations (single Actor handles the whole plan).
