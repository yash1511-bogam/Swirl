#!/usr/bin/env python3
"""Compares a list of Swirl's parts (Scripts/make-sbom.py) with OSV, the open database of known weaknesses, and fails when one of them
has a weakness that isn't accepted in Scripts/accepted-weaknesses.txt. It only reads: nothing is opened or reported anywhere, and the
answer is what it prints and its exit status, 0 without findings, 1 with findings, 2 when OSV couldn't be asked.

  Scripts/check-sbom.py Swirl-sbom.cdx.json [more.cdx.json …] [--accept Scripts/accepted-weaknesses.txt] [--summary FILE]

Parts in an ecosystem that OSV knows (Maven, PyPI, Swift packages, GitHub Actions) are looked up by name and version. The others, such as
FFmpeg and its codecs, Python and QuickJS, are listed at the end, to be followed by hand: OSV has no ecosystem for them.
"""

import argparse
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

OSV = "https://api.osv.dev/v1"
# OSV answers 1000 questions at once at most.
BATCH = 500
# Answers larger than this aren't read: no honest one comes near it.
MOST = 16 << 20
TIMEOUT = 30
ATTEMPTS = 3
DETAILS = 200


class Unreachable(Exception):
    pass


def ask(path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(f"{OSV}{path}", data=data, headers={"Content-Type": "application/json", "User-Agent": "Swirl check-sbom.py"})
    for attempt in range(ATTEMPTS):
        try:
            with urllib.request.urlopen(request, timeout=TIMEOUT) as answer:
                text = answer.read(MOST + 1)
                if len(text) > MOST:
                    raise Unreachable(f"{path}: the answer is larger than {MOST >> 20} MB")
                value = json.loads(text)
                if not isinstance(value, dict):
                    raise Unreachable(f"{path}: not an object")
                return value
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, ConnectionError) as problem:
            if attempt == ATTEMPTS - 1:
                raise Unreachable(f"{path}: {problem}") from problem
            time.sleep(2 ** attempt * 2)
    raise Unreachable(path)


def parts(paths):
    """Every part with an OSV ecosystem, and the others, from the SBOMs."""
    checkable, others = {}, {}
    for path in paths:
        text = Path(path).read_text(encoding="utf-8")
        document = json.loads(text)
        for item in document.get("components", []):
            if not isinstance(item, dict):
                continue
            properties = {p.get("name"): p.get("value") for p in item.get("properties", []) if isinstance(p, dict)}
            ecosystem, name, version = properties.get("swirl:osv:ecosystem"), properties.get("swirl:osv:name"), str(item.get("version", ""))
            ref = str(item.get("bom-ref", ""))
            if ecosystem and name and version and version != "unknown":
                checkable[(ecosystem, name, version)] = item.get("scope", "required")
            elif not ref.startswith("app:") and item.get("scope") == "required":
                others[ref] = f"{item.get('name')} {version}"
    return checkable, others


def accepted(path):
    found = {}
    if path and Path(path).is_file():
        for line in Path(path).read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                identifier, _, reason = line.partition(" ")
                found[identifier] = reason.strip()
    return found


def lookup(checkable):
    """The weaknesses' identifiers for each part."""
    keys = sorted(checkable)
    found = {}
    for start in range(0, len(keys), BATCH):
        chunk = keys[start:start + BATCH]
        queries = [{"package": {"ecosystem": e, "name": n}, "version": v} for e, n, v in chunk]
        results = ask("/querybatch", {"queries": queries}).get("results", [])
        if not isinstance(results, list) or len(results) != len(chunk):
            raise Unreachable("/querybatch: not one answer for each question")
        for key, result in zip(chunk, results):
            ids = [v.get("id") for v in (result or {}).get("vulns", []) if isinstance(v, dict) and isinstance(v.get("id"), str)]
            token, pages = (result or {}).get("next_page_token"), 0
            while token and pages < 20:
                more = ask("/query", {"package": {"ecosystem": key[0], "name": key[1]}, "version": key[2], "page_token": token})
                ids += [v.get("id") for v in more.get("vulns", []) if isinstance(v, dict) and isinstance(v.get("id"), str)]
                token, pages = more.get("next_page_token"), pages + 1
            if ids:
                found[key] = sorted(set(ids))
    return found


def fixed_in(vulnerability, ecosystem, name):
    versions = []
    for affected in vulnerability.get("affected", []):
        package = affected.get("package", {}) if isinstance(affected, dict) else {}
        if package.get("ecosystem") != ecosystem or package.get("name") != name:
            continue
        for range_ in affected.get("ranges", []):
            for event in range_.get("events", []) if isinstance(range_, dict) else []:
                if isinstance(event, dict) and isinstance(event.get("fixed"), str):
                    versions.append(event["fixed"])
    return ", ".join(sorted(set(versions))[:5]) or "no fixed version yet"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("sboms", nargs="+")
    parser.add_argument("--accept", help="weaknesses that were looked at and don't apply, one identifier and the reason per line")
    parser.add_argument("--summary", help="also writes the result here as Markdown, such as $GITHUB_STEP_SUMMARY")
    options = parser.parse_args()

    checkable, others = parts(options.sboms)
    allowed = accepted(options.accept)
    try:
        found = lookup(checkable)
        lines, open_ = [], 0
        details = 0
        for (ecosystem, name, version), ids in sorted(found.items()):
            for identifier in ids:
                about = {}
                if details < DETAILS:
                    about = ask(f"/vulns/{urllib.parse.quote(identifier, safe='')}")
                    details += 1
                aliases = [a for a in about.get("aliases", []) if isinstance(a, str)]
                reason = next((allowed[i] for i in [identifier, *aliases] if i in allowed), None)
                summary = str(about.get("summary") or about.get("details") or "").splitlines()[0:1]
                text = f"{identifier} ({', '.join(aliases[:3])})" if aliases else identifier
                scope = "in the apps" if checkable[(ecosystem, name, version)] == "required" else "only while building"
                line = f"| {ecosystem} | {name} {version} | {scope} | {text} | {(summary[0] if summary else '')[:160]} | {fixed_in(about, ecosystem, name)} |"
                if reason is None:
                    open_ += 1
                    lines.append(line)
                else:
                    lines.append(line.replace(f"| {text} |", f"| {text}, accepted: {reason[:120]} |", 1))
    except Unreachable as problem:
        print(f"✗ OSV couldn't be asked: {problem}", file=sys.stderr)
        return 2

    report = [f"Checked {len(checkable)} parts against OSV."]
    if lines:
        report += ["", "| Ecosystem | Part | Where | Weakness | What | Fixed in |", "| --- | --- | --- | --- | --- | --- |", *lines]
    if others:
        report += ["", "OSV has no ecosystem for these parts of the apps. Follow their own announcements:", ""]
        report += [f"- {others[ref]}" for ref in sorted(others)]
    text = "\n".join(report)
    print(text)
    if options.summary:
        with open(options.summary, "a", encoding="utf-8") as summary:
            summary.write(text + "\n")
    if open_:
        print(f"✗ {open_} known weaknesses. Update the part, or say in Scripts/accepted-weaknesses.txt why it doesn't apply.", file=sys.stderr)
        return 1
    print("✓ No known weaknesses that aren't accepted.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
