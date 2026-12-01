#!/usr/bin/env python3
"""memory-losscheck.py - list memory text a change removed and nothing kept.

usage: memory-losscheck.py --since <rev> [--dir <memory dir>] [--extra <file|dir>]...

For every line removed between <rev> (a commit of ~/.claude/memory-history.git, written by
~/.claude/hooks/memory-autocommit.py) and the current files on disk, the normalised text of
that line must still appear somewhere in the same memory dir. A line that does not is LOST,
printed as `<path>@<rev>:<old line no>: <text>`, and the exit code is 1. A usage or git
error exits 2, so a caller can tell "text lost" (1) from "could not check" (2).

Without --dir, every memory dir that changed since <rev> is checked against its own files.
--extra adds files or dirs (*.md, recursive) to every haystack; the compaction skill passes
~/.claude/rules so a body moved there by `promote` is not reported.

Normalisation (applied to the removed line and to the haystack alike): markdown link targets
dropped (`[text](x.md)` -> `text`), `*`, `_` and backticks dropped, a leading bullet / number /
quote / heading marker dropped per line, all whitespace (newlines included) collapsed, case
folded. Each file is one haystack string, so a sentence that was moved and re-wrapped across
lines still matches; files are joined with a separator a line cannot span.

Not checked (ignored): lines shorter than MIN_LEN after normalisation, frontmatter
`modified:` / `originSessionId:` lines, `---` fences, heading lines, and lines that are only
links / wiki-links.

Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys

HOME = os.path.expanduser("~")
DEFAULT_ROOT = os.path.join(HOME, ".claude", "projects")
DEFAULT_GIT_DIR = os.path.join(HOME, ".claude", "memory-history.git")
# Shorter removed lines are skipped and only counted: a 12-char fragment ("type: project")
# matches too much of a directory-wide haystack to prove anything. "Never delete HUB images"
# (23 chars) is checked.
MIN_LEN = 12


def die(msg: str) -> None:
    print(msg, file=sys.stderr)
    sys.exit(2)

LINK_RE = re.compile(r"\[([^\]\n]*)\]\([^)\n]*\)")
MARK_RE = re.compile(r"[*_`]+")
LEAD_RE = re.compile(r"^\s*(?:[-*+>]|\d+[.)]|#{1,6})\s+")
WS_RE = re.compile(r"\s+")
IGNORED_KEY_RE = re.compile(r"^\s*(?:modified|originSessionId)\s*:")
HEADING_RE = re.compile(r"^\s*#{1,6}\s")
FENCE_RE = re.compile(r"^\s*-{3,}\s*$")
PURE_LINK_RE = re.compile(r"^(?:\s|[-*+>,;:|·•—–]|\d+[.)]|\[[^\]\n]*\]\([^)\n]*\)|\[\[[^\]\n]*\]\])*$")
HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+\d+(?:,\d+)? @@")
FILE_SEP = "\n\x00\n"


def norm_line(line: str) -> str:
    line = LEAD_RE.sub("", line)
    line = LINK_RE.sub(r"\1", line)
    line = MARK_RE.sub("", line)
    return line


def collapse(text: str) -> str:
    return WS_RE.sub(" ", text).strip().casefold()


def normalise(line: str) -> str:
    return collapse(norm_line(line))


def haystack_of(text: str) -> str:
    return collapse(" ".join(norm_line(line) for line in text.splitlines()))


def ignored(raw: str) -> bool:
    return bool(IGNORED_KEY_RE.match(raw) or HEADING_RE.match(raw) or FENCE_RE.match(raw)
                or PURE_LINK_RE.match(raw))


def git(args: list[str], git_dir: str, root: str) -> str:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env["GIT_OPTIONAL_LOCKS"] = "0"  # never take index.lock away from a concurrent autocommit
    proc = subprocess.run(
        ["git", f"--git-dir={git_dir}", f"--work-tree={root}", "-c", "core.quotePath=false"] + args,
        cwd=root, env=env, capture_output=True, text=True)
    if proc.returncode != 0:
        die(f"memory-losscheck: git {' '.join(args[:2])} failed: {proc.stderr.strip()}")
    return proc.stdout


def removed_lines(diff: str) -> list[tuple[str, int, str]]:
    """(path, old line number, text) for every '-' line of a -U0 diff."""
    out: list[tuple[str, int, str]] = []
    path, old_no, old_left = None, 0, 0
    for line in diff.splitlines():
        if old_left == 0:
            if line.startswith("diff --git "):
                path = None
                continue
            if line.startswith("--- "):
                src = line[4:].rstrip("\t")  # git appends a tab to a name containing a space
                path = src[2:] if src.startswith("a/") else None
                continue
            hunk = HUNK_RE.match(line)
            if hunk:
                old_no = int(hunk.group(1))
                old_left = int(hunk.group(2)) if hunk.group(2) is not None else 1
            continue
        if line.startswith("-"):
            if path is not None:
                out.append((path, old_no, line[1:]))
            old_no += 1
            old_left -= 1
        # '+' and '\ No newline' lines do not consume old lines
    return out


def md_files(path: str) -> list[str]:
    if os.path.isfile(path):
        return [path]
    found = []
    for dirpath, _, names in os.walk(path):
        found += [os.path.join(dirpath, n) for n in names if n.endswith(".md")]
    return sorted(found)


def read(path: str) -> str:
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def dir_haystack(mem_dir: str, extra: list[str]) -> str:
    parts = [haystack_of(read(p)) for p in md_files(mem_dir)]
    for item in extra:
        parts += [haystack_of(read(p)) for p in md_files(item)]
    return FILE_SEP.join(parts)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--since", required=True, help="rev of the memory-history repo")
    ap.add_argument("--dir", help="one memory dir (default: every memory dir changed since --since)")
    ap.add_argument("--extra", action="append", default=[], help="extra haystack file or dir")
    ap.add_argument("--root", default=DEFAULT_ROOT)
    ap.add_argument("--git-dir", default=DEFAULT_GIT_DIR)
    args = ap.parse_args()
    root = os.path.realpath(args.root)
    extra = [os.path.expanduser(e) for e in args.extra]

    if args.dir:
        rel = os.path.relpath(os.path.realpath(args.dir), root)
        if rel.startswith("..") or rel.split(os.sep)[-1] != "memory":
            die(f"memory-losscheck: --dir must be <root>/<slug>/memory, got {args.dir}")
        pathspec = [rel]
    else:
        pathspec = [":(glob)*/memory/**"]

    rev = git(["rev-parse", "--verify", args.since + "^{commit}"], args.git_dir, root).strip()
    if args.dir and not git(["ls-tree", "-r", "--name-only", rev, "--", pathspec[0]], args.git_dir, root).strip():
        die(f"memory-losscheck: {pathspec[0]} has no file in {rev[:12]}; nothing to compare")
    # Explicit prefixes: a user diff.noprefix / diff.mnemonicPrefix would otherwise make the
    # "--- a/" parser drop every path and report 0 lost.
    diff = git(["diff", "--no-renames", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/",
                "-U0", rev, "--"] + pathspec, args.git_dir, root)
    removed = removed_lines(diff)

    haystacks: dict[str, str] = {}
    lost: list[str] = []
    checked = skipped = 0
    for path, old_no, raw in removed:
        if ignored(raw):
            skipped += 1
            continue
        text = normalise(raw)
        if len(text) < MIN_LEN:
            skipped += 1
            continue
        checked += 1
        mem_dir = os.path.join(root, *path.split("/")[:2])
        if mem_dir not in haystacks:
            haystacks[mem_dir] = dir_haystack(mem_dir, extra) if os.path.isdir(mem_dir) else ""
        if text not in haystacks[mem_dir]:
            lost.append(f"{path}@{rev[:12]}:{old_no}: {raw.strip()[:160]}")

    print(f"memory-losscheck since {rev[:12]}: {len(removed)} removed lines, {skipped} ignored, "
          f"{checked} checked, {len(lost)} lost")
    for line in lost:
        print(f"LOST {line}")
    return 1 if lost else 0


if __name__ == "__main__":
    sys.exit(main())
