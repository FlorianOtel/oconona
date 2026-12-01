#!/usr/bin/env bash
# orchestra-worktree-create.sh — create an isolated git worktree for a second /brain or
# /duo session, so it does not share the main checkout with a session already running.
#
# Port of claude-orchestra/scripts/orchestra-worktree-create.sh. Differences from CC:
#   - project root = realpath(OPENCODE_PROJECT_DIR or pwd); it must be the ROOT of a git
#     checkout that is the MAIN checkout (not a linked worktree, not a subdirectory)
#   - worktrees live under <project>/.opencode/worktrees/ (CC: .claude/worktrees/)
#   - the session dir is global (~/.config/opencode/orchestra/sessions/<id>), so this script
#     cannot write the session's sidecars. The caller does that after the session has moved
#     into the worktree (plugins/oconona.js orchestra_enter_worktree writes them; see the
#     sidecar contract in the header of scripts/orchestra-worktree-merge.sh).
#
# Usage:  orchestra-worktree-create.sh <duo|brain>
#
# Run from the MAIN checkout (OPENCODE_PROJECT_DIR or cwd) before the session is moved.
# The caller then calls orchestra_enter_worktree with worktree_path.
#
# Output (stdout). Either:
#   WORKTREE_OK                        followed by these lines:
#     worktree_path=<absolute path>    <main>/.opencode/worktrees/<name>
#     branch=<name>                    the new branch, created at the main HEAD
#   then, only if the main checkout has uncommitted changes (a warning, not a refusal):
#     WARN_UNCOMMITTED: ...            followed by the `git status --porcelain` lines.
#                                      Those changes are NOT in the worktree.
# or exactly one line:
#   WORKTREE_FAILED: <reason>        an invariant did not hold; nothing was created
#                                    (or, for a git error, the reason git reported)
#
# Always exits 0. A failure is reported by the status word.
#
# Env (optional):
#   OPENCODE_PROJECT_DIR   project root (default: $(pwd)); realpath'd
set -u

MODE="${1:-}"
case "$MODE" in
  duo|brain) ;;
  *) echo "WORKTREE_FAILED: usage: orchestra-worktree-create.sh <duo|brain>"; exit 0 ;;
esac

# ── Step 1: project root must be the root of a git checkout ─────────────────
# realpath so that the comparison with --show-toplevel (always a real path) is reliable.
PROJECT="$(realpath "${OPENCODE_PROJECT_DIR:-$(pwd)}" 2>/dev/null)" || PROJECT=""
if [ -z "$PROJECT" ] || [ ! -d "$PROJECT" ]; then
  echo "WORKTREE_FAILED: project directory does not exist: ${OPENCODE_PROJECT_DIR:-$(pwd)}"
  exit 0
fi
ROOT="$(git -C "$PROJECT" rev-parse --show-toplevel 2>/dev/null)" || ROOT=""
if [ -z "$ROOT" ]; then
  echo "WORKTREE_FAILED: not inside a git repository: ${PROJECT}"
  exit 0
fi
ROOT="$(realpath "$ROOT")"
if [ "$ROOT" != "$PROJECT" ]; then
  echo "WORKTREE_FAILED: project directory is not the root of its git checkout (root is ${ROOT}): ${PROJECT}"
  exit 0
fi

# ── Step 2: refuse when the project is already a linked worktree ───────────
# In a linked worktree --git-dir (<main>/.git/worktrees/<name>) differs from
# --git-common-dir (<main>/.git). In the main checkout they are the same. A worktree
# inside a worktree would nest the session registry and confuse the merge step.
# --path-format=absolute (git >= 2.31) makes both paths comparable.
GIT_DIR_ABS="$(git -C "$ROOT" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || GIT_DIR_ABS=""
COMMON_DIR_ABS="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || COMMON_DIR_ABS=""
if [ -z "$GIT_DIR_ABS" ] || [ -z "$COMMON_DIR_ABS" ]; then
  echo "WORKTREE_FAILED: cannot read git directories of: ${ROOT}"
  exit 0
fi
GIT_DIR_ABS="$(realpath "$GIT_DIR_ABS")"
COMMON_DIR_ABS="$(realpath "$COMMON_DIR_ABS")"
if [ "$GIT_DIR_ABS" != "$COMMON_DIR_ABS" ]; then
  echo "WORKTREE_FAILED: project is already inside a linked worktree; run from the main checkout: ${ROOT}"
  exit 0
fi

# ── Step 3: name, path and branch ───────────────────────────────────────────
# UTC timestamp to the second, so names sort by creation time. The same name twice in one
# second fails at step 6 (branch already exists), which is reported, not overwritten.
TS="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="orch-${MODE}-${TS}"
WT_PATH="${ROOT}/.opencode/worktrees/${NAME}"
BRANCH="$NAME"

# ── Step 4: keep the worktree out of the main checkout's git status ─────────
# A worktree at <repo>/.opencode/worktrees/<name> lives inside the main checkout. Unless the
# project's .gitignore covers .opencode/worktrees, it would show as untracked and refuse
# every merge. The fix goes in the REPO-LOCAL exclude file (info/exclude): untracked, shared
# by all worktrees of this repo, and never edits the operator's tracked .gitignore.
# Idempotent: the line is added once, however many worktrees are created.
EXCLUDE_FILE="$(git -C "$ROOT" rev-parse --git-path info/exclude 2>/dev/null)" || EXCLUDE_FILE=""
if [ -z "$EXCLUDE_FILE" ]; then
  echo "WORKTREE_FAILED: cannot locate the repo-local exclude file in: ${ROOT}"
  exit 0
fi
# --git-path may print a path relative to the directory git ran in (ROOT). Make it absolute.
case "$EXCLUDE_FILE" in
  /*) ;;
  *) EXCLUDE_FILE="${ROOT}/${EXCLUDE_FILE}" ;;
esac
EXCLUDE_LINE='/.opencode/worktrees/'
mkdir -p "$(dirname "$EXCLUDE_FILE")" 2>/dev/null || {
  echo "WORKTREE_FAILED: cannot create the directory of ${EXCLUDE_FILE}"
  exit 0
}
# -x: whole-line match, -F: literal string. Add only when absent.
if ! grep -qxF "$EXCLUDE_LINE" "$EXCLUDE_FILE" 2>/dev/null; then
  {
    echo '# orchestra: worktrees of parallel /brain and /duo sessions (repo-local, untracked)'
    echo "$EXCLUDE_LINE"
  } >> "$EXCLUDE_FILE" || {
    echo "WORKTREE_FAILED: cannot write ${EXCLUDE_FILE}"
    exit 0
  }
fi

# ── Step 5: record uncommitted main changes (warn only) ─────────────────────
# The worktree is made from the committed HEAD, so uncommitted main changes do NOT carry
# over. Taken now, before the worktree exists, so the list reflects the main checkout as the
# operator left it.
MAIN_DIRTY="$(git -C "$ROOT" status --porcelain 2>/dev/null)" || MAIN_DIRTY=""

# ── Step 6: create the worktree and its branch (one git call) ───────────────
mkdir -p "${ROOT}/.opencode/worktrees" 2>/dev/null || {
  echo "WORKTREE_FAILED: cannot create ${ROOT}/.opencode/worktrees"
  exit 0
}
ADD_OUT="$(git -C "$ROOT" worktree add -b "$BRANCH" "$WT_PATH" HEAD 2>&1)" || {
  echo "WORKTREE_FAILED: git worktree add failed for ${WT_PATH}: $(printf '%s' "$ADD_OUT" | tr '\n' ' ')"
  exit 0
}

# ── Output ───────────────────────────────────────────────────────────────────
echo "WORKTREE_OK"
echo "worktree_path=${WT_PATH}"
echo "branch=${BRANCH}"
if [ -n "$MAIN_DIRTY" ]; then
  echo "WARN_UNCOMMITTED: the main checkout has uncommitted changes; they are NOT in the worktree:"
  printf '%s\n' "$MAIN_DIRTY"
fi
exit 0
