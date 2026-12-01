#!/usr/bin/env python3
"""memory-lint.py - report the health of a Claude Code auto-memory dir.

usage: memory-lint.py [--dir <memory dir>] [--all] [--today YYYY-MM-DD] [--stale-days 14]

Checks, per memory dir:
  index size      MEMORY.md as Claude Code loads it (frontmatter and block HTML comments
                  stripped, same as memory_index.py) against 200 lines / 25,600 bytes; warn
                  from 80 %.
  pointers        index links `(x.md)` whose file does not exist.
  frontmatter     every other *.md needs `name`, `description` and `metadata.type`
                  (user|feedback|project|reference). A `type:` at the top level instead of
                  under `metadata:` is counted separately as the legacy shape.
  hangul          index lines carrying Hangul (memory files are written in English).
  stale markers   lines carrying OPEN / Live-unproven / tracked whose newest date is older
                  than --stale-days. Dates are YYYY-MM-DD or MM-DD (year = the most recent
                  past occurrence); a marker line with no date takes the newest YYYY-MM-DD in
                  its file; a file with no date at all is skipped.
  history         uncommitted memory changes and autocommit.log failure lines of
                  ~/.claude/memory-history.git (memory-autocommit.py).

Without --dir the current project's memory dir is resolved like memory_index.py does.
--all prints one summary line per memory dir under ~/.claude/projects.

Report only: exit 0, except exit 1 when an index is over the hard limit.
Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import memory_index as mi  # noqa: E402  (same skill dir)

HOME = os.path.expanduser("~")
DEFAULT_ROOT = os.path.join(HOME, ".claude", "projects")
DEFAULT_GIT_DIR = os.path.join(HOME, ".claude", "memory-history.git")
WARN_LINES = int(mi.LINE_LIMIT * mi.WARN_RATIO)
WARN_BYTES = int(mi.BYTE_LIMIT * mi.WARN_RATIO)
TYPES = {"user", "feedback", "project", "reference"}

HANGUL_RE = re.compile(r"[ᄀ-ᇿ㄰-㆏가-힣]")
# The tracking marker is `tracked` closing a clause ("checks tracked.", "(tracked)"); git
# vocabulary ("git-tracked", "a tracked file", "untracked") is not it. `fail-OPEN` is not OPEN.
MARKER_RE = re.compile(r"(?<![-\w])OPEN(?![-\w])|Live-unproven|(?<![-\w])[Tt]racked(?=\s*(?:[.;,)]|$))")
FULL_DATE_RE = re.compile(r"\b(20\d\d)-(\d\d)-(\d\d)\b")
SHORT_DATE_RE = re.compile(r"(?<![\d-])(\d\d)-(\d\d)(?![\d-])")
INDEX_LINK_RE = re.compile(r"\]\(([^)\s]+\.md)(?:#[^)]*)?\)")
TOP_KEY_RE = re.compile(r"^([A-Za-z_][\w-]*):\s*(.*?)\s*$")
NESTED_KEY_RE = re.compile(r"^\s+([A-Za-z_][\w-]*):\s*(.*?)\s*$")


def read(path: str) -> str:
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def frontmatter(raw: str) -> tuple[dict, dict] | None:
    head, _ = mi.split_frontmatter(raw)
    if not head:
        return None
    top: dict[str, str] = {}
    meta: dict[str, str] = {}
    in_meta = False
    for line in head.splitlines()[1:]:
        if line.strip() == "---":
            break
        m = TOP_KEY_RE.match(line)
        if m:
            top[m.group(1)] = m.group(2).strip("\"'")
            in_meta = m.group(1) == "metadata" and not m.group(2)
            continue
        n = NESTED_KEY_RE.match(line)
        if n and in_meta:
            meta[n.group(1)] = n.group(2).strip("\"'")
    return top, meta


def frontmatter_issues(path: str) -> tuple[list[str], bool]:
    """(issues, legacy_top_level_type)."""
    parsed = frontmatter(read(path))
    if parsed is None:
        return ["no frontmatter"], False
    top, meta = parsed
    issues = [f"missing {k}" for k in ("name", "description") if not top.get(k)]
    legacy = False
    mtype = meta.get("type")
    if mtype:
        if mtype not in TYPES:
            issues.append(f"invalid metadata.type '{mtype}'")
    elif top.get("type"):
        legacy = True
        if top["type"] not in TYPES:
            issues.append(f"invalid type '{top['type']}'")
    else:
        issues.append("missing metadata.type")
    return issues, legacy


def to_date(year: int, month: int, day: int) -> dt.date | None:
    try:
        return dt.date(year, month, day)
    except ValueError:
        return None


def dates_in(text: str, today: dt.date) -> list[dt.date]:
    found = [d for d in (to_date(int(y), int(m), int(dd)) for y, m, dd in FULL_DATE_RE.findall(text)) if d]
    stripped = FULL_DATE_RE.sub(" ", text)
    for m, dd in SHORT_DATE_RE.findall(stripped):
        d = to_date(today.year, int(m), int(dd))
        if d and d > today:
            d = to_date(today.year - 1, int(m), int(dd))
        if d:
            found.append(d)
    return found


def stale_markers(path: str, today: dt.date, stale_days: int) -> list[tuple[int, dt.date, str]]:
    raw = read(path)
    file_dates = [d for d in (to_date(int(y), int(m), int(dd)) for y, m, dd in FULL_DATE_RE.findall(raw)) if d]
    file_newest = max(file_dates) if file_dates else None
    cutoff = today - dt.timedelta(days=stale_days)
    out = []
    for no, line in enumerate(raw.splitlines(), 1):
        if not MARKER_RE.search(line):
            continue
        dates = dates_in(line, today)
        newest = max(dates) if dates else file_newest
        if newest and newest < cutoff:
            out.append((no, newest, line.strip()))
    return out


def git_status(git_dir: str, root: str, pathspec: str) -> list[str] | None:
    if not os.path.isfile(os.path.join(git_dir, "HEAD")):
        return None
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env["GIT_OPTIONAL_LOCKS"] = "0"  # never take index.lock away from a concurrent autocommit
    proc = subprocess.run(
        ["git", f"--git-dir={git_dir}", f"--work-tree={root}", "-c", "core.quotePath=false",
         "status", "--porcelain", "--", pathspec],
        cwd=root, env=env, capture_output=True, text=True)
    return proc.stdout.splitlines() if proc.returncode == 0 else None


def log_lines(git_dir: str) -> list[str]:
    path = os.path.join(git_dir, "autocommit.log")
    return read(path).splitlines() if os.path.isfile(path) else []


def lint_dir(mem_dir: str, today: dt.date, stale_days: int) -> dict:
    index = os.path.join(mem_dir, "MEMORY.md")
    res: dict = {"dir": mem_dir, "index": None, "missing": [], "fm": [], "legacy": [],
                 "hangul": [], "stale": []}
    if os.path.isfile(index):
        raw = read(index)
        loaded = mi.loaded_text(raw)
        lines = len(loaded.splitlines())
        size = len(loaded.encode("utf-8"))
        state = ("OVER" if lines > mi.LINE_LIMIT or size > mi.BYTE_LIMIT
                 else "warn" if lines >= WARN_LINES or size >= WARN_BYTES else "ok")
        res["index"] = (lines, size, state)
        for no, line in enumerate(raw.splitlines(), 1):
            for target in INDEX_LINK_RE.findall(line):
                if "://" in target:
                    continue
                if not os.path.exists(os.path.normpath(os.path.join(mem_dir, target))):
                    res["missing"].append(f"MEMORY.md:{no} -> {target}")
            if HANGUL_RE.search(line):
                res["hangul"].append(f"MEMORY.md:{no}")
    for dirpath, _, names in os.walk(mem_dir):
        for name in sorted(names):
            if not name.endswith(".md"):
                continue
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, mem_dir)
            if rel != "MEMORY.md":
                issues, legacy = frontmatter_issues(path)
                res["fm"] += [f"{rel}: {i}" for i in issues]
                if legacy:
                    res["legacy"].append(rel)
            res["stale"] += [f"{rel}:{no} [newest {d}] {text[:140]}"
                             for no, d, text in stale_markers(path, today, stale_days)]
    return res


def print_full(res: dict, pending: list[str] | None, failures: list[str], stale_days: int) -> None:
    print(f"memory-lint {res['dir']}")
    if res["index"]:
        lines, size, state = res["index"]
        print(f"index: {lines} lines / {size} bytes (limit {mi.LINE_LIMIT} / {mi.BYTE_LIMIT}, "
              f"warn {WARN_LINES} / {WARN_BYTES}) [{state}]")
    else:
        print("index: MEMORY.md missing")
    if pending is None:
        print("history: ~/.claude/memory-history.git not initialised or unreadable")
    else:
        print(f"history: {len(pending)} uncommitted memory changes; autocommit.log {len(failures)} failure lines"
              + (f" (last: {failures[-1][:160]})" if failures else ""))
        for p in pending[:20]:
            print(f"  pending {p}")
    sections = [
        ("missing index pointers", res["missing"]),
        ("frontmatter issues", res["fm"]),
        ("hangul index lines", res["hangul"]),
        (f"stale OPEN/Live-unproven/tracked markers (> {stale_days} d)", res["stale"]),
    ]
    for title, items in sections:
        print(f"{title}: {len(items)}")
        for item in items:
            print(f"  {item}")
    print(f"legacy top-level `type:` (not under metadata): {len(res['legacy'])} files")
    for item in res["legacy"][:20]:
        print(f"  {item}")
    if len(res["legacy"]) > 20:
        print(f"  ... {len(res['legacy']) - 20} more")


def summary_line(res: dict, pending: int | None) -> str:
    slug = os.path.basename(os.path.dirname(res["dir"]))
    if res["index"]:
        lines, size, state = res["index"]
        idx = f"index {lines}/{mi.LINE_LIMIT} lines {size}/{mi.BYTE_LIMIT} B [{state}]"
    else:
        idx = "index missing"
    pend = "?" if pending is None else str(pending)
    return (f"{slug}: {idx} | missing-ptr {len(res['missing'])} | fm-issues {len(res['fm'])} "
            f"| legacy-type {len(res['legacy'])} | hangul-index {len(res['hangul'])} "
            f"| stale-markers {len(res['stale'])} | pending {pend}")


def over(res: dict) -> bool:
    return bool(res["index"] and res["index"][2] == "OVER")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--dir")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--today", help="YYYY-MM-DD (default: today)")
    ap.add_argument("--stale-days", type=int, default=14)
    ap.add_argument("--root", default=DEFAULT_ROOT)
    ap.add_argument("--git-dir", default=DEFAULT_GIT_DIR)
    args = ap.parse_args()
    today = dt.date.fromisoformat(args.today) if args.today else dt.date.today()
    root = os.path.realpath(args.root)
    failures = log_lines(args.git_dir)

    if args.all:
        status = git_status(args.git_dir, root, ":(glob)*/memory/**")
        per_slug: dict[str, int] = {}
        for line in status or []:
            slug = line[3:].strip('"').split("/", 1)[0]
            per_slug[slug] = per_slug.get(slug, 0) + 1
        print(f"memory-history: {'not initialised' if status is None else f'{len(status)} uncommitted memory changes'}; "
              f"autocommit.log {len(failures)} failure lines")
        rc = 0
        for slug in sorted(os.listdir(root)):
            mem_dir = os.path.join(root, slug, "memory")
            if not os.path.isdir(mem_dir):
                continue
            res = lint_dir(mem_dir, today, args.stale_days)
            print(summary_line(res, None if status is None else per_slug.get(slug, 0)))
            rc |= over(res)
        return 1 if rc else 0

    mem_dir = os.path.realpath(args.dir) if args.dir else mi.memory_dir(os.getcwd())[0]
    if not os.path.isdir(mem_dir):
        print(f"memory-lint: {mem_dir} does not exist")
        return 0
    res = lint_dir(mem_dir, today, args.stale_days)
    rel = os.path.relpath(mem_dir, root)
    pending = None if rel.startswith("..") else git_status(args.git_dir, root, rel)
    print_full(res, pending, failures, args.stale_days)
    return 1 if over(res) else 0


if __name__ == "__main__":
    sys.exit(main())
