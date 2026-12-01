#!/usr/bin/env bash
# orchestra-cleanup.sh — single-entry cleanup for /brain and /duo sessions.
#
# Usage (two forms):
#   orchestra-cleanup.sh <session_dir> <outcome>            2-arg, command auto-detected
#   orchestra-cleanup.sh <session_dir> <command> <outcome>  3-arg, explicit (legacy, still supported)
#
# 2-arg command detection (define):
#   1. .duo-inflight or .brain-inflight present in <session_dir> → that command. Both present → refuse.
#   2. No marker (already removed by an earlier cleanup) → the .command sidecar, which every run
#      writes before it removes the marker. Neither → refuse; nothing is changed. Use the 3-arg form.
#   .project-dir is not used: it names the project, not the command.
#
# Worktree archive (first step, no-op without a sidecar): when <session_dir>/.worktree-path exists,
# write <session_dir>/worktree-final.diff = `git diff HEAD` of that worktree followed by the list of
# untracked files. Failures are recorded in .cleanup-error and never stop the cleanup. Worktree
# sidecars (.worktree-path, .worktree-branch, .main-checkout) are never removed or changed here.
#
# Owns the full end-of-session sequence in the correct order:
#   1. write .outcome (atomic)
#   2. capture .parent-snapshot-end via oc-db.py (with {} fallback)
#   3. write .cleanup-in-progress sidecar (atomic; marks cleanup active)
#   4. invoke telemetry-summarize.sh
#   5. post-verify: if telemetry.json absent, log + retry once
#   6. rm -f <session_dir>/.<command>-inflight  (clears badge; last state change)
#   7. rm -f .cleanup-in-progress sidecar (also cleaned by EXIT trap)
#
# EXIT trap removes .cleanup-in-progress sidecar if cleanup crashes before removal.
# Always exits 0 — cleanup is best-effort, never blocks the pipeline.
# Final stdout line: "cleanup ok: outcome=<outcome> telemetry=<exists|MISSING>"
#
# chmod +x me after deploy

# Do not use set -e here — we want best-effort, not abort-on-error.
set -uo pipefail

SESSION_DIR="${1:-}"
ARG2="${2:-}"
ARG3="${3:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Python venv location differs per platform: Linux keeps it under ~/Gin-AI,
# macOS under ~/.python-3.12. Keep this block identical across all files that use it.
case "$(uname -s)" in
    Darwin) PYVENV="$HOME/.python-3.12" ;;
    *)      PYVENV="$HOME/Gin-AI/.Gin-AI-python-3.12" ;;
esac
VENV="$PYVENV"

# ── Validate args ─────────────────────────────────────────────────────────────
_fail() { echo "orchestra-cleanup.sh: $*" >&2; exit 0; }

[ -n "${SESSION_DIR}" ] || _fail "session_dir required as \$1"
[ -d "${SESSION_DIR}" ] || _fail "session_dir not a directory: ${SESSION_DIR}"

if [ -n "${ARG3}" ]; then
    # 3-arg form: <session_dir> <command> <outcome>
    COMMAND="${ARG2}"
    OUTCOME="${ARG3}"
    case "${COMMAND}" in brain|duo) ;; *) _fail "command must be brain or duo, got: ${COMMAND}" ;; esac
else
    # 2-arg form: <session_dir> <outcome>. Command from the marker, else from .command.
    OUTCOME="${ARG2}"
    COMMAND=""
    case "${OUTCOME}" in
        brain|duo) _fail "outcome required after the command: <session_dir> <command> <outcome>" ;;
    esac
    [ -n "${OUTCOME}" ] || _fail "outcome required: <session_dir> <outcome>, or <session_dir> <command> <outcome>"
    _HAS_BRAIN=0
    _HAS_DUO=0
    [ -f "${SESSION_DIR}/.brain-inflight" ] && _HAS_BRAIN=1
    [ -f "${SESSION_DIR}/.duo-inflight" ] && _HAS_DUO=1
    if [ "${_HAS_BRAIN}" -eq 1 ] && [ "${_HAS_DUO}" -eq 1 ]; then
        _fail "both .brain-inflight and .duo-inflight present; pass the command: <session_dir> brain|duo <outcome>"
    elif [ "${_HAS_DUO}" -eq 1 ]; then
        COMMAND="duo"
    elif [ "${_HAS_BRAIN}" -eq 1 ]; then
        COMMAND="brain"
    else
        COMMAND="$(cat "${SESSION_DIR}/.command" 2>/dev/null | tr -d ' \n')"
    fi
    case "${COMMAND}" in
        brain|duo) ;;
        *) _fail "cannot detect brain|duo: no inflight marker and no .command sidecar in ${SESSION_DIR}; use the 3-arg form" ;;
    esac
fi

INFLIGHT_MARKER="${SESSION_DIR}/.${COMMAND}-inflight"
CLEANUP_SIDECAR="${SESSION_DIR}/.cleanup-in-progress"

# ── EXIT trap: remove sidecar on crash (set here, before any pipeline state change) ──
trap 'rm -f "${CLEANUP_SIDECAR}"' EXIT

# ── Step 0a: worktree archive (first; no-op unless .worktree-path exists) ────
# Captures the worktree's uncommitted state before anything else. Writes only
# worktree-final.diff (atomic); never touches the worktree or its sidecars.
if [ -f "${SESSION_DIR}/.worktree-path" ]; then
    _WT="$(cat "${SESSION_DIR}/.worktree-path" 2>/dev/null | tr -d '\n')"
    if [ -n "${_WT}" ] && [ -d "${_WT}" ]; then
        {
            git -C "${_WT}" diff HEAD 2>/dev/null
            printf '\n# untracked files (not in the diff above):\n'
            git -C "${_WT}" ls-files --others --exclude-standard 2>/dev/null
        } > "${SESSION_DIR}/worktree-final.diff.tmp" 2>/dev/null \
            && mv -f "${SESSION_DIR}/worktree-final.diff.tmp" "${SESSION_DIR}/worktree-final.diff" \
            || { rm -f "${SESSION_DIR}/worktree-final.diff.tmp"; \
                 printf 'worktree-final.diff not written at %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "${SESSION_DIR}/.cleanup-error"; }
    else
        printf 'worktree-final.diff not written: worktree path missing (%s) at %s\n' "${_WT}" \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "${SESSION_DIR}/.cleanup-error"
    fi
fi

# ── Step 0b: record the command so a later 2-arg run can find it after the marker is gone ──
printf '%s\n' "${COMMAND}" > "${SESSION_DIR}/.command.tmp" && mv -f "${SESSION_DIR}/.command.tmp" "${SESSION_DIR}/.command"

# ── Step 1: write .outcome atomically ────────────────────────────────────────
printf '%s' "${OUTCOME}" > "${SESSION_DIR}/.outcome.tmp"
mv -f "${SESSION_DIR}/.outcome.tmp" "${SESSION_DIR}/.outcome"

# ── Step 2: capture .parent-snapshot-end via oc-db.py ────────────────────────
_OC_SID=""
if [ -f "${SESSION_DIR}/.oc-session-id" ]; then
    _OC_SID="$(cat "${SESSION_DIR}/.oc-session-id" 2>/dev/null | tr -d ' \n')"
fi

if [ -n "${_OC_SID}" ] && [ -d "${VENV}" ]; then
    _SNAP_JSON=$(OC_SID="${_OC_SID}" "${VENV}/bin/python3" \
        "${HOME}/.config/opencode/scripts/oc-snapshot.py" 2>/dev/null)
    if [ -n "${_SNAP_JSON:-}" ]; then
        printf '%s\n' "${_SNAP_JSON}" > "${SESSION_DIR}/.parent-snapshot-end.tmp"
        mv -f "${SESSION_DIR}/.parent-snapshot-end.tmp" "${SESSION_DIR}/.parent-snapshot-end"
    else
        printf '{}' > "${SESSION_DIR}/.parent-snapshot-end.tmp"
        mv -f "${SESSION_DIR}/.parent-snapshot-end.tmp" "${SESSION_DIR}/.parent-snapshot-end"
    fi
fi

# ── Step 3: write .cleanup-in-progress sidecar (atomic; marks cleanup active) ─
printf 'cleanup_pid=%s\ntimestamp=%s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${CLEANUP_SIDECAR}.tmp"
mv -f "${CLEANUP_SIDECAR}.tmp" "${CLEANUP_SIDECAR}"

# ── Step 4: invoke telemetry-summarize.sh ────────────────────────────────────
_SUMMARIZE="${SCRIPT_DIR}/telemetry-summarize.sh"
_run_summarize() {
    if [ -x "${_SUMMARIZE}" ]; then
        "${_SUMMARIZE}" "${SESSION_DIR}" "${COMMAND}" "${OUTCOME}" "" 2>&1
    else
        echo "orchestra-cleanup.sh: telemetry-summarize.sh not found at ${_SUMMARIZE}" >&2
    fi
}
_run_summarize

# ── Step 5: post-verify — telemetry.json must exist ──────────────────────────
_TELEMETRY_STATUS="exists"
if [ ! -f "${SESSION_DIR}/telemetry.json" ]; then
    _TELEMETRY_STATUS="MISSING"
    {
        printf 'cleanup_warn: telemetry.json absent after first summarise attempt\n'
        printf 'timestamp=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'outcome=%s\n' "${OUTCOME}"
        printf 'command=%s\n' "${COMMAND}"
    } > "${SESSION_DIR}/.cleanup-error"
    echo "WARN: telemetry.json missing — retrying telemetry-summarize.sh" >&2
    _run_summarize
    # Re-check after retry
    if [ -f "${SESSION_DIR}/telemetry.json" ]; then
        _TELEMETRY_STATUS="exists (retry)"
        rm -f "${SESSION_DIR}/.cleanup-error"
    fi
fi

# ── Step 6: remove inflight marker (clears badge; last state change) ──────────
rm -f "${INFLIGHT_MARKER}"

# ── Step 7: remove .cleanup-in-progress sidecar (also cleaned by EXIT trap) ──
rm -f "${CLEANUP_SIDECAR}"

# ── Final status line ─────────────────────────────────────────────────────────
echo "cleanup ok: outcome=${OUTCOME} telemetry=${_TELEMETRY_STATUS}"
