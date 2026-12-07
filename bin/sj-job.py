#!/usr/bin/env python3
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

"""The parts of bin/sj-job.sh that want a real parser: job specs (TOML) and run records (JSON).

  sj-job.py spec <file.toml>                 the spec, checked and expanded, as one JSON object
  sj-job.py record <meta.json> <stream> [<steps>]
                                             the run record: meta + what the stream-json says, and
                                             each [[steps]] entry's outcome (one JSON line a step)

A spec is authored config in <data>/jobs/<name>.toml. Every path in it may start with ~, and
`{cwd}` in pre/notify/turns/on_failure/steps expands to the job's folder. Errors go to stderr, one per line, exit 2.
Standard library only (tomllib: Python 3.11+).
"""
from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
STEP_ID = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")
WHEN = {"success", "failure", "always"}
HARNESSES = {"claude"}                      # v1: the runner builds claude -p commands only
EFFORTS = {"low", "medium", "high", "xhigh", "max"}
MODES = {"dontAsk", "acceptEdits", "plan", "manual"}   # never bypassPermissions or auto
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
              "profile", "permission_mode", "notify", "on_failure"):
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
    for k in ("host", "cwd", "when", "prompt"):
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
    profile = s.get("profile", "")
    if profile:
        p = Path(exp(profile))
        profile = str(p if p.is_absolute() else path.parent / p)
        if not Path(profile).is_file():
            errs.append(f"profile '{s.get('profile')}' not found ({profile})")
    pre = s.get("pre", [])
    if not (isinstance(pre, list) and all(isinstance(x, str) for x in pre)):
        errs.append("'pre' is a list of commands")
        pre = []
    turns = s.get("turns", [])
    if not (isinstance(turns, list) and all(isinstance(t, dict) and isinstance(t.get("prompt"), str) for t in turns)):
        errs.append("each [[turns]] entry needs a 'prompt'")
        turns = []
    steps, step_errs = _steps(s.get("steps", []), tsec or 0, sub)
    errs += step_errs
    out = {
        "name": name, "file": str(path), "description": s.get("description", ""),
        "host": s.get("host", ""), "cwd": cwd, "harness": harness,
        "model": s.get("model", ""), "effort": effort, "when": s.get("when", ""),
        "timeout": str(timeout), "timeout_s": tsec or 0, "prompt": sub(s.get("prompt", "")),
        "profile": profile, "permission_mode": mode,
        "pre": [sub(x) for x in pre], "notify": sub(s.get("notify", "")),
        "turns": [sub(t["prompt"]) for t in turns],
        "on_failure": sub(s.get("on_failure", "")),
        "steps": steps,
        "enabled": s.get("enabled", True) is True,
    }
    known = set(out) | {"profile"}
    for k in raw:
        if k not in known:
            errs.append(f"unknown key '{k}'")
    return out, errs


def _steps(raw, job_timeout: int, sub) -> tuple[list[dict], list[str]]:
    """[[steps]]: more sessions after the job's own prompt (the step "main"), each a fresh session,
    started once the steps it depends on have finished and its `when` holds against them: success
    (all of them ok), failure (one of them failed or timed out) or always. Returned in an order
    where a step comes after everything it depends on; a cycle or an unknown dependency is an error."""
    errs: list[str] = []
    if not isinstance(raw, list) or not all(isinstance(x, dict) for x in raw):
        return [], ["[[steps]] entries are tables"]
    out: dict[str, dict] = {}
    for i, st in enumerate(raw, 1):
        sid = st.get("id")
        where = f"step {sid or i}"
        if not isinstance(sid, str) or not STEP_ID.match(sid) or sid == "main":
            errs.append(f"{where}: 'id' is required: lower-case letters, digits, '-' (and not 'main')")
            continue
        if sid in out:
            errs.append(f"{where}: the id is used twice")
            continue
        if not isinstance(st.get("prompt"), str) or not st["prompt"].strip():
            errs.append(f"{where}: 'prompt' is required")
            continue
        deps = st.get("depends_on", ["main"])
        if isinstance(deps, str):
            deps = [deps]
        if not (isinstance(deps, list) and deps and all(isinstance(d, str) for d in deps)):
            errs.append(f"{where}: 'depends_on' is a list of step ids")
            deps = ["main"]
        when = st.get("when", "success")
        if when not in WHEN:
            errs.append(f"{where}: when '{when}': one of {', '.join(sorted(WHEN))}")
            when = "success"
        t = st.get("timeout")
        ts = seconds(t) if isinstance(t, (str, int)) and not isinstance(t, bool) else (job_timeout if t is None else None)
        if not ts:
            errs.append(f"{where}: timeout '{t}': a number with s, min or h")
            ts = job_timeout
        for k in st:
            if k not in ("id", "prompt", "depends_on", "when", "timeout"):
                errs.append(f"{where}: unknown key '{k}'")
        out[sid] = {"id": sid, "prompt": sub(st["prompt"]), "depends_on": deps, "when": when, "timeout_s": ts}
    for st in out.values():
        for d in st["depends_on"]:
            if d != "main" and d not in out:
                errs.append(f"step {st['id']}: depends on '{d}', which is no step")
    # Dependencies first; what is left over sits on a cycle
    order: list[dict] = []
    done = {"main"}
    left = [st for st in out.values() if all(d == "main" or d in out for d in st["depends_on"])]
    while left:
        ready = [st for st in left if all(d in done for d in st["depends_on"])]
        if not ready:
            errs.append("steps depend on each other in a circle: " + ", ".join(st["id"] for st in left))
            break
        for st in ready:
            order.append(st)
            done.add(st["id"])
        left = [st for st in left if st["id"] not in done]
    return order, errs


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


def _read_stream(stream: Path, sessions: list, results: list, denied: list, step: str = "",
                 keys: list | None = None) -> None:
    for ev in _events(stream):
        if ev.get("type") == "system" and ev.get("subtype") == "init" and ev.get("session_id"):
            if ev["session_id"] not in sessions:
                sessions.append(ev["session_id"])
            src = ev.get("apiKeySource")
            if keys is not None and isinstance(src, str) and src not in keys:
                keys.append(src)
        elif ev.get("type") == "result":
            results.append(ev)
            for d in ev.get("permission_denials") or []:
                denied.append({"tool": d.get("tool_name", ""), "input": d.get("tool_input", {}), **({"step": step} if step else {})})


def record(meta: dict, stream: Path, steps: Path | None = None) -> dict:
    """What the run did, from stream-json: one `result` event per claude invocation (the first
    prompt, then each turn), its session from the `system/init` event before it. With [[steps]],
    each step's own stream too: the run is failed (or timed out) when any step that ran was, and its
    result is the last step's that said something."""
    sessions, results, denied, keys = [], [], [], []
    _read_stream(stream, sessions, results, denied, keys=keys)
    main_results = list(results)
    step_recs = []
    for line in (steps.read_text(errors="replace").splitlines() if steps and steps.is_file() else []):
        try:
            st = json.loads(line)
        except ValueError:
            continue
        if not isinstance(st, dict) or not st.get("id"):
            continue
        sr: list = []
        if st.get("ran"):
            _read_stream(Path(st.get("stream", "")), sessions, sr, denied, st["id"], keys)
            results.extend(sr)
            last = sr[-1] if sr else {}
            if st.get("status") == "ok" and any(r.get("is_error") for r in sr):
                st["status"], st["reason"] = "failed", "claude reported an error"
            st["result"] = last.get("result", "")
            st["cost_usd"] = round(sum(r.get("total_cost_usd") or 0 for r in sr), 4)
        st.pop("stream", None)
        step_recs.append(st)
    usage: dict[str, int] = {}
    for r in results:
        for k, v in (r.get("usage") or {}).items():
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                usage[k] = usage.get(k, 0) + v
    last = main_results[-1] if main_results else {}
    rec = dict(meta)
    rec["sessions"] = sessions or [s for s in [meta.get("session")] if s]
    rec["turns"] = [{"subtype": r.get("subtype", ""), "is_error": bool(r.get("is_error")),
                     "num_turns": r.get("num_turns"), "duration_ms": r.get("duration_ms")} for r in results]
    rec["result"] = last.get("result", "")
    rec["usage"] = usage
    rec["cost_usd"] = round(sum(r.get("total_cost_usd") or 0 for r in results), 4)
    # Who pays: claude's init event names the key it used; "none" is the claude.ai login (a
    # subscription), so cost_usd is then only what the tokens would cost at API prices.
    rec["api_key_source"] = keys
    rec["billing"] = "" if not keys else "subscription" if keys == ["none"] else "api"
    rec["denied"] = denied
    # A run claude finished but called an error is a failure, whatever its exit code said.
    if rec.get("status") == "ok" and any(r.get("is_error") for r in main_results):
        rec["status"] = "failed"
        rec["reason"] = rec.get("reason") or "claude reported an error"
    if step_recs:
        rec["steps"] = step_recs
        ran = [st for st in step_recs if st.get("ran")]
        said = [st for st in ran if st.get("result")]
        if said:
            rec["result"] = said[-1]["result"]
        for bad in ("timeout", "failed"):
            hit = next((st for st in ran if st.get("status") == bad), None)
            if hit and rec.get("status") == "ok":
                rec["status"] = bad
                rec["reason"] = f"step {hit['id']}: {hit.get('reason') or bad}"
    return rec


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[0] == "spec":
        out, errs = spec(Path(argv[1]))
        if errs:
            for e in errs:
                print(f"{Path(argv[1]).name}: {e}", file=sys.stderr)
            return 2
        print(json.dumps(out))
        return 0
    if len(argv) >= 3 and argv[0] == "record":
        meta = json.loads(Path(argv[1]).read_text())
        print(json.dumps(record(meta, Path(argv[2]), Path(argv[3]) if len(argv) > 3 else None), indent=1))
        return 0
    print(__doc__.strip(), file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
