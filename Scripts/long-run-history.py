#!/usr/bin/env python3
"""Adds tonight's long run to the six nights before it, and shows them as a table in the job's summary.

Usage: Scripts/long-run-history.py <folder> [title]

The folder holds tonight's long-run.json, if the run got that far, and history/history.jsonl from the night before, if there
was one. reliability.yml keeps history/ as an artifact for the next night: one for the Mac, one for Linux.
"""
import json
import os
import pathlib
import sys

folder = pathlib.Path(sys.argv[1])
title = sys.argv[2] if len(sys.argv) > 2 else "The last nights"
history = folder / "history" / "history.jsonl"
nights = [json.loads(line) for line in history.read_text().splitlines() if line.strip()] if history.exists() else []
report = folder / "long-run.json"
if report.exists():
    run = json.loads(report.read_text())
    last = run["samples"][-1] if run.get("samples") else {}
    nights.append({"started": run.get("started"), "seed": run.get("seed"), "seconds": run.get("seconds"), "passed": run.get("passed"),
                   "problems": run.get("problems", []), "threads": last.get("threads"), "openFiles": last.get("openFiles"),
                   "residentMB": round((last.get("resident") or 0) / 1048576), "actions": sum(run.get("actions", {}).values())})
else:
    nights.append({"started": None, "seed": None, "seconds": None, "passed": False, "problems": ["The run ended without a summary"]})
nights = nights[-7:]
history.parent.mkdir(parents=True, exist_ok=True)
history.write_text("".join(json.dumps(night) + "\n" for night in nights))
lines = ["| Started | Seed | Hours | Actions | Threads | Open files | Resident MB | Result |", "| --- | --- | --- | --- | --- | --- | --- | --- |"]
for night in nights:
    result = "passed" if night.get("passed") else "failed: " + "; ".join(night.get("problems") or ["?"])
    hours = round((night.get("seconds") or 0) / 3600, 1)
    lines.append(f"| {night.get('started')} | {night.get('seed')} | {hours} | {night.get('actions')} | {night.get('threads')} | {night.get('openFiles')} | {night.get('residentMB')} | {result} |")
summary = f"## {title}\n\n" + "\n".join(lines) + "\n\nRepeat a night with the seed: Run workflow, and give it as `seed`.\n"
(history.parent / "history.md").write_text(summary)
# Outside a workflow there's no summary, only the file.
if "GITHUB_STEP_SUMMARY" in os.environ:
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
        out.write(summary)
