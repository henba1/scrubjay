#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp[cli]>=1.2,<2"]
# ///
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

"""sjmcp — a read interface over the scrubjay archive, exposed via MCP.

scrubjay *writes* every session's records to the NAS (transcripts, plans, cross-machine
memory, notes); this server is the missing *read* path back into a live Claude Code session. It is
**read-only** and runs where the archive is mounted (the archive host). Config comes from the same
pointers the rest of scrubjay uses (`~/.config/scrubjay/config`), passed in as env:

    SCRUBJAY_LOCAL_CHATS   storage root: contains <host>/{readable,plans,<slug>}/, memory/
    SCRUBJAY_MEMORY        the cross-machine memory clone (fallback memory source; also
                           <project>/notes/, the /sjnote store)
    SCRUBJAY_DATA          the data repo: logs/<host>.log, hosts/<host>/chats.index.json

Where a tree is absent (e.g. a non-NAS machine has no readable/ archive) the server simply
serves what it can and reports the rest as unavailable, rather than failing.

The recall path is deliberately embedding-free: a fast ripgrep prefilter surfaces candidate
snippets and the in-session model does the semantic ranking. (A deferred local-embedding
rerank was considered and kept as an internal note, not built.)

Run `python sjmcp_server.py --selftest` to exercise the core logic against the real archive
without the MCP stdio handshake.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass, asdict
from pathlib import Path

# ── storage roots ──────────────────────────────────────────────────────────────────────────
# Resolved once from env. Any of these may be missing on a given machine; callers must cope.


def _dir(env: str) -> Path | None:
    v = os.environ.get(env, "").strip()
    if not v:
        return None
    p = Path(v).expanduser()
    return p if p.is_dir() else None


@dataclass(frozen=True)
class Roots:
    chats: Path | None  # SCRUBJAY_LOCAL_CHATS (the archive root)
    memory: Path | None  # memory tree (chats/memory if present, else SCRUBJAY_MEMORY clone)
    data: Path | None  # SCRUBJAY_DATA (logs + chats.index.json)

    @property
    def all(self) -> list[Path]:
        return [p for p in (self.chats, self.memory, self.data) if p]


def roots() -> Roots:
    chats = _dir("SCRUBJAY_LOCAL_CHATS")
    # Prefer the archive's own memory/ tree (full, cross-machine) over the local clone.
    mem = (chats / "memory") if chats and (chats / "memory").is_dir() else _dir("SCRUBJAY_MEMORY")
    return Roots(chats=chats, memory=mem, data=_dir("SCRUBJAY_DATA"))


# ── metadata parsing ───────────────────────────────────────────────────────────────────────
# Filenames already encode the metadata scrubjay assigns on relay:
#   readable transcript: <project>/<date>_<topic>__<sid8>.md
#   plan:                <date>_<topic>.md
#   memory:              <project>/<name>.md   (+ a MEMORY.md index per project)
#   note:                <project>/notes/<date>_<topic>__<sid8>.md   (the sid8 is optional)

# The handle is 8 chars of the session id — hex for a Claude/Codex UUID, base62 for an opencode
# `ses_…` id (bin/lib.sh: sj_session_handle). Topics are slugified to [a-z0-9-], so they can never
# contain the `__` that separates them from the handle.
_READABLE = re.compile(r"^(?P<date>\d{4}-\d{2}-\d{2})_(?P<topic>.+)__(?P<sid8>[0-9A-Za-z_-]{8})$")
_PLAN = re.compile(r"^(?P<date>\d{4}-\d{2}-\d{2})_(?P<topic>.+)$")


def _untopic(slug: str) -> str:
    return slug.replace("-", " ").strip()


@dataclass
class Artifact:
    type: str  # transcript | plan | memory | note
    host: str  # "" for memory (cross-machine, not host-keyed)
    project: str
    date: str  # YYYY-MM-DD ("" if unknown)
    topic: str  # human-ish title
    sid: str  # 8-char session id ("" if n/a)
    path: str  # absolute path to the artifact
    turns: int | None = None
    size: str = ""

    def to_row(self) -> dict:
        d = asdict(self)
        return {k: v for k, v in d.items() if v not in (None, "")}


def _fmt_bytes(n: float) -> str:
    """Bytes → something a reader (human or model) can use without doing the division itself.

    Sizes travelled as raw byte counts (`2063729`), so every caller converted them by hand, per
    row, and could get it wrong. Rendering once here is both cheaper and authoritative."""
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" or n >= 100 else f"{n:.1f} {unit}"
        n /= 1024
    return ""


def _size_bytes(s) -> float:
    """The inverse, best-effort — a sort key for `size` whatever shape it arrived in (raw bytes
    off a log line, or a rendered `2.0 MB`). Unparseable → 0, which sinks rather than raises."""
    if isinstance(s, (int, float)):
        return float(s)
    m = re.match(r"^\s*([0-9]*\.?[0-9]+)\s*([KMGT]?)B?\s*$", str(s or ""), re.I)
    if not m:
        return 0.0
    return float(m.group(1)) * (1024 ** " KMGT".index(m.group(2).upper() or " "))


def _human_size(p: Path) -> str:
    try:
        return _fmt_bytes(p.stat().st_size)
    except OSError:
        return ""


def _turns(md: Path) -> int | None:
    # The readable render carries a `_N turns_` line near the top; fall back to counting the
    # `## User` / `## Assistant` block headers.
    try:
        head = md.read_text(errors="replace")
    except OSError:
        return None
    m = re.search(r"^_(\d+) turns_", head, re.M)
    if m:
        return int(m.group(1))
    n = len(re.findall(r"^## (?:User|Assistant)\b", head, re.M))
    return n or None


# ── enumeration ────────────────────────────────────────────────────────────────────────────


def _first_line(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.readline().strip()
    except OSError:
        return ""


def _split_superseded(arts: list[Artifact]) -> tuple[list[Artifact], set[str]]:
    """One readable per session: (kept, paths of stale copies).

    A readable file's NAME can move while its session grows: the topic in it falls back to the first
    slash command until the session has a prose prompt (bin/lib.sh sj_session_topic), so a session
    that opened with `/clear` is first filed as `…_clear__<sid8>.md` and later under its real topic.
    The receiver is write-only for every relay key, so the shipper cannot delete the old name, and
    it lingers as a truncated copy under the same handle. resolve_ref then returned whichever copy
    it iterated onto first — the stale one, here — and list/recall showed both.

    Two copies are the same session when they share host + handle AND their first line, which is
    the rendering's `# <first user prompt>` title: a session's first turn never changes as it grows,
    while two different sessions that happen to share an 8-char prefix will not share it. Of such a
    group the most recently written copy is kept. Anything without a handle is never grouped.
    """
    groups: dict[tuple[str, str], list[Artifact]] = {}
    for a in arts:
        if a.sid:
            groups.setdefault((a.host, a.sid), []).append(a)
    stale: set[str] = set()
    for members in groups.values():
        if len(members) < 2:
            continue
        by_title: dict[str, list[Artifact]] = {}
        for a in members:
            by_title.setdefault(_first_line(a.path), []).append(a)
        for title, same in by_title.items():
            if not title or len(same) < 2:
                continue
            newest = max(same, key=lambda a: os.path.getmtime(a.path))
            stale.update(a.path for a in same if a is not newest)
    return [a for a in arts if a.path not in stale], stale


def _iter_transcripts(r: Roots) -> list[Artifact]:
    return _split_superseded(_iter_transcripts_raw(r))[0]


def _superseded_transcripts(r: Roots) -> set[str]:
    return _split_superseded(_iter_transcripts_raw(r))[1]


def _iter_transcripts_raw(r: Roots) -> list[Artifact]:
    out: list[Artifact] = []
    if not r.chats:
        return out
    for host_dir in sorted(p for p in r.chats.iterdir() if p.is_dir() and p.name not in ("memory", "memory.git")):
        rd = host_dir / "readable"
        if not rd.is_dir():
            continue
        for proj_dir in sorted(p for p in rd.iterdir() if p.is_dir()):
            for md in sorted(proj_dir.glob("*.md")):
                m = _READABLE.match(md.stem)
                date = m.group("date") if m else ""
                topic = _untopic(m.group("topic")) if m else md.stem
                sid = m.group("sid8") if m else ""
                out.append(Artifact("transcript", host_dir.name, proj_dir.name, date, topic, sid,
                                     str(md), size=_human_size(md)))
    return out


def _iter_plans(r: Roots) -> list[Artifact]:
    out: list[Artifact] = []
    if not r.chats:
        return out
    for host_dir in sorted(p for p in r.chats.iterdir() if p.is_dir()):
        pd = host_dir / "plans"
        if not pd.is_dir():
            continue
        for md in sorted(pd.glob("*.md")):
            m = _PLAN.match(md.stem)
            date = m.group("date") if m else ""
            topic = _untopic(m.group("topic")) if m else md.stem
            out.append(Artifact("plan", host_dir.name, "", date, topic, "", str(md),
                                 size=_human_size(md)))
    return out


def _iter_memories(r: Roots) -> list[Artifact]:
    out: list[Artifact] = []
    if not r.memory:
        return out
    for proj_dir in sorted(p for p in r.memory.iterdir() if p.is_dir()):
        # Deliberately non-recursive: notes/ lives one level down and is a different artifact type
        # (see _iter_notes), so this glob is what keeps the two from being conflated.
        for md in sorted(proj_dir.glob("*.md")):
            if md.name == "MEMORY.md":  # the per-project index, not a fact
                continue
            out.append(Artifact("memory", "", proj_dir.name, "", md.stem, "", str(md),
                                 size=_human_size(md)))
    return out


def _iter_notes(r: Roots) -> list[Artifact]:
    """Notes: long-form documents written during a session (bin/sj-note.sh), filed under the memory
    repo but OUTSIDE the auto-loaded index — so they are durable and searchable without spending a
    session's context. Cross-machine like memory, so host is "". A note keeps a session backlink in
    its name when one was resolvable; when it wasn't, the name degrades to a plan's <date>_<topic>,
    and then to the bare stem for a file dropped in by hand on the NAS. All three still list."""
    out: list[Artifact] = []
    if not r.memory:
        return out
    for proj_dir in sorted(p for p in r.memory.iterdir() if p.is_dir()):
        nd = proj_dir / "notes"
        if not nd.is_dir():
            continue
        for md in sorted(nd.glob("*.md")):
            m = _READABLE.match(md.stem) or _PLAN.match(md.stem)
            date = m.group("date") if m else ""
            topic = _untopic(m.group("topic")) if m else md.stem
            sid = m.groupdict().get("sid8", "") if m else ""
            out.append(Artifact("note", "", proj_dir.name, date, topic, sid or "", str(md),
                                 size=_human_size(md)))
    return out


def _all_artifacts(r: Roots) -> list[Artifact]:
    return _iter_transcripts(r) + _iter_plans(r) + _iter_memories(r) + _iter_notes(r)


# ── session-log catalogue ──────────────────────────────────────────────────────────────────
# <data>/logs/<host>.log carries ONE line per session, appended by the SessionEnd hook:
#   "YYYY-MM-DD HH:MM | host | cwd | "topic" | session=<uuid> | harness=<h> | model=<m> | …"
# Everything from `session=` on is a sequence of additive `key=value` fields — `harness=`, then
# `model=`/`turns=`/`size=`, and whatever is added later (a `token=` is reserved). Older lines have
# fewer of them; the parser must tolerate any trailing set (before this it anchored `session=<sid>$`
# and silently dropped every modern line — the harness= regression this fixes).
# This is the *complete* cross-machine index — it includes sessions whose full transcript never
# reached this archive (other machines, un-relayed runs). Recall folds it in: a topic match here
# links to the transcript when present, else stands alone as a "look on <host>" pointer.
#
# A row whose topic was never authored is NOT dropped. It used to be, and that hid 5 of every 6
# sessions from `/sjbrowse chats` while bin/sj-catalogue.sh showed all of them — the same source,
# two different answers, with no way for the caller to tell the omission had happened. The row is
# a real, resumable session; a blank topic is a missing summary, not a missing session. `(no text)`
# is normalized to "" so the two readers agree on what "no topic" looks like. Recall still skips
# them at its own call site, where a row with no prose genuinely has nothing to match on.
#
# A session may have MORE THAN ONE row: bin/sj-topics.sh backfills a topic by appending a corrected
# copy rather than editing in place, because logs/*.log ride git with `merge=union` and that only
# holds while every host appends. _iter_logs resolves them last-wins, as do sj_log_catalogue and
# bin/sj-catalogue.sh.

_LOG = re.compile(
    r'^(?P<date>\d{4}-\d{2}-\d{2}) (?P<time>\d{2}:\d{2}) \| '
    r'(?P<host>[^|]*?) \| (?P<cwd>[^|]*?) \| '
    r'"(?P<topic>.*)" \| session=(?P<sid>(?:ses_)?[0-9A-Za-z][0-9A-Za-z-]+)'
    r'(?P<extra>(?: \| [^|]*)*)\s*$'
)
_NOISE_TOPICS = {"", "(no text)"}
# One wording for one condition, shared by recall (which degrades to a pointer) and get /
# search_within (which fail with one). A caller that learns it from either recognises it in both.
_POINTER_NOTE = "transcript not in this archive — recall it on {host}"


def _parse_extra(extra: str) -> dict[str, str]:
    """The trailing ` | key=value | key=value` fields → dict. Unknown keys are kept, so a field
    added to the log later (e.g. token=) is readable here without a code change."""
    out: dict[str, str] = {}
    for field in extra.split(" | "):
        field = field.strip()
        if "=" in field:
            k, v = field.split("=", 1)
            out[k.strip()] = v.strip()
    return out


@dataclass
class LogEntry:
    date: str
    time: str
    host: str
    cwd: str
    topic: str
    sid: str  # full uuid as logged
    harness: str = ""
    model: str = ""
    turns: str = ""
    size: str = ""
    forked_from: str = ""  # parent session id, when this one was branched off it

    @property
    def sid8(self) -> str:
        return _handle(self.sid)

    @property
    def project(self) -> str:
        return Path(self.cwd).name if self.cwd else ""


def _parse_log_line(line: str) -> LogEntry | None:
    m = _LOG.match(line.rstrip("\n"))
    if not m:
        return None
    topic = m.group("topic").lstrip("❯>").strip()  # drop stray prompt markers
    if topic in _NOISE_TOPICS:  # never authored — normalize to blank, like bin/sj-catalogue.sh
        topic = ""
    extra = _parse_extra(m.group("extra") or "")
    return LogEntry(m.group("date"), m.group("time"), m.group("host").strip(),
                    m.group("cwd").strip(), topic, m.group("sid").strip(),
                    harness=extra.get("harness", ""), model=extra.get("model", ""),
                    turns=extra.get("turns", ""), size=extra.get("size", ""),
                    forked_from=extra.get("forked_from", ""))


def _logs_dir(r: Roots) -> Path | None:
    d = (r.data / "logs") if r.data else None
    return d if d and d.is_dir() else None


def _iter_logs(r: Roots) -> list[LogEntry]:
    d = _logs_dir(r)
    if not d:
        return []
    # Keyed by session id, insertion-ordered, later row replacing earlier: one entry per session
    # even when a backfilled row supersedes the original. Session ids are unique across hosts, so
    # this collapses nothing that was not already the same session.
    out: dict[str, LogEntry] = {}
    for lf in sorted(d.glob("*.log")):
        try:
            for line in lf.read_text(errors="replace").splitlines():
                e = _parse_log_line(line)
                if e:
                    out[e.sid] = e
        except OSError:
            continue
    return list(out.values())


# ── id / path resolution ───────────────────────────────────────────────────────────────────
# A `ref` accepted by sj_get / sj_search_within may be: an absolute path under a known root, a
# root-relative path, a `sj://…` resource URI, or a bare 8-char session id. We resolve to a real
# path and confine it to the configured roots (no traversal out of the archive).


def _confined(p: Path, r: Roots) -> Path | None:
    try:
        rp = p.resolve()
    except OSError:
        return None
    for root in r.all:
        try:
            rp.relative_to(root.resolve())
            return rp
        except ValueError:
            continue
    return None


# The handle as sj_list/sj_recall print it: hex for Claude/Codex, base62 for opencode. This must
# stay as wide as _READABLE's sid8 group — a narrower `[0-9a-f]{8}` rejected exactly the handles
# the other two tools hand out (an opencode sid8 with a letter past `f`).
_SID8 = re.compile(r"[0-9A-Za-z_-]{8}")

# A *whole* session id, the way `claude --resume` and the catalogue's `session=` field spell it:
# a UUID, or opencode's `ses_<base62>`. Both carry the same 8-char handle the archive is filed by.
_SID_FULL = re.compile(r"(?:ses_)?[0-9A-Za-z][0-9A-Za-z-]{8,}")


def _handle(sid: str) -> str:
    """The 8-char handle an id is filed under — `sjh_session_handle` (bin/adapters/*.sh) in Python.
    `ses_` is a prefix rather than part of the id, and a UUID's dashes are punctuation."""
    s = sid.strip()
    if s.startswith("ses_"):
        s = s[4:]
    return s.replace("-", "")[:8].lower()


def resolve_ref(ref: str, r: Roots) -> Path | None:
    ref = ref.strip()
    if ref.startswith("sj://"):
        return _resolve_uri(ref, r)
    # bare session id → find the readable for it. Both spellings resolve: the 8-char handle the
    # other tools print, and the whole id you paste from `--resume`, `sj_list(fields="full")` or
    # the catalogue. They differ only in punctuation, but a full id used to miss here, fall through
    # to the path branch, and come back as "no transcript in this archive" — which names another
    # host and reads as "it is not on this machine" for a session sitting right there.
    # On a miss we still fall through rather than return: a bare word is a plausible relative path.
    if _SID8.fullmatch(ref) or _SID_FULL.fullmatch(ref):
        want = {ref.lower(), _handle(ref)}
        # Stale copies of a session are already gone (_split_superseded). What can remain is a real
        # collision — two sessions sharing an 8-char handle — and then the most recent one is the
        # better guess than whichever sorts first; the full id is how to ask for the other.
        hits = [a for a in _iter_transcripts(r) if a.sid.lower() in want]
        if hits:
            return Path(max(hits, key=lambda a: os.path.getmtime(a.path)).path)
    p = Path(ref).expanduser()
    if p.is_absolute():
        return _confined(p, r) if p.exists() else None
    # root-relative: try each root
    for root in r.all:
        cand = root / ref
        if cand.exists():
            return _confined(cand, r)
    return None


def _log_for_ref(ref: str, r: Roots) -> LogEntry | None:
    """The catalogue row for a session id, if the catalogue knows it. Only consulted when a ref
    failed to resolve — that is the difference between "this session is on another machine" and
    "no such session"."""
    ref = ref.strip()
    if "/" in ref or "." in ref or len(ref) < 8:
        return None
    key = _handle(ref)
    for e in _iter_logs(r):
        if e.sid8 == key or e.sid.lower() == ref.lower():
            return e
    return None


def unresolved(ref: str, r: Roots) -> dict:
    """The error body for a ref that didn't resolve. The archive is keyed by host, so a sid the
    catalogue knows but this machine hasn't got locally is a *pointer*, not a bad id — say which,
    and in the same words `core_recall` uses for the same condition."""
    e = _log_for_ref(ref, r)
    if e:
        return {"error": "no transcript in this archive", "sid": e.sid8, "host": e.host,
                "date": e.date, "topic": e.topic, "cwd": e.cwd,
                "hint": _POINTER_NOTE.format(host=e.host)}
    return {"error": f"not found or outside the archive: {ref!r}"}


# ── jsonl <-> readable mapping ─────────────────────────────────────────────────────────────


def _jsonl_for(readable: Path, r: Roots) -> Path | None:
    # readable:  <root>/<host>/readable/<project>/<date>_<topic>__<sid8>.md
    # canonical: <root>/<host>/<slug>/<sid>.<ext>  (slug != project; find by the sid8 handle)
    #
    # .jsonl is a Claude/Codex transcript, .json an opencode session export. The handle can sit
    # anywhere in the id (opencode's is the base62 *after* the `ses_` prefix), so match it as a
    # substring — the glob is pinned to <host>/<slug>/, so a session's sidecar records, which live
    # one level deeper, can never be mistaken for the transcript.
    m = _READABLE.match(readable.stem)
    if not (m and r.chats):
        return None
    sid8 = m.group("sid8")
    # host = the dir two levels up from the project dir (…/<host>/readable/<project>/file)
    try:
        host_dir = readable.parents[2]
    except IndexError:
        return None
    hits = [p for ext in ("jsonl", "json") for p in host_dir.glob(f"*/*{sid8}*.{ext}")]
    return hits[0] if hits else None


# ── result budgets ─────────────────────────────────────────────────────────────────────────
# Every result here is spent out of the caller's context window, so nothing returns unbounded.
# Two rules, both from having been burned:
#   1. A cap the caller cannot see is a bug. Anything trimmed says it was trimmed, how much is
#      left, and the exact argument that fetches the rest.
#   2. A cap is a budget, not a constant. Each has a parameter and an env override, so a client
#      with a bigger window (or a script that wants everything) raises it instead of paging.
# 0 anywhere below means "no cap" — deliberately reachable, never the default.

_LIST_MAX_CHARS = 12_000   # ~3k tokens: a page you can afford to be wrong about
_GET_MAX_CHARS = 24_000    # ~6k tokens; a 153K transcript used to be returned whole (#50)
# `format="condensed"` buys about twice the conversation per character, so it gets its own budget
# rather than paging at a cap sized for verbatim text. At 48k it holds a median session (43K
# readable, ~22K condensed) in one fetch, which is the whole point of the format.
_GET_CONDENSED_MAX_CHARS = 48_000


def _budget(param, env: str, default: int) -> int:
    if param is not None:
        try:
            return max(0, int(param))
        except (TypeError, ValueError):
            return default
    try:
        return max(0, int(os.environ.get(env, "").strip()))
    except ValueError:
        return default


# The compact row: what a browse actually chooses on. `cwd` is dropped (it is `…/<project>`, and
# `project` is right there), so are `harness`/`model` (constant down a page) and the byte `size`.
# `type` is dropped only when the caller filtered by it, since it would echo the argument back.
_COMPACT_FIELDS = ("type", "date", "time", "host", "project", "topic", "sid", "path")
_SORT_FIELDS = ("date", "size", "turns", "host", "project", "topic")


def _num(v) -> float:
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def _field(o, name, default=""):
    v = o.get(name, default) if isinstance(o, dict) else getattr(o, name, default)
    return default if v is None else v


def _sort_rows(items, sort: str, order: str):
    """Sort in place by one of _SORT_FIELDS. Unknown key → date, so a typo degrades to the
    documented default instead of erroring out of a browse."""
    key = (sort or "date").strip().lower()
    if key not in _SORT_FIELDS:
        key = "date"
    rev = (order or "desc").strip().lower() != "asc"

    def value(o):
        # size and turns must sort by magnitude — "2.0 MB" vs "412 B" is not a string comparison,
        # and a log line's turns= arrives as text.
        if key == "size":
            return _size_bytes(_field(o, "size", 0))
        if key == "turns":
            return _num(_field(o, "turns", 0))
        if key == "date":
            # host is the tiebreaker the old sort used; time only exists on log rows.
            return (str(_field(o, "date")), str(_field(o, "time")), str(_field(o, "host")))
        return str(_field(o, key)).lower()

    items.sort(key=value, reverse=rev)
    return key, ("desc" if rev else "asc")


def _shape(row: dict, fields: str, drop_type: bool, keep: str = "") -> dict:
    if (fields or "compact").lower() != "compact":
        return row
    # `keep` is whatever the caller sorted on. Ordering a page by a column it cannot see is worse
    # than the extra characters: the result looks unsorted and gets re-fetched.
    cols = _COMPACT_FIELDS + ((keep,) if keep and keep not in _COMPACT_FIELDS else ())
    out = {k: row[k] for k in cols if k in row}
    if drop_type:
        out.pop("type", None)
    return out


def _page(rows: list, total: int, offset: int, max_chars: int, hint: str = "") -> dict:
    """Serialize-measure the page and drop from the tail until it fits the budget, then say so.

    Filter first, slice second, admit the slice third — the order bin/sj-table.sh already uses on
    the rendered catalogue. One row always survives the trim: a single oversized row is still an
    answer, and returning nothing at all would read as "no matches"."""
    # max_chars bounds the whole result, so the envelope (counts, paging hints, the sort label)
    # is charged for before the rows are. Its exact length is not knowable until the rows are
    # chosen — `capped` only exists if a row was dropped — so it is reserved generously instead.
    room = max(1, max_chars - 320) if max_chars else 0
    kept, used = [], 0
    for row in rows:
        n = len(json.dumps(row, ensure_ascii=False, default=str)) + 1
        if kept and room and used + n > room:
            break
        used += n
        kept.append(row)
    out = {"total": total, "offset": offset, "shown": len(kept), "items": kept}
    dropped = len(rows) - len(kept)
    nxt = offset + len(kept)
    if dropped:
        out["capped"] = (f"result capped at {max_chars} chars — {dropped} of the requested rows "
                         f"were dropped. Raise max_chars, or page with offset.")
    if nxt < total:
        out["next_offset"] = nxt
        out["more"] = f"{total - nxt} more row(s) — re-call with offset={nxt}."
    if hint:
        out["fields"] = hint
    return out


# ── core: list ─────────────────────────────────────────────────────────────────────────────


def core_list(type=None, host=None, project=None, since=None, until=None, limit=20,
              offset=0, sort="date", order="desc", fields="compact", max_chars=None, r=None):
    r = r or roots()
    cap = _budget(max_chars, "SJMCP_LIST_MAX_CHARS", _LIST_MAX_CHARS)
    off = max(0, int(offset or 0))
    lim = max(0, int(limit or 0))  # 0 (or nonsense) = no limit; the byte budget still applies
    compact = (fields or "compact").lower() == "compact"
    hint = "compact — pass fields='full' for cwd/harness/model/size" if compact else ""
    if type == "log":  # browse the cross-machine session catalogue (not a file-backed artifact)
        rows = []
        for e in _iter_logs(r):
            if host and e.host != host:
                continue
            if project and project.lower() not in e.project.lower():
                continue
            if since and e.date < since:
                continue
            if until and e.date > until:
                continue
            rows.append({"type": "log", "host": e.host, "project": e.project, "date": e.date,
                         "time": e.time, "topic": e.topic, "sid": e.sid8, "cwd": e.cwd,
                         "harness": e.harness, "model": e.model, "turns": e.turns,
                         "size": _fmt_bytes(_size_bytes(e.size)) if e.size else "",
                         **({"forked_from": _handle(e.forked_from)} if e.forked_from else {})})
        skey, sord = _sort_rows(rows, sort, order)
        total = len(rows)
        rows = rows[off: off + lim] if lim else rows[off:]
        page = _page([_shape(d, fields, True, skey) for d in rows], total, off, cap, hint)
        page["sort"] = f"{skey} {sord}"
        return page
    arts = _all_artifacts(r)
    if type:
        arts = [a for a in arts if a.type == type]
    if host:
        arts = [a for a in arts if a.host == host]
    if project:
        pl = project.lower()
        arts = [a for a in arts if pl in a.project.lower()]
    if since:
        arts = [a for a in arts if a.date and a.date >= since]
    if until:
        arts = [a for a in arts if a.date and a.date <= until]
    # Sorting on turns is the one key we cannot answer from the filenames, so it — and only it —
    # pays to read the whole filtered set before ordering it.
    if (sort or "").strip().lower() == "turns":
        for a in arts:
            if a.type == "transcript" and a.turns is None:
                a.turns = _turns(Path(a.path))
    # newest first; memory (no date) sinks to the end but stays grouped
    skey, sord = _sort_rows(arts, sort, order)
    total = len(arts)
    arts = arts[off: off + lim] if lim else arts[off:]
    # fill turns lazily only for the page we return (cheap; keeps listing fast) — and not at all
    # in compact mode, where the row does not carry it: that is one file read per row saved.
    if not compact:
        for a in arts:
            if a.type == "transcript" and a.turns is None:
                a.turns = _turns(Path(a.path))
    rows = [_shape(a.to_row(), fields, bool(type), skey) for a in arts]
    page = _page(rows, total, off, cap, hint)
    page["sort"] = f"{skey} {sord}"
    return page


# ── core: get ──────────────────────────────────────────────────────────────────────────────


# ── condensed transcripts ──────────────────────────────────────────────────────────────────
# About half a readable transcript by weight is tool traffic — the command and the output it
# printed, which every adapter's renderer emits as a fenced block under a `**→ tool**` /
# `**⎿ output:**` marker. That is what you want when you are reading *how* something was done,
# and pure cost when you are reading what was *said*. `format="condensed"` keeps the conversation
# verbatim and folds each of those blocks to its first lines, which is what lets a whole session
# arrive in one fetch instead of two.

_TOOL_MARK = re.compile(r"^\*\*(?:→|⎿)")
_COND_KEEP = 2      # lines kept from each folded block — enough for the command, not its output
_COND_WIDTH = 200   # ...each clipped to this: a tool's JSON input is one very long line


def _condense(text: str) -> tuple[str, int]:
    """Fold tool blocks. Returns (text, blocks folded).

    Only a fence *introduced by a tool marker* is touched, so an assistant that wrote code into
    its answer keeps it verbatim. The closing fence is the next ``` line, which is how markdown
    itself reads the file — a tool output containing a fence of its own already renders wrong."""
    out: list[str] = []
    buf: list[str] = []
    opener = ""
    armed = infence = False
    folded = 0
    for ln in text.splitlines():
        if infence:
            if ln.startswith("```"):
                infence = False
                folded += 1
                out.append(opener)
                for k in buf[:_COND_KEEP]:
                    out.append(k if len(k) <= _COND_WIDTH else k[:_COND_WIDTH] + " …")
                if len(buf) > _COND_KEEP:
                    out.append(f"… (+{len(buf) - _COND_KEEP} lines elided)")
                out.append("```")
            else:
                buf.append(ln)
            continue
        if armed and ln.startswith("```"):
            infence, opener, buf, armed = True, ln, [], False
            continue
        if _TOOL_MARK.match(ln):
            armed = True
        elif ln.strip():
            armed = False
        out.append(ln)
    if infence:  # a fence that never closed: hand the lines back rather than eat them
        out.append(opener)
        out.extend(buf)
    return "\n".join(out) + ("\n" if text.endswith("\n") else ""), folded


def _slice_lines(text: str, spec: str) -> str:
    lines = text.splitlines()
    lo, _, hi = spec.partition("-")
    a = max(1, int(lo)); b = int(hi) if hi else a
    sel = lines[a - 1 : b]
    return f"[lines {a}-{a + len(sel) - 1} of {len(lines)}]\n" + "\n".join(sel)


def _slice_turns(text: str, spec: str) -> str:
    # A turn = a `## User` / `## Assistant` block. Slice blocks [lo..hi] inclusive (1-based).
    lines = text.splitlines(keepends=True)
    bounds = [i for i, ln in enumerate(lines) if re.match(r"^## (?:User|Assistant)\b", ln)]
    if not bounds:
        return text
    bounds.append(len(lines))
    lo, _, hi = spec.partition("-")
    a = max(1, int(lo)); b = int(hi) if hi else a
    a = min(a, len(bounds) - 1); b = min(b, len(bounds) - 1)
    chunk = "".join(lines[bounds[a - 1] : bounds[b]])
    return f"[turns {a}-{b} of {len(bounds) - 1}]\n{chunk}"


def core_get(ref, format="readable", turns=None, lines=None, max_chars=None, r=None):
    r = r or roots()
    path = resolve_ref(ref, r)
    if not path:
        return unresolved(ref, r)
    if format == "raw":
        jl = _jsonl_for(path, r) if path.suffix == ".md" else path
        if not jl or not jl.exists():
            return {"error": f"no raw .jsonl for {ref!r}"}
        path = jl
    try:
        text = path.read_text(errors="replace")
    except OSError as e:
        return {"error": str(e)}
    folded = 0
    if format == "condensed":
        # Nothing else in the archive has tool blocks to fold, and a memory or note whose code
        # fence got clipped would be silently wrong — so condensing a non-transcript is a no-op
        # that reports the format it actually returned.
        if re.search(r"^## (?:User|Assistant)\b", text, re.M):
            text, folded = _condense(text)
        else:
            format = "readable"
    body = text
    if lines:
        body = _slice_lines(text, lines)
    elif turns and format != "raw":
        body = _slice_turns(text, turns)
    out = {"path": str(path), "format": format, "content": body}
    if folded:
        # Rule 1 of the budgets below: anything trimmed says so, and names the way back.
        out["elided"] = (f"{folded} tool blocks folded to their first {_COND_KEEP} lines — "
                         "line and turn numbers here index this condensed view, not the readable "
                         "file; re-fetch with format='readable' for the full text")
    # The cap applies to a slice too. `lines=1-99999` is not a smaller request than no slice at
    # all, and the failure it used to cause — the client dumping the whole result object to a
    # file, with the transcript's newlines JSON-escaped into one unreadable line (#50) — did not
    # care which argument got it there.
    cap = (_budget(max_chars, "SJMCP_GET_CONDENSED_MAX_CHARS", _GET_CONDENSED_MAX_CHARS)
           if format == "condensed"
           else _budget(max_chars, "SJMCP_GET_MAX_CHARS", _GET_MAX_CHARS))
    if cap and len(body) > cap:
        head = body[:cap]
        head = head[: head.rfind("\n") + 1] or head  # never cut mid-line
        # A slice prepends one `[lines a-b of N]` / `[turns …]` header; it is not file content,
        # so it must not shift the line number we hand back as the place to resume from.
        sliced = bool(lines) or bool(turns and format != "raw")
        shown = max(0, head.count("\n") - (1 if sliced else 0))
        start = 1
        if lines:
            try:
                start = max(1, int(lines.partition("-")[0]))
            except ValueError:
                start = 1
        n_lines = len(text.splitlines())
        n_turns = len(re.findall(r"^## (?:User|Assistant)\b", text, re.M))
        nxt = start + shown
        out["content"] = head
        out["truncated"] = True
        out["total_lines"] = n_lines
        if n_turns:
            out["total_turns"] = n_turns
        out["hint"] = (
            f"capped at {cap} chars — you have lines {start}-{nxt - 1} of {n_lines}"
            + (f" ({n_turns} turns in this file)" if n_turns else "")
            + (f". Continue with lines='{nxt}-{min(n_lines, nxt + shown - 1)}'"
               if nxt <= n_lines else ". That is the end of the file")
            + (", jump straight to a turn with turns='A-B'" if n_turns and format != "raw" else "")
            + ", locate the right spot first with sj_search_within, or raise max_chars."
        )
    return out


# ── ripgrep prefilter (grep fallback) ──────────────────────────────────────────────────────


def _rg_available() -> bool:
    return shutil.which("rg") is not None


def _search_paths(r: Roots, type=None) -> list[Path]:
    paths: list[Path] = []
    if r.chats:
        for host_dir in r.chats.iterdir():
            if not host_dir.is_dir() or host_dir.name in ("memory", "memory.git"):
                continue
            if type in (None, "transcript") and (host_dir / "readable").is_dir():
                paths.append(host_dir / "readable")
            if type in (None, "plan") and (host_dir / "plans").is_dir():
                paths.append(host_dir / "plans")
    # One root covers both: notes are a subtree of the memory repo, and the grep below recurses.
    # That is why notes were already turning up in recall before they had a type — as untyped
    # `{"type": "file"}` hits, because nothing enumerated them. _iter_notes is what names them.
    if type in (None, "memory", "note") and r.memory:
        paths.append(r.memory)
    return paths


def _grep(query: str, paths: list[Path], globs=("*.md",), max_count_per_file=3
          ) -> list[tuple[str, int, str]]:
    """Return (file, lineno, line) hits. Case-insensitive, fixed-string, restricted to `globs`.

    `-a` (treat every file as text) is load-bearing, not a micro-optimisation. A transcript can
    carry a stray NUL byte from captured terminal output — /proc/device-tree/* strings are
    NUL-terminated — and both backends then classify the *whole file* as binary and skip it
    silently: rg applies binary detection to files reached by traversal (we always pass
    directories, never explicit file arguments), and GNU grep suppresses output for binary files
    in a UTF-8 locale. The session vanishes from recall's corpus while sj_get and sj_search_within,
    which read in Python with errors="replace", still return it in full — recall and the archive
    stop being the same set of files. That cost 3.5% of one real archive, biased toward exactly the
    hardware/forensic sessions worth searching for. These are `*.md` renderings of conversations;
    there is no real binary here to guard against. Renderers strip NUL at write time too (#66), but
    only `-a` reaches sessions archived before that fix.
    """
    if not paths:
        return []
    hits: list[tuple[str, int, str]] = []
    if _rg_available():
        gargs = [a for g in globs for a in ("-g", g)]
        cmd = ["rg", "-i", "-F", "-a", "--no-heading", "--line-number", "-m",
               str(max_count_per_file), *gargs, "--", query, *map(str, paths)]
    else:
        gargs = [f"--include={g}" for g in globs]
        cmd = ["grep", "-r", "-i", "-F", "-a", "-n", *gargs, "-m", str(max_count_per_file),
               "--", query, *map(str, paths)]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return []
    for line in out.stdout.splitlines():
        # path:lineno:text
        parts = line.split(":", 2)
        if len(parts) == 3 and parts[1].isdigit():
            hits.append((parts[0], int(parts[1]), parts[2]))
    return hits


# ── core: recall ───────────────────────────────────────────────────────────────────────────


def _index_meta(path: str, by_path: dict) -> dict:
    """Best-effort metadata for a hit's file, so recall results are self-describing. Looks the
    file up in a prebuilt {path: Artifact} map (built once per recall) instead of re-walking the
    whole archive per hit."""
    a = by_path.get(path)
    if a:
        row = a.to_row()
        row.setdefault("topic", Path(path).stem)
        return row
    return {"type": "file", "path": path, "topic": Path(path).stem}


# ── scoring ────────────────────────────────────────────────────────────────────────────────
# The prefilter's job is to hand the calling model a shortlist worth reading. The original score
# — `len(terms) * 10 + n` — made raw hit count the tiebreak at equal term coverage, so a long
# session that *mentions* every term repeatedly outranked the short one that actually answers the
# query (#53: 91 vs 76 on a real archive). Repetition is not relevance. What is:
#
#   coverage    how many distinct query terms the file matches at all      (unchanged, dominant)
#   passage     the most terms that co-occur inside one _PASSAGE_LINES window — a topic discussed
#               in one place, rather than a word that recurs in ten unrelated ones
#   log         the hit came from the session catalogue: a human-written one-line summary of the
#               whole session, consistently higher signal than a grep hit in body text
#   hits        raw count, capped — a weak tiebreak, no longer a rank driver
_W_TERM, _W_PASSAGE, _W_LOG, _HITS_CAP = 10, 6, 8, 6
_PASSAGE_LINES = 10   # lines within which two term hits count as "the same passage"
_SNIPPET_SPREAD = 20  # keep chosen snippets at least this far apart, so 4 slots show 4 places
_MAX_TRACKED_LINES = 60


def _passage_terms(hits: dict[int, set]) -> int:
    """The most distinct terms co-occurring within a _PASSAGE_LINES window of each other."""
    if not hits:
        return 0
    lines = sorted(hits)
    best = 0
    for i, start in enumerate(lines):
        window: set = set()
        for ln in lines[i:]:
            if ln - start > _PASSAGE_LINES:
                break
            window |= hits[ln]
        best = max(best, len(window))
    return best


def _pick_snippets(hits: dict[int, dict], limit: int = 4) -> list[dict]:
    """Choose the snippets the caller ranks by. Densest lines first (most query terms), deduped by
    line, and spread out: a candidate within _SNIPPET_SPREAD lines of one already chosen is skipped
    while other regions remain. Without this, the single densest line claims a slot once per term
    it matches and three of four slots show one paragraph (#53)."""
    ranked = sorted(hits.items(), key=lambda kv: (-len(kv[1]["terms"]), kv[0]))
    chosen: list[int] = []
    for lineno, _h in ranked:
        if len(chosen) >= limit:
            break
        if any(abs(lineno - c) < _SNIPPET_SPREAD for c in chosen):
            continue
        chosen.append(lineno)
    for lineno, _h in ranked:  # short of a full set? relax the spread rule rather than return fewer
        if len(chosen) >= limit:
            break
        if lineno not in chosen:
            chosen.append(lineno)
    return [{"line": ln, "text": hits[ln]["text"]} for ln in sorted(chosen)]


def core_recall(query, host=None, project=None, since=None, k=8, r=None):
    r = r or roots()
    terms = [t for t in re.split(r"\s+", query.strip()) if len(t) > 2] or [query]
    paths = _search_paths(r)
    # Enumerate the archive ONCE and index by path, so a hit's metadata (below) is a dict lookup
    # rather than re-walking the whole tree per candidate (recall used to be O(hits × corpus)).
    arts = _all_artifacts(r)
    by_path = {a.path: a for a in arts}
    # Union hits across the individual terms (OR), keyed by line so a line matching several terms
    # is one hit that knows it matched several — that is what the passage score reads. This is the
    # lexical *prefilter*; the calling model still does the semantic ranking.
    per_file: dict[str, dict] = {}
    for term in terms:
        # 8 rather than 3 per term: the extra lines are the evidence _passage_terms scores on, and
        # they are discarded again by _pick_snippets, so nothing extra reaches the caller.
        for path, lineno, text in _grep(term, paths, max_count_per_file=8):
            f = per_file.setdefault(path, {"terms": set(), "hits": {}, "n": 0, "log": None,
                                           "log_hits": []})
            f["terms"].add(term.lower())
            f["n"] += 1
            hit = f["hits"].get(lineno)
            if hit:
                hit["terms"].add(term.lower())
            elif len(f["hits"]) < _MAX_TRACKED_LINES:
                f["hits"][lineno] = {"text": text.strip()[:240], "terms": {term.lower()}}

    # A stale copy of a session (see _split_superseded) is not a separate result: drop its hits,
    # the current copy carries its own.
    for path in _superseded_transcripts(r) & per_file.keys():
        del per_file[path]

    # Fold in the session-log catalogue. A topic match in the log keys onto the *transcript* when
    # one exists here (so a session surfaces even if only its first-prompt/topic matched, not its
    # body) — otherwise it stands alone as a cross-machine pointer (type=log). One sid → one key,
    # so a session matched in BOTH its body and its log naturally scores higher (more terms/hits).
    logs_dir = _logs_dir(r)
    if logs_dir:
        readable_by_sid = {a.sid: a.path for a in arts if a.type == "transcript" and a.sid}
        for term in terms:
            for _lf, _lineno, text in _grep(term, [logs_dir], globs=("*.log",), max_count_per_file=80):
                e = _parse_log_line(text)
                # A topic-less row is listable (sj_list shows it — it is a real session) but not
                # recallable: recall ranks on prose, and this row has none. _parse_log_line no
                # longer drops it, so the filter recall always applied lives here now.
                if not e or not e.topic:
                    continue
                key = readable_by_sid.get(e.sid8) or f"log:{e.sid8}"
                f = per_file.setdefault(key, {"terms": set(), "hits": {}, "n": 0, "log": None,
                                              "log_hits": []})
                f["terms"].add(term.lower())
                f["n"] += 1
                f["log"] = e
                # No `line`: this text lives in <host>.log, not in the artifact `path` points at,
                # and every other snippet's line is a line in that file (see sj_recall's docstring).
                snip = {"source": "log",
                        "text": f"🗒 log · {e.host} · {e.date} · {e.project}: {e.topic}"[:240]}
                if snip not in f["log_hits"] and len(f["log_hits"]) < 2:
                    f["log_hits"].append(snip)

    scored = []
    for key, f in per_file.items():
        log = f.get("log")
        if isinstance(key, str) and key.startswith("log:") and log:
            # log-only: no transcript in this archive — surface as a "look on <host>" pointer
            meta = {"type": "log", "host": log.host, "project": log.project, "date": log.date,
                    "topic": log.topic, "sid": log.sid8, "cwd": log.cwd,
                    "path": str((logs_dir / f"{log.host}.log")) if logs_dir else "",
                    "note": _POINTER_NOTE.format(host=log.host)}
        else:
            meta = _index_meta(key, by_path)
            if log:  # enrich a transcript hit with the log's exact cwd (readables keep only basename)
                meta.setdefault("cwd", log.cwd)
        if host and meta.get("host") != host:
            continue
        if project and project.lower() not in str(meta.get("project", "")).lower():
            continue
        if since and (meta.get("date", "") or "") < since:
            continue
        passage = _passage_terms({ln: h["terms"] for ln, h in f["hits"].items()})
        score = (_W_TERM * len(f["terms"])
                 + _W_PASSAGE * max(0, passage - 1)   # one term alone is not co-occurrence
                 + (_W_LOG if log else 0)
                 + min(f["n"], _HITS_CAP))
        why = f"{len(f['terms'])}/{len(terms)} terms"
        if passage > 1:
            why += f" · {passage} in one passage"
        if log:
            why += " · catalogue line"
        scored.append((score, {**meta, "score": score, "why": why,
                               "snippets": _pick_snippets(f["hits"]) + f["log_hits"]}))
    scored.sort(key=lambda x: (x[0], x[1].get("date", "")), reverse=True)
    results = [r_ for _, r_ in scored[: int(k)]]
    note = ("ripgrep" if _rg_available() else "grep") + " prefilter (transcripts·plans·memory·notes " \
           "+ the session-log catalogue) — rank these by reading the snippets; sj_get the best one. " \
           "A snippet's `line` is a line number in `path`: pass it to sj_get(lines='N-M') to fetch " \
           "just that passage instead of the whole file. `score`/`why` are lexical only — term " \
           "coverage, co-occurrence in one passage, catalogue hits — so treat them as a shortlist, " \
           "not a verdict. type=log hits have no transcript here: their host/cwd/date say where."
    return {"query": query, "engine": note, "count": len(results), "results": results}


# ── core: search within ────────────────────────────────────────────────────────────────────


def core_search_within(ref, query, context=2, r=None):
    r = r or roots()
    path = resolve_ref(ref, r)
    if not path:
        return unresolved(ref, r)
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError as e:
        return {"error": str(e)}
    # map line -> enclosing turn (## User / ## Assistant block index), so a hit cites a turn.
    turn_at = []
    cur = 0
    for ln in lines:
        if re.match(r"^## (?:User|Assistant)\b", ln):
            cur += 1
        turn_at.append(cur)
    ctx = max(0, int(context))
    q = query.lower()
    passages = []
    for i, ln in enumerate(lines):
        if q in ln.lower():
            lo = max(0, i - ctx); hi = min(len(lines), i + ctx + 1)
            passages.append({
                "line": i + 1,
                "turn": turn_at[i] or None,
                "excerpt": "\n".join(lines[lo:hi]).strip()[:600],
            })
    return {"path": str(path), "query": query, "matches": len(passages), "passages": passages[:40]}


# ── live sessions and job runs (sj_live, sj_jobs; the session viewer reads them too) ────────────
# Both are snapshots: a host relays its leases (<host>/live/*.lease) and run records
# (<host>/jobs/<job>/<run>.run) when it publishes, so another host's are "as of" its last publish.
# This machine's own (SCRUBJAY_RUN_DIR) are read directly. Nothing here can act on an agent:
# steering is `sj ctl`, on the host the agent runs on.

APP = Path(__file__).resolve().parent.parent   # the scrubjay checkout: bin/sj-job.py reads specs
LEASE_MAX = 7 * 86400     # a host deletes its own leases at 7 days (bin/sj-live.sh)
ENDED_SHOWN = 86400       # a session that ended stays in sj_live this long
_LIVE_ORDER = {"waiting": 0, "working": 1, "idle": 2, "exited": 3, "ended": 4}


def run_dir() -> Path:
    return Path(os.environ.get("SCRUBJAY_RUN_DIR") or Path.home() / ".scrubjay" / "run")


def read_leases(d: Path) -> list[dict]:
    """The leases in a live/ folder; a file that is not one (a probe, half-written) is skipped."""
    out = []
    for f in d.glob("*.lease") if d.is_dir() else []:
        try:
            lease = json.loads(f.read_text())
        except (OSError, ValueError):
            continue
        if isinstance(lease, dict) and lease.get("sid"):
            out.append(lease)
    return out


def _alive(pid) -> bool:
    try:
        os.kill(int(pid), 0)
    except (ValueError, TypeError, ProcessLookupError):
        return False
    except PermissionError:
        return True
    return True


def _ago(sec: float) -> str:
    s = max(0, int(sec))
    return f"{s}s" if s < 60 else f"{s // 60}m" if s < 3600 else f"{s // 3600}h" if s < 86400 else f"{s // 86400}d"


def core_live(r=None, host: str | None = None) -> dict:
    r = r or roots()
    here, now = os.environ.get("SCRUBJAY_HOST", ""), time.time()
    sources: list[tuple[str, Path, str]] = []
    local = run_dir() / "live"
    if local.is_dir():
        sources.append((here or "this machine", local, "here"))
    if r.chats and r.chats.is_dir():
        for d in sorted(r.chats.iterdir()):
            if d.is_dir() and (d / "live").is_dir() and not (d.name == here and local.is_dir()):
                sources.append((d.name, d / "live", "relayed"))
    topics = {e.sid: e.topic for e in _iter_logs(r)}
    rows = []
    for h, d, src in sources:
        if host and h != host:
            continue
        for w in read_leases(d):
            state, ts = w.get("state") or "idle", w.get("ts") or 0
            if not isinstance(ts, (int, float)):
                ts = 0
            age = now - ts
            if state == "ended" and age > ENDED_SHOWN or age > LEASE_MAX:
                continue
            # Here a lease can be checked against its process: one gone without SessionEnd exited
            if src == "here" and state in ("working", "waiting", "idle") and w.get("pid") and not _alive(w["pid"]):
                state = "exited"
            rows.append({"host": h, "sid": w["sid"], "sid8": _handle(w["sid"]), "state": state,
                         "since": _ago(age), "as_of": time.strftime("%Y-%m-%d %H:%M", time.localtime(ts)) if ts else "",
                         "source": src, "cwd": w.get("cwd") or "", "topic": topics.get(w["sid"], ""), "_ts": ts})
    rows.sort(key=lambda x: (_LIVE_ORDER.get(x["state"], 9), -x.pop("_ts")))
    return {"sessions": rows, "count": len(rows),
            "note": "relayed rows are as of that host's last publish; on the host itself `sj ctl ls` is live"}


def job_specs(r) -> dict[str, dict]:
    """The specs in the data repo, read the way the runner reads them (bin/sj-job.py)."""
    out: dict[str, dict] = {}
    d = r.data / "jobs" if r.data else None
    if not (d and d.is_dir()):
        return out
    try:
        import importlib.util
        spec = importlib.util.spec_from_file_location("sj_job", APP / "bin" / "sj-job.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)  # type: ignore[union-attr]
    except (OSError, ImportError, SyntaxError):
        return out
    for f in sorted(d.glob("*.toml")):
        try:
            s, errs = mod.spec(f)
        except Exception as e:  # a spec that does not read is shown, not fatal
            s, errs = {"name": f.stem}, [str(e)]
        out[f.stem] = {**s, "errors": errs}
    return out


def job_records(r, local: Path | None = None) -> dict[str, dict[str, dict]]:
    """{job: {run-id: record}}: the archive's copy of every host's, and this machine's own (a record
    not relayed yet is still a run). One run read twice is one run."""
    recs: dict[str, dict[str, dict]] = {}
    places = [r.chats.glob("*/jobs/*/*.run")] if r.chats else []
    places.append(((local or run_dir()) / "jobs").glob("*/*.run"))
    for it in places:
        for f in it:
            try:
                rec = json.loads(f.read_text(errors="replace"))
            except (OSError, ValueError):
                continue
            if isinstance(rec, dict) and rec.get("run"):
                recs.setdefault(rec.get("job") or f.parent.name, {})[rec["run"]] = rec
    return recs


def core_jobs(r=None, job: str | None = None, runs: int = 5) -> dict:
    r = r or roots()
    specs, recs = job_specs(r), job_records(r)
    out = []
    for name in sorted(set(specs) | set(recs)):
        if job and name != job:
            continue
        s = specs.get(name, {})
        rs = sorted(recs.get(name, {}).values(), key=lambda x: x.get("start", ""), reverse=True)[:max(runs, 0)]
        out.append({
            "name": name, "host": s.get("host", ""), "when": s.get("when", ""), "enabled": s.get("enabled"),
            "errors": s.get("errors", []) if s else ["no spec in the data repo (removed?)"],
            "runs": [{k: v for k, v in {
                "run": x.get("run"), "status": x.get("status"), "reason": x.get("reason") or "",
                "trigger": x.get("trigger"), "host": x.get("host"), "start": x.get("start"), "end": x.get("end"),
                "sessions": x.get("sessions", []), "result": (x.get("result") or "")[:300],
                "on_failure": ({"status": x["on_failure"].get("status"),
                                "result": (x["on_failure"].get("result") or "")[:300]}
                               if isinstance(x.get("on_failure"), dict) else None),
                "steps": [{"id": st.get("id"), "status": st.get("status"), **({"reason": st["reason"]} if st.get("reason") else {})}
                          for st in x.get("steps") or [] if isinstance(st, dict)],
                "denied": len(x.get("denied") or []), "cost_usd": x.get("cost_usd"), "billing": x.get("billing"),
            }.items() if v not in (None, "", [])} for x in rs],
        })
    if job and not out:
        return {"error": f"no job '{job}' (no spec, no runs)", "jobs": []}
    return {"jobs": out}


# ── status (for graceful-degradation visibility) ───────────────────────────────────────────


def core_status(r=None):
    r = r or roots()
    arts = _all_artifacts(r)
    by_type: dict[str, int] = {}
    for a in arts:
        by_type[a.type] = by_type.get(a.type, 0) + 1
    by_type["log_sessions"] = len(_iter_logs(r))
    return {
        "archive_root": str(r.chats) if r.chats else None,
        "memory_root": str(r.memory) if r.memory else None,
        "data_root": str(r.data) if r.data else None,
        "logs_dir": str(_logs_dir(r)) if _logs_dir(r) else None,
        "ripgrep": _rg_available(),
        "counts": by_type,
        "unavailable": [name for name, present in
                        (("transcripts/plans", r.chats), ("memory", r.memory), ("logs", _logs_dir(r)))
                        if not present],
    }


# ── MCP server ─────────────────────────────────────────────────────────────────────────────


def _with_timeout(fn, seconds: int = 45):
    """Run fn() under a wall-clock budget so a stalled archive read can't hang the stdio
    response (a stuck read once silently wedged a remote sj_recall/sj_get — no repro, so this
    is a safety net, not a targeted fix). Returns fn()'s dict, or an error dict on timeout.
    A daemon thread is used because a blocking filesystem syscall can't be interrupted; on
    timeout we abandon the thread and return so the client isn't left waiting forever."""
    import threading
    box: dict = {}

    def _run():
        try:
            box["v"] = fn()
        except Exception as e:  # propagate real errors to the caller, don't mask as a timeout
            box["err"] = e

    t = threading.Thread(target=_run, daemon=True)
    t.start()
    t.join(seconds)
    if t.is_alive():
        return {"error": f"timed out after {seconds}s (archive read stalled)"}
    if "err" in box:
        raise box["err"]
    return box["v"]


def build_server():
    from mcp.server.fastmcp import FastMCP

    mcp = FastMCP("sjmcp")
    R = roots()

    @mcp.tool()
    def sj_list(type: str | None = None, host: str | None = None, project: str | None = None,
                since: str | None = None, until: str | None = None, limit: int = 20,
                offset: int = 0, sort: str = "date", order: str = "desc",
                fields: str = "compact", max_chars: int | None = None) -> dict:
        """List archived artifacts (transcripts, plans, memories, notes) with metadata.

        Filters: type (transcript|plan|memory|note|log), host, project (substring), since/until
        (YYYY-MM-DD). Use this to browse, then sj_get to pull one in.
        type=log browses the cross-machine session catalogue (one row per session, all hosts).
        type=note lists long-form documents written with /sjnote — durable, cross-machine, and
        deliberately NOT loaded into a session unless asked for.

        Paging: limit (default 20, 0 = no limit) + offset. A result that has more rows carries
        `next_offset` and `more` — page with those instead of re-listing with a bigger limit.
        sort: date (default) | size | turns | host | project | topic, with order='desc'|'asc'.
        fields: 'compact' (default — date/host/project/topic/sid/path) or 'full', which adds
        cwd/harness/model/size/turns. Ask for 'full' only when the extra columns decide something.
        The whole result is held under max_chars (default 12000, 0 = uncapped); if rows were
        dropped to fit, `capped` says so."""
        return _with_timeout(lambda: core_list(type, host, project, since, until, limit,
                                               offset, sort, order, fields, max_chars))

    @mcp.tool()
    def sj_get(ref: str, format: str = "readable", turns: str | None = None,
               lines: str | None = None, max_chars: int | None = None) -> dict:
        """Fetch an artifact (or a slice) to inject into context.

        ref: a sj:// URI, a session id — the 8-char handle sj_list/sj_recall print, or the whole
        id from `--resume`/the catalogue — or a path.
        format: 'readable' (default), 'condensed', or 'raw' (the .jsonl).

        'condensed' keeps the conversation verbatim and folds each tool call and tool output to
        its first lines. That is about half the characters, so it is how you read a *whole*
        session; it carries its own larger budget (default 48000) for exactly that reason. Its
        line and turn numbers index the condensed view, so use 'readable' with a number you got
        from sj_recall or sj_search_within.

        Slice with turns='5-10' or lines='1200-1300'. lines= indexes the same file sj_recall
        greps, so a recall snippet's `line` goes straight in: lines='<line-20>-<line+20>' fetches
        the passage that matched instead of the whole transcript. Prefer that.

        Content is capped at max_chars (default 24000 readable / 48000 condensed, 0 = uncapped).
        Over the cap you get the head of the file plus `truncated`, `total_lines`/`total_turns`
        and a `hint` naming the exact next slice — an unbounded transcript used to be big enough
        that the client refused the result outright. For a targeted read, run sj_search_within
        first and sj_get the turns around the hit.

        The archive is host-keyed. A session the catalogue knows but this machine has not got
        locally returns {"error": "no transcript in this archive", "host": …, "hint": …} — that is
        a pointer to the machine that has it, not a bad id; don't retry it here."""
        return _with_timeout(lambda: core_get(ref, format, turns, lines, max_chars))

    @mcp.tool()
    def sj_recall(query: str, host: str | None = None, project: str | None = None,
                  since: str | None = None, k: int = 8) -> dict:
        """Find past sessions/plans/memories/notes matching a topic description.

        query: whitespace-separated terms, OR-ed. Each is a case-insensitive **substring**
        (`percentage` matches `percentage_used`), not a regex; terms of 2 characters or fewer are
        dropped. Describe the topic in a few distinctive words.

        Runs a lexical prefilter and returns candidates with matched snippets. `score` and `why`
        are lexical only (term coverage, co-occurrence within one passage, catalogue hits) — a
        shortlist, not a verdict: YOU rank them by reading the snippets, then sj_get the best.

        A snippet's `line` is a 1-based line number in that result's `path` — the same file and
        numbering sj_get reads, so pass it to sj_get(lines='N-M') (pad by ~20 lines) to pull just
        that passage rather than the whole file. Snippets marked "source": "log" come from the
        session catalogue and carry no line. type=log results have no transcript on this machine:
        their host/date/cwd say where to find it."""
        return _with_timeout(lambda: core_recall(query, host, project, since, k))

    @mcp.tool()
    def sj_search_within(ref: str, query: str, context: int = 2) -> dict:
        """Find where a topic appears *within* one session/plan/memory.

        query: ONE case-insensitive literal substring — not a regex, not several terms. `a|b`
        matches the characters `a|b`. Search one phrase at a time; `matches: 0` on a multi-term
        query means the phrase is absent, not the topic.

        Returns matching passages with line anchors (usable as sj_get(lines=…)) and the enclosing
        turn number. A session the catalogue knows but this machine has not got locally returns
        {"error": "no transcript in this archive", "host": …} — look on that host, don't retry."""
        return _with_timeout(lambda: core_search_within(ref, query, context))

    @mcp.tool()
    def sj_live(host: str | None = None) -> dict:
        """Which agent sessions are live on which machine: waiting (at a permission prompt — a
        human is needed), working, idle, exited (its process went without saying so), ended.

        Each row: host, sid8, state, since (how long in that state), as_of, source, cwd, topic.
        source 'here' is read on this machine; 'relayed' is a snapshot from that host's last
        publish, so a relayed 'working' may be stale. Read-only: to look at or steer an agent, use
        `sj ctl` on the host it runs on. Filter with host=."""
        return _with_timeout(lambda: core_live(None, host))

    @mcp.tool()
    def sj_jobs(job: str | None = None, runs: int = 5) -> dict:
        """Scheduled agent runs (jobs): each job's host and schedule, and its last `runs` runs —
        status (ok, failed, timeout, skipped), reason, start/end, sessions, the start of the last
        reply, each [[steps]] entry's outcome, what an on_failure session found, how many tool
        calls the profile denied. cost_usd is at API prices; it is billed only when billing is
        'api' (an API key), not 'subscription' (the claude.ai login).

        A run's sessions are ordinary archived sessions: sj_get pulls one in. Read-only: starting a
        run is `sj job run <name>` on its host. Filter with job=."""
        return _with_timeout(lambda: core_jobs(None, job, runs))

    @mcp.tool()
    def sj_status() -> dict:
        """Report which archive trees are reachable from this machine and their counts."""
        return core_status()

    # Resources: expose each artifact as a pickable resource with a human title, so Claude
    # Code's @-mention / resource picker shows meaningful, date-sorted names. Templates handle
    # read; concrete entries (added below) make them listable.
    from mcp.server.fastmcp.resources import FunctionResource
    from pydantic import AnyUrl

    def _register_concrete():
        # Not a caller's context window: this is the resource picker, which needs every row, so
        # it opts out of both budgets. It stays on the compact row deliberately — that carries
        # the type, path, title and date it uses, and skips one file read per transcript (the
        # turn count) that nothing here ever displays. That read is the whole cost of startup.
        for a in core_list(limit=0, max_chars=0)["items"]:
            uri = _uri_for(a)
            if not uri:
                continue
            title = _title_for(a)
            path = a["path"]
            mcp.add_resource(FunctionResource(
                uri=AnyUrl(uri), name=title, description=title, mime_type="text/markdown",
                fn=(lambda p=path: Path(p).read_text(errors="replace")),
            ))

    try:
        _register_concrete()
    except Exception as e:  # never let resource listing break the tools
        print(f"sjmcp: resource registration skipped: {e}", file=sys.stderr)

    @mcp.resource("sj://transcript/{host}/{project}/{stem}")
    def _transcript(host: str, project: str, stem: str) -> str:
        return _read_template(R, "transcript", host=host, project=project, stem=stem)

    @mcp.resource("sj://plan/{host}/{stem}")
    def _plan(host: str, stem: str) -> str:
        return _read_template(R, "plan", host=host, stem=stem)

    @mcp.resource("sj://memory/{project}/{name}")
    def _memory(project: str, name: str) -> str:
        return _read_template(R, "memory", project=project, name=name)

    @mcp.resource("sj://note/{project}/{stem}")
    def _note(project: str, stem: str) -> str:
        return _read_template(R, "note", project=project, stem=stem)

    return mcp


# ── resource URI helpers ───────────────────────────────────────────────────────────────────


def _uri_for(a: dict) -> str | None:
    t = a["type"]
    if t == "transcript":
        stem = Path(a["path"]).stem
        return f"sj://transcript/{a.get('host','')}/{a.get('project','')}/{stem}"
    if t == "plan":
        stem = Path(a["path"]).stem
        return f"sj://plan/{a.get('host','')}/{stem}"
    if t == "memory":
        return f"sj://memory/{a.get('project','')}/{Path(a['path']).stem}"
    if t == "note":
        return f"sj://note/{a.get('project','')}/{Path(a['path']).stem}"
    return None


def _title_for(a: dict) -> str:
    t = a["type"]
    if t == "transcript":
        return f"{a.get('topic','?')} — {a.get('date','')} · {a.get('host','')}"
    if t == "plan":
        return f"plan: {a.get('topic','?')} — {a.get('date','')} · {a.get('host','')}"
    if t == "note":
        return f"note: {a.get('topic','?')} — {a.get('date','')} · {a.get('project','')}"
    return f"memory: {a.get('topic','?')} · {a.get('project','')}"


def _read_template(r: Roots, kind: str, **kw) -> str:
    if kind == "transcript" and r.chats:
        p = r.chats / kw["host"] / "readable" / kw["project"] / f"{kw['stem']}.md"
    elif kind == "plan" and r.chats:
        p = r.chats / kw["host"] / "plans" / f"{kw['stem']}.md"
    elif kind == "memory" and r.memory:
        p = r.memory / kw["project"] / f"{kw['name']}.md"
    elif kind == "note" and r.memory:
        p = r.memory / kw["project"] / "notes" / f"{kw['stem']}.md"
    else:
        return f"(unavailable: {kind})"
    p = _confined(p, r)
    return p.read_text(errors="replace") if p and p.exists() else f"(not found: {kind})"


def _resolve_uri(uri: str, r: Roots) -> Path | None:
    m = re.match(r"^sj://(transcript|plan|memory|note)/(.+)$", uri)
    if not m:
        return None
    kind, rest = m.group(1), m.group(2).split("/")
    try:
        if kind == "transcript" and r.chats and len(rest) >= 3:
            host, project, stem = rest[0], rest[1], "/".join(rest[2:])
            return _confined(r.chats / host / "readable" / project / f"{stem}.md", r)
        if kind == "plan" and r.chats and len(rest) >= 2:
            return _confined(r.chats / rest[0] / "plans" / f"{'/'.join(rest[1:])}.md", r)
        if kind == "memory" and r.memory and len(rest) >= 2:
            return _confined(r.memory / rest[0] / f"{'/'.join(rest[1:])}.md", r)
        if kind == "note" and r.memory and len(rest) >= 2:
            return _confined(r.memory / rest[0] / "notes" / f"{'/'.join(rest[1:])}.md", r)
    except (OSError, IndexError):
        return None
    return None


# ── entrypoints ────────────────────────────────────────────────────────────────────────────


def _selftest():
    r = roots()
    print("== status =="); print(json.dumps(core_status(r=r), indent=2))
    print("\n== list transcripts (5) =="); print(json.dumps(core_list(type="transcript", limit=5, r=r), indent=2))
    print("\n== recall 'extend scrubjay with an MCP server' =="); print(json.dumps(core_recall("extend scrubjay with an MCP server", k=4, r=r), indent=2))
    print("\n== list notes (5, full rows) =="); print(json.dumps(core_list(type="note", limit=5, fields="full", r=r), indent=2))
    print("\n== list logs (catalogue, 5) =="); print(json.dumps(core_list(type="log", limit=5, r=r), indent=2))
    print("\n== list logs (page 2, biggest first) =="); print(json.dumps(core_list(type="log", limit=5, offset=5, sort="size", r=r), indent=2))
    print("\n== recall 'VERONA foolbox' (log-only / cross-machine pointer) =="); print(json.dumps(core_recall("VERONA foolbox attack", k=4, r=r), indent=2))
    # search within the known transcript for 'mcp'
    rec = core_recall("read and understand the scrubjay project", k=1, r=r)
    if rec["results"]:
        ref = rec["results"][0]["path"]
        sw = core_search_within(ref, "mcp", context=1, r=r)
        print(f"\n== search_within {Path(ref).name} for 'mcp' =="); print(json.dumps({k: v for k, v in sw.items() if k != "passages"}, indent=2)); print("first 3 passages:", json.dumps(sw.get("passages", [])[:3], indent=2))


def main():
    if "--selftest" in sys.argv:
        _selftest(); return
    build_server().run()


if __name__ == "__main__":
    main()
