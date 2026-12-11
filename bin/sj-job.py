#!/usr/bin/env python3
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

"""The parts of bin/sj-job.sh that want a real parser: job specs (TOML) and run records (JSON).

  sj-job.py spec <file.toml> [--args TEXT]   the spec, checked and expanded, as one JSON object
  sj-job.py record <meta.json> <stream>      the run record: meta + what the stream-json says

A spec is authored config in <data>/jobs/<name>.toml. Every path in it may start with ~, and
`{cwd}` in pre/notify/turns/on_failure expands to the job's folder, and `{{args}}` in a prompt (the job's,
a turn's, a step's) to the run's arguments: `args` in the spec is their hint, shown by /flow-<name>. Errors go to stderr, one per line, exit 2.
Standard library only (tomllib: Python 3.11+).
"""
from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
HARNESSES = {"claude"}                      # v1: the runner builds claude -p commands only
EFFORTS = {"low", "medium", "high", "xhigh", "max"}
MODES = {"dontAsk", "acceptEdits", "plan", "manual"}   # never bypassPermissions or auto
ROLES = ("task", "review")                   # a workflow's steps (bin/sj-flow.sh); the coordinator is the runner
STEP_KEYS = {"id", "role", "prompt", "skill", "model", "profile", "worktree", "max_turns", "timeout"}
UNITS = {"s": 1, "sec": 1, "m": 60, "min": 60, "h": 3600, "hr": 3600}


def seconds(t: str) -> int | None:
    """'120min', '2h', '90s', '600' -> seconds."""
    m = re.fullmatch(r"\s*(\d+)\s*([a-z]*)\s*", str(t))
    if not m or (m.group(2) and m.group(2) not in UNITS):
        return None
    return int(m.group(1)) * UNITS.get(m.group(2) or "s", 1)


def spec(path: Path) -> tuple[dict, list[str]]:
    import tomllib
    errs: list[str] = []
    try:
        raw = tomllib.loads(path.read_text())
    except (OSError, tomllib.TOMLDecodeError) as e:
        return {}, [f"{path.name}: {e}"]
    s = dict(raw)
    # Every scalar has one type; a wrong one is named here, never a traceback further down.
    for k in ("name", "description", "host", "cwd", "harness", "model", "effort", "when", "prompt",
              "profile", "permission_mode", "notify", "on_failure", "args"):
        if k in s and not isinstance(s[k], str):
            errs.append(f"'{k}' must be a string")
            s.pop(k)
    if "timeout" in s and not isinstance(s["timeout"], (str, int)):
        errs.append("'timeout' must be a string like \"120min\"")
        s.pop("timeout")
    if "enabled" in s and not isinstance(s["enabled"], bool):
        errs.append("'enabled' must be true or false (not a string)")
        s["enabled"] = False
    name = s.get("name") or path.stem
    if name != path.stem:
        errs.append(f"name '{name}' must match the file name '{path.stem}'")
    if not NAME.match(name):
        errs.append(f"name '{name}': lower-case letters, digits and '-' only")
    # A job with [[steps]] is a workflow (bin/sj-flow.sh): its prompts are in the steps. Without `when` a
    # job runs only by hand (sj job run).
    steps_raw = s.get("steps", [])
    for k in ("host", "cwd") + (() if steps_raw else ("prompt",)):
        if not isinstance(s.get(k), str) or not s.get(k).strip():
            errs.append(f"'{k}' is required")
    harness = s.get("harness", "claude")
    if harness not in HARNESSES:
        errs.append(f"harness '{harness}': only {', '.join(sorted(HARNESSES))} for now")
    effort = s.get("effort", "")
    if effort and effort not in EFFORTS:
        errs.append(f"effort '{effort}': one of {', '.join(sorted(EFFORTS))}")
    mode = s.get("permission_mode", "dontAsk")
    if mode not in MODES:
        errs.append(f"permission_mode '{mode}': one of {', '.join(sorted(MODES))} (a job never bypasses permissions)")
    timeout = s.get("timeout", "60min")
    tsec = seconds(timeout) if not isinstance(timeout, bool) else None
    if not tsec:
        errs.append(f"timeout '{timeout}': a number with s, min or h")
    home = str(Path.home())
    exp = lambda v: re.sub(r"^~(?=/|$)", home, v) if isinstance(v, str) else v  # noqa: E731
    cwd = exp(s.get("cwd", ""))
    sub = lambda v: exp(v).replace("{cwd}", cwd) if isinstance(v, str) else v  # noqa: E731
    def resolve(prof: str, where: str) -> str:  # a settings profile: absolute, or beside the spec
        if not prof:
            return ""
        p = Path(exp(prof))
        p = p if p.is_absolute() else path.parent / p
        if not p.is_file():
            errs.append(f"{where}profile '{prof}' not found ({p})")
        return str(p)
    profile = resolve(s.get("profile", ""), "")
    pre = s.get("pre", [])
    if not (isinstance(pre, list) and all(isinstance(x, str) for x in pre)):
        errs.append("'pre' is a list of commands")
        pre = []
    turns = s.get("turns", [])
    if not (isinstance(turns, list) and all(isinstance(t, dict) and isinstance(t.get("prompt"), str) for t in turns)):
        errs.append("each [[turns]] entry needs a 'prompt'")
        turns = []
    steps = []
    if not isinstance(steps_raw, list):
        errs.append("'steps' is a list of [[steps]] tables")
        steps_raw = []
    for i, st in enumerate(steps_raw):
        where = f"step {i + 1}"
        if not isinstance(st, dict):
            errs.append(f"{where}: a table"); continue
        role = st.get("role", "")
        if role not in ROLES:
            errs.append(f"{where}: role '{role}': one of {', '.join(ROLES)}")
        has = lambda k: isinstance(st.get(k), str) and st[k].strip()  # noqa: E731
        if not has("prompt") and not has("skill"):
            errs.append(f"{where}: 'prompt' or 'skill' is required")
        for k in st:
            if k not in STEP_KEYS:
                errs.append(f"{where}: unknown key '{k}'")
        for k in ("id", "model", "prompt", "skill", "profile"):
            if k in st and not isinstance(st[k], str):
                errs.append(f"{where}: '{k}' must be a string")
        if "worktree" in st and not isinstance(st["worktree"], bool):
            errs.append(f"{where}: 'worktree' must be true or false")
        mt = st.get("max_turns", 0)
        if "max_turns" in st and (role != "task" or isinstance(mt, bool) or not isinstance(mt, int) or mt < 1):
            errs.append(f"{where}: 'max_turns' is a whole number of replies, on the task step only")
            mt = 0
        skill = st.get("skill", "") if isinstance(st.get("skill"), str) else ""
        prompt = st.get("prompt", "") if isinstance(st.get("prompt"), str) else ""
        if skill:  # a skill is a slash command; the prompt, if any, is its argument
            prompt = f"/{skill.strip().lstrip('/')}" + (f" {prompt}" if prompt.strip() else "")
        stt = st.get("timeout", timeout)
        ssec = seconds(stt) if isinstance(stt, (str, int)) and not isinstance(stt, bool) else None
        if not ssec:
            errs.append(f"{where}: timeout '{stt}': a number with s, min or h")
        sprof = resolve(st.get("profile", ""), f"{where}: ") if isinstance(st.get("profile"), str) else ""
        steps.append({"id": st.get("id") or f"{role}{i + 1}", "role": role, "prompt": sub(prompt),
                      "model": st.get("model", ""), "profile": sprof or (profile if role == "task" else ""),  # a review never inherits the job's
                      "worktree": st.get("worktree", False) is True, "max_turns": mt,
                      "timeout_s": ssec or 0})
    roles = [x["role"] for x in steps]
    if steps and (roles.count("task") != 1 or roles[0] != "task" or roles.count("review") > 1):
        errs.append("steps: one task step first, then at most one review step (for now)")
    out = {
        "name": name, "file": str(path), "description": s.get("description", ""),
        "host": s.get("host", ""), "cwd": cwd, "harness": harness,
        "model": s.get("model", ""), "effort": effort, "when": s.get("when", ""),
        "timeout": str(timeout), "timeout_s": tsec or 0, "prompt": sub(s.get("prompt", "")),
        "profile": profile, "permission_mode": mode,
        "pre": [sub(x) for x in pre], "notify": sub(s.get("notify", "")),
        "turns": [sub(t["prompt"]) for t in turns],
        "on_failure": sub(s.get("on_failure", "")),
        "enabled": s.get("enabled", True) is True,
        "steps": steps, "coordinator_model": s.get("coordinator_model", ""),
        "max_rounds": s.get("max_rounds", 2) if isinstance(s.get("max_rounds", 2), int) else 2,
        "escalate": [x for x in s.get("escalate", []) if isinstance(x, str)] if isinstance(s.get("escalate", []), list) else [],
        "args": s.get("args", ""),
    }
    known = set(out) | {"profile"}
    for k in raw:
        if k not in known:
            errs.append(f"unknown key '{k}'")
    return out, errs


def _events(stream: Path):
    try:
        with stream.open(errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("{"):
                    try:
                        yield json.loads(line)
                    except ValueError:
                        pass
    except OSError:
        return


def record(meta: dict, stream: Path) -> dict:
    """What the run did, from stream-json: one `result` event per claude invocation (the first
    prompt, then each turn), its session from the `system/init` event before it."""
    sessions, results, denied = [], [], []
    for ev in _events(stream):
        if ev.get("type") == "system" and ev.get("subtype") == "init" and ev.get("session_id"):
            if ev["session_id"] not in sessions:
                sessions.append(ev["session_id"])
        elif ev.get("type") == "result":
            results.append(ev)
            for d in ev.get("permission_denials") or []:
                denied.append({"tool": d.get("tool_name", ""), "input": d.get("tool_input", {})})
    usage: dict[str, int] = {}
    for r in results:
        for k, v in (r.get("usage") or {}).items():
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                usage[k] = usage.get(k, 0) + v
    last = results[-1] if results else {}
    rec = dict(meta)
    rec["sessions"] = sessions or [s for s in [meta.get("session")] if s]
    rec["turns"] = [{"subtype": r.get("subtype", ""), "is_error": bool(r.get("is_error")),
                     "num_turns": r.get("num_turns"), "duration_ms": r.get("duration_ms")} for r in results]
    rec["result"] = last.get("result", "")
    rec["usage"] = usage
    # total_cost_usd is the session's running total: repeated on every result a process emits (one per
    # wake after a background subagent) and carried across --resume. So the last one per session.
    cost: dict[str, float] = {}
    for i, r in enumerate(results):
        cost[r.get("session_id") or f"#{i}"] = r.get("total_cost_usd") or 0
    rec["cost_usd"] = round(sum(cost.values()), 4)
    rec["denied"] = denied
    # A run claude finished but called an error is a failure, whatever its exit code said.
    if rec.get("status") == "ok" and any(r.get("is_error") for r in results):
        rec["status"] = "failed"
        rec.setdefault("reason", "claude reported an error")
    return rec


def with_args(out: dict, args: str) -> dict:
    """{{args}} in the prompts, never in pre/notify/on_failure: the arguments are text for the agent,
    not shell."""
    put = lambda v: v.replace("{{args}}", args) if isinstance(v, str) else v  # noqa: E731
    out["prompt"] = put(out.get("prompt", ""))
    out["turns"] = [put(t) for t in out.get("turns", [])]
    for st in out.get("steps", []):
        st["prompt"] = put(st.get("prompt", ""))
    return out


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[0] == "spec":
        args = argv[argv.index("--args") + 1] if "--args" in argv[2:-1] else ""
        out, errs = spec(Path(argv[1]))
        out = with_args(out, args) if not errs else out
        if errs:
            for e in errs:
                print(f"{Path(argv[1]).name}: {e}", file=sys.stderr)
            return 2
        print(json.dumps(out))
        return 0
    if len(argv) >= 3 and argv[0] == "record":
        meta = json.loads(Path(argv[1]).read_text())
        print(json.dumps(record(meta, Path(argv[2])), indent=1))
        return 0
    print(__doc__.strip(), file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
