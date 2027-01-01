"""Packs Python's own modules and yt-dlp into one zip of compiled code, for phones.

    python3.15 modules.py <Python's library folder> <yt-dlp> <version> <output> [more modules…]

Nothing in it is compressed: Python starts faster that way, and the app's download is compressed as a whole. Has to run
with the same version of Python (3.15) as the phones', because compiled code only works with its own.
"""
import importlib._bootstrap_external as bootstrap
import pathlib
import subprocess
import sys
import zipfile

library, ytdlp, version, output = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
wanted = (library / "importlib/util.py").exists() and library.name
assert wanted == f"python{sys.version_info[0]}.{sys.version_info[1]}", f"needs {wanted}, not {sys.version}"

# Parts that yt-dlp never touches. The fewer there are on a phone, the less a manipulated page has to work with, and the
# smaller the app is.
UNUSED = {
    "test", "idlelib", "tkinter", "turtledemo", "turtle.py", "ensurepip", "venv", "lib2to3", "pydoc_data", "pydoc.py", "unittest", "doctest.py",
    "pdb.py", "bdb.py", "sqlite3", "dbm", "curses", "wsgiref", "xmlrpc", "_pyrepl", "profile.py", "cProfile.py", "pstats.py", "profiling",
    "site-packages", "__pycache__", "lib-dynload", "config-3.15", "antigravity.py", "this.py", "mailbox.py", "imaplib.py", "smtplib.py", "poplib.py",
    "ftplib.py.old", "_pydecimal.py.old", "__phello__", "__hello__.py",
    # Tools for people who write Python, and formats yt-dlp doesn't read.
    "tomllib", "zipapp.py", "pickletools.py", "tabnanny.py", "pyclbr.py", "modulefinder.py", "trace.py", "timeit.py", "rlcompleter.py",
    "cmd.py", "code.py", "compileall.py", "py_compile.py", "tty.py", "pty.py", "sched.py", "wave.py", "graphlib.py",
    "statistics.py",
}


def compiled(source, name):
    code = compile(source, name, "exec", dont_inherit=True, optimize=1)
    # Never checked against a source file: there's none.
    return bootstrap._code_to_hash_pyc(code, b"\0" * 8, False)


with zipfile.ZipFile(output, "w", zipfile.ZIP_STORED) as out:
    def add(name, data):
        out.writestr(zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0)), data)

    for file in sorted(library.rglob("*.py")):
        name = file.relative_to(library)
        if name.parts[0] in UNUSED or "test" in name.parts[:-1] or "tests" in name.parts:
            continue
        add(f"{name.with_suffix('')}.pyc", compiled(file.read_bytes(), str(name)))
    with zipfile.ZipFile(ytdlp) as program:
        for name in sorted(program.namelist()):
            if name.endswith(".py") and name != "__main__.py":
                add(name[:-3] + ".pyc", compiled(program.read(name), name))
            elif not name.endswith((".py", "/")):
                add(name, program.read(name))
    for file in map(pathlib.Path, sys.argv[5:]):
        add(f"{file.stem}.pyc", compiled(file.read_bytes(), file.name))
    # Last, where the app looks for it.
    add("yt-dlp.version", version)

# With a newer Python or yt-dlp, something that's left out above can be needed after all, and then no video could be downloaded
# on any phone. So yt-dlp has to start from the finished file, without anything of this computer's Python but its compiled modules.
START = """
import sys
sys.path[:] = [sys.argv[1]] + [path for path in sys.path if path.endswith("lib-dynload")]
sys.path_importer_cache.clear()
import yt_dlp
yt_dlp.YoutubeDL({"quiet": True, "cachedir": False}).close()
from yt_dlp.extractor import gen_extractor_classes
assert sum(1 for _ in gen_extractor_classes()) > 1000
"""
try:
    subprocess.run([sys.executable, "-I", "-S", "-c", START, output], check=True)
except subprocess.CalledProcessError:
    pathlib.Path(output).unlink()
    sys.exit("error: yt-dlp doesn't start with these modules. Is something it needs among the UNUSED ones?")
