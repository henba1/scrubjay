#!/usr/bin/env python3
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

"""The workflow editor's engine: everything a GUI needs to read and change a job spec and its tool
profiles, so no GUI (the /sjview page now, a desktop app later) holds logic of its own.

  sj-flowedit.py raw <spec.toml>                       the spec as written (not expanded), as JSON
  sj-flowedit.py save <spec.toml> [--new] [--if-mtime N]   JSON on stdin -> the TOML, checked first
  sj-flowedit.py profile <profile.json> <jobs-dir>     its rules, the jobs that use it, escape hatches
  sj-flowedit.py profile-save <profile.json> [--new] [--from P] [--if-mtime N]
                                                       its allow/deny from stdin; the rest of the file stays
  sj-flowedit.py perm <command> [--profile P] [--cwd D]  would this run, part by part, and why
  sj-flowedit.py suggest <record.run>...               rules that would have allowed what runs were refused
  sj-flowedit.py bundle <spec.toml> <runs-dir>         all the editor shows for one workflow, in one read
  sj-flowedit.py strip                                 a workflow as text (its spec JSON, as read, on stdin)
  (perm and suggest take --profile P --cwd D; perm also --rules -: {"allow":[…],"deny":[…]} on stdin, for
  rules not saved yet)

Permissions are the profile merged with the user's and the project's settings, deny first. A rule
matches the start of a command (`Bash(git diff:*)`), the whole of it (`Bash(git status)`), or a
pattern with `*`; each part of a chain (`&&`, `||`, `;`, `|`) must be allowed by itself. This mirrors
Claude Code's matcher closely enough to explain a refusal; it is not the matcher itself.
Standard library only (tomllib: Python 3.11+). Errors go to stderr, one per line, exit 2.
"""
from __future__ import annotations

import fnmatch
import json
import os
import re
import sys
import tempfile
from pathlib import Path

APP = Path(__file__).resolve().parent.parent

# Key order when a spec is written back: the order docs/jobs.md shows them in.
JOB_ORDER = ["name", "description", "host", "cwd", "harness", "model", "effort", "when", "timeout",
             "args", "prompt", "profile", "permission_mode", "pre", "notify", "on_failure", "enabled",
             "coordinator_model", "max_rounds", "escalate"]
STEP_ORDER = ["id", "role", "model", "skill", "prompt", "profile", "worktree", "timeout", "max_turns"]
# Rules that let an agent do anything, so a deny elsewhere no longer holds.
HATCHES = {"python": "runs any code", "python3": "runs any code", "node": "runs any code",
           "deno": "runs any code", "bun": "runs any code", "perl": "runs any code",
           "ruby": "runs any code", "bash": "runs any shell", "sh": "runs any shell",
           "zsh": "runs any shell", "eval": "runs any shell", "env": "runs any command",
           "xargs": "runs any command", "find": "-exec runs any command",
           "curl": "reaches any URL, and can send files", "wget": "reaches any URL"}
SHELL_WORDS = {"for", "do", "done", "while", "until", "if", "then", "elif", "else", "fi", "case", "esac", "{", "}"}
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
# Commands whose second word is what they do (`git push`, not `git`): a suggested rule keeps it.
TWO_WORD = {"git", "gh", "npm", "pnpm", "yarn", "uv", "cargo", "go", "docker", "sj", "kubectl", "make"}


def _sj_job():
    import importlib.util
    spec = importlib.util.spec_from_file_location("sj_job", APP / "bin" / "sj-job.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)  # type: ignore[union-attr]
    return mod


# ---- specs ----

def header(text: str) -> str:
    """The comment block above the first key: kept when the spec is written back."""
    out = []
    for line in text.splitlines():
        if line.startswith("#") or (not line.strip() and out):
            out.append(line)
        else:
            break
    while out and not out[-1].strip():
        out.pop()
    return "\n".join(out)


def raw(path: Path) -> dict:
    import tomllib
    text = path.read_text()
    return {"spec": tomllib.loads(text), "header": header(text)}


KEY = re.compile(r"^[A-Za-z0-9_-]+$")
TQ = ('"' * 3, "'" * 3)   # the two kinds of TOML multi-line string


def _str(v: str) -> str:
    plain = not any(ord(c) < 32 and c not in "\n\t" for c in v)
    if "\n" in v and TQ[1] not in v and plain:  # a multi-line literal: what you see is the value
        return TQ[1] + "\n" + v + TQ[1]
    return json.dumps(v, ensure_ascii=False)  # a JSON string is a TOML basic string


def _val(v) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    if isinstance(v, str):
        return _str(v)
    if isinstance(v, list):
        return "[" + ", ".join(_val(x) for x in v) + "]"
    raise ValueError(f"cannot write {type(v).__name__}")


def _table(d: dict, order: list[str]) -> list[str]:
    keys = [k for k in order if k in d] + sorted(k for k in d if k not in order)
    for k in keys:
        if not KEY.match(str(k)):
            raise ValueError(f"'{k}' is not a key")
    return [f"{k} = {_val(d[k])}" for k in keys if d[k] is not None and d[k] != "" and not isinstance(d[k], dict)]


def to_toml(spec: dict, head: str = "") -> str:
    lines = [head, ""] if head else []
    lines += _table({k: v for k, v in spec.items() if k not in ("turns", "steps")}, JOB_ORDER)
    for t in spec.get("turns") or []:
        lines += ["", "[[turns]]"] + _table(t, ["prompt"])
    for st in spec.get("steps") or []:
        lines += ["", "[[steps]]"] + _table(st, STEP_ORDER)
    return "\n".join(lines) + "\n"


def body_comments(text: str) -> int:
    """Comments below the header: a save cannot keep them (the standard library writes no TOML)."""
    n, multi = 0, False
    for line in text.splitlines()[len(header(text).splitlines()):]:
        odd = any(line.count(q) % 2 for q in TQ)
        if multi or odd:
            multi = multi != odd
            continue
        bare = re.sub(r'"(?:\\.|[^"\\])*"|' + r"'[^']*'", "", line)
        n += "#" in bare
    return n


def _anchored(spec: dict, jobs_dir: Path) -> dict:
    """A copy whose relative profile paths point into <jobs_dir>, so it can be checked elsewhere."""
    fix = lambda p: str(jobs_dir / p) if isinstance(p, str) and p and not os.path.isabs(os.path.expanduser(p)) else p  # noqa: E731
    out = dict(spec)
    if "profile" in out:
        out["profile"] = fix(out["profile"])
    out["steps"] = [{**st, "profile": fix(st["profile"])} if isinstance(st, dict) and "profile" in st else st
                    for st in spec.get("steps") or []]
    if not out["steps"]:
        out.pop("steps")
    return out


def _guard(path: Path, new: bool, if_mtime: int | None) -> list[str]:
    """Create only what is new; update only what has not changed since it was read (a sync's pull)."""
    if new and path.exists():
        return [f"'{path.stem}' exists already: open it to change it, or pick another name"]
    if if_mtime is not None and path.exists() and path.stat().st_mtime_ns != if_mtime:
        return [f"'{path.stem}' changed on disk since you opened it (a sync?): reload, then edit again"]
    return []


def _write(path: Path, text: str, like: Path | None = None) -> None:
    """Atomically, keeping the file's mode (or <like>'s, or the umask's for a new one). The temp file
    sits next to the target for the rename, and only for that instant."""
    src = path if path.exists() else like if like and like.exists() else None
    if src:
        mode = src.stat().st_mode & 0o777
    else:
        um = os.umask(0)
        os.umask(um)
        mode = 0o666 & ~um
    fd, tmp = tempfile.mkstemp(prefix=".sj-edit-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except OSError:
        Path(tmp).unlink(missing_ok=True)
        raise


def save(path: Path, spec: dict, head: str | None = None, new: bool = False, if_mtime: int | None = None) -> list[str]:
    """Write <spec> as <path>, but only the exact text the runner reads (`sj job show`'s check)."""
    if not isinstance(spec, dict):
        return ["not a spec"]
    errs = _guard(path, new, if_mtime)
    if errs:
        return errs
    if head is None:
        head = header(path.read_text()) if path.exists() else ""
    if any(line.strip() and not line.startswith("#") for line in head.splitlines()):
        return ["the header holds only comment lines (each starting with #)"]
    try:
        text = to_toml(spec, head)
        check = to_toml(_anchored(spec, path.parent), head)
    except ValueError as e:
        return [str(e)]
    with tempfile.TemporaryDirectory() as d:   # outside the data repo: a push never sees it
        probe = Path(d) / path.name                # sj-job.py wants name = file name
        probe.write_text(check)
        _, errs = _sj_job().spec(probe)
    if errs:
        return errs
    _write(path, text)
    return []


# ---- profiles ----

def _rules(obj: dict) -> tuple[list[str], list[str]]:
    p = obj.get("permissions") if isinstance(obj.get("permissions"), dict) else obj
    good = lambda xs: [x for x in xs if isinstance(x, str)] if isinstance(xs, list) else []  # noqa: E731
    return good(p.get("allow")), good(p.get("deny"))


def _ask(obj: dict) -> list[str]:
    p = obj.get("permissions") if isinstance(obj.get("permissions"), dict) else obj
    return [x for x in p.get("ask", []) if isinstance(x, str)] if isinstance(p.get("ask"), list) else []


def _read_json(path: Path) -> dict:
    try:
        d = json.loads(path.read_text())
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def hatches(allow: list[str]) -> list[dict]:
    out = []
    for r in allow:
        tool, arg = _split_rule(r)
        if tool != "Bash":
            continue
        if arg in (None, "*", ""):
            out.append({"rule": r, "why": "allows every command"})
            continue
        a = arg[:-2] if arg.endswith(":*") else arg
        w = a.split()
        first, second = (w + ["", ""])[:2]
        if first in ("curl", "wget"):
            hit = "://" not in a           # a fixed URL prefix is not "any URL"
        elif first in ("eval", "env", "xargs", "find"):
            hit = True
        else:                              # an interpreter: open, or -c/-e code, not a named script
            hit = first in HATCHES and (not second or second in ("-c", "-e"))
        if hit:
            out.append({"rule": r, "why": HATCHES[first]})
    return out


def users(jobs_dir: Path, profile: Path) -> list[str]:
    """The jobs whose spec (job-level or any step) names this profile."""
    import tomllib
    want = profile.resolve()
    out = []
    for f in sorted(jobs_dir.glob("*.toml")):
        try:
            s = tomllib.loads(f.read_text())
        except (OSError, ValueError):
            continue
        refs = [s.get("profile")] + [st.get("profile") for st in s.get("steps") or [] if isinstance(st, dict)]
        for ref in refs:
            if isinstance(ref, str) and ref:
                p = Path(os.path.expanduser(ref))
                if (p if p.is_absolute() else jobs_dir / p).resolve() == want:
                    out.append(f.stem)
                    break
    return out


def profile_info(path: Path, jobs_dir: Path) -> dict:
    obj = _read_json(path)
    allow, deny = _rules(obj)
    return {"file": str(path), "name": path.stem, "allow": allow, "deny": deny, "ask": _ask(obj),
            "mtime": str(path.stat().st_mtime_ns) if path.exists() else None,   # a string: ns overflow a JS number
            "mode": (obj.get("permissions") or {}).get("defaultMode", "") if isinstance(obj.get("permissions"), dict) else "",
            "used_by": users(jobs_dir, path), "hatches": hatches(allow)}


def profile_save(path: Path, obj: dict, new: bool = False, base: Path | None = None,
                 if_mtime: int | None = None) -> list[str]:
    """Set a profile's allow and deny lists. Everything else in the file (defaultMode, ask, env,
    additionalDirectories, hooks …) stays; a new profile starts as a copy of <base>, if given."""
    if not isinstance(obj, dict):
        return ["not a profile"]
    p = obj.get("permissions")
    if not isinstance(p, dict):
        return ["a profile holds a 'permissions' table"]
    errs = []
    for k in ("allow", "deny"):
        v = p.get(k, [])
        if not isinstance(v, list) or not all(isinstance(x, str) and x.strip() for x in v):
            errs.append(f"permissions.{k}: a list of rules")
        else:
            for r in v:
                if _split_rule(r)[0] is None:
                    errs.append(f"permissions.{k}: '{r}' is not a rule (Tool or Tool(argument))")
    errs = errs or _guard(path, new, if_mtime)
    if errs:
        return errs
    start = path if path.exists() else base
    out = _read_json(start) if start and start.exists() else {}
    perms = out.get("permissions") if isinstance(out.get("permissions"), dict) else {}
    if not out:
        perms["defaultMode"] = p.get("defaultMode", "dontAsk")
    perms["allow"], perms["deny"] = list(p.get("allow", [])), list(p.get("deny", []))
    out["permissions"] = perms
    _write(path, json.dumps(out, indent=2) + "\n", like=base)
    return []


# ---- would this run? ----

RULE = re.compile(r"^([A-Za-z][\w-]*)(?:\((.*)\))?$", re.S)


def _split_rule(r: str) -> tuple[str | None, str | None]:
    m = RULE.match(r.strip())
    return (m.group(1), m.group(2)) if m else (None, None)


HEREDOC = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?")
COMMAND = re.compile(r"^(?:[A-Za-z][\w.+-]*|\.{0,2}/[\w./+-]+)$")   # what a command's first word looks like


def parts(command: str) -> list[str]:
    """A command line split at unquoted &&, ||, ;, | and newlines. A heredoc's body stays with its
    command; comment lines are dropped."""
    out, cur, q, i = [], [], "", 0
    while i < len(command):
        c = command[i]
        if c == "\n" and not q and (m := HEREDOC.search("".join(cur))):
            end = re.search(rf"(?m)^\s*{re.escape(m.group(1))}\s*$", command[i + 1:])
            i = i + 1 + end.end() if end else len(command)   # the body is the command's input
            out.append("".join(cur)); cur = []
            continue
        if q:
            cur.append(c)
            if c == "\\" and q == '"' and i + 1 < len(command):
                cur.append(command[i + 1]); i += 1
            elif c == q:
                q = ""
        elif c in "'\"":
            q = c; cur.append(c)
        elif command.startswith(("&&", "||"), i):
            out.append("".join(cur)); cur = []; i += 1
        elif c in ";|\n":
            out.append("".join(cur)); cur = []
        else:
            cur.append(c)
        i += 1
    out.append("".join(cur))
    return [p.strip() for p in out if p.strip() and not p.strip().startswith("#")]


def _matches(rule: str, tool: str, arg: str | None) -> bool:
    rt, ra = _split_rule(rule)
    if rt != tool:
        return False
    if ra in (None, "", "*"):
        return True
    if arg is None:
        return False
    if tool == "Bash":
        if ra.endswith(":*"):
            pre = ra[:-2]
            return arg == pre or arg.startswith(pre + " ") or (pre.endswith(" ") and arg.startswith(pre))
        if "*" in ra:
            return fnmatch.fnmatchcase(arg, ra)
        return arg == ra
    # Paths (Read/Edit/Write) and the rest: ~ expands, ** and * are globs.
    home = str(Path.home())
    ra_x = re.sub(r"^~(?=/|$)", home, ra)
    arg_x = re.sub(r"^~(?=/|$)", home, arg)
    return fnmatch.fnmatchcase(arg_x, ra_x) or arg_x == ra_x or (ra_x.endswith("/**") and arg_x.startswith(ra_x[:-2]))


def effective(profile: Path | None, cwd: Path | None, rules: dict | None = None) -> dict:
    """Every place a run's rules come from, in the order Claude Code merges them. <rules> stands in
    for the profile: what the editor holds before it is saved."""
    srcs = []
    if profile and rules is None:
        srcs.append(("profile", profile))
    srcs.append(("your settings", Path.home() / ".claude" / "settings.json"))
    if cwd:
        srcs += [("project settings", cwd / ".claude" / "settings.json"),
                 ("project local settings", cwd / ".claude" / "settings.local.json")]
    allow, deny, ask = [], [], []
    if rules is not None:
        a, d = _rules(rules)
        allow += [(r, "profile") for r in a]
        deny += [(r, "profile") for r in d]
        ask += [(r, "profile") for r in _ask(_read_json(profile))] if profile else []   # not edited here
    for label, p in srcs:
        obj = _read_json(p) if p.is_file() else {}
        a, d = _rules(obj)
        allow += [(r, label) for r in a]
        deny += [(r, label) for r in d]
        ask += [(r, label) for r in _ask(obj)]
    return {"allow": allow, "deny": deny, "ask": ask}


def notes(part: str, cwd: Path | None) -> list[str]:
    """What Claude Code checks beyond the rules, which this does not model: said, not judged."""
    out = []
    w = part.split()
    if w and (w[0] in SHELL_WORDS or ASSIGN.match(w[0])):
        out.append("a shell construct, not a command: no rule can allow it; write one plain command")
    elif "$" in part.replace("$(", ""):
        out.append("uses a variable: Claude Code may ask about it, and dontAsk then refuses")
    home = str(Path.home())
    for p in re.findall(r"(?:^|\s)(~?/[^\s'\"]+)", part):
        px = re.sub(r"^~(?=/|$)", home, p)
        if cwd is None or not px.startswith(str(cwd)):
            out.append(f"touches {p}, outside the job's folder: Claude Code may ask, and dontAsk then refuses")
            break
    return out


def check(command: str, eff: dict, cwd: Path | None = None) -> dict:
    """One command line (or `Tool` / `Tool(argument)`) against the effective rules."""
    tool, arg = _split_rule(command)
    if tool and tool[0].isupper() and (arg is not None or " " not in command):
        units = [(tool, arg, command)]
    else:
        units = [("Bash", p, p) for p in parts(command)]
    res = []
    for t, a, text in units:
        r = {"part": text, "tool": t, "notes": notes(a or "", cwd) if t == "Bash" else []}
        if t == "Bash" and a and ("$(" in a or "`" in a):
            r.update(verdict="refused", why="command substitution is always asked, so dontAsk refuses it")
        elif (d := next((x for x in eff["deny"] if _matches(x[0], t, a)), None)):
            r.update(verdict="denied", why=f"denied by {d[0]} ({d[1]})", rule=d[0])
        elif (k := next((x for x in eff.get("ask", []) if _matches(x[0], t, a)), None)):
            r.update(verdict="refused", why=f"{k[0]} ({k[1]}) asks, and dontAsk refuses what would be asked", rule=k[0])
        elif (al := next((x for x in eff["allow"] if _matches(x[0], t, a)), None)):
            r.update(verdict="allowed", why=f"allowed by {al[0]} ({al[1]})", rule=al[0])
        else:
            r.update(verdict="refused", why="no rule allows it, so dontAsk refuses it")
            first = (a or "").split()[0] if t == "Bash" and (a or "").split() else ""
            if t != "Bash" or (first not in SHELL_WORDS and not ASSIGN.match(first) and COMMAND.match(first)):
                r["suggest"] = suggest_rule(t, a)
        res.append(r)
    return {"command": command, "runs": all(x["verdict"] == "allowed" for x in res), "parts": res}


def suggest_rule(tool: str, arg: str | None) -> str:
    if tool != "Bash":
        if tool in ("Write", "Edit", "Read") and arg:
            return f"{tool}({str(Path(arg).parent)}/**)"
        return tool
    words = (arg or "").split()
    if not words:
        return "Bash"
    n = 1
    while n < len(words) and n < (3 if words[0] == "gh" else 2 if words[0] in TWO_WORD else 1) and not words[n].startswith("-"):
        n += 1   # `gh pr view`, `git push`: what they do is in the next word(s)
    return f"Bash({' '.join(words[:n])}:*)"


def suggest(records: list[Path], eff: dict | None = None) -> list[dict]:
    """From runs' refused tool calls: the rule each would have needed, with how often and an example."""
    seen: dict[str, dict] = {}
    for rp in records:
        rec = _read_json(rp)
        for d in rec.get("denied") or []:
            tool = d.get("tool", "")
            inp = d.get("input") or {}
            if tool == "Bash":
                cmd = inp.get("command", "")
                result = check(cmd, eff or {"allow": [], "deny": []})
                rules = [(p["suggest"], p["part"]) for p in result["parts"] if p.get("suggest")]
                if any("shell construct" in n for p in result["parts"] for n in p["notes"]):
                    rules.append(("", cmd.split("\n")[0][:120]))
            else:
                arg = inp.get("file_path") or inp.get("path") or inp.get("url")
                rules = [(suggest_rule(tool, arg), f"{tool} {arg or ''}".strip())]
            for rule, example in rules:
                e = seen.setdefault(rule, {"rule": rule, "count": 0, "example": example, "run": rec.get("run", "")}
                                    if rule else {"rule": "", "count": 0, "example": example, "run": rec.get("run", ""),
                                                  "advice": "loops and variables: tell the agent one plain command per call"})
                e["count"] += 1
    out = sorted(seen.values(), key=lambda e: -e["count"])
    for e in out:
        h = hatches([e["rule"]])
        if h:
            e["hatch"] = h[0]["why"]
    return out


def bundle(path: Path, runs_dir: Path, last: int = 5) -> dict:
    """One workflow for the editor: the spec as written and as read, every profile in jobs/profiles
    (the ones it uses first), and from its last runs what was refused and each run's flow events."""
    jobs_dir = path.parent
    out: dict = {"name": path.stem, "file": str(path), "exists": path.exists()}
    if path.exists():
        try:
            out.update(raw(path))
        except ValueError as e:
            out.update(spec={}, header="", errors=[str(e)])
        out["mtime"] = str(path.stat().st_mtime_ns)
        out["body_comments"] = body_comments(path.read_text())
        read, errs = _sj_job().spec(path)
        out["read"] = read
        out["errors"] = out.get("errors", []) + errs
    else:
        out.update(spec={}, header="", read={}, errors=[])
    used = {p for p in [out.get("read", {}).get("profile")] + [st.get("profile") for st in out.get("read", {}).get("steps", [])] if p}
    profs = sorted((jobs_dir / "profiles").glob("*.json"), key=lambda p: (str(p) not in used, p.name))
    out["profiles"] = [profile_info(p, jobs_dir) for p in profs]
    recs = sorted((runs_dir / path.stem).glob("*.run"), reverse=True)[:last] if runs_dir else []
    rd = out.get("read") or {}
    task = (rd.get("steps") or [{}])[0] if rd.get("steps") else {}
    prof = task.get("profile") or rd.get("profile") or ""
    eff = effective(Path(prof) if prof else None, Path(rd["cwd"]) if rd.get("cwd") else None)
    out["suggest"] = suggest(recs, eff)
    out["runs"] = []
    for rp in recs:
        r = _read_json(rp)
        out["runs"].append({k: r.get(k) for k in ("run", "status", "reason", "start", "end", "pr", "flow", "trigger")})
    return out


def strip(s: dict) -> str:
    """The step strip in a terminal: what the editor's cards show, one line per agent."""
    def tools(p: str) -> str:
        if not p:
            return "your usual permissions"
        a, d = _rules(_read_json(Path(p)))
        return f"{Path(p).stem}: allow {len(a)} · deny {len(d)}"
    steps = s.get("steps") or []
    task = next((x for x in steps if x.get("role") == "task"), {})
    rev = next((x for x in steps if x.get("role") == "review"), None)
    model = lambda x: x.get("model") or s.get("model") or "default model"  # noqa: E731
    prompt = " ".join((task.get("prompt") or "").split())
    rows = [("trigger", " · ".join(filter(None, [s.get("when") or "by hand only", f"budget {s.get('timeout')}",
                                                f"/flow-{s.get('name')}" + (f" {s['args']}" if s.get("args") else "")]))),
            ("task", " · ".join(filter(None, [model(task), "kept session", tools(task.get("profile") or s.get("profile", "")),
                                             f"≤ {task['max_turns']} replies" if task.get("max_turns") else "",
                                             "worktree" if task.get("worktree") else ""]))),
            ("", prompt[:100] + ("…" if len(prompt) > 100 else ""))]
    if rev:
        rows.append(("review", " · ".join([model(rev), "claude -p, read-only" + (f" + {Path(rev['profile']).stem}" if rev.get("profile") else ""),
                                           f"≤ {s.get('max_rounds', 2)} rounds"])))
    rows += [("decider", f"{s.get('coordinator_model') or 'default model'} · Read, Grep, Glob"),
             ("you", "merge #N? when approved, or whatever escalates")]
    head = f"{s.get('name')}" + (f" — {s['description']}" if s.get("description") else "")
    return head + "\n" + "\n".join(f"  {k:<8} {v}" for k, v in rows)


# ---- CLI ----

def _die(errs: list[str]) -> int:
    for e in errs:
        print(e, file=sys.stderr)
    return 2


def main(argv: list[str]) -> int:
    def opt(name: str) -> str | None:
        return argv[argv.index(name) + 1] if name in argv[:-1] else None
    cmd = argv[0] if argv else ""
    if cmd == "raw" and len(argv) >= 2:
        print(json.dumps(raw(Path(argv[1]))))
        return 0
    if cmd == "save" and len(argv) >= 2:
        try:
            body = json.load(sys.stdin)
        except ValueError:
            return _die(["not JSON"])
        spec = body.get("spec", body) if isinstance(body, dict) else body
        mt = opt("--if-mtime")
        errs = save(Path(argv[1]), spec, body.get("header") if isinstance(body, dict) and "spec" in body else None,
                    new="--new" in argv, if_mtime=int(mt) if mt and mt.isdigit() else None)
        if errs:
            return _die(errs)
        print(Path(argv[1]).stat().st_mtime_ns)   # what the next save's --if-mtime compares against
        return 0
    if cmd == "profile" and len(argv) >= 3:
        print(json.dumps(profile_info(Path(argv[1]), Path(argv[2]))))
        return 0
    if cmd == "profile-save" and len(argv) >= 2:
        try:
            obj = json.load(sys.stdin)
        except ValueError:
            return _die(["not JSON"])
        mt, base = opt("--if-mtime"), opt("--from")
        errs = profile_save(Path(argv[1]), obj, new="--new" in argv, base=Path(base) if base else None,
                            if_mtime=int(mt) if mt and mt.isdigit() else None)
        if errs:
            return _die(errs)
        print(Path(argv[1]).stat().st_mtime_ns)
        return 0
    if cmd == "strip":
        try:
            print(strip(json.load(sys.stdin)))
        except (ValueError, AttributeError):
            return _die(["strip: a spec as JSON on stdin"])
        return 0
    if cmd == "bundle" and len(argv) >= 3:
        print(json.dumps(bundle(Path(argv[1]), Path(argv[2]))))
        return 0
    if cmd == "perm" and len(argv) >= 2:
        prof, cwd = opt("--profile"), opt("--cwd")
        rules = None
        if opt("--rules") == "-":
            try:
                rules = json.load(sys.stdin)
            except ValueError:
                return _die(["--rules -: not JSON"])
        eff = effective(Path(prof) if prof else None, Path(os.path.expanduser(cwd)) if cwd else None, rules)
        print(json.dumps(check(argv[1], eff, Path(os.path.expanduser(cwd)) if cwd else None)))
        return 0
    if cmd == "suggest" and len(argv) >= 2:
        prof, cwd = opt("--profile"), opt("--cwd")
        recs = [Path(a) for a in argv[1:] if a.endswith(".run")]
        eff = effective(Path(prof) if prof else None, Path(os.path.expanduser(cwd)) if cwd else None)
        print(json.dumps(suggest(recs, eff)))
        return 0
    print(__doc__.strip(), file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
