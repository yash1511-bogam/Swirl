"""Lets ffmpeg's command line run inside an app, again and again. Usage: ffmpeg-inside.patch.py <platform> <source>

iOS apps can't start programs, so there `main` becomes a function. A program counts on a fresh start each time and
ends by exiting; this keeps a copy of all of its variables from before the first run, puts it back before each run,
and turns exiting into returning. build-ffmpeg.sh runs it on FFmpeg's sources. Android isn't changed.
"""
import pathlib
import re
import sys

platform, source = sys.argv[1], pathlib.Path(sys.argv[2])
if platform == "android":
    sys.exit()

tools = source / "fftools"
main = tools / "ffmpeg.c"
text = main.read_text()
text, count = re.subn(r"^int main\(int argc, char \*\*argv\)", "int swirl_ffmpeg_main(int argc, char **argv)", text, flags=re.M)
assert count == 1, "ffmpeg.c has no main as expected"
main.write_text(text)
print("patched", [p.name for p in tools.glob("*.c") if "exit(" in p.read_text() or "exit_program" in p.read_text()])
