#!/usr/bin/env python3
"""Makes the words of Swirl Server's web page in every language from the apps' String Catalogs.

    python3 Scripts/web-strings.py           writes Server/Web/i18n/<language>.json
    python3 Scripts/web-strings.py --check   writes nothing; fails if a word has no translation or a file isn't up to date

The page's keys are the English texts it names in its own files: t('…') and N('…') in Server/Web/js, and data-t="…",
data-t-label="…", data-t-placeholder="…" and data-t-title="…" in its HTML. Each key's translations come from
App/Localizable.xcstrings, or from iOS/App/Localizable.xcstrings where the Mac's catalog has none. English needs no file:
the key is the English text. Standard library only, so it runs anywhere Python 3.9 does.
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
WEB = ROOT / "Server/Web"
OUT = WEB / "i18n"
CATALOGS = [ROOT / "App/Localizable.xcstrings", ROOT / "iOS/App/Localizable.xcstrings"]
LANGUAGES = ["de", "es", "fr", "hi", "it", "ja", "ko", "pt-BR", "ru", "zh-Hans"]

# t('…') and N('…') with a single-quoted literal; the page writes its keys that way so they can be found.
CALL = re.compile(r"(?<![\w$.])[tN]\(\s*'((?:[^'\\\n]|\\.)*)'")
ATTRIBUTE = re.compile(r"\bdata-t(?:-label|-placeholder|-title)?=\"([^\"]*)\"")
ESCAPES = {"n": "\n", "t": "\t", "'": "'", '"': '"', "\\": "\\", "`": "`"}


def unescape(text):
    return re.sub(r"\\(.)", lambda match: ESCAPES.get(match[1], match[1]), text)


def page_keys():
    keys = {}
    for path in sorted(WEB.rglob("*")):
        relative = path.relative_to(WEB)
        if not path.is_file() or relative.parts[0] in ("tests", "i18n") or any(part.startswith(".") for part in relative.parts):
            continue
        if path.suffix == ".js":
            for match in CALL.finditer(path.read_text(encoding="utf-8")):
                keys.setdefault(unescape(match[1]), str(relative))
        elif path.suffix == ".html":
            for match in ATTRIBUTE.finditer(path.read_text(encoding="utf-8")):
                keys.setdefault(match[1].replace("&amp;", "&"), str(relative))
    return keys


def translations():
    found = {}
    for catalog in CATALOGS:
        strings = json.loads(catalog.read_text(encoding="utf-8")).get("strings", {})
        for key, entry in strings.items():
            for language, localization in (entry.get("localizations") or {}).items():
                unit = localization.get("stringUnit") or {}
                value = unit.get("value")
                if value and unit.get("state", "translated") in ("translated", "needs_review"):
                    found.setdefault(key, {}).setdefault(language, value)
    return found


def placeholders(text):
    result = []
    for index, match in enumerate(re.finditer(r"%(?:(\d+)\$)?(@|lld|ld|d)", text)):
        result.append((int(match[1]) if match[1] else index + 1, "@" if match[2] == "@" else "d"))
    return sorted(result)


def main():
    check = "--check" in sys.argv
    keys = page_keys()
    known = translations()
    problems = []
    tables = {language: {} for language in LANGUAGES}
    for key, where in sorted(keys.items()):
        for language in LANGUAGES:
            value = known.get(key, {}).get(language)
            if value is None:
                problems.append(f"{where}: no {language} for {key!r}")
            elif placeholders(value) != placeholders(key):
                problems.append(f"{where}: {language} has other placeholders for {key!r}")
            else:
                tables[language][key] = value
    stale = []
    for language, table in tables.items():
        text = json.dumps(dict(sorted(table.items())), ensure_ascii=False, indent=1) + "\n"
        path = OUT / f"{language}.json"
        if check:
            if not path.exists() or path.read_text(encoding="utf-8") != text:
                stale.append(str(path.relative_to(ROOT)))
        else:
            OUT.mkdir(exist_ok=True)
            path.write_text(text, encoding="utf-8")
    missing = sorted({problem.split("for ", 1)[1] for problem in problems if " no " in problem})
    if missing:
        print(f"Words without every translation ({len(missing)}):")
        for key in missing:
            print(f"  {key}")
    for problem in problems:
        if " no " not in problem:
            print(problem)
    for path in stale:
        print(f"Not up to date: {path} (run python3 Scripts/web-strings.py)")
    print(f"{len(keys)} words in the page")
    if problems or stale:
        sys.exit(1)


if __name__ == "__main__":
    main()
