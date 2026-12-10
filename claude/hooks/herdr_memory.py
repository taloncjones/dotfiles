#!/usr/bin/env python3
"""Per-repo memory store: owner messages, owner requests, links and decisions.

One SQLite file per repository (`<state>/<slug>/memory.sqlite3`), machine-local.
Every write runs under the core's owner lock; the core calls into this module
and owns argument parsing, fencing and exit codes. See
claude/skills/herdr-orchestration/references/state-layout.md.
"""

import contextlib
import importlib.util
import json
import os
import re
import secrets
import shlex
import sqlite3
import stat
import sys
import time
import urllib.parse
from pathlib import Path

STORE_NAME = "memory.sqlite3"
ROLLOVER_PROMPT = "resume director"  # successor launch prompt; never an owner message
MARKER_NAME = "decisions.migrated"
LEGACY_NAME = "decisions.jsonl"
SCHEMA_VERSION = "1"
MESSAGE_MAX = 32000
MESSAGE_CUT = "[cut at 32000 characters]"
REQUEST_TEXT_MAX = 500
LINK_TITLE_MAX = 120
LINK_URL_MAX = 2048
LINK_KINDS = ("artifact", "prd", "doc", "pr", "other")
REQUEST_OUTCOMES = ("done", "dropped", "superseded")
LINE_MAX = 300
BRIEF_MAX = 2500
BRIEF_REQUESTS = 8
BRIEF_MESSAGES = 5
VIEW_LIMIT = 20
CORE_CLI = "python3 ~/.claude/hooks/herdr_orch_core.py"
LOST_MESSAGE = "memory: store missing after migration; see state-layout.md recovery"

SCHEMA = """
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE messages (
  id TEXT PRIMARY KEY, ts TEXT, session TEXT,
  source TEXT CHECK (source IN ('chat','answer')), text TEXT, transcript TEXT);
CREATE TABLE message_refs (
  message_id TEXT, ref_kind TEXT CHECK (ref_kind IN ('request','decision','task','ack')),
  ref_id TEXT, ts TEXT, PRIMARY KEY (message_id, ref_kind, ref_id));
CREATE TABLE requests (
  id TEXT PRIMARY KEY, ts TEXT, task TEXT, text TEXT,
  status TEXT CHECK (status IN ('open','done','dropped','superseded')),
  closed_ts TEXT, note TEXT, session TEXT, fence INTEGER);
CREATE TABLE links (
  id TEXT PRIMARY KEY, ts TEXT, task TEXT, kind TEXT, url TEXT, title TEXT,
  retired_ts TEXT, session TEXT, fence INTEGER, UNIQUE (task, url));
CREATE TABLE decisions (seq INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, rec TEXT NOT NULL);
"""


class StoreError(ValueError):
    """A store refusal the core turns into a message and an exit code."""

    code = 1


class StoreLost(StoreError):
    def __init__(self, message=LOST_MESSAGE):
        super().__init__(message)


class StoreUnreadable(StoreError):
    def __init__(self):
        super().__init__("memory: unreadable store")


class UnknownId(StoreError):
    code = 2


class Retired(StoreError):
    code = 2

    def __init__(self):
        super().__init__("decisions: store retired for rollback; "
                         "run memory reimport-decisions to resume")


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def new_id():
    return secrets.token_hex(6)


def _fault(point):
    """Crash on purpose at a named point; the tests use it to leave real crash state."""
    if os.environ.get("HERDR_MEMORY_FAULT") == point:
        os._exit(97)


def store_path(rd):
    return Path(rd) / STORE_NAME


def marker_path(rd):
    return Path(rd) / MARKER_NAME


def _fsync_dir(path):
    fd = os.open(str(path), os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def valid_link_url(url):
    """The fleet panel's safeHttps rule: https, at most 2048 characters, no whitespace
    or control character."""
    if not isinstance(url, str) or not url.startswith("https://") or len(url) > LINK_URL_MAX:
        return False
    return not any(c.isspace() or ord(c) < 0x20 or 0x7F <= ord(c) <= 0x9F for c in url)


def parse_decisions(text):
    """v1 dict lines in order. A bad line is skipped, and so is a record whose id, or a
    retire's retires, is not a string."""
    out = []
    for line in text.splitlines():
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if not isinstance(rec, dict) or rec.get("v") != 1 or not isinstance(rec.get("id"), str):
            continue
        if rec.get("event") == "retire" and not isinstance(rec.get("retires"), str):
            continue
        out.append(rec)
    return out


def _read_legacy(rd):
    path = Path(rd) / LEGACY_NAME
    try:
        fd = os.open(str(path), os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0))
    except FileNotFoundError:
        return []
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError("payload must be a regular file")
        return parse_decisions(stream.read().decode("utf-8"))


def _dump(rec):
    return json.dumps(rec, sort_keys=True)


# --- open rules ------------------------------------------------------------

def _check_regular(path):
    """True when path is a regular, non-link file; False when absent; else StoreUnreadable."""
    try:
        st = os.lstat(str(path))
    except FileNotFoundError:
        return False
    if not stat.S_ISREG(st.st_mode):
        raise StoreUnreadable()
    return True


def _open(path):
    uri = "file:" + urllib.parse.quote(str(path)) + "?mode=rw"
    conn = sqlite3.connect(uri, uri=True, timeout=5.0, isolation_level=None)
    conn.execute("PRAGMA busy_timeout = 5000")
    conn.execute("PRAGMA synchronous = FULL")
    return conn


def _meta(conn):
    try:
        return dict(conn.execute("SELECT key, value FROM meta").fetchall())
    except sqlite3.DatabaseError:
        return None


def _build(rd):
    """Create the store whole: build a temp file, then rename it into place."""
    rd = Path(rd)
    rd.mkdir(parents=True, exist_ok=True)
    for stale in rd.glob(STORE_NAME + ".tmp-*"):
        with contextlib.suppress(OSError):
            stale.unlink()
    tmp = rd / f"{STORE_NAME}.tmp-{os.getpid()}"
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    os.close(fd)
    try:
        conn = _open(tmp)
        try:
            conn.executescript("BEGIN;" + SCHEMA)
            conn.execute("INSERT INTO meta VALUES ('schema', ?)", (SCHEMA_VERSION,))
            conn.execute("COMMIT")
        finally:
            conn.close()
    except sqlite3.Error as exc:
        raise StoreError(f"store build failed ({exc})") from exc
    fd = os.open(str(tmp), os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    _fault("build-before-rename")
    os.rename(str(tmp), str(store_path(rd)))
    _fsync_dir(rd)


def connect(rd, write):
    """Open the store. A read of a missing store returns None and creates nothing;
    a write (owner lock held) refuses after-migration loss, then builds a missing store."""
    path = store_path(rd)
    marker = marker_path(rd).exists()
    present = _check_regular(path)
    if not present:
        if not write:
            if marker:
                raise StoreLost()
            return None
        if marker:
            raise StoreLost()
        _build(rd)
    try:
        conn = _open(path)
        meta = _meta(conn)
    except sqlite3.Error:
        raise StoreLost() if marker else StoreUnreadable()
    if meta is None:
        conn.close()
        raise StoreLost() if marker else StoreUnreadable()
    if write and marker and "decisions_imported" not in meta:
        conn.close()
        raise StoreLost()
    return conn


# --- decisions -------------------------------------------------------------

def import_legacy_decisions(conn, rd):
    """Insert the legacy records whose id the table lacks, in file order. -> count."""
    count = 0
    for rec in _read_legacy(rd):
        cur = conn.execute("INSERT OR IGNORE INTO decisions (id, rec) VALUES (?, ?)",
                           (rec["id"], _dump(rec)))
        count += cur.rowcount
    return count


@contextlib.contextmanager
def write_txn(rd, decisions=False, skip_import=False):
    """One write transaction under the owner lock: open (building if absent), import
    the legacy decisions, yield the connection, commit, then write the marker."""
    conn = connect(rd, write=True)
    assert conn is not None
    try:
        conn.execute("BEGIN IMMEDIATE")
        restored = "legacy_restored" in (_meta(conn) or {})
        if restored and decisions:
            raise Retired()
        if not restored and not skip_import:
            import_legacy_decisions(conn, rd)
            conn.execute("INSERT OR REPLACE INTO meta VALUES ('decisions_imported', ?)", (now_iso(),))
        yield conn
        _fault("txn-before-commit")
        conn.execute("COMMIT")
    except sqlite3.Error as exc:
        _rollback(conn)
        raise StoreError(f"memory: store write failed ({exc})") from exc
    except BaseException:
        _rollback(conn)
        raise
    finally:
        conn.close()
    _fault("import-before-marker")
    if not marker_path(rd).exists():
        _write_marker(rd)


def _rollback(conn):
    with contextlib.suppress(sqlite3.Error):
        if conn.in_transaction:
            conn.execute("ROLLBACK")


def _write_marker(rd):
    data = json.dumps({"v": 1, "ts": now_iso()}).encode()
    tmp = Path(rd) / f"{MARKER_NAME}.tmp-{os.getpid()}"
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.rename(str(tmp), str(marker_path(rd)))
    _fsync_dir(rd)


def decision_records(rd):
    """The table's records in write order; None when the legacy file is the source
    (no store yet, or restored for rollback); StoreLost when the marker outlives the store."""
    conn = connect(rd, write=False)
    if conn is None:
        return None
    try:
        meta = _meta(conn)
        if meta is None:
            raise StoreLost() if marker_path(rd).exists() else StoreUnreadable()
        if "legacy_restored" in meta:
            return None
        if "decisions_imported" not in meta:
            if marker_path(rd).exists():
                raise StoreLost()
            return None
        out = []
        for (rec,) in conn.execute("SELECT rec FROM decisions ORDER BY seq"):
            out.extend(parse_decisions(rec))
        return out
    finally:
        conn.close()


def _add_refs(conn, message_ids, kind, ref_id):
    for mid in message_ids:
        conn.execute("INSERT OR IGNORE INTO message_refs VALUES (?, ?, ?, ?)",
                     (mid, kind, ref_id, now_iso()))


def _require_messages(conn, message_ids):
    for mid in message_ids:
        if conn.execute("SELECT 1 FROM messages WHERE id = ?", (mid,)).fetchone() is None:
            raise UnknownId(f"unknown message id: {mid}")


def append_decision_records(rd, recs, message_ids=()):
    """Append decision records (and refs from message_ids to the first decision)
    in one transaction."""
    with write_txn(rd, decisions=True) as conn:
        _require_messages(conn, message_ids)
        for rec in recs:
            conn.execute("INSERT INTO decisions (id, rec) VALUES (?, ?)", (rec["id"], _dump(rec)))
        if message_ids and recs:
            _add_refs(conn, message_ids, "decision", recs[0]["id"])


def export_decisions(rd):
    """Every table record as one legacy-compatible JSON line, in seq order."""
    conn = connect(rd, write=False)
    if conn is None:
        return "".join(_dump(r) + "\n" for r in _read_legacy(rd))
    try:
        return "".join(rec + "\n" for (rec,) in conn.execute("SELECT rec FROM decisions ORDER BY seq"))
    finally:
        conn.close()


def restore_legacy_decisions(rd):
    """Publish the table as decisions.jsonl and mark the store retired. -> record count.
    A rerun after an interruption repeats every step; after success it is a no-op."""
    rd = Path(rd)
    with write_txn(rd) as conn:
        data = "".join(rec + "\n" for (rec,) in conn.execute("SELECT rec FROM decisions ORDER BY seq"))
        if conn.execute("SELECT 1 FROM meta WHERE key = 'legacy_restored'").fetchone():
            return data.count("\n")
        legacy = rd / LEGACY_NAME
        tmp = rd / f"{LEGACY_NAME}.restore-{os.getpid()}"
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0), 0o600)
        with os.fdopen(fd, "wb") as stream:
            stream.write(data.encode("utf-8"))
            stream.flush()
            os.fsync(stream.fileno())
        if [_dump(r) for r in parse_decisions(tmp.read_text(encoding="utf-8"))] != data.splitlines():
            tmp.unlink()
            raise StoreError("memory: restore export does not match the table")
        _fault("restore-before-publish")
        backup = rd / (LEGACY_NAME + ".pre-restore")
        if legacy.exists() and legacy.read_bytes() != data.encode("utf-8"):
            with contextlib.suppress(FileNotFoundError):
                backup.unlink()
            os.link(str(legacy), str(backup))
        os.rename(str(tmp), str(legacy))
        _fsync_dir(rd)
        _fault("restore-before-flag")
        conn.execute("INSERT OR REPLACE INTO meta VALUES ('legacy_restored', ?)", (now_iso(),))
        return data.count("\n")


def reimport_decisions(rd):
    """Import the legacy file's unseen ids and clear the rollback flag. -> records imported."""
    with write_txn(rd, skip_import=True) as conn:
        count = import_legacy_decisions(conn, rd)
        conn.execute("DELETE FROM meta WHERE key = 'legacy_restored'")
        return count


# --- messages --------------------------------------------------------------

def filtered_message(text):
    """True for text the capture verb skips: empty, machine prompts, a bare slash command."""
    if not text.strip():
        return True
    if text.startswith(("herdr-wake v=1 ", "<task-notification>")):
        return True
    if text.strip() == ROLLOVER_PROMPT:
        return True
    return re.fullmatch(r"/[A-Za-z][A-Za-z0-9:_-]*", text.strip()) is not None


def insert_message(rd, session, source, text, transcript):
    """Store one owner message verbatim (cut at MESSAGE_MAX). -> its id."""
    if len(text) > MESSAGE_MAX:
        text = text[:MESSAGE_MAX] + MESSAGE_CUT
    mid = new_id()
    with write_txn(rd) as conn:
        conn.execute("INSERT INTO messages VALUES (?, ?, ?, ?, ?, ?)",
                     (mid, now_iso(), session, source, text, transcript or ""))
    return mid


def ack_messages(rd, message_ids, task):
    with write_txn(rd) as conn:
        _require_messages(conn, message_ids)
        if task:
            _add_refs(conn, message_ids, "task", task)
        else:
            _add_refs(conn, message_ids, "ack", "")


# --- requests --------------------------------------------------------------

def note_request(rd, task, text, message_ids, session, fence):
    """Open an owner request. -> (id, already_open)."""
    with write_txn(rd) as conn:
        _require_messages(conn, message_ids)
        row = conn.execute("SELECT id FROM requests WHERE status = 'open' AND task IS ? AND text = ?",
                           (task, text)).fetchone()
        existed = row is not None
        rid = row[0] if existed else new_id()
        if not existed:
            conn.execute("INSERT INTO requests VALUES (?, ?, ?, ?, 'open', NULL, NULL, ?, ?)",
                         (rid, now_iso(), task, text, session, fence))
        _add_refs(conn, message_ids, "request", rid)
    return rid, existed


def close_request(rd, rid, outcome, note):
    """-> True when closed now, False when it was already closed."""
    with write_txn(rd) as conn:
        row = conn.execute("SELECT status FROM requests WHERE id = ?", (rid,)).fetchone()
        if row is None:
            raise UnknownId("unknown request id")
        if row[0] != "open":
            return False
        conn.execute("UPDATE requests SET status = ?, closed_ts = ?, note = ? WHERE id = ?",
                     (outcome, now_iso(), note, rid))
    return True


# --- links -----------------------------------------------------------------

def note_link(rd, task, kind, url, title, session, fence):
    """Record or refresh a link. -> its id."""
    scope = task or ""
    with write_txn(rd) as conn:
        row = conn.execute("SELECT id FROM links WHERE task = ? AND url = ?", (scope, url)).fetchone()
        if row:
            conn.execute("UPDATE links SET title = ?, kind = ?, retired_ts = NULL WHERE id = ?",
                         (title, kind, row[0]))
            return row[0]
        lid = new_id()
        conn.execute("INSERT INTO links VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?)",
                     (lid, now_iso(), scope, kind, url, title, session, fence))
        return lid


def retire_link(rd, lid):
    """-> True when retired now, False when it was already retired."""
    with write_txn(rd) as conn:
        row = conn.execute("SELECT retired_ts FROM links WHERE id = ?", (lid,)).fetchone()
        if row is None:
            raise UnknownId("unknown link id")
        if row[0]:
            return False
        conn.execute("UPDATE links SET retired_ts = ? WHERE id = ?", (now_iso(), lid))
    return True


# --- reads -----------------------------------------------------------------

def _cut(line, limit=LINE_MAX):
    line = line.replace("\n", " ").replace("\r", " ")
    return line if len(line) <= limit else line[:limit - 3] + "..."


def _day(ts):
    return (ts or "")[:10]


def _minute(ts):
    return (ts or "")[:10] + " " + (ts or "")[11:16]


def _scope(task):
    return task or "repo"


def _read_conn(rd):
    return connect(rd, write=False)


def _open_requests(conn):
    return conn.execute("SELECT id, ts, task, text FROM requests WHERE status = 'open' "
                        "ORDER BY ts, rowid").fetchall()


def _unacked(conn):
    return conn.execute("SELECT id, ts, text FROM messages m WHERE NOT EXISTS "
                        "(SELECT 1 FROM message_refs r WHERE r.message_id = m.id) "
                        "ORDER BY ts DESC, rowid DESC").fetchall()


def _live_links(conn):
    return conn.execute("SELECT id, ts, task, kind, url, title FROM links WHERE retired_ts IS NULL "
                        "ORDER BY ts DESC, rowid DESC").fetchall()


def brief(rd, repo_path, task_status):
    """The session-start block: counts, open requests and unacknowledged messages."""
    conn = _read_conn(rd)
    if conn is None:
        return ""
    try:
        requests, unacked, links = _open_requests(conn), _unacked(conn), _live_links(conn)
    finally:
        conn.close()
    if not (requests or unacked or links):
        return ""
    path = shlex.quote(repo_path)
    header = _cut(f"[INFO] herdr memory: {len(requests)} open owner requests, "
                  f"{len(unacked)} unacknowledged owner messages, {len(links)} links "
                  f"(query: {CORE_CLI} memory requests --repo-path {path})")

    def request_line(row):
        rid, ts, task, text = row
        line = f"- request {rid} {_scope(task)} {_day(ts)}: {text}"
        status = task_status(task) if task else None
        return _cut(line if not status else f"{line} [task {status}]")

    def message_line(row):
        mid, ts, text = row
        return _cut(f"- unacknowledged {mid} {_minute(ts)}: {text[:200]}")

    nr, nu = min(BRIEF_REQUESTS, len(requests)), min(BRIEF_MESSAGES, len(unacked))
    while True:
        lines = [header] + [request_line(r) for r in requests[:nr]] + [message_line(m) for m in unacked[:nu]]
        if len(requests) > nr:
            lines.append(_cut(f"({len(requests) - nr} more requests: {CORE_CLI} memory requests --repo-path {path})"))
        if len(unacked) > nu:
            lines.append(_cut(f"({len(unacked) - nu} more messages: {CORE_CLI} memory messages "
                              f"--unacked --repo-path {path})"))
        block = "\n".join(lines)
        if len(block) <= BRIEF_MAX or (nr == 0 and nu == 0):
            return block
        if nu >= nr:
            nu -= 1
        else:
            nr -= 1


def _view_rows(lines, limit):
    shown = [_cut(line) for line in lines[:limit]]
    if len(lines) > limit:
        shown.append(f"({len(lines) - limit} more; raise --limit)")
    return "\n".join(shown)


def view_requests(rd, show_all, limit):
    conn = _read_conn(rd)
    if conn is None:
        return ""
    try:
        where = "" if show_all else "WHERE status = 'open'"
        rows = conn.execute(f"SELECT id, ts, task, text, status FROM requests {where} "
                            "ORDER BY ts, rowid").fetchall()
    finally:
        conn.close()
    return _view_rows([f"request {i} {s} {_scope(t)} {_day(ts)}: {x}" for i, ts, t, x, s in rows], limit)


def view_messages(rd, unacked, limit):
    conn = _read_conn(rd)
    if conn is None:
        return ""
    try:
        rows = _unacked(conn) if unacked else conn.execute(
            "SELECT id, ts, text FROM messages ORDER BY ts DESC, rowid DESC").fetchall()
    finally:
        conn.close()
    return _view_rows([f"message {i} {_minute(ts)}: {x}" for i, ts, x in rows], limit)


def view_links(rd, task, limit):
    conn = _read_conn(rd)
    if conn is None:
        return ""
    try:
        rows = _live_links(conn)
    finally:
        conn.close()
    if task:
        rows = [r for r in rows if r[2] == task]
    return _view_rows([f"link {i} {_scope(t)} {k} {u} {ti}" for i, _ts, t, k, u, ti in rows], limit)


def view_task(rd, task, limit):
    conn = _read_conn(rd)
    if conn is None:
        return ""
    try:
        requests = conn.execute("SELECT id, ts, text, status FROM requests WHERE task = ? "
                                "ORDER BY ts, rowid", (task,)).fetchall()
        links = conn.execute("SELECT id, kind, url, title FROM links WHERE task = ? AND retired_ts IS NULL "
                             "ORDER BY ts DESC", (task,)).fetchall()
        recs = [r for (rec,) in conn.execute("SELECT rec FROM decisions ORDER BY seq")
                for r in parse_decisions(rec)]
        retired = {r.get("retires") for r in recs if r.get("event") == "retire"}
        decisions = [r for r in recs if r.get("event") == "decision" and r.get("task") == task]
        ids = ([r[0] for r in requests] + [d["id"] for d in decisions] + [task])
        marks = ",".join("?" * len(ids))
        messages = conn.execute(
            "SELECT DISTINCT m.id, m.ts, m.text FROM messages m JOIN message_refs r ON r.message_id = m.id "
            f"WHERE r.ref_id IN ({marks}) ORDER BY m.ts", ids).fetchall()
    finally:
        conn.close()
    lines = [f"request {i} {s} {_day(ts)}: {x}" for i, ts, x, s in requests]
    lines += [f"decision {d['id']} {_day(d.get('ts'))}{' [retired]' if d['id'] in retired else ''}: "
              f"{d.get('text')}" for d in decisions]
    lines += [f"link {i} {k} {u} {t}" for i, k, u, t in links]
    lines += [f"message {i} {_minute(ts)}: {x}" for i, ts, x in messages]
    return _view_rows(lines, limit)


def view_search(rd, terms, limit):
    """Rank message, request, decision and link text with repo-recall's query builder."""
    conn = _read_conn(rd)
    if conn is None:
        return ""
    try:
        docs = [("message", i, _day(ts), x) for i, ts, x in conn.execute("SELECT id, ts, text FROM messages")]
        docs += [("request", i, _day(ts), x) for i, ts, x in conn.execute("SELECT id, ts, text FROM requests")]
        docs += [("link", i, _day(ts), f"{ti} {u}") for i, ts, ti, u in
                 conn.execute("SELECT id, ts, title, url FROM links WHERE retired_ts IS NULL")]
        for (rec,) in conn.execute("SELECT rec FROM decisions ORDER BY seq"):
            for r in parse_decisions(rec):
                if r.get("event") == "decision" and isinstance(r.get("text"), str):
                    docs.append(("decision", r["id"], _day(r.get("ts")), r["text"]))
    finally:
        conn.close()
    recall = _load_recall()
    mem = sqlite3.connect(":memory:")
    try:
        mem.execute("CREATE VIRTUAL TABLE s USING fts5(kind UNINDEXED, id UNINDEXED, day UNINDEXED, body)")
    except sqlite3.OperationalError:
        return None
    mem.executemany("INSERT INTO s VALUES (?, ?, ?, ?)", docs)
    query = recall.build_query(terms, False)
    rows = mem.execute("SELECT kind, id, day, snippet(s, 3, '>>', '<<', '...', 24) FROM s "
                       "WHERE s MATCH ? ORDER BY bm25(s)", (query,)).fetchall()
    return _view_rows([f"{k} {i} {d}: {sn}" for k, i, d, sn in rows], limit)


def _load_recall():
    path = Path(__file__).resolve().parent.parent / "skills" / "repo-recall" / "scripts" / "recall.py"
    spec = importlib.util.spec_from_file_location("repo_recall_scripts", path)
    module = importlib.util.module_from_spec(spec)
    sys.path.insert(0, str(path.parent))
    sys.path.insert(0, str(path.parent.parent.parent / "lib"))
    spec.loader.exec_module(module)
    return module


def panel_parts(rd):
    """-> (open requests, links) for the fleet panel; both empty without a store."""
    conn = _read_conn(rd)
    if conn is None:
        return [], {"repo": [], "tasks": {}}
    try:
        requests = [{"id": i, "task": t, "text": x, "ts": ts} for i, ts, t, x in _open_requests(conn)]
        links = {"repo": [], "tasks": {}}
        for lid, _ts, task, kind, url, title in _live_links(conn):
            entry = {"id": lid, "kind": kind, "url": url, "title": title}
            if task:
                links["tasks"].setdefault(task, []).append(entry)
            else:
                links["repo"].append(entry)
    finally:
        conn.close()
    return requests, links
