#!/usr/bin/env python3
"""Makes res/values*/strings.xml and assets/engine/*.json in all 11 languages.

    python3 Android/tools/strings.py

strings/strings.txt has every key with its English text. Translations come from the Mac app's
App/Localizable.xcstrings or the iPhone's where the English is the same, and otherwise from strings/<language>.txt.
A key that starts with "*" is a plural. Fails when anything is missing or its placeholders differ.
"""
import json, pathlib, re, sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
MAIN = ROOT / "Android/app/src/main"
LANGUAGES = {"de": "de", "es": "es", "fr": "fr", "hi": "hi", "it": "it", "ja": "ja", "ko": "ko", "pt-BR": "pt-rBR", "ru": "ru", "zh-Hans": "b+zh+Hans"}
FORMS = {"ja": ["other"], "ko": ["other"], "zh-Hans": ["other"], "ru": ["one", "few", "many", "other"],
         "es": ["one", "many", "other"], "fr": ["one", "many", "other"], "it": ["one", "many", "other"], "pt-BR": ["one", "many", "other"]}

mac = {}
for catalog in ("Widget Extension", "iOS/App", "App"):
    if (file := ROOT / catalog / "Localizable.xcstrings").exists():
        mac |= json.loads(file.read_text())["strings"]


def pairs(path):
    out = {}
    if not path.exists():
        return out
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        if " = " not in line:
            sys.exit(f"{path.name}:{number}: no ' = '")
        key, text = line.split(" = ", 1)
        if key in out:
            sys.exit(f"{path.name}:{number}: {key} is there twice")
        out[key] = text.replace("\\n", "\n")
    return out


def placeholders(text):
    """Swift's %@ and %lld in the order of their arguments, as "s" and "d"."""
    found = []
    for i, match in enumerate(re.finditer(r"%(?:(\d+)\$)?(@|lld|d|s)", text)):
        found.append((int(match[1]) if match[1] else i + 1, "s" if match[2] in "@s" else "d"))
    return sorted(set(found))


def is_broken(text):
    """A "%" that's meant as a sign, in a text with a placeholder, which stops the app when it's filled in."""
    return bool(placeholders(text)) and "%" in re.sub(r"%(?:\d+\$)?(?:@|lld|d|s)", "", text)


def android(text):
    count = 0

    def replace(match):
        nonlocal count
        count += 1
        return f"%{match[1] or count}${'s' if match[2] in '@s' else 'd'}"

    text = re.sub(r"%(?:(\d+)\$)?(@|lld|d|s)", replace, text)
    text = text.replace("\\", "\\\\").replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("'", "\\'").replace('"', '\\"').replace("\n", "\\n")
    # Examples to type, such as "file[001-100].zip" or "2024-03-01", stay as they are in every language, with their hyphens.
    text = re.sub(r"[\w.\[]*\d-\d[\w.\]-]*\w", r"<xliff:g>\g<0></xliff:g>", text)
    return "\\" + text if text[:1] in "@?" else text


def from_mac(english, language):
    entry = mac.get(english, {}).get("localizations", {}).get(language)
    if not entry:
        return None
    if "stringUnit" in entry:
        return entry["stringUnit"]["value"]
    plural = entry.get("variations", {}).get("plural")
    return {form: item["stringUnit"]["value"] for form, item in plural.items()} if plural else None


source = pairs(HERE / "strings/strings.txt")
problems = []


def write(folder, language, texts, code):
    path = MAIN / "res" / folder / "strings.xml"
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = ['<?xml version="1.0" encoding="utf-8"?>', "<!-- Made by Android/tools/strings.py. Change the texts there. -->", '<resources xmlns:xliff="urn:oasis:names:tc:xliff:document:1.2">']
    if language is None:
        lines.append('  <string name="app_name" translatable="false">Swirl</string>')
    lines.append(f'  <string name="language_code">{code}</string>')
    for key, text in texts.items():
        if isinstance(text, dict):
            lines.append(f'  <plurals name="{key}">')
            lines += [f'    <item quantity="{form}">{android(value)}</item>' for form, value in text.items()]
            lines.append("  </plurals>")
        else:
            lines.append(f'  <string name="{key}">{android(text)}</string>')
    path.write_text("\n".join(lines + ["</resources>", ""]))


def english_plural(text):
    """"%lld files" with its singular after a bar: "%lld file|%lld files"."""
    one, _, other = text.partition("|")
    return {"one": one, "other": other}


english = {}
for key, text in source.items():
    # The Mac app tells some equal words apart by a name in brackets, and has their English as a translation.
    own = from_mac(text, "en")
    english[key.lstrip("*")] = english_plural(text) if key.startswith("*") else own if isinstance(own, str) else text
write("values", None, english, "en")

for language, folder in LANGUAGES.items():
    own, texts = pairs(HERE / f"strings/{language}.txt"), {}
    for key, text in source.items():
        name, plural = key.lstrip("*"), key.startswith("*")
        if plural:
            other = english_plural(text)["other"]
            found = own.get(name) or from_mac(other, language) or {}
            if isinstance(found, str):
                found = {"other": found}
            found |= {form: own[f"{name}.{form}"] for form in ("one", "few", "many", "other") if f"{name}.{form}" in own}
            if not found or "other" not in found:
                problems.append(f"{language}: {name}: {other}")
                continue
            forms = FORMS.get(language, ["one", "other"])
            found = {form: found.get(form, found["other"]) for form in forms}
            for value in found.values():
                # Forms are written one by one, as in "name.few". Only the English ones have a bar between them.
                if "|" in value:
                    problems.append(f"{language}: {name}: several forms in one: {value}")
                if is_broken(value):
                    problems.append(f"{language}: {name}: a % that isn't a placeholder: {value}")
                if placeholders(value) != placeholders(other):
                    problems.append(f"{language}: {name}: different placeholders: {value}")
            texts[name] = found
        else:
            found = own.get(name) or from_mac(text, language)
            if isinstance(found, dict):
                found = found["other"]
            if not found:
                problems.append(f"{language}: {name}: {text}")
                continue
            if is_broken(found):
                problems.append(f"{language}: {name}: a % that isn't a placeholder: {found}")
            if placeholders(found) != placeholders(text):
                problems.append(f"{language}: {name}: different placeholders: {found}")
            texts[name] = found
    unknown = {re.sub(r"\.(one|few|many|other)$", "", key) for key in own} - {key.lstrip("*") for key in source}
    if unknown:
        problems.append(f"{language}: not in strings.txt: {', '.join(sorted(unknown))}")
    write(f"values-{folder}", language, texts, language)

# The engine's own words, by the English that's in its code. The shared model and the bridge are compiled into Android's
# library too, so their words are the engine's there.
engine = set()
sources = [ROOT / "Packages/TorrentKit/Sources", ROOT / "App/Model", ROOT / "Android/Bridge/Sources/SwirlBridge"]
for file in sorted({path.resolve() for folder in sources for path in folder.rglob("*.swift")}):
    for match in re.finditer(r'String\(localized: "((?:[^"\\]|\\.|\\\((?:[^()]|\([^()]*\))*\))*)"', file.read_text()):
        engine.add(re.sub(r"\\\((?:[^()]|\([^()]*\))*\)", "%@", match[1]).replace('\\"', '"'))
phone = pairs(HERE / "strings/engine-en.txt")
out = MAIN / "assets/engine"
out.mkdir(parents=True, exist_ok=True)


def known(key):
    """The key as the Mac app has it: numbers are %lld there."""
    if key in mac:
        return key
    pattern = re.compile("^" + "(?:%@|%lld)".join(map(re.escape, key.split("%@"))) + "$")
    return next((k for k in mac if pattern.match(k)), None)


for language in ["en", *LANGUAGES]:
    words, own = {}, pairs(HERE / f"strings/engine-{language}.txt")
    for key in sorted(engine):
        name = known(key)
        if key in own or name in own:
            words[name or key] = own.get(key) or own[name]
        elif language != "en":
            found = from_mac(name, language) if name else None
            if not found:
                problems.append(f"{language}: engine: {key}")
            else:
                words[name] = found["other"] if isinstance(found, dict) else found
    (out / f"{language}.json").write_text(json.dumps(words, ensure_ascii=False, indent=0, sort_keys=True) + "\n")

print(f"{len(source)} strings, {len(engine)} from the engine")
if problems:
    missing = [p for p in problems if p.startswith("de: ")]
    print("\n".join(missing if "--short" in sys.argv else problems))
    sys.exit(f"{len(problems)} problems")
