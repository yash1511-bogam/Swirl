#!/usr/bin/env python3
"""Brings the String Catalogs of the iPhone and iPad app up to date.

The app, its widgets and its Share sheet use many of the Mac's words. This takes every string that the last build
found (its .stringsdata files) and looks up its translations: first in new-strings.json, which has the words that
only phones need, then in the Mac app's catalogs. It lists what has no translation yet.

    iOS/Scripts/strings.py <derived data folder>
"""
import glob, json, os, re, sys

root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
languages = ["de", "es", "fr", "hi", "it", "ja", "ko", "pt-BR", "ru", "zh-Hans"]
objects = os.path.join(sys.argv[1], "Build/Intermediates.noindex")


def load(path):
    path = os.path.join(root, path)
    return json.load(open(path))["strings"] if os.path.exists(path) else {}


def found(folder):
    keys = {}
    for path in glob.glob(f"{objects}/{folder}/**/*.stringsdata", recursive=True):
        for table, entries in json.load(open(path)).get("tables", {}).items():
            if table == "Localizable":
                for entry in entries: keys.setdefault(entry["key"], entry.get("comment") or None)
    return keys


def engine():
    """The package's messages, which its build doesn't list. Values in them are matched by their place."""
    known = {re.sub(r"%(\d+\$)?(lld|@)", "•", key): key for key in mac}
    keys = {}
    for path in glob.glob(os.path.join(root, "Packages/TorrentKit/Sources/**/*.swift"), recursive=True):
        for text in re.findall(r'String\(\s*localized:\s*"((?:[^"\\]|\\\((?:[^()]|\([^()]*\))*\))*)"', open(path).read()):
            key = known.get(re.sub(r"\\\((?:[^()]|\([^()]*\))*\)", "•", text))
            if key: keys[key] = None
    return keys


mac = {**load("Widget Extension/Localizable.xcstrings"), **load("App/Localizable.xcstrings")}
written = load("iOS/Scripts/new-strings.json")
project = "Swirl.build/Debug-iphonesimulator"
targets = {
    "iOS/App/Localizable.xcstrings": [f"{project}/Swirl.build"],
    "iOS/Widgets/Localizable.xcstrings": [f"{project}/Swirl Widgets.build"],
    "iOS/Share/Localizable.xcstrings": [f"{project}/Swirl Share.build"],
}
missing = {}
for path, folders in targets.items():
    old, new, keys = load(path), {}, {}
    for folder in folders: keys.update(found(folder))
    if path.startswith("iOS/App"): engine_only, keys = engine().keys() - keys.keys(), {**engine(), **keys}
    for key in sorted(keys):
        if not any(c.isalpha() for c in key.replace("%@", "").replace("%lld", "").replace("%1$@", "").replace("%2$@", "")):
            new[key] = {"shouldTranslate": False}
            continue
        entry = written.get(key) or mac.get(key) or old.get(key) or {}
        entry = {name: value for name, value in entry.items() if name != "extractionState"}
        if keys[key] and "comment" not in entry: entry["comment"] = keys[key]
        if path.startswith("iOS/App") and key in engine_only: entry["extractionState"] = "manual"
        new[key] = entry
        if any(language not in entry.get("localizations", {}) for language in languages): missing.setdefault(key, []).append(path.split("/")[1])
    with open(os.path.join(root, path), "w") as file:
        json.dump({"sourceLanguage": "en", "strings": new, "version": "1.1"}, file, ensure_ascii=False, indent=2, separators=(",", " : "))
        file.write("\n")
print(json.dumps(missing, ensure_ascii=False, indent=0))
