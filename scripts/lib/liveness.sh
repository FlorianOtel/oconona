#!/usr/bin/env bash
# liveness.sh — classify an orchestra session marker as LIVE or STALE. Source, don't execute.
#
# Used by session-setup.sh to decide whether an unfinished /brain or /duo session (a
# .brain-inflight or .duo-inflight marker) belongs to an OpenCode session that is still
# working, or was left behind. Counterpart of claude-orchestra/scripts/lib/liveness.sh,
# which keys on the Claude Code PID (.lck). OpenCode has no per-session PID, so the
# signal here is the OC session DB row (opened read-only by scripts/oc-db.py).
#
# Rule (orchestra_classify_marker <session_dir>), for the session named by <session_dir>/.oc-session-id:
#   LIVE   if the row is RUNNING (a run has started and not yet gone idle), at any age; or
#          IDLE or UNKNOWN (pre-state-column DB) and time_updated is within the 30-minute
#          window that oc-db.py is_session_over() uses (SESSION_STALE_WINDOW_MS); or
#          the session could not be inspected at all: oc-db.py failed (DB missing, locked,
#          schema error) or the python interpreter is absent. Brain decision: never offer to
#          finalise a session we cannot inspect, so an unreadable DB is LIVE, not STALE.
#   STALE  otherwise: no .oc-session-id, MISSING row (row absent from a readable DB),
#          ARCHIVED row, or IDLE/UNKNOWN beyond the window.
#
# This is WEAKER than the CC pid check for idle sessions. A Brain session waiting between
# operator turns is IDLE and recent, so it reads as LIVE. A session abandoned less than 30
# minutes ago also reads as LIVE, and an idle session whose window has lapsed reads as STALE
# even if its operator still intends to resume it. The OC server process is deliberately not
# consulted: the DB row is the source of truth, and the server may be down while a row exists.
#
# Inputs (env, all optional):
#   ORCHESTRA_PYTHON     python interpreter for oc-db.py (default: python3)
#   ORCHESTRA_OC_DB_PY   path to oc-db.py (default: <this lib dir>/../oc-db.py)
#   OC_DB_PATH           read by oc-db.py itself to override the DB location (tests only)
#
# Portable bash 3.2 / BSD userland. Nothing here is OS-specific.

# orchestra_classify_marker <session_dir>
#   <session_dir> is the directory that CONTAINS the inflight marker, i.e.
#   <sessions root>/<SESSION_ID>. Echoes exactly one word on stdout: LIVE or STALE.
#   Always returns 0.
orchestra_classify_marker() {
  local _dir _sid _py _db _out _state _outcome _recency

  _dir="$1"
  _sid="$(head -1 "${_dir}/.oc-session-id" 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$_sid" ]; then
    echo "STALE"
    return 0
  fi

  _py="${ORCHESTRA_PYTHON:-python3}"
  _db="${ORCHESTRA_OC_DB_PY:-$(dirname "${BASH_SOURCE[0]}")/../oc-db.py}"

  # oc-db.py prints "<STATE> <idle_outcome|none> <recent|stale>", or nothing on error.
  _out="$("$_py" "$_db" session-state "$_sid" 2>/dev/null)"
  read -r _state _outcome _recency <<< "$_out"

  case "$_state" in
    RUNNING)
      echo "LIVE" ;;
    IDLE|UNKNOWN)
      if [ "$_recency" = "recent" ]; then echo "LIVE"; else echo "STALE"; fi ;;
    ARCHIVED|MISSING)
      echo "STALE" ;;
    *)
      # Empty or unrecognised output: DB or interpreter unavailable, or session-state errored.
      # We cannot inspect the session, so it is LIVE. Never offer to finalise it.
      echo "LIVE" ;;
  esac
  return 0
}
