#!/usr/bin/env node
// Claude Code statusline.
// Shows: model | current in-progress todo | directory + git branch/worktree |
// context-window meter.
//
// In terminals that render OSC 8 hyperlinks the branch/worktree label is
// clickable: it opens that checkout's root in the editor owning the terminal.
// Claude Code's TUI captures the mouse, so a bare click never reaches the
// terminal -- hold shift to hand the click over. Confirmed in Ghostty on
// macOS, where cmd-shift-click on the label opens VS Code on that worktree.
//
// The git segment reflects the session's ANCHORED dir (workspace.current_dir),
// never whatever a Bash command last `cd`'d into -- per-command cwd resets and
// is invisible to this render process. Enter worktrees via the native worktree
// tool (it re-anchors the session) so this segment tracks them; a worktree
// driven by per-command `cd` from the main checkout keeps showing the main
// branch because the anchor never moved.
//
// Ported from GSD's statusline (the model/dir/context/todo render only); all
// GSD-specific state, update-check, and context-monitor bridge logic dropped.
// Git branch/worktree segment added locally.

const fs = require("fs");
const path = require("path");
const os = require("os");
const { execFileSync } = require("child_process");

// Claude Code compacts about 33000 tokens below the auto-compact window: its
// docs give 400K -> ~367K, and 112 recorded compactions on a 350000 window
// start at 316627-322671 tokens.
const AUTO_COMPACT_HEADROOM_TOKENS = 33000;

const RESET = "\x1b[0m";
const DIM = "\x1b[2m";
const BOLD = "\x1b[1m";

// Marker shown before the branch name when the cwd is a linked worktree, so a
// glance tells you you are not in the main checkout.
const WORKTREE_GLYPH = "⑂";

// Terminals known to render OSC 8 hyperlinks. Everywhere else the label stays
// plain text rather than risk a terminal echoing the raw escape.
const HYPERLINK_TERMS = new Set([
  "vscode",
  "iTerm.app",
  "WezTerm",
  "ghostty",
  "Hyper",
]);

/**
 * Whether the branch label can carry a clickable OSC 8 hyperlink.
 * tmux requires explicit passthrough for OSC 8, so opt out inside it instead
 * of emitting escapes the multiplexer may mangle. STATUSLINE_NO_LINKS=1 forces
 * the plain-text form everywhere.
 */
function supportsHyperlinks(env = process.env) {
  if (env.STATUSLINE_NO_LINKS) return false;
  if (env.TMUX) return false;
  return HYPERLINK_TERMS.has(env.TERM_PROGRAM || "");
}

/**
 * URL scheme of the editor owning this terminal. Every VS Code fork reports
 * TERM_PROGRAM=vscode, so the app path in the git-askpass shim disambiguates
 * them; plain VS Code is the fallback.
 */
function editorScheme(env = process.env) {
  const app = env.VSCODE_GIT_ASKPASS_MAIN || "";
  if (/cursor/i.test(app)) return "cursor";
  if (/windsurf/i.test(app)) return "windsurf";
  return "vscode";
}

/**
 * Editor URI that opens `dir` as a folder, e.g.
 * 'vscode://file/Users/me/repo'. encodeURI leaves '#' and '?' alone, which
 * would truncate the path, so escape those two explicitly.
 */
function editorFolderUri(dir, env = process.env) {
  const encoded = encodeURI(dir).replace(/#/g, "%23").replace(/\?/g, "%3F");
  return `${editorScheme(env)}://file${encoded}`;
}

/** Wrap `text` in an OSC 8 hyperlink pointing at `uri`. */
function hyperlink(text, uri) {
  return `\x1b]8;;${uri}\x1b\\${text}\x1b]8;;\x1b\\`;
}

/**
 * Find the activeForm of the most recent in-progress todo for this session.
 * Returns '' when there is none or the todos dir is unreadable.
 */
function readActiveTask(session, claudeDir) {
  if (!session) return "";
  const todosDir = path.join(claudeDir, "todos");
  if (!fs.existsSync(todosDir)) return "";
  try {
    const files = fs
      .readdirSync(todosDir)
      .filter(
        (f) =>
          f.startsWith(session) && f.includes("-agent-") && f.endsWith(".json"),
      )
      .map((f) => ({
        name: f,
        mtime: fs.statSync(path.join(todosDir, f)).mtime,
      }))
      .sort((a, b) => b.mtime - a.mtime);
    if (files.length === 0) return "";
    const todos = JSON.parse(
      fs.readFileSync(path.join(todosDir, files[0].name), "utf8"),
    );
    const inProgress = todos.find((t) => t.status === "in_progress");
    return inProgress ? inProgress.activeForm || "" : "";
  } catch (e) {
    return "";
  }
}

/**
 * Read git branch, dirty state, and whether `dir` is a linked worktree.
 * Returns null when `dir` is not inside a git work tree or git is unavailable.
 * Fails silently: the statusline must never break on a non-git dir.
 */
function readGitInfo(dir) {
  if (!dir) return null;
  const run = (args) =>
    execFileSync("git", args, {
      cwd: dir,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
      timeout: 1000,
    }).trim();
  try {
    // One call yields the branch, the per-worktree git dir, and the shared
    // common dir. A linked worktree has a git dir distinct from the common dir.
    const out = run([
      "rev-parse",
      "--abbrev-ref",
      "HEAD",
      "--git-dir",
      "--git-common-dir",
    ]);
    const [rawBranch, gitDir, commonDir] = out.split("\n");
    let branch = rawBranch;
    if (branch === "HEAD") {
      // Detached HEAD: show the short commit instead of the literal "HEAD".
      try {
        branch = run(["rev-parse", "--short", "HEAD"]);
      } catch (e) {
        branch = "detached";
      }
    }
    const resolvedCommon = path.resolve(dir, commonDir);
    const isWorktree = path.resolve(dir, gitDir) !== resolvedCommon;
    // Repo-root name, stable across the main checkout and every linked
    // worktree: the common dir is "<repo-root>/.git", so its parent's basename
    // is the repo name. Without this the segment would show the worktree's own
    // directory (e.g. "rw-bess-BESS-1704-..."), which duplicates the branch and
    // pushes the context meter off-screen. Fall back to the cwd basename for
    // non-standard layouts (custom git dir, bare repo) where the assumption
    // does not hold.
    const repoName =
      path.basename(resolvedCommon) === ".git"
        ? path.basename(path.dirname(resolvedCommon))
        : path.basename(dir);
    let dirty = false;
    try {
      dirty = run(["status", "--porcelain"]) !== "";
    } catch (e) {
      dirty = false;
    }
    // Root of THIS checkout (the linked worktree's own dir, not the main
    // checkout), used as the hyperlink target. Kept in its own try because it
    // fails in a bare repo, where the rest of the segment still renders.
    let root = "";
    try {
      root = run(["rev-parse", "--show-toplevel"]);
    } catch (e) {
      root = "";
    }
    return { branch, dirty, isWorktree, repoName, root };
  } catch (e) {
    return null; // not a git repo, or git not on PATH
  }
}

/**
 * Percentage of the way to auto-compaction, 0-100 (null when the host reports
 * no percentage). The host's used_percentage is measured against the effective
 * auto-compact window W, so W = tokens * 100 / used_percentage; compaction
 * starts near W - AUTO_COMPACT_HEADROOM_TOKENS and the bar reads 100 there.
 * Without token counts, the host's own percentage is shown.
 */
function usedPercent(contextWindow) {
  const cw = contextWindow || {};
  let used = cw.used_percentage;
  if (typeof used !== "number" || !Number.isFinite(used)) {
    const remaining = cw.remaining_percentage;
    used = typeof remaining === "number" ? 100 - remaining : NaN;
  }
  if (typeof used !== "number" || !Number.isFinite(used)) return null;

  let pct = used;
  const tokens = cw.total_input_tokens;
  if (typeof tokens === "number" && tokens > 0 && used > 0) {
    const trigger =
      Math.round((tokens * 100) / used) - AUTO_COMPACT_HEADROOM_TOKENS;
    if (trigger > 0) pct = (tokens * 100) / trigger;
  }
  return Math.max(0, Math.min(100, Math.floor(pct)));
}

/**
 * Build the colored context-window meter segment, e.g. ' █████░░░░░ 47%'.
 * Returns '' when the host does not report context usage.
 */
function buildContextMeter(contextWindow) {
  const used = usedPercent(contextWindow);
  if (used == null) return "";

  const filled = Math.floor(used / 10);
  const bar = "█".repeat(filled) + "░".repeat(10 - filled);

  if (used < 50) return ` \x1b[32m${bar} ${used}%${RESET}`;
  if (used < 65) return ` \x1b[33m${bar} ${used}%${RESET}`;
  if (used < 80) return ` \x1b[38;5;208m${bar} ${used}%${RESET}`;
  return ` \x1b[5;31m${bar} ${used}%${RESET}`;
}

const SESSION_ID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/**
 * Record this herdr session's context fill for the director's check-in.
 * The numbers come from the host's statusline input, never from the model.
 */
function recordContext(data, env, nowMs) {
  try {
    const session = data?.session_id;
    if (env.HERDR_ENV !== "1" || typeof session !== "string") return;
    if (!SESSION_ID_RE.test(session)) return;
    const used = usedPercent(data.context_window);
    if (used == null) return;
    const base = env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude");
    const dir = path.join(base, "herdr-orch", "context");
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    const file = path.join(dir, `${session}.json`);
    const tmp = `${file}.${process.pid}.tmp`;
    const record = {
      v: 1,
      session_id: session,
      used_pct: used,
      ts: Math.floor(nowMs / 1000),
    };
    // The successor director launches with these on rollover.
    const modelId = data.model?.id;
    if (typeof modelId === "string" && modelId && modelId.length <= 64) {
      const oneM = data.context_window.context_window_size >= 1000000;
      record.model = oneM && !modelId.endsWith("[1m]") ? `${modelId}[1m]` : modelId;
    }
    const effort = data.effort?.level;
    if (typeof effort === "string" && effort && effort.length <= 16) {
      record.effort = effort;
    }
    fs.writeFileSync(tmp, JSON.stringify(record) + "\n", { mode: 0o600 });
    fs.renameSync(tmp, file);
  } catch (e) {
    // Never break the statusline over a context record.
  }
}

/**
 * Build the directory segment, suffixed with git branch/worktree info. Inside a
 * git repo the label is the repo-root name, not the cwd basename, so a linked
 * worktree reads 'rw-bess  ⑂ talon/BESS-1704/...' instead of repeating the
 * worktree's own long directory name. Outside git it falls back to the cwd
 * basename, e.g. 'Downloads'.
 */
function buildDirSegment(dir) {
  const git = readGitInfo(dir);
  if (!git) return `${DIM}${path.basename(dir)}${RESET}`;
  const wt = git.isWorktree ? `${WORKTREE_GLYPH} ` : "";
  const flag = git.dirty ? "*" : "";
  let branchLabel = `${wt}${git.branch}${flag}`;
  if (git.root && supportsHyperlinks()) {
    // Click the branch to open this checkout in the editor. Every linked
    // worktree is its own folder, so this is the shortest path from "which
    // branch is this session on" to its files.
    branchLabel = hyperlink(branchLabel, editorFolderUri(git.root));
  }
  return `${DIM}${git.repoName}  ${branchLabel}${RESET}`;
}

function render(data) {
  const model = data.model?.display_name || "Claude";
  const dir = data.workspace?.current_dir || process.cwd();
  const session = data.session_id || "";
  const claudeDir =
    process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude");

  const ctx = buildContextMeter(data.context_window);
  const task = readActiveTask(session, claudeDir);

  const modelSeg = `${DIM}${model}${RESET}`;
  const dirSeg = buildDirSegment(dir);

  // Context meter leads the line so a long branch/dir can never push it
  // off-screen. buildContextMeter returns a leading-space form built for
  // end-of-line use; trim it for mid-line placement, and omit the segment
  // entirely when the host reports no context.
  const segments = [];
  if (ctx) segments.push(ctx.trimStart());
  segments.push(modelSeg);
  if (task) segments.push(`${BOLD}${task}${RESET}`);
  segments.push(dirSeg);
  return segments.join(" │ ");
}

function main() {
  let input = "";
  // Exit silently if stdin never closes (pipe issues), instead of hanging.
  const timeout = setTimeout(() => process.exit(0), 3000);
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", (chunk) => {
    input += chunk;
  });
  process.stdin.on("end", () => {
    clearTimeout(timeout);
    try {
      const data = JSON.parse(input);
      process.stdout.write(render(data));
      recordContext(data, process.env, Date.now());
    } catch (e) {
      // Silent fail: never break the host's statusline on bad input.
    }
  });
}

module.exports = {
  render,
  buildContextMeter,
  usedPercent,
  recordContext,
  readActiveTask,
  readGitInfo,
  buildDirSegment,
  supportsHyperlinks,
  editorScheme,
  editorFolderUri,
  hyperlink,
};

if (require.main === module) main();
