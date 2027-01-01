#!/usr/bin/env python3
"""Lists every part that Swirl is made of, with its version, licence and checksum, as a CycloneDX 1.6 SBOM.

It reads what the project pins: the Swift packages' Package.resolved files, what Gradle verifies (Android/gradle/verification-metadata.xml)
and, from a build, which of those the Android app really contains, the versions and checksums of the media tools in Scripts and of Swirl
Server's in Server/tools.sh, the Swift SDK and the NDK that Android's engine comes with, and the actions the workflows use. Given the
published files, it lists them with their own checksums too, and the checksums of the tools inside Swirl Server's packages. The same
project and files always give the same list, byte for byte.

  Scripts/make-sbom.py --output Swirl-sbom.cdx.json [--version 0.31] [--file Swirl-0.31-arm64.dmg ...]
                       [--gradle-runtime runtime.txt] [--gradle-licences licences.json]
  Scripts/make-sbom.py --write-gradle-licences licences.json [--gradle-runtime runtime.txt] [--gradle-cache DIR]

runtime.txt is what `./gradlew -q :app:dependencies --configuration releaseRuntimeClasspath` prints. Without it, everything Gradle loads
is listed, the tools that build the app as well, as "excluded" from the app. The licences of Gradle's parts come from their POM files in
Gradle's cache, which --write-gradle-licences collects where the cache is, such as in the Android build; parts without one get the
licence their maker is known for, or none.
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tarfile
import uuid
import xml.etree.ElementTree as ElementTree
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# Nothing it reads is that large; a file that is, isn't read.
MOST = 32 << 20

MAC, IOS, ANDROID = "app:mac", "app:ios", "app:android"
# Swirl Server's packages for Linux, one for each kind of processor.
SERVER_X86, SERVER_ARM = "app:server-x86_64", "app:server-arm64"
APPS = {
    MAC: ("Swirl for Mac", "-arm64.dmg"),
    IOS: ("Swirl for iPhone and iPad", "-ios.ipa"),
    ANDROID: ("Swirl for Android", "-android.apk"),
    SERVER_X86: ("Swirl Server for Linux on x86_64", "-linux-x86_64.tar.gz"),
    SERVER_ARM: ("Swirl Server for Linux on arm64", "-linux-arm64.tar.gz"),
}

# Licences of what the project pins by hand, by SPDX identifier.
KNOWN = {
    "sparkle": "MIT",
    "swift-crypto": "Apache-2.0",
    "swift-asn1": "Apache-2.0",
    "swift-toolchain-sqlite": "blessing",
    "ffmpeg": "LGPL-3.0-or-later",
    "dav1d": "BSD-2-Clause",
    "ogg": "BSD-3-Clause",
    "vorbis": "BSD-3-Clause",
    "opus": "BSD-3-Clause",
    "lame": "LGPL-2.0-or-later",
    "vpx": "BSD-3-Clause",
    "quickjs": "MIT",
    "curl": "curl",
    "openssl": "Apache-2.0",
    "python": "PSF-2.0",
    "swift-sdk-android": "Apache-2.0 WITH Swift-exception",
    "android-ndk": "Apache-2.0 WITH LLVM-exception",
    "gradle": "Apache-2.0",
    "meson": "Apache-2.0",
    "ninja": "Apache-2.0",
    "pkgconf": "ISC",
    "ds-store": "MIT",
    "mac-alias": "MIT",
}
# What a part has inside that isn't listed by itself.
BRINGS = {
    "swift-crypto": "With the BoringSSL it carries (CCryptoBoringSSL)",
    "swift-toolchain-sqlite": "SQLite, for the engine's library on Android",
}
# Makers whose Maven parts all have one licence, for when Gradle's cache isn't there.
GROUPS = [
    ("androidx.", "Apache-2.0"), ("com.google.android.", "Apache-2.0"), ("org.jetbrains.kotlin", "Apache-2.0"),
    ("org.jetbrains.compose", "Apache-2.0"), ("com.google.guava", "Apache-2.0"), ("org.jspecify", "Apache-2.0"),
    ("com.google.errorprone", "Apache-2.0"), ("com.android.", "Apache-2.0"), ("com.google.code.gson", "Apache-2.0"),
    ("com.squareup.", "Apache-2.0"), ("junit", "EPL-1.0"), ("org.hamcrest", "BSD-3-Clause"),
]
ARTIFACTS = {"org.jetbrains:annotations": "Apache-2.0"}
SPDX_NAMES = [
    (re.compile(r"apache.*2", re.I), "Apache-2.0"), (re.compile(r"^mit\b|mit license", re.I), "MIT"),
    (re.compile(r"eclipse public license.*1\.0|epl.?1", re.I), "EPL-1.0"), (re.compile(r"eclipse public license.*2|epl.?2", re.I), "EPL-2.0"),
    (re.compile(r"bsd.*3|new bsd|revised bsd", re.I), "BSD-3-Clause"), (re.compile(r"bsd.*2|simplified bsd", re.I), "BSD-2-Clause"),
    (re.compile(r"lgpl.*2\.1|lesser general public license.*2\.1", re.I), "LGPL-2.1-only"),
    (re.compile(r"mozilla public license.*2", re.I), "MPL-2.0"), (re.compile(r"^isc\b", re.I), "ISC"),
]


def read(path):
    path = Path(path)
    if not path.is_file() or path.stat().st_size > MOST:
        return None
    return path.read_text(encoding="utf-8", errors="replace")


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def setting(text, name):
    """A shell variable's value, such as YTDLP=2026.12.12."""
    found = re.search(rf"^{name}=([^\s$()]+)\s*$", text or "", re.M)
    return found.group(1) if found else None


def licences(expression):
    if not expression:
        return None
    if " " in expression:
        return [{"expression": expression}]
    return [{"license": {"id": expression}}]


def component(ref, kind, name, version, *, scope="required", licence=None, purl=None, hashes=(), url=None, vcs=None, osv=None, group=None,
              description=None, commit=None):
    item = {"bom-ref": ref, "type": kind, "name": name, "version": version or "unknown", "scope": scope}
    if group:
        item["group"] = group
    if description:
        item["description"] = description
    if licence:
        item["licenses"] = licence
    if purl:
        item["purl"] = purl
    hashes = [{"alg": alg, "content": content} for alg, content in hashes if content]
    if hashes:
        item["hashes"] = hashes
    references = [{"type": kind, "url": address} for kind, address in (("distribution", url), ("vcs", vcs)) if address]
    if references:
        item["externalReferences"] = references
    if commit:
        item["pedigree"] = {"commits": [{"uid": commit}]}
    properties = []
    if osv:
        properties += [{"name": "swirl:osv:ecosystem", "value": osv[0]}, {"name": "swirl:osv:name", "value": osv[1]}]
    if properties:
        item["properties"] = properties
    return item


class Bill:
    def __init__(self):
        self.components = {}
        self.inside = {app: set() for app in APPS}

    def add(self, item, apps=()):
        ref = item["bom-ref"]
        if ref in self.components:
            # The same part in two places is one part. What ships wins over what only builds.
            if item["scope"] == "required":
                self.components[ref]["scope"] = "required"
        else:
            self.components[ref] = item
        for app in apps:
            self.inside[app].add(ref)


def swift_packages(bill):
    places = [
        (ROOT / "Swirl.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", [MAC]),
        (ROOT / "iOS/Swirl.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", [IOS]),
        # Swirl Server resolves the same ones: the engine's part for Linux asks for what Android's does.
        (ROOT / "Android/Bridge/Package.resolved", [ANDROID, SERVER_X86, SERVER_ARM]),
        (ROOT / "Packages/TorrentKit/Package.resolved", [MAC, IOS]),
    ]
    for path, apps in places:
        text = read(path)
        if text is None:
            continue
        for pin in json.loads(text).get("pins", []):
            identity, location = str(pin.get("identity", "")), str(pin.get("location", ""))
            state = pin.get("state", {})
            version, revision = state.get("version"), state.get("revision")
            address = re.sub(r"^https?://|\.git$", "", location)
            name = address.rsplit("/", 1)[-1]
            namespace = address.rsplit("/", 1)[0] if "/" in address else ""
            bill.add(component(
                f"swift:{identity}", "library", name, version or revision, licence=licences(KNOWN.get(identity)),
                purl=f"pkg:swift/{namespace}/{name}@{version}" if version else None, vcs=location, commit=revision,
                osv=("SwiftURL", address) if version else None, description=BRINGS.get(identity)), apps)


def gradle_metadata():
    """Every part Gradle verifies, with the checksum of its main file."""
    text = read(ROOT / "Android/gradle/verification-metadata.xml")
    found = {}
    if text is None:
        return found
    space = {"g": "https://schema.gradle.org/dependency-verification"}
    tree = ElementTree.fromstring(text)
    for element in tree.iterfind(".//g:components/g:component", space):
        group, name, version = element.get("group"), element.get("name"), element.get("version")
        files = {}
        for artifact in element.iterfind("g:artifact", space):
            value = artifact.find("g:sha256", space)
            if value is not None:
                files[artifact.get("name", "")] = value.get("value")
        main = next((files[f] for f in sorted(files) if f.endswith((".aar", ".jar")) and not f.endswith(("-sources.jar", "-javadoc.jar"))), None)
        main = main or next((files[f] for f in sorted(files) if f.endswith(".pom")), None)
        found[(group, name, version)] = main
    return found


DEPENDENCY = re.compile(r"[+\\]--- ([A-Za-z0-9_.\-]+):([A-Za-z0-9_.\-]+)(?::([A-Za-z0-9_.\-+]+))?(?: -> ([A-Za-z0-9_.\-+]+))?(.*)$")


def gradle_runtime(path):
    """What `dependencies --configuration releaseRuntimeClasspath` says goes into the app."""
    text = read(path) if path else None
    if text is None:
        return None
    parts = set()
    for line in text.splitlines():
        found = DEPENDENCY.search(line)
        if not found:
            continue
        group, name, asked, resolved, rest = found.groups()
        # Constraints and parts that couldn't be resolved aren't in the app.
        if "(c)" in rest or "(n)" in rest:
            continue
        version = resolved or asked
        if version:
            parts.add((group, name, version))
    return parts


def pom_licences(cache, group, name, version, depth=0):
    """The licences a POM in Gradle's cache names, or its parent's."""
    folder = Path(cache) / group / name / version
    if depth > 4 or not folder.is_dir():
        return []
    for pom in sorted(folder.glob(f"*/{name}-{version}.pom")):
        text = read(pom)
        if text is None:
            continue
        try:
            tree = ElementTree.fromstring(re.sub(r'\sxmlns="[^"]+"', "", text, count=1))
        except ElementTree.ParseError:
            continue
        found = []
        for licence in tree.iterfind("licenses/license"):
            title, address = (licence.findtext("name") or "").strip(), (licence.findtext("url") or "").strip()
            identifier = next((spdx for pattern, spdx in SPDX_NAMES if pattern.search(title)), None)
            if identifier:
                found.append({"license": {"id": identifier}})
            elif title or address:
                found.append({"license": {k: v for k, v in (("name", title[:200]), ("url", address[:500])) if v}})
        if found:
            return found
        parent = tree.find("parent")
        if parent is not None:
            return pom_licences(cache, parent.findtext("groupId", ""), parent.findtext("artifactId", ""), parent.findtext("version", ""), depth + 1)
    return []


def known_licence(group, name):
    identifier = ARTIFACTS.get(f"{group}:{name}") or next((spdx for prefix, spdx in GROUPS if group == prefix or group.startswith(prefix)), None)
    return licences(identifier)


def gradle_parts(bill, runtime, collected):
    verified = gradle_metadata()
    shipped = gradle_runtime(runtime)
    if runtime and not shipped:
        sys.exit(f"error: {runtime} names no parts of the app")
    every = set(verified) | (shipped or set())
    for group, name, version in sorted(every):
        coordinate = f"{group}:{name}:{version}"
        ships = shipped is not None and (group, name, version) in shipped
        found = collected.get(coordinate) or known_licence(group, name)
        digest = verified.get((group, name, version))
        bill.add(component(
            f"maven:{coordinate}", "library", name, version, group=group, scope="required" if ships else "excluded", licence=found,
            purl=f"pkg:maven/{group}/{name}@{version}", hashes=[("SHA-256", digest)] if digest else (),
            osv=("Maven", f"{group}:{name}")), [ANDROID] if ships else [])


def media_tools(bill):
    desktop = read(ROOT / "Scripts/fetch-media-tools.sh") or ""
    phones = read(ROOT / "Scripts/mobile-tools/fetch.sh") or ""
    ffmpeg = read(ROOT / "Scripts/build-ffmpeg.sh") or ""
    ytdlp = setting(desktop, "YTDLP")
    if ytdlp:
        bill.add(component(
            "tool:yt-dlp-macos", "application", "yt-dlp", ytdlp, licence=licences("Unlicense AND GPL-3.0-or-later"),
            purl=f"pkg:pypi/yt-dlp@{ytdlp}", hashes=[("SHA-256", setting(desktop, "YTDLP_SHA"))],
            url=f"https://github.com/yt-dlp/yt-dlp/releases/download/{ytdlp}/yt-dlp_macos.zip", osv=("PyPI", "yt-dlp"),
            description="The official build for macOS, repacked by Scripts/media-tools/shrink.py"), [MAC])
        if setting(phones, "YTDLP_SHA"):
            bill.add(component(
                "tool:yt-dlp", "application", "yt-dlp", ytdlp, licence=licences("Unlicense"), purl=f"pkg:pypi/yt-dlp@{ytdlp}",
                hashes=[("SHA-256", setting(phones, "YTDLP_SHA"))], url=f"https://github.com/yt-dlp/yt-dlp/releases/download/{ytdlp}/yt-dlp",
                osv=("PyPI", "yt-dlp"), description="The official zipapp, run by Python on phones"), [IOS, ANDROID])
    quickjs = setting(desktop, "QUICKJS")
    if quickjs:
        bill.add(component(
            "tool:quickjs", "application", "quickjs-ng", quickjs, licence=licences(KNOWN["quickjs"]),
            purl=f"pkg:github/quickjs-ng/quickjs@v{quickjs}", hashes=[("SHA-256", setting(desktop, "QUICKJS_SHA"))],
            url=f"https://github.com/quickjs-ng/quickjs/releases/download/v{quickjs}/qjs-darwin-arm64"), [MAC])
    python = setting(phones, "PYTHON")
    for key, app, what in [("PYTHON_IOS", IOS, "iOS-XCframework"), ("PYTHON_ANDROID", ANDROID, "aarch64-linux-android")]:
        if python and setting(phones, key):
            bill.add(component(
                f"tool:python-{app.split(':')[1]}", "framework", "python", python, licence=licences(KNOWN["python"]),
                purl=f"pkg:generic/python@{python}", hashes=[("SHA-256", setting(phones, key))],
                url=f"https://www.python.org/ftp/python/{python}/python-{python}-{what}.tar.gz",
                description="The official build, with the OpenSSL, libffi, bzip2, xz and zlib it brings"), [app])
    # FFmpeg and its codecs, the same sources for all three.
    block = re.search(r'^SOURCES="\n(.*?)^"', ffmpeg, re.S | re.M)
    version = setting(ffmpeg, "FFMPEG")
    for line in (block.group(1).splitlines() if block else []):
        fields = line.split()
        if len(fields) != 3:
            continue
        file, digest, address = fields
        name = file.split(".")[0]
        address = address.replace("$FFMPEG", version or "")
        found = re.search(r"[-/]v?(\d+(?:\.\d+)+)\.tar", address)
        release = version if name == "ffmpeg" else (found.group(1) if found else "unknown")
        bill.add(component(
            f"tool:{name}", "library", name, release, licence=licences(KNOWN.get(name)), purl=f"pkg:generic/{name}@{release}",
            hashes=[("SHA-256", digest)], url=address,
            description="Built from source by Scripts/build-ffmpeg.sh and Scripts/mobile-tools/build-ffmpeg.sh"), [MAC, IOS, ANDROID])


def package_tools(path):
    """The SHA-256 of each file in the tools folder of a Swirl Server package, by its path in that folder."""
    found = {}
    if not path:
        return found
    place = "lib/swirl/tools/"
    try:
        with tarfile.open(path, "r:gz") as archive:
            for member in archive:
                # Every path starts with the package's own folder, swirl-server-<version>-linux-<arch>.
                inner = member.name.split("/", 1)[1] if "/" in member.name else ""
                if not inner.startswith(place) or not member.isfile() or member.size > 512 << 20:
                    continue
                stream = archive.extractfile(member)
                if stream is None:
                    continue
                digest = hashlib.sha256()
                for block in iter(lambda: stream.read(1 << 20), b""):
                    digest.update(block)
                found[inner[len(place):]] = digest.hexdigest()
    except (OSError, EOFError, tarfile.TarError) as error:
        sys.exit(f"error: {path} can't be read: {error}")
    return found


def server_tools(bill, files):
    """yt-dlp and QuickJS in Swirl Server's packages, a build of each for each processor (Server/tools.sh). QuickJS has its SHA-256
    pinned there. yt-dlp is taken only when yt-dlp's own key signed its checksum, so the project has none of its own: the one listed
    is that of the file in the package, when the package is given."""
    tools = read(ROOT / "Server/tools.sh") or ""
    ytdlp = setting(read(ROOT / "Scripts/fetch-media-tools.sh"), "YTDLP")
    quickjs = setting(tools, "QUICKJS")
    signer = setting(tools, "FINGERPRINT")
    signed = f"yt-dlp's key {signer}" if signer else "yt-dlp's key"
    for app, arch, build, program, pin in [
        (SERVER_X86, "x86_64", "yt-dlp_linux", "qjs-linux-x86_64", "QUICKJS_X86_64"),
        (SERVER_ARM, "arm64", "yt-dlp_linux_aarch64", "qjs-linux-aarch64", "QUICKJS_AARCH64"),
    ]:
        package = next((path for path in files if Path(path).name.endswith(APPS[app][1])), None)
        inside = package_tools(package)
        if ytdlp:
            if package and f"yt-dlp/{build}" not in inside:
                sys.exit(f"error: {Path(package).name} has no yt-dlp/{build}")
            bill.add(component(
                f"tool:yt-dlp-linux-{arch}", "application", "yt-dlp", ytdlp, licence=licences("Unlicense AND GPL-3.0-or-later"),
                purl=f"pkg:pypi/yt-dlp@{ytdlp}", hashes=[("SHA-256", inside.get(f"yt-dlp/{build}"))],
                url=f"https://github.com/yt-dlp/yt-dlp/releases/download/{ytdlp}/{build}", osv=("PyPI", "yt-dlp"),
                description=f"The official build for Linux, taken only with a checksum that {signed} signed (Server/tools.sh)"),
                [app])
        digest = setting(tools, pin)
        if quickjs and digest:
            # What's in the package is what Server/tools.sh let through, or the package isn't the one this commit makes.
            if package and inside.get("quickjs") != digest:
                sys.exit(f"error: the QuickJS in {Path(package).name} isn't the one Server/tools.sh pins")
            bill.add(component(
                f"tool:quickjs-linux-{arch}", "application", "quickjs-ng", quickjs, licence=licences(KNOWN["quickjs"]),
                purl=f"pkg:github/quickjs-ng/quickjs@v{quickjs}", hashes=[("SHA-256", digest)],
                url=f"https://github.com/quickjs-ng/quickjs/releases/download/v{quickjs}/{program}",
                description="The official build for Linux, which only starts through Swirl's guard (tools/js/qjs)"), [app])


def curl_for_ios(bill):
    """libcurl and OpenSSL, built from source by Scripts/build-curl.sh into the iPhone and iPad app, for FTP."""
    script = read(ROOT / "Scripts/build-curl.sh") or ""
    for name, version, digest, address in [
        ("curl", setting(script, "CURL"), setting(script, "CURL_SHA"), "https://curl.se/download/curl-{v}.tar.xz"),
        ("openssl", setting(script, "OPENSSL"), setting(script, "OPENSSL_SHA"),
         "https://github.com/openssl/openssl/releases/download/openssl-{v}/openssl-{v}.tar.gz"),
    ]:
        if not version:
            continue
        bill.add(component(
            f"library:{name}-ios", "library", name, version, licence=licences(KNOWN[name]), purl=f"pkg:generic/{name}@{version}",
            hashes=[("SHA-256", digest)], url=address.format(v=version),
            description="Built from source by Scripts/build-curl.sh"), [IOS])


def android_toolchain(bill):
    setup = read(ROOT / "Scripts/setup-android-build.sh") or ""
    bridge = read(ROOT / "Android/Bridge/build.sh") or ""
    swift = setting(bridge, "SWIFT")
    if swift:
        bill.add(component(
            "tool:swift-sdk-android", "framework", "swift-sdk-android", swift, licence=licences(KNOWN["swift-sdk-android"]),
            purl=f"pkg:generic/swift-sdk-android@{swift}", hashes=[("SHA-256", setting(setup, "SWIFT_ANDROID"))],
            description="Swift's runtime and Foundation, which the engine's library brings along"), [ANDROID])
    ndk = setting(setup, "NDK")
    if ndk:
        bill.add(component(
            "tool:android-ndk", "framework", "android-ndk", ndk, licence=licences(KNOWN["android-ndk"]),
            purl=f"pkg:generic/android-ndk@{ndk}", hashes=[("SHA-1", setting(setup, "NDK_SHA1"))],
            url=f"https://dl.google.com/android/repository/android-ndk-{ndk}-darwin.zip", description="libc++, which the engine's library brings along"),
            [ANDROID])
    wrapper = read(ROOT / "Android/gradle/wrapper/gradle-wrapper.properties") or ""
    found = re.search(r"gradle-([\d.]+)-bin\.zip", wrapper)
    digest = re.search(r"^distributionSha256Sum=(\w+)", wrapper, re.M)
    if found:
        bill.add(component(
            "build:gradle", "application", "gradle", found.group(1), scope="excluded", licence=licences(KNOWN["gradle"]),
            purl=f"pkg:generic/gradle@{found.group(1)}", hashes=[("SHA-256", digest.group(1))] if digest else ()))


def build_tools(bill):
    """Python packages that run while the apps are made, and the actions of the workflows."""
    for path in sorted((ROOT / "Scripts/requirements").glob("*.txt")):
        for line in (read(path) or "").splitlines():
            found = re.match(r"^([A-Za-z0-9_.\-]+)==([^\s]+)\s+--hash=sha256:([0-9a-f]{64})", line.strip())
            if found:
                name, version, digest = found.groups()
                normal = re.sub(r"[-_.]+", "-", name.lower())
                bill.add(component(
                    f"build:pypi:{normal}", "library", normal, version, scope="excluded", licence=licences(KNOWN.get(normal)),
                    purl=f"pkg:pypi/{normal}@{version}", hashes=[("SHA-256", digest)], osv=("PyPI", normal)))
    for workflow in sorted((ROOT / ".github/workflows").glob("*.yml")):
        for found in re.finditer(r"uses:\s*([\w.\-]+/[\w.\-]+)(?:/[\w.\-/]+)?@([0-9a-f]{40})(?:\s*#\s*v?([\w.\-]+))?", read(workflow) or ""):
            action, commit, version = found.groups()
            bill.add(component(
                f"build:action:{action}@{commit}", "application", action, version or commit, scope="excluded",
                purl=f"pkg:githubactions/{action}@{version or commit}", hashes=[("SHA-1", commit)], commit=commit,
                vcs=f"https://github.com/{action}", osv=("GitHub Actions", action) if version else None))


def git(*arguments):
    try:
        return subprocess.run(["git", "-C", str(ROOT), *arguments], capture_output=True, text=True, timeout=30, check=True).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None


def collect_licences(runtime, cache, output):
    shipped = gradle_runtime(runtime)
    parts = shipped if shipped is not None else set(gradle_metadata())
    found = {}
    for group, name, version in sorted(parts):
        named = pom_licences(cache, group, name, version)
        if named:
            found[f"{group}:{name}:{version}"] = named
    Path(output).write_text(json.dumps(found, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    print(f"Licences of {len(found)} of {len(parts)} parts: {output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", help="where the SBOM goes")
    parser.add_argument("--version", help="Swirl's version, such as 0.31 (otherwise Scripts/version.sh's)")
    parser.add_argument("--file", action="append", default=[], help="a published file, listed with its checksum")
    parser.add_argument("--gradle-runtime", help="what Gradle's dependencies task says of releaseRuntimeClasspath")
    parser.add_argument("--gradle-licences", help="what --write-gradle-licences collected")
    parser.add_argument("--gradle-cache", default=str(Path.home() / ".gradle/caches/modules-2/files-2.1"))
    parser.add_argument("--write-gradle-licences", metavar="OUTPUT", help="only collects the licences of Gradle's parts from its cache")
    options = parser.parse_args()
    if options.write_gradle_licences:
        return collect_licences(options.gradle_runtime, options.gradle_cache, options.write_gradle_licences)
    if not options.output:
        parser.error("--output is needed")

    collected = {}
    if options.gradle_licences and read(options.gradle_licences):
        collected = {str(k): v for k, v in json.loads(read(options.gradle_licences)).items() if isinstance(v, list)}
    bill = Bill()
    swift_packages(bill)
    gradle_parts(bill, options.gradle_runtime, collected)
    media_tools(bill)
    server_tools(bill, options.file)
    curl_for_ios(bill)
    android_toolchain(bill)
    build_tools(bill)

    commit = os.environ.get("GITHUB_SHA") or git("rev-parse", "HEAD") or "unknown"
    version = options.version or git("describe", "--tags", "--abbrev=0") or "unknown"
    named = re.search(r'"UPDATE_GITHUB_REPOSITORY": "([^"]+)"', read(ROOT / "Swirl.xcodeproj/project.xcproj") or "")
    repository = os.environ.get("GITHUB_REPOSITORY") or (named.group(1) if named else "unknown/Swirl")
    for path in options.file:
        file = Path(path)
        app = next((ref for ref, (_, ending) in APPS.items() if file.name.endswith(ending)), None)
        if app is None:
            sys.exit(f"error: {file.name} isn't one of the apps")
        title, _ = APPS[app]
        bill.add(component(
            app, "application", title, version, hashes=[("SHA-256", sha256(file))],
            url=f"https://github.com/{repository}/releases/download/v{version}/{file.name}", description=file.name))
    # An app that wasn't given still says what it's made of.
    for app, (title, _) in APPS.items():
        if app not in bill.components:
            bill.add(component(app, "application", title, version))

    epoch = os.environ.get("SOURCE_DATE_EPOCH")
    moment = datetime.fromtimestamp(int(epoch), timezone.utc) if epoch and epoch.isdigit() else datetime.now(timezone.utc)
    components = [bill.components[ref] for ref in sorted(bill.components)]
    apps = [ref for ref in APPS]
    dependencies = [{"ref": "swirl", "dependsOn": apps}]
    dependencies += [{"ref": app, "dependsOn": sorted(bill.inside[app])} for app in apps]
    document = {
        "bomFormat": "CycloneDX",
        "specVersion": "1.6",
        "serialNumber": f"urn:uuid:{uuid.uuid5(uuid.NAMESPACE_URL, f'https://github.com/{repository}/sbom/{version}/{commit}')}",
        "version": 1,
        "metadata": {
            "timestamp": moment.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "tools": {"components": [{"type": "application", "name": "make-sbom.py", "description": "Scripts/make-sbom.py in Swirl"}]},
            "component": {
                "bom-ref": "swirl", "type": "application", "name": "Swirl", "version": version,
                "externalReferences": [{"type": "vcs", "url": f"https://github.com/{repository}"}],
                "properties": [{"name": "swirl:commit", "value": commit}],
            },
        },
        "components": components,
        "dependencies": dependencies,
    }
    Path(options.output).write_text(json.dumps(document, indent=1, sort_keys=True, ensure_ascii=False) + "\n", encoding="utf-8")
    shipped = sum(1 for item in components if item["scope"] == "required")
    print(f"✓ {options.output}: {len(components)} parts, {shipped} of them in the apps")


if __name__ == "__main__":
    main()
