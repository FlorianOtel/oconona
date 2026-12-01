#!/usr/bin/env bash
# orchestra-worktree-merge.sh — commit a worktree session's changes and merge its branch
# into the MAIN checkout.
#
# Port of claude-orchestra/scripts/orchestra-worktree-merge.sh. Differences from CC:
#   - oconona session dirs are GLOBAL (~/.config/opencode/orchestra/sessions/<id>), not under
#     the worktree, so the worktree is NOT derived from the session dir path. It is read from
#     the sidecars below.
#   - worktrees live under <main>/.opencode/worktrees/ (the pathspec excludes that directory).
#
# Called only after an explicit operator "yes" to "commit and merge into the main checkout?"
# (the cleanup phase of commands/brain.md and commands/duo-act.md). It never runs on its own.
#
# Usage: orchestra-worktree-merge.sh <session_dir>
#   session_dir: ~/.config/opencode/orchestra/sessions/<SESSION_ID>  (global, not project-local)
#
# Sidecar contract (written into the session dir; all paths absolute, one line each):
#   .worktree-path    REQUIRED. The linked worktree the session runs in. Written by
#                     orchestra_enter_worktree (plugins/oconona.js) after the session has moved
#                     into the worktree. Without it this script refuses (MERGE_FAILED).
#   .worktree-branch  OPTIONAL. Branch of that worktree. If present it must equal the
#                     worktree's current branch, else MERGE_FAILED (guards against a stale file).
#   .main-checkout    OPTIONAL. Main checkout root. If present it must equal the root derived
#                     from the worktree's git common dir, else MERGE_FAILED.
#   The enter tool writes all three after a successful move. orchestra_exit_worktree never
#   deletes or edits them: the merge runs after the session has moved back to main.
#
# Steps (ordered):
#   1. Read .worktree-path and confirm it is a LINKED worktree.
#   2. Derive the main checkout root (parent of --git-common-dir) and the worktree's branch.
#   3. Refuse if the main checkout has ANY uncommitted change (status --porcelain).
#      Refusal changes nothing.
#   4. Commit pending worktree changes on the worktree branch (add -A, commit).
#   5. Merge the branch into the main checkout (merge --no-edit). If the merge does not
#      complete (conflict or any other failure), run merge --abort in main and report.
#
# Never uses --force, reset or branch deletion. Removing the worktree and its branch is a
# separate operator decision, offered only after a successful merge.
#
# Output: the FIRST stdout line is the status word; any further lines are detail.
#   MERGED: <worktree> branch=<branch> into=<main> (checked out: <main branch>)   exit 0
#   REFUSED_DIRTY: <main>                              exit 2  (main has uncommitted changes; nothing changed)
#   CONFLICT_ABORTED: <branch> into <main>             exit 3  (merge did not complete; main restored)
#   MERGE_FAILED: <reason>                             exit 4  (no sidecar, not a linked worktree, commit failed, ...)
#   usage error (MERGE_FAILED: usage ...)              exit 1
#
# Why `set -u` and not `set -e`: every git call's result matters, and each failure must map
# to one of the status words above rather than abort the script silently.
set -uo pipefail

SESSION_DIR_ARG="${1:-}"
if [ -z "$SESSION_DIR_ARG" ] || [ ! -d "$SESSION_DIR_ARG" ]; then
  echo "MERGE_FAILED: usage: orchestra-worktree-merge.sh <session_dir> (not a directory: '${SESSION_DIR_ARG}')"
  exit 1
fi
SESSION_DIR="$(realpath "$SESSION_DIR_ARG")"

# Read one sidecar's first line, trimmed. Empty when missing.
read_sidecar() {
  local f="${SESSION_DIR}/$1"
  [ -f "$f" ] || { echo ""; return 0; }
  head -n 1 "$f" | sed -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//'
}

# ── Step 1: worktree from the sidecar ────────────────────────────────────────
WT_RAW="$(read_sidecar .worktree-path)"
if [ -z "$WT_RAW" ]; then
  echo "MERGE_FAILED: no .worktree-path sidecar in session dir (not a worktree session): ${SESSION_DIR}"
  exit 4
fi
WT="$(realpath "$WT_RAW" 2>/dev/null)" || WT=""
if [ -z "$WT" ] || [ ! -d "$WT" ]; then
  echo "MERGE_FAILED: worktree directory does not exist: ${WT_RAW}"
  exit 4
fi

# Linked worktree test: in a linked worktree --git-dir (.git/worktrees/<name>) differs from
# --git-common-dir (the main repo's .git). In the main checkout they are the same.
# --path-format=absolute makes both absolute, so the string comparison is reliable after
# realpath.
WT_GIT_DIR="$(git -C "$WT" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || WT_GIT_DIR=""
WT_COMMON_DIR="$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || WT_COMMON_DIR=""
if [ -z "$WT_GIT_DIR" ] || [ -z "$WT_COMMON_DIR" ]; then
  echo "MERGE_FAILED: not a git repository: ${WT}"
  exit 4
fi
WT_GIT_DIR="$(realpath "$WT_GIT_DIR")"
WT_COMMON_DIR="$(realpath "$WT_COMMON_DIR")"
if [ "$WT_GIT_DIR" = "$WT_COMMON_DIR" ]; then
  echo "MERGE_FAILED: not a linked worktree (this is the main checkout): ${WT}"
  exit 4
fi

# ── Step 2: main root and branch ─────────────────────────────────────────────
# The common dir is <main>/.git, so its parent is the main checkout root.
MAIN="$(dirname "$WT_COMMON_DIR")"

SIDE_MAIN="$(read_sidecar .main-checkout)"
if [ -n "$SIDE_MAIN" ]; then
  SIDE_MAIN_REAL="$(realpath "$SIDE_MAIN" 2>/dev/null)" || SIDE_MAIN_REAL="$SIDE_MAIN"
  if [ "$SIDE_MAIN_REAL" != "$MAIN" ]; then
    echo "MERGE_FAILED: .main-checkout sidecar (${SIDE_MAIN}) does not match the worktree's main checkout (${MAIN})"
    exit 4
  fi
fi

# The worktree's branch name. "HEAD" means detached, which cannot be merged by name.
BRANCH="$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null)" || BRANCH=""
if [ -z "$BRANCH" ] || [ "$BRANCH" = "HEAD" ]; then
  echo "MERGE_FAILED: worktree is on a detached HEAD, no branch to merge: ${WT}"
  exit 4
fi
SIDE_BRANCH="$(read_sidecar .worktree-branch)"
if [ -n "$SIDE_BRANCH" ] && [ "$SIDE_BRANCH" != "$BRANCH" ]; then
  echo "MERGE_FAILED: .worktree-branch sidecar (${SIDE_BRANCH}) does not match the worktree branch (${BRANCH})"
  exit 4
fi

# ── Step 3: refuse on a dirty main checkout ──────────────────────────────────
# Any uncommitted change in main (tracked or untracked) refuses the merge. The pathspec
# excludes .opencode/worktrees: the worktree being merged lives there and must not count.
MAIN_STATUS="$(git -C "$MAIN" status --porcelain -- . ':(exclude).opencode/worktrees' 2>/dev/null)" || {
  echo "MERGE_FAILED: cannot read status of the main checkout: ${MAIN}"
  exit 4
}
if [ -n "$MAIN_STATUS" ]; then
  echo "REFUSED_DIRTY: ${MAIN}"
  echo "Uncommitted changes in the main checkout (commit or stash them, then retry):"
  printf '%s\n' "$MAIN_STATUS"
  exit 2
fi

# ── Step 4: commit pending worktree changes ──────────────────────────────────
# Commit only if there is something to commit. A clean worktree that the session already
# committed goes straight to the merge.
WT_STATUS="$(git -C "$WT" status --porcelain 2>/dev/null)" || {
  echo "MERGE_FAILED: cannot read status of the worktree: ${WT}"
  exit 4
}
if [ -n "$WT_STATUS" ]; then
  if ! git -C "$WT" add -A >&2; then
    echo "MERGE_FAILED: git add failed in worktree: ${WT}"
    exit 4
  fi
  if ! git -C "$WT" commit -m "orchestra: $(basename "$SESSION_DIR")" >&2; then
    echo "MERGE_FAILED: git commit failed in worktree: ${WT} (branch ${BRANCH})"
    exit 4
  fi
fi

# ── Step 5: merge into the main checkout ─────────────────────────────────────
# --no-edit accepts the default merge message (non-interactive). No --force, no reset.
if ! git -C "$MAIN" merge --no-edit "$BRANCH" >&2; then
  # A failed merge can leave MERGE_HEAD behind (conflicts). Abort only when a merge is in
  # progress; otherwise there is nothing to abort.
  if git -C "$MAIN" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    if ! git -C "$MAIN" merge --abort >&2; then
      echo "MERGE_FAILED: merge of ${BRANCH} failed and 'merge --abort' also failed; main needs manual repair: ${MAIN}"
      exit 4
    fi
  fi
  echo "CONFLICT_ABORTED: ${BRANCH} into ${MAIN}"
  echo "The merge did not complete and was aborted. The main checkout is unchanged."
  echo "The worktree and branch are kept: ${WT}"
  exit 3
fi

# ── Success ──────────────────────────────────────────────────────────────────
MAIN_BRANCH="$(git -C "$MAIN" rev-parse --abbrev-ref HEAD 2>/dev/null)" || MAIN_BRANCH="?"
echo "MERGED: ${WT} branch=${BRANCH} into=${MAIN} (checked out: ${MAIN_BRANCH})"
exit 0
