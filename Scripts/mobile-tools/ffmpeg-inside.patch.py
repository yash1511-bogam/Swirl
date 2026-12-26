"""Lets ffmpeg's command line run inside an app, again and again. Usage: ffmpeg-inside.patch.py <platform> <source>

iOS apps can't start programs, so there `main` becomes a function in a library of its own: see ffmpeg-inside.c. What it
prints goes to files it's given, and it leaves the app's signals and terminal alone. build-ffmpeg.sh runs this on
FFmpeg's sources. Android isn't changed.
"""
import pathlib
import re
import shutil
import sys

platform, source = sys.argv[1], pathlib.Path(sys.argv[2])
if platform == "android":
    sys.exit()

here, tools = pathlib.Path(__file__).parent, source / "fftools"
main = tools / "ffmpeg.c"
text = main.read_text()


def replace(pattern, by, count=1):
    global text
    text, found = re.subn(pattern, by, text, flags=re.M)
    assert found == count, f"{pattern}: found {found} times"


replace(r"^int main\(int argc, char \*\*argv\)", "int swirl_ffmpeg_main(int argc, char **argv)")
replace(r"^void term_init\(void\)\n\{", "void term_init(void)\n{\n    return;")
replace(r"^static void term_exit_sigsafe\(void\)\n\{", "static void term_exit_sigsafe(void)\n{\n    return;")
text += """
/* As if somebody had pressed Control-C: it finishes the file it's making. */
void swirl_ffmpeg_stop(void);
void swirl_ffmpeg_stop(void)
{
    received_sigterm = SIGTERM;
    received_nb_signals++;
}
"""
main.write_text(text)
shutil.copy(here / "ffmpeg-inside.h", tools)

# Every part of the command line prints through these.
for file in tools.rglob("*.c"):
    content = file.read_text()
    includes = [m.end() for m in re.finditer(r"^#include .*$", content, flags=re.M)]
    if includes and file.name not in ("ffprobe.c", "ffplay.c"):
        at = includes[-1]
        # After an #endif, if the last one is conditional.
        rest = content[at:]
        depth = content[:at].count("\n#if") + content.startswith("#if") - content[:at].count("\n#endif")
        while depth > 0:
            end = re.search(r"^#endif.*$", rest, flags=re.M)
            at += end.end()
            rest = content[at:]
            depth -= 1
        file.write_text(content[:at] + '\n#include "fftools/ffmpeg-inside.h"' + rest)
