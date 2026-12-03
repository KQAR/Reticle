#!/usr/bin/env python3
"""Assert on `ui read-list --json` output, for the e2e suites (both platforms).

usage: check_read_list.py <expect> <file.json> [<file2.json>]
  mid-down     one read from mid-list to the end: COMPLETE, a `start:` reason,
               ends on the list's last row, no line twice
  up           one read up to the top: COMPLETE, contains Row 0, no line twice
  partial      the file is PARTIAL and carries a continuation (printed on stdout)
  whole        <file> PARTIAL + <file2> its continuation: together exactly
               Row 0..Row <ROWS-1> in order, each once
"""
import json
import os
import sys

ROWS = int(os.environ.get("ROWS", "60"))


def load(path):
    doc = json.load(open(path))
    if not doc.get("ok"):
        sys.exit(f"FAIL: read-list failed: {doc}")
    return doc["data"]


def texts(data):
    return [i["text"] for p in data["pages"] for i in p["items"]]


def fail(msg, data):
    sys.exit(f"FAIL: {msg}\n{json.dumps(data, indent=1)[:4000]}")


expect, path = sys.argv[1], sys.argv[2]
d = load(path)
t = texts(d)
if expect != "partial" and len(t) != len(set(t)):
    fail("a line was returned twice — the overlap was not removed", d)
if expect == "mid-down":
    if d["outcome"] != "complete":
        fail(f"expected COMPLETE, got {d['outcome']}", d)
    if not any(r.startswith("start:") for r in d["reasons"]):
        fail("a read begun mid-list must say lines above page 1 were not read", d)
    if t[-1] != f"Row {ROWS - 1}":
        fail(f"the read must end on Row {ROWS - 1}, ended on {t[-1]!r}", d)
elif expect == "up":
    if d["outcome"] != "complete" or "Row 0" not in t:
        fail("reading up must reach Row 0 and say COMPLETE", d)
elif expect == "partial":
    if d["outcome"] != "partial" or not d.get("continuation"):
        fail("a --max-pages stop must be PARTIAL with a continuation", d)
    print(d["continuation"])
elif expect == "whole":
    second = load(sys.argv[3])
    if d["outcome"] != "partial" or second["outcome"] != "complete":
        fail(f"expected PARTIAL then COMPLETE, got {d['outcome']} then {second['outcome']}", second)
    got = t + texts(second)
    want = [f"Row {i}" for i in range(ROWS)]
    if got != want:
        fail(f"partial + continuation must be exactly Row 0..Row {ROWS - 1} once each, got {got}", second)
else:
    sys.exit(f"unknown expectation {expect}")
