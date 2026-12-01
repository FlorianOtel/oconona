#!/usr/bin/env bash
# check-orphans.sh — find shell processes that outlived the subagent that spawned them.
#
# Port of claude-orchestra/scripts/check-orphans.sh for OpenCode (oconona).
#
# Why this exists: agent lifecycle and process lifecycle are not the same thing, and only
# the first is visible in the tooling. A subagent can report COMPLETED while a command it
# started keeps running — which both burns the box and holds the agent's harness row open,
# because the agent cannot finalise until every child exits.
#
# A subagent's own "I cleaned up" is the least-checked claim in its report, so this check
# is deliberately external to the agent.
#
# Scope: one leg only — filesystem-walk binaries matched by exact executable name (bfs, find).
#
# Dropped from CC's check (no OpenCode equivalent that can be observed here):
#   CC's `shell-snapshots` leg matches the path of CC's per-call snapshot file in argv.
#   OpenCode's shell tool has no snapshot file. It does set OPENCODE_SESSION_ID=<session id>
#   (plus AGENT=1, OPENCODE=1) in the environment of every command it starts (verified in the
#   opencode-cli 2.4.3 binary, the shell tool's env assignment block). An env-marker leg was
#   built and tested, then dropped: macOS `ps -E` shows the environment only for non-platform
#   binaries (node, bun, builder-mcp). Apple-signed binaries (bash, sleep, find) show argv only,
#   so the marker is invisible for the processes an orphan usually is. Verified on this Mac
#   2026-11-30 with `sleep` and `bash` (no env shown) versus `node` (env shown).
#   Re-add when a process-tree check (descendants of the opencode-cli serve pid) is verified.
#
# Ancestor-chain exclusion is kept: the caller (an OpenCode or Claude Code shell) is never reported.
#
# Usage:
#   check-orphans.sh                  # report only (default)
#   check-orphans.sh --kill           # report, then kill what was found
#   check-orphans.sh --min-seconds N  # only consider processes older than N (default 600)
#
# Exit status: 0 = clean, 1 = orphans found (whether or not --kill was passed), 2 = bad argument.
#
# Portable to bash 3.2 and BSD (macOS) ps as well as procps (Linux).
#
# SAFETY — match the binary or the marker, never a pattern string fed to kill.
#   A previous incident used `pgrep -f 'bfs -S dfs|find / -path /proc'`. That pattern appears
#   in the command line of the shell running it, so it matched and killed its own pipeline.
#   Here: `pgrep -x` matches the executable name exactly, leg 2 matches an environment variable
#   name on a snapshot, and this script's own ancestor chain is excluded explicitly.
#   Never reintroduce a -f pattern match that feeds kill.

set -uo pipefail

DO_KILL=false
MIN_SECONDS=600

while [ $# -gt 0 ]; do
    case "$1" in
        --kill)        DO_KILL=true;        shift ;;
        --min-seconds) MIN_SECONDS="${2:-600}"; shift 2 ;;
        -h|--help)     sed -n '2,33p' "$0"; exit 0 ;;
        *) echo "check-orphans.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

case "$MIN_SECONDS" in
    ''|*[!0-9]*) echo "check-orphans.sh: --min-seconds needs a whole number" >&2; exit 2 ;;
esac

# PIDs belonging to this check itself — the whole ancestor chain, not just the parent.
#
# $$ and $PPID are NOT enough. Invoked inside a command substitution, the shell that called
# this script is the GRANDparent, so a two-level guard leaves it exposed. That shell is the
# caller's own bash (an OpenCode or Claude Code shell tool), which must never be killed.
SELF_PIDS=" "

_ppid_of() { ps -o ppid= -p "$1" 2>/dev/null | tr -d '[:space:]'; }

_collect_ancestors() {
    local pid="$1" guard=0
    while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ "$guard" -lt 64 ]; do
        SELF_PIDS="${SELF_PIDS}${pid} "
        pid="$(_ppid_of "$pid")"
        guard=$(( guard + 1 ))
    done
}
_collect_ancestors "$$"

is_self() {
    case "$SELF_PIDS" in *" $1 "*) return 0 ;; esac
    return 1
}

OS="$(uname -s 2>/dev/null || echo unknown)"

# Snapshot ps ONCE, before any filtering runs, normalised to "pid secs args...".
# Darwin: BSD ps has only etime ([[dd-]hh:]mm:ss); convert it to seconds.
if [ "$OS" = "Darwin" ]; then
    PS_SNAPSHOT="$(ps -axo pid=,etime=,args= 2>/dev/null | awk '
        {
            pid = $1; etime = $2
            cmd = ""
            for (i = 3; i <= NF; i++) cmd = cmd (i > 3 ? " " : "") $i
            days = 0
            n = split(etime, dparts, "-")
            if (n == 2) { days = dparts[1]; rest = dparts[2] } else { rest = dparts[1] }
            m = split(rest, tparts, ":")
            if (m == 3)      secs = tparts[1]*3600 + tparts[2]*60 + tparts[3]
            else if (m == 2) secs = tparts[1]*60 + tparts[2]
            else             secs = tparts[1]
            secs += days * 86400
            print pid, secs, cmd
        }' || true)"
else
    PS_SNAPSHOT="$(ps -eo pid=,etimes=,args= 2>/dev/null || true)"
fi

FOUND_PIDS=""
FOUND_REPORT=""

record() {
    # $1 = pid, $2 = elapsed seconds, $3... = command
    local pid="$1" secs="$2"; shift 2
    is_self "$pid" && return 0
    case " $FOUND_PIDS " in *" $pid "*) return 0 ;; esac
    FOUND_PIDS="${FOUND_PIDS}${pid} "
    FOUND_REPORT="${FOUND_REPORT}$(printf '  pid %-8s %5sm  %s\n' "$pid" "$(( secs / 60 ))" "$(printf '%s' "$*" | cut -c1-160)")"$'\n'
}

# --- 1. Filesystem-walk binaries, matched by exact executable name ------------------------
# `find` on this host execs as `bfs`; check both names rather than assuming.
for binary in bfs find; do
    while read -r pid; do
        [ -n "$pid" ] || continue
        is_self "$pid" && continue
        line="$(printf '%s\n' "$PS_SNAPSHOT" | awk -v p="$pid" '$1==p {print; exit}')"
        [ -n "$line" ] || continue
        secs="$(printf '%s\n' "$line" | awk '{print $2}')"
        [ "${secs:-0}" -ge "$MIN_SECONDS" ] 2>/dev/null || continue
        record "$pid" "$secs" "$(printf '%s\n' "$line" | cut -d' ' -f3-)"
    done < <(pgrep -x "$binary" 2>/dev/null || true)
done

# --- Report -------------------------------------------------------------------------------
if [ -z "$FOUND_PIDS" ]; then
    echo "check-orphans: clean (nothing older than ${MIN_SECONDS}s)"
    exit 0
fi

count="$(printf '%s' "$FOUND_PIDS" | wc -w | tr -d ' ')"
echo "check-orphans: ${count} orphan candidate(s) older than ${MIN_SECONDS}s:"
printf '%s' "$FOUND_REPORT"

if $DO_KILL; then
    echo "check-orphans: killing by PID (never by pattern)"
    for pid in $FOUND_PIDS; do
        is_self "$pid" && continue
        if kill -TERM "$pid" 2>/dev/null; then
            echo "  TERM $pid"
        else
            echo "  TERM $pid — failed or already gone"
        fi
    done
    sleep 2
    for pid in $FOUND_PIDS; do
        is_self "$pid" && continue
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null && echo "  KILL $pid"
        fi
    done
else
    echo "check-orphans: report only — pass --kill to terminate these"
fi

exit 1
