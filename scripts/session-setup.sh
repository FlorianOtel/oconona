#!/usr/bin/env bash
# session-setup.sh — open an oconona /brain or /duo session. Replaces the inline "Setup" bash
# block that commands/brain.md and commands/duo-plan.md each carried. Same side effects, one
# implementation. Lineage: claude-orchestra/scripts/session-setup.sh (same LIVE/STALE contract).
#
# Usage:  session-setup.sh <brain|duo> '<task title>'
#
# Order of work. Everything before "creation" is read-only, so every SETUP_FAILED exit that
# happens before creation leaves nothing behind:
#   1. harness session id and live model (read-only)
#   2. tier profile from the deployed config (read-only)
#   3. preflight gates: empty tier_* (anthropic) first, then MODEL_GATE (brain + anthropic)
#   4. detection of unfinished sessions of this project (LIVE / STALE lines)
#   5. creation: session dir, sidecars, inflight marker, self-verification
#
# Output (stdout). Either:
#   LIVE: <session_dir>     one line per unfinished session of THIS project (its .project-dir
#   STALE: <session_dir>    matches), LIVE lines first. Nothing is created; exit 0. The caller
#                           decides: LIVE means worktree or abort; STALE means offer finalisation,
#                           then re-run this script. Classification: scripts/lib/liveness.sh.
#                           A session whose DB row cannot be read is LIVE, never STALE.
# or exactly one of:
#   SETUP_FAILED: <msg>     an invariant did not hold. Stop. Nothing was created, or the partial
#                           marker was removed. Covers MODEL_GATE (brain under profile=anthropic
#                           with a non-Opus/Sonnet-5+ or unresolvable model) and empty tier_*
#                           under profile=anthropic.
#   SETUP_OK                followed by ADVISORY: (Sonnet 5 under the anthropic profile, optional),
#                           then session_dir=... and retention_days=... and the profile/tier lines.
#                           Any WARN: lines are printed before SETUP_OK.
#
# Harness session id (the .oc-session-id sidecar) comes from the environment when the OC shell
# tool has exported OPENCODE_SESSION_ID (v2, primary). Otherwise the v1 legacy path queries
# http://localhost:$OPENCODE_PORT/session and takes the most recently updated top-level session
# in this project directory.
#
# Env (all optional):
#   OPENCODE_PROJECT_DIR       project root (default: $(pwd)); realpath'd
#   OPENCODE_SESSION_ID        harness session id (v2 primary path)
#   OPENCODE_PORT              v1 lookup port (default 4096)
#   ORCHESTRA_ROOT             orchestra state root (default ~/.config/opencode/orchestra)
#   ORCHESTRA_PYTHON           python for oc-db.py / oc-snapshot.py (default: per-platform venv)
#   ORCHESTRA_OC_DB_PY         oc-db.py path (default: oc-db.py beside this script)
#   ORCHESTRA_OC_SNAPSHOT_PY   oc-snapshot.py path (default: oc-snapshot.py beside this script)
set -u

MODE="${1:-}"
TASK="${2:-}"
case "$MODE" in
  brain|duo) ;;
  *) echo "SETUP_FAILED: usage: session-setup.sh <brain|duo> '<task title>'"; exit 0 ;;
esac

# Badge: mode prefix + title of at most 30 characters, single quotes stripped. Control
# characters are removed; non-ASCII bytes are kept (a tr [:print:] filter would drop them).
case "$MODE" in
  brain) BADGE_PREFIX="orchestra -> brain " ;;
  duo)   BADGE_PREFIX="orchestra -> plan " ;;
esac
TITLE="$(printf '%s' "$TASK" | tr -d "'" | tr -d '\000-\037\177' | cut -c1-30)"
BADGE="${BADGE_PREFIX}${TITLE}"
MARKER_NAME=".${MODE}-inflight"

# OPENCODE_PROJECT_DIR may be unset in Bash subprocesses, so resolve it first.
OPENCODE_PROJECT_DIR="$(realpath "${OPENCODE_PROJECT_DIR:-$(pwd)}" 2>/dev/null || echo "${OPENCODE_PROJECT_DIR:-$(pwd)}")"
ORCHESTRA_ROOT="${ORCHESTRA_ROOT:-${HOME}/.config/opencode/orchestra}"
SESSIONS_ROOT="${ORCHESTRA_ROOT}/sessions"
_SETUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Python venv location differs per platform: Linux keeps it under ~/Gin-AI, macOS under
# ~/.python-3.12. Keep this block identical across all files that use it.
case "$(uname -s)" in
    Darwin) PYVENV="$HOME/.python-3.12" ;;
    *)      PYVENV="$HOME/Gin-AI/.Gin-AI-python-3.12" ;;
esac
ORCHESTRA_PYTHON="${ORCHESTRA_PYTHON:-$PYVENV/bin/python3}"
ORCHESTRA_OC_DB_PY="${ORCHESTRA_OC_DB_PY:-$_SETUP_DIR/oc-db.py}"
ORCHESTRA_OC_SNAPSHOT_PY="${ORCHESTRA_OC_SNAPSHOT_PY:-$_SETUP_DIR/oc-snapshot.py}"
export ORCHESTRA_PYTHON ORCHESTRA_OC_DB_PY

if ! . "${_SETUP_DIR}/lib/liveness.sh" 2>/dev/null; then
  echo "SETUP_FAILED: cannot load ${_SETUP_DIR}/lib/liveness.sh"
  exit 0
fi

# ── 1. Harness session id + live model (read-only) ────────────────────────────
# v2 (primary): OpenCode's shell tool exports OPENCODE_SESSION_ID into bash subprocesses.
#   The live model comes from the session_v2 row via oc-db.py (brain only).
# v1 legacy (fallback when OPENCODE_SESSION_ID is unset): HTTP lookup of the most recently
#   updated top-level session in this directory. Its model fields are also live.
_OC_SESSION_ID=""
_OC_MODEL_KEY=""
if [ -n "${OPENCODE_SESSION_ID:-}" ]; then
    _OC_SESSION_ID="${OPENCODE_SESSION_ID}"
    if [ "$MODE" = "brain" ]; then
        # Prints nothing on any failure, so the model is reported as unresolved.
        _OC_MODEL_KEY="$("$ORCHESTRA_PYTHON" "$ORCHESTRA_OC_DB_PY" model-key "$_OC_SESSION_ID" 2>/dev/null)"
    fi
else
    _OC_PORT="${OPENCODE_PORT:-4096}"
    _OC_DIR="$(realpath "${OPENCODE_PROJECT_DIR}" 2>/dev/null || pwd)"
    _OC_SESSION_TSV=$(curl -sS -H "x-opencode-directory: ${_OC_DIR}" "http://localhost:${_OC_PORT}/session" 2>/dev/null \
        | jq -r --arg dir "$_OC_DIR" '
            [.[] | select(.parentID == null and .directory == $dir)]
            | sort_by(.time.updated) | last
            | [.id // "", .model.providerID // "", .model.id // ""] | @tsv' 2>/dev/null)
    _OC_SESSION_ID="$(printf '%s' "${_OC_SESSION_TSV}" | cut -f1)"
    _OC_MODEL_PROVIDER="$(printf '%s' "${_OC_SESSION_TSV}" | cut -f2)"
    _OC_MODEL_ID="$(printf '%s' "${_OC_SESSION_TSV}" | cut -f3)"
    if [ -n "${_OC_MODEL_PROVIDER:-}" ] && [ -n "${_OC_MODEL_ID:-}" ]; then
        _OC_MODEL_KEY="${_OC_MODEL_PROVIDER}/${_OC_MODEL_ID}"
    fi
fi

# ── 2. Tier profile (read-only): config/orchestra-tiers.yaml `profiles:` from the DEPLOYED copies
_CFG_DIR="${ORCHESTRA_ROOT}"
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
  *) echo "WARN: unknown active_profile '${PROFILE}' — treating as default" >&2; PROFILE="default" ;;
esac
PROFILE="${PROFILE:-default}"
BRAIN_MODEL="$(_pv "$PROFILE" recommendations brain model)"

# ── 3. Preflight gates (read-only; before creation and before the detection report) ──
# Anthropic Opus/Sonnet >= 5 under either spelling. Bedrock ids carry a region prefix.
_RE_DIRECT='^anthropic/claude-(opus|sonnet)-([0-9]+)'
_RE_BEDROCK='^amazon-bedrock[^/]*/(eu\.|us\.|au\.|global\.)?anthropic\.claude-(opus|sonnet)-([0-9]+)'
# _classify_model <providerID/modelID>: echoes OPUS | SONNET (both >= 5) or OTHER.
_classify_model() {
  local _m="$1" _fam="" _ver=""
  if [[ "$_m" =~ $_RE_DIRECT ]]; then
    _fam="${BASH_REMATCH[1]}"; _ver="${BASH_REMATCH[2]}"
  elif [[ "$_m" =~ $_RE_BEDROCK ]]; then
    _fam="${BASH_REMATCH[2]}"; _ver="${BASH_REMATCH[3]}"
  else
    echo "OTHER"; return 0
  fi
  if [ "$_ver" -lt 5 ] 2>/dev/null; then echo "OTHER"; return 0; fi
  case "$_fam" in
    opus)   echo "OPUS" ;;
    sonnet) echo "SONNET" ;;
    *)      echo "OTHER" ;;
  esac
}

ADVISORY_LINE=""
if [ "$PROFILE" = "anthropic" ]; then
  _EMPTY_TIERS=""
  for _tier in planner actor reviewer researcher researcher-deep; do
    [ -z "$(_pv anthropic tiers "$_tier" model)" ] && _EMPTY_TIERS="${_EMPTY_TIERS} ${_tier}"
  done
  if [ -n "$_EMPTY_TIERS" ]; then
    echo "SETUP_FAILED: anthropic profile but the deployed tier map is empty for:${_EMPTY_TIERS}. Run ./deploy.sh --tiers anthropic and re-run."
    exit 0
  fi
fi

if [ "$MODE" = "brain" ] && [ "$PROFILE" = "anthropic" ]; then
  if [ -z "${_OC_MODEL_KEY:-}" ]; then
    echo "SETUP_FAILED: MODEL_GATE: unresolved — could not read the session model. Confirm you are on Opus or Sonnet 5+ (/model) and re-run."
    exit 0
  fi
  case "$(_classify_model "$_OC_MODEL_KEY")" in
    OPUS)
      ;;
    SONNET)
      ADVISORY_LINE="ADVISORY: /brain is running on ${_OC_MODEL_KEY} (minimum met). Opus 5 is recommended for hard architectural reasoning — /model ${BRAIN_MODEL} to switch if needed." ;;
    *)
      echo "SETUP_FAILED: MODEL_GATE: ${_OC_MODEL_KEY} — /brain under the anthropic profile requires Opus or Sonnet 5+. Switch model (/model) and re-run."
      exit 0 ;;
  esac
fi

# ── 4. Detection: unfinished /brain or /duo sessions of THIS project ───────────
# Runs before anything is created or cleaned up, so a detection exit has no side effects.
# A second session is allowed in principle (the caller may offer a worktree), so this does
# not refuse. It only reports what exists.
_unfinished_report() {
  local _marker _dir _proj _real
  [ -d "$SESSIONS_ROOT" ] || return 0
  while IFS= read -r _marker; do
    [ -z "$_marker" ] && continue
    _dir="$(dirname "$_marker")"
    # Per-project filter. A marker with no .project-dir is skipped (legacy or write race).
    _proj="$(head -1 "${_dir}/.project-dir" 2>/dev/null)"
    [ -z "$_proj" ] && continue
    _real="$(realpath "$_proj" 2>/dev/null || echo "$_proj")"
    [ "$_real" = "$OPENCODE_PROJECT_DIR" ] || continue
    printf '%s: %s\n' "$(orchestra_classify_marker "$_dir")" "$_dir"
  done < <(find "$SESSIONS_ROOT" -mindepth 2 -maxdepth 2 \
                \( -name '.brain-inflight' -o -name '.duo-inflight' \) 2>/dev/null)
  return 0
}
_UNFINISHED="$(_unfinished_report | sort -u)"
if [ -n "$_UNFINISHED" ]; then
  printf '%s\n' "$_UNFINISHED"
  exit 0
fi

# ── Retention window: ${ORCHESTRA_ROOT}/oconona-config.yaml > hardcoded 30 ─────
_parse_retention() {
  awk '
    /^housekeeping:/ { in_hk = 1; next }
    in_hk && /^[^ ]/ { in_hk = 0 }
    in_hk && /session_retention_days:/ {
      sub(/^[^:]*:/, "");
      gsub(/[^0-9]/, "");
      print;
      exit
    }
  ' "${1}" 2>/dev/null
}
RETENTION_DAYS=$(_parse_retention "${ORCHESTRA_ROOT}/oconona-config.yaml")
RETENTION_DAYS="${RETENTION_DAYS:-30}"

# Lazy cleanup: drop session subdirs older than RETENTION_DAYS days.
if [ -d "${SESSIONS_ROOT}" ]; then
  find "${SESSIONS_ROOT}" -mindepth 1 -maxdepth 1 -type d \
       -mtime +"${RETENTION_DAYS}" -exec rm -rf {} + 2>/dev/null
fi

# ── 5. Creation ───────────────────────────────────────────────────────────────
# The shell variables SESSION_DIR and SESSION_ID are local to this process. Later bash calls
# do not inherit them, so callers must use the literal session_dir=... line from this output.
SESSION_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
SESSION_DIR="${SESSIONS_ROOT}/${SESSION_ID}"
mkdir -p "${SESSION_DIR}" || { echo "SETUP_FAILED: cannot create ${SESSION_DIR}"; exit 0; }

_fail() {
  rm -f "${SESSION_DIR}/${MARKER_NAME}" "${SESSION_DIR}/${MARKER_NAME}.tmp"
  echo "SETUP_FAILED: $1"
  exit 0
}

printf '%s\n' "${OPENCODE_PROJECT_DIR}" > "${SESSION_DIR}/.project-dir" \
  || _fail "cannot write .project-dir"

# Sanity check: warn if the OC daemon was anchored at $HOME with no project context.
# Relative paths in the prompt would then resolve against $HOME, not the project.
if [ "$(realpath "${OPENCODE_PROJECT_DIR}")" = "$(realpath "$HOME")" ] && \
   ! git -C "$HOME" rev-parse --show-toplevel >/dev/null 2>&1; then
    echo "WARN: OC daemon cwd is \$HOME (${HOME}). Relative paths in your /${MODE} prompt"
    echo "WARN: resolve against \$HOME, not octmux's launch directory. Use absolute paths,"
    echo "WARN: or restart OC from a project root (systemctl --user restart opencode-server)."
fi

# Identity sidecars come before the inflight marker, so a marker never exists without one.
printf '%s\n' "${_OC_SESSION_ID}" > "${SESSION_DIR}/.oc-session-id" \
  || _fail "cannot write .oc-session-id"
[ -z "$_OC_SESSION_ID" ] && echo "WARN: telemetry-summarize: .oc-session-id will be empty — check /session endpoint or header" >&2

# Live model for the /brain Prerequisites #1 advisory. Atomic write; an empty file signals a
# lookup failure, and the advisory then falls back to reading the system context.
if [ "$MODE" = "brain" ]; then
  if [ -n "${_OC_MODEL_KEY:-}" ]; then
    printf '%s\n' "${_OC_MODEL_KEY}" > "${SESSION_DIR}/.oc-current-model.tmp" \
      && mv -f "${SESSION_DIR}/.oc-current-model.tmp" "${SESSION_DIR}/.oc-current-model" \
      || _fail "cannot write .oc-current-model"
  else
    : > "${SESSION_DIR}/.oc-current-model"
  fi
fi

# Snapshot OC parent cost+tokens at session start (attribution). Written after .oc-session-id.
# Fallback: if the snapshot fails (DB miss, session not yet in DB) write an empty "{}" sentinel,
# so cleanup knows setup ran but the snapshot failed.
if [ -n "${_OC_SESSION_ID:-}" ]; then
    _SNAP_JSON=$(OC_SID="$_OC_SESSION_ID" "$ORCHESTRA_PYTHON" "$ORCHESTRA_OC_SNAPSHOT_PY" 2>/dev/null)
    if [ -n "${_SNAP_JSON:-}" ]; then
        printf '%s\n' "$_SNAP_JSON" > "${SESSION_DIR}/.parent-snapshot-start.tmp" \
          && mv -f "${SESSION_DIR}/.parent-snapshot-start.tmp" "${SESSION_DIR}/.parent-snapshot-start" \
          || _fail "cannot write .parent-snapshot-start"
    else
        printf '{}' > "${SESSION_DIR}/.parent-snapshot-start.tmp" \
          && mv -f "${SESSION_DIR}/.parent-snapshot-start.tmp" "${SESSION_DIR}/.parent-snapshot-start" \
          || _fail "cannot write .parent-snapshot-start"
    fi
fi

# ── Inflight marker (atomic rename). The status-line badge and the OC plugin read it. ──
# Stays live until removed by the cleanup block (PASS / abandon / block branches) or by
# /brain-abandon, /duo-act, /duo-abandon.
printf '%s' "$BADGE" > "${SESSION_DIR}/${MARKER_NAME}.tmp" \
  && mv -f "${SESSION_DIR}/${MARKER_NAME}.tmp" "${SESSION_DIR}/${MARKER_NAME}" \
  || _fail "cannot write ${MARKER_NAME}"

# ── Self-verification ─────────────────────────────────────────────────────────
[ -f "${SESSION_DIR}/${MARKER_NAME}" ] || _fail "${MARKER_NAME} missing after write"
[ -f "${SESSION_DIR}/.oc-session-id" ] || _fail ".oc-session-id missing after write"

# ── Output ────────────────────────────────────────────────────────────────────
echo "SETUP_OK"
[ -n "$ADVISORY_LINE" ] && echo "$ADVISORY_LINE"
echo "session_dir=${SESSION_DIR}"
echo "retention_days=${RETENTION_DAYS}"
echo "profile=${PROFILE}"
echo "tier_planner=$(_pv "$PROFILE" tiers planner model)"
echo "tier_actor=$(_pv "$PROFILE" tiers actor model)"
echo "tier_reviewer=$(_pv "$PROFILE" tiers reviewer model)"
echo "tier_researcher=$(_pv "$PROFILE" tiers researcher model)"
echo "tier_researcher_deep=$(_pv "$PROFILE" tiers researcher-deep model)"
echo "brain_model=${BRAIN_MODEL}"
echo "brain_enforcement=$(_pv "$PROFILE" recommendations brain enforcement)"
