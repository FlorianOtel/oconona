// oconona.js — OpenCode v2 plugin that publishes orchestra session state onto the
// harness (top-level) OpenCode session, as `metadata.orchestra`, so the OC client can
// show a badge for an active /brain or /duo run.
//
// Contract (ACKed; see the session dir RESEARCH.md "Orchestra v2 contract"):
//   metadata.orchestra = {
//     version: 1,
//     mode: "brain" | "duo",
//     title: string,                       // badge text, truncated to 48 characters
//     active: boolean,
//     updatedAt: number,                   // epoch milliseconds
//     parserWarnings?: [{code, message}],  // from telemetry.json parser_warnings
//     outcome?: "pass" | "fix-loop" | "block" | "abandoned"
//   }
//
// How it finds the run: every orchestra session dir lives under
// ~/.config/opencode/orchestra/sessions/<dir>/. The dir whose .oc-session-id sidecar
// equals the harness session id is the one this plugin reads.
//
// Worktree tools (Phase 5.2), registered for every session and refused for subagents:
//   orchestra_enter_worktree {path}   move THIS session into an existing linked worktree of
//                                     its own project (session.move), then write the
//                                     worktree sidecars into the session dir.
//   orchestra_exit_worktree {action}  move THIS session back to its main checkout (read from
//                                     the worktree's git common dir). action must be "keep".
//                                     Never deletes or edits a worktree, branch or sidecar.
// Sidecars written into the session dir matched by .oc-session-id (read by
// scripts/orchestra-worktree-merge.sh):
//   .worktree-path     absolute linked-worktree path (required by the merge script)
//   .worktree-branch   branch checked out in that worktree
//   .main-checkout     absolute main checkout root
// Errors from the tools are thrown from execute; the OpenCode tool adapter turns them into
// tool errors for the model. They never escape the server as exceptions.
// Edit guard (Phase 6.1), tool.execute.before:
//   While a /brain or /duo run is in flight (.brain-inflight / .duo-inflight in the session dir
//   whose .oc-session-id is the calling session), the TOP-LEVEL session may not change project
//   files with edit / write / patch / apply_patch / multiedit. Writes whose target resolves inside
//   that session dir (RESEARCH.md, PLAN.md, TASKS.json, review-comments.md, .outcome, ...) are
//   allowed. Subagent sessions (parentID set) are never blocked. bash is NOT blocked: it is too
//   broad to police by name, and CC's guard does not block it either. Any internal error in the
//   guard fails open (logged). A patch whose target list cannot be read is denied.
//
// Orphan events (Phase 6.2, best effort): session.deleted, session.execution.failed and
// session.execution.interrupted for a session that owns an inflight marker are appended as one
// line each to <session dir>/.orphan-events. Nothing is cleaned up automatically; the operator
// runs scripts/check-orphans.sh and orchestra-cleanup.sh.
//
// Hard rules (this code runs inside the OpenCode server process, on every shell call):
//   - never throw out of the hook; every failure is logged and swallowed
//   - only bounded, read-mostly filesystem work; git calls are time-limited
//   - only ever write to the session whose id matched a .oc-session-id sidecar
//   - no secrets in logs
//
// Only node: builtins are imported; the plugin needs no npm packages.

import { execFile } from "node:child_process";
import { appendFile, readFile, readdir, realpath, rename, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

// Version of the metadata.orchestra contract written by this plugin.
const CONTRACT_VERSION = 1;

// Badge text limit from the contract.
const TITLE_MAX_CHARS = 48;

// While a run is active, refresh updatedAt at most once an hour.
const REFRESH_INTERVAL_MS = 60 * 60 * 1000;

// Values the cleanup script may write to .outcome. Anything else is ignored.
const OUTCOMES = new Set(["pass", "fix-loop", "block", "abandoned"]);

// Inflight marker files, checked in order. Each marker's file content is the run title.
const MODE_MARKERS = [
  [".brain-inflight", "brain"],
  [".duo-inflight", "duo"],
];

// Read a small text file. Returns undefined when it is missing or unreadable.
async function readText(file) {
  try {
    return await readFile(file, "utf8");
  } catch {
    return undefined;
  }
}

// Truncate to TITLE_MAX_CHARS characters (not UTF-16 code units, so emoji are not split).
function truncateTitle(text) {
  return Array.from(text).slice(0, TITLE_MAX_CHARS).join("");
}

// Find the most recently modified orchestra dir whose .oc-session-id matches sessionID.
// Returns the dir path, or undefined when nothing matches (the plugin is then inert).
async function findSessionDir(sessionsRoot, sessionID) {
  let names;
  try {
    names = await readdir(sessionsRoot);
  } catch {
    // No orchestra sessions directory on this host: nothing to publish.
    return undefined;
  }

  let best;
  for (const name of names) {
    const dir = path.join(sessionsRoot, name);
    const sidecar = await readText(path.join(dir, ".oc-session-id"));
    // The sidecar is trimmed before comparing; an empty sidecar never matches.
    if (!sidecar || sidecar.trim() !== sessionID) continue;

    const info = await stat(dir).catch(() => undefined);
    if (!info || !info.isDirectory()) continue;
    if (!best || info.mtimeMs > best.mtimeMs) best = { dir, mtimeMs: info.mtimeMs };
  }
  return best?.dir;
}

// Read telemetry.json parser_warnings, keeping only well-formed {code, message} string pairs.
// Returns undefined when telemetry.json is absent or unparseable, so the key is omitted.
async function readParserWarnings(dir) {
  const text = await readText(path.join(dir, "telemetry.json"));
  if (text === undefined) return undefined;

  let telemetry;
  try {
    telemetry = JSON.parse(text);
  } catch {
    return undefined;
  }

  const warnings = Array.isArray(telemetry?.parser_warnings) ? telemetry.parser_warnings : [];
  return warnings
    .filter((w) => w && typeof w.code === "string" && typeof w.message === "string")
    .map((w) => ({ code: w.code, message: w.message }));
}

// Derive the published state for one run from its sidecar files.
//   last: the state published earlier for this harness session (undefined if none).
// Returns undefined when there is nothing to say: no marker now and no earlier publish.
async function deriveState(dir, last) {
  // An inflight marker means the run is active; its content is the title.
  let mode;
  let title;
  for (const [marker, markerMode] of MODE_MARKERS) {
    const text = await readText(path.join(dir, marker));
    if (text !== undefined) {
      mode = markerMode;
      title = truncateTitle(text.trim());
      break;
    }
  }

  const active = mode !== undefined;
  if (!active) {
    // Marker gone: the run has ended. Keep the mode and title we last published.
    if (!last) return undefined;
    mode = last.mode;
    title = last.title;
  }

  const state = { mode, title, active };

  // A finished run carries its outcome in .outcome.
  if (!active) {
    const outcome = (await readText(path.join(dir, ".outcome")))?.trim();
    if (OUTCOMES.has(outcome)) state.outcome = outcome;
  }

  // telemetry.json is written by the summariser at the end of a run.
  const parserWarnings = await readParserWarnings(dir);
  if (parserWarnings !== undefined) state.parserWarnings = parserWarnings;

  return state;
}

// Orchestra state root for the session dirs (global, not project-local).
const SESSIONS_ROOT = path.join(os.homedir(), ".config", "opencode", "orchestra", "sessions");

// Write metadata.orchestra onto the harness session.
// Read-modify-write: other metadata keys on the session are preserved.
async function publish(ctx, sessionID, state, now) {
  const session = await ctx.session.get({ sessionID });
  const existing = session?.metadata;
  const metadata =
    existing && typeof existing === "object" && !Array.isArray(existing) ? { ...existing } : {};

  metadata.orchestra = { version: CONTRACT_VERSION, ...state, updatedAt: now };
  await ctx.session.update({ sessionID, metadata });
}

// Turn an unknown thrown value into a short message for the log.
function errorText(err) {
  return err instanceof Error ? err.message : String(err);
}

// ── Worktree tools (Phase 5.2) ─────────────────────────────────────────────

// Time limit for each git call; the tools run inside the server process.
const GIT_TIMEOUT_MS = 10 * 1000;

// Run git in dir and resolve to its trimmed stdout. Rejects on any failure.
function git(dir, args) {
  return new Promise((resolve, reject) => {
    execFile("git", ["-C", dir, ...args], { timeout: GIT_TIMEOUT_MS, maxBuffer: 1024 * 1024 }, (err, stdout) => {
      if (err) reject(new Error(`git ${args[0]} failed in ${dir}`));
      else resolve(String(stdout).trim());
    });
  });
}

// Git layout of a directory. linked is true for a linked worktree, false for the main
// checkout. main is the main checkout root (parent of the common git dir).
async function gitLayout(dir) {
  const gitDir = await git(dir, ["rev-parse", "--path-format=absolute", "--git-dir"]);
  const commonDir = await git(dir, ["rev-parse", "--path-format=absolute", "--git-common-dir"]);
  const real = await realpath(gitDir);
  const common = await realpath(commonDir);
  return { gitDir: real, commonDir: common, linked: real !== common, main: path.dirname(common) };
}

// Resolve dir to a real path that is the top level of its own checkout.
async function checkoutRoot(dir) {
  const real = await realpath(dir);
  const top = await realpath(await git(real, ["rev-parse", "--show-toplevel"]));
  if (top !== real) throw new Error(`not the top level of a git checkout: ${dir}`);
  return real;
}

// Load the calling session and refuse subagents (sessions with a parentID).
async function callerSession(ctx, sessionID) {
  if (typeof sessionID !== "string" || sessionID === "") throw new Error("no calling session id");
  const session = await ctx.session.get({ sessionID });
  if (!session) throw new Error("calling session not found");
  if (session.parentID) throw new Error("worktree tools are for the top-level (Brain/Duo) session only");
  return session;
}

// The directory the session currently runs in. Field names follow the OpenCode 2.4.3 Session.Info.
function sessionDirectory(session) {
  const dir = session?.location?.directory ?? session?.directory;
  if (typeof dir !== "string" || !path.isAbsolute(dir)) throw new Error("cannot read the session directory");
  return dir;
}

// Write the worktree sidecars into the session dir matched by .oc-session-id.
// Returns a warning string when no session dir matches; the move has already happened.
async function writeWorktreeSidecars(sessionID, values) {
  const dir = await findSessionDir(SESSIONS_ROOT, sessionID);
  if (!dir) return `no session dir with .oc-session-id=${sessionID}; worktree sidecars not written`;
  for (const [name, value] of Object.entries(values)) {
    const file = path.join(dir, name);
    const tmp = `${file}.tmp`;
    await writeFile(tmp, `${value}\n`, "utf8");
    await rename(tmp, file);
  }
  return undefined;
}

// orchestra_enter_worktree: move the calling session into a linked worktree of its project.
async function enterWorktree(ctx, sessionID, rawPath) {
  if (typeof rawPath !== "string" || !path.isAbsolute(rawPath)) {
    throw new Error("path must be an absolute directory path of a linked worktree");
  }
  const session = await callerSession(ctx, sessionID);
  const current = await realpath(sessionDirectory(session));

  const target = await realpath(rawPath).catch(() => {
    throw new Error(`not an existing directory: ${rawPath}`);
  });
  await checkoutRoot(target);
  const targetLayout = await gitLayout(target);
  if (!targetLayout.linked) throw new Error(`not a linked worktree (it is a main checkout): ${target}`);

  const currentLayout = await gitLayout(current);
  if (targetLayout.commonDir !== currentLayout.commonDir) {
    throw new Error(`worktree belongs to a different repository than the session project: ${target}`);
  }

  const branch = await git(target, ["rev-parse", "--abbrev-ref", "HEAD"]);
  if (branch === "HEAD") throw new Error(`worktree is on a detached HEAD; check out a branch first: ${target}`);

  if (target !== current) await ctx.session.move({ sessionID, directory: target });

  const warning = await writeWorktreeSidecars(sessionID, {
    ".worktree-path": target,
    ".worktree-branch": branch,
    ".main-checkout": targetLayout.main,
  });
  const lines = [`Session moved to worktree: ${target}`, `branch=${branch}`, `main=${targetLayout.main}`];
  if (warning) lines.push(`WARN: ${warning}`);
  return { content: lines.join("\n"), metadata: { directory: target, branch, main: targetLayout.main } };
}

// orchestra_exit_worktree: move the calling session back to its main checkout. Keeps the worktree.
async function exitWorktree(ctx, sessionID, action) {
  if (action !== "keep") {
    throw new Error('action must be "keep": this tool only moves the session back to the main checkout');
  }
  const session = await callerSession(ctx, sessionID);
  const current = await realpath(sessionDirectory(session));
  const layout = await gitLayout(current);
  if (!layout.linked) {
    return { content: `Session is already in the main checkout: ${current}`, metadata: { directory: current } };
  }

  const main = await checkoutRoot(layout.main);
  const mainLayout = await gitLayout(main);
  if (mainLayout.linked || mainLayout.commonDir !== layout.commonDir) {
    throw new Error(`cannot find the main checkout of the worktree: ${current}`);
  }

  await ctx.session.move({ sessionID, directory: main });
  return {
    content: `Session moved back to the main checkout: ${main}\nWorktree kept (nothing deleted): ${current}`,
    metadata: { directory: main, worktree: current },
  };
}

// Register the two worktree tools. Runs once in setup; a registration failure is logged only.
async function registerWorktreeTools(ctx) {
  await ctx.tool.transform((editor) => {
    editor.add({
      name: "orchestra_enter_worktree",
      description:
        "Move the current top-level session into an existing linked git worktree of its own project, " +
        "and record the worktree in the orchestra session dir. The move applies at the next step boundary. " +
        "Refused in subagent sessions.",
      input: {
        type: "object",
        properties: {
          path: { type: "string", description: "Absolute path of the linked worktree (its top-level directory)." },
        },
        required: ["path"],
        additionalProperties: false,
      },
      execute: async (input, context) => enterWorktree(ctx, context?.sessionID, input?.path),
    });
    editor.add({
      name: "orchestra_exit_worktree",
      description:
        "Move the current top-level session back to the main checkout of its project. Keeps the worktree: " +
        'nothing is deleted. Use action "keep". Refused in subagent sessions.',
      input: {
        type: "object",
        properties: {
          action: { type: "string", enum: ["keep"], description: 'Must be "keep".' },
        },
        required: ["action"],
        additionalProperties: false,
      },
      execute: async (input, context) => exitWorktree(ctx, context?.sessionID, input?.action),
    });
  });
}

// ── Edit guard (Phase 6.1) ─────────────────────────────────────────────────

// Tool ids that change files. Literal ids found in the OpenCode 2.4.3 binary (edit, write, patch,
// apply_patch) and core/src/tool/plugin/{edit,write,patch}.ts. "multiedit" was not found in 2.4.3;
// it is listed so a build that registers it is covered.
const EDIT_TOOLS = new Set(["edit", "write", "patch", "apply_patch", "multiedit"]);

// Marker files that mean a /brain or /duo run is in flight.
const INFLIGHT_FILES = [".brain-inflight", ".duo-inflight"];

// How long a marker lookup is reused, so a burst of edit calls does not rescan the sessions root.
const MARKER_CACHE_MS = 2 * 1000;

const EDIT_DENIED =
  "oconona: /brain|/duo is active — project edits go through the Actor subagent (dispatch `subagent` agent=actor). Session-dir artefacts are exempt.";

// sessionID -> { at, dirs }. Entries are dropped after MARKER_CACHE_MS; the map is cleared when it grows.
const markerCache = new Map();

async function fileExists(file) {
  try {
    await stat(file);
    return true;
  } catch {
    return false;
  }
}

// Session dirs whose .oc-session-id equals sessionID and that carry an inflight marker.
async function inflightDirsFor(sessionID) {
  let names;
  try {
    names = await readdir(SESSIONS_ROOT);
  } catch {
    return [];
  }
  const dirs = [];
  for (const name of names) {
    const dir = path.join(SESSIONS_ROOT, name);
    const sidecar = await readText(path.join(dir, ".oc-session-id"));
    if (!sidecar || sidecar.trim() !== sessionID) continue;
    for (const marker of INFLIGHT_FILES) {
      if (await fileExists(path.join(dir, marker))) {
        dirs.push(dir);
        break;
      }
    }
  }
  return dirs;
}

// Cached variant of inflightDirsFor, used on the per-call hot path.
async function cachedInflightDirs(sessionID) {
  const now = Date.now();
  const hit = markerCache.get(sessionID);
  if (hit && now - hit.at < MARKER_CACHE_MS) return hit.dirs;
  const dirs = await inflightDirsFor(sessionID);
  if (markerCache.size > 200) markerCache.clear();
  markerCache.set(sessionID, { at: now, dirs });
  return dirs;
}

// Paths named by an apply_patch / patch body: "*** Add File:", "*** Update File:",
// "*** Delete File:" and the "*** Move to:" destination.
function patchTargets(patchText) {
  const targets = [];
  for (const line of patchText.split(/\r?\n/)) {
    const match = /^\*\*\* (?:Add File|Update File|Delete File|Move to):\s*(.+?)\s*$/.exec(line);
    if (match) targets.push(match[1]);
  }
  return targets;
}

// Target paths of one edit-tool call, from its input. Returns [] when the shape is not understood.
//   edit / write: input.path (also accepts filePath / file_path)
//   patch / apply_patch: input.patchText (headers parsed)
//   multiedit: input.edits[] each with a path
function editTargets(input) {
  if (!input || typeof input !== "object") return [];
  if (typeof input.patchText === "string") return patchTargets(input.patchText);
  const direct = input.path ?? input.filePath ?? input.file_path;
  if (typeof direct === "string" && direct !== "") return [direct];
  if (Array.isArray(input.edits)) {
    return input.edits
      .map((edit) => edit?.path ?? edit?.filePath ?? edit?.file_path)
      .filter((p) => typeof p === "string" && p !== "");
  }
  return [];
}

// Absolute path of target with symlinks followed on the longest existing prefix, so a write
// through a symlink inside the session dir cannot escape it. Relative targets resolve against base.
async function resolveTarget(base, target) {
  let current = path.resolve(base, target);
  const tail = [];
  for (;;) {
    try {
      const real = await realpath(current);
      return path.join(real, ...tail.reverse());
    } catch {
      const parent = path.dirname(current);
      if (parent === current) return path.join(current, ...tail.reverse());
      tail.push(path.basename(current));
      current = parent;
    }
  }
}

// Returns { target } when the call must be denied, undefined when it may run.
// Throws on internal failure; the caller fails open.
async function decideEdit(ctx, event) {
  if (!EDIT_TOOLS.has(event.tool)) return undefined;
  const sessionID = event.sessionID;
  if (typeof sessionID !== "string" || sessionID === "") return undefined;

  // Cheap filesystem check first: a subagent or an idle session has no marker and costs no API call.
  const dirs = await cachedInflightDirs(sessionID);
  if (dirs.length === 0) return undefined;

  // Only the top-level session is guarded; subagents (parentID set) may edit.
  const session = await ctx.session.get({ sessionID });
  if (!session || session.parentID) return undefined;

  const base = sessionDirectory(session);
  const targets = editTargets(event.input);
  // No readable target: cannot show it is an artefact, so deny.
  if (targets.length === 0) return { target: "(no target path in input)" };

  const roots = await Promise.all(dirs.map((dir) => realpath(dir).catch(() => dir)));
  for (const target of targets) {
    const resolved = await resolveTarget(base, target);
    const inside = roots.some((root) => resolved === root || resolved.startsWith(root + path.sep));
    if (!inside) return { target: resolved };
  }
  return undefined;
}

// ── Orphan events (Phase 6.2, best effort) ─────────────────────────────────

const ORPHAN_EVENT_TYPES = new Set([
  "session.deleted",
  "session.execution.failed",
  "session.execution.interrupted",
]);

// Append one line to .orphan-events in every inflight session dir of sessionID. Never cleans up.
async function recordOrphanEvent(type, sessionID) {
  const dirs = await inflightDirsFor(sessionID);
  for (const dir of dirs) {
    const line = `${new Date().toISOString()} ${type} sessionID=${sessionID}\n`;
    await appendFile(path.join(dir, ".orphan-events"), line, "utf8");
  }
}

// Subscribe to the event bus and record orphan events. Runs detached; any failure is logged only.
function startOrphanWatch(ctx) {
  const subscribe = ctx.event?.subscribe;
  if (typeof subscribe !== "function") {
    console.error("[oconona plugin] ctx.event.subscribe unavailable; .orphan-events not written");
    return;
  }
  (async () => {
    try {
      const stream = subscribe.call(ctx.event);
      if (!stream || typeof stream[Symbol.asyncIterator] !== "function") {
        console.error("[oconona plugin] event subscription is not async-iterable; .orphan-events not written");
        return;
      }
      for await (const event of stream) {
        const type = event?.type;
        if (!ORPHAN_EVENT_TYPES.has(type)) continue;
        const sessionID = event?.data?.sessionID ?? event?.properties?.sessionID;
        if (typeof sessionID !== "string" || sessionID === "") continue;
        try {
          await recordOrphanEvent(type, sessionID);
        } catch (err) {
          console.error("[oconona plugin] orphan event record failed:", errorText(err));
        }
      }
    } catch (err) {
      console.error("[oconona plugin] orphan event watch stopped:", errorText(err));
    }
  })();
}

export default {
  id: "oconona",

  async setup(ctx) {
    // Last state published per harness session id. Kept in memory only, so a server
    // restart forgets it; a finished run is then not re-published until a marker appears again.
    const published = new Map();

    const sessionsRoot = SESSIONS_ROOT;

    // Worktree tools are best effort: a registration failure must not break the metadata hook.
    try {
      await registerWorktreeTools(ctx);
    } catch (err) {
      console.error("[oconona plugin] worktree tool registration failed:", errorText(err));
    }

    await ctx.tool.hook("execute.after", async (event) => {
      try {
        // Only completed shell calls can carry a run's state change; ignore everything else.
        if (event.tool !== "shell" || event.status !== "completed") return;

        const sessionID = event.sessionID;
        const dir = await findSessionDir(sessionsRoot, sessionID);
        if (!dir) return;

        const last = published.get(sessionID);
        const state = await deriveState(dir, last?.state);
        if (!state) return;

        // Publish when the state changed, or when an active run's updatedAt is due a refresh.
        const now = Date.now();
        const key = JSON.stringify(state);
        const refreshDue = state.active && last !== undefined && now - last.publishedAt > REFRESH_INTERVAL_MS;
        if (last !== undefined && last.key === key && !refreshDue) return;

        await publish(ctx, sessionID, state, now);
        published.set(sessionID, { state, key, publishedAt: now });
      } catch (err) {
        // Never let the hook throw into the server; log a short message and move on.
        console.error("[oconona plugin] orchestra metadata publish failed:", errorText(err));
      }
    });

    // Edit guard. A thrown error is the deny signal; every other failure fails open.
    await ctx.tool.hook("execute.before", async (event) => {
      let decision;
      try {
        decision = await decideEdit(ctx, event);
      } catch (err) {
        console.error("[oconona plugin] edit guard failed open:", errorText(err));
        return;
      }
      if (decision) {
        console.error(`[oconona plugin] edit guard denied ${event.tool}: ${decision.target}`);
        throw new Error(EDIT_DENIED);
      }
    });

    // Orphan events (best effort, detached).
    startOrphanWatch(ctx);
  },
};
