"""Runs yt-dlp inside the iOS app, where nothing can start another program. Several runs can happen at once, each on a
thread of its own with its own output. FFmpeg and the scripts from sites run inside the app too: `_swirl`, which is
inside.c, has them.
"""
import contextvars
import io
import ipaddress
import os
import re
import subprocess
import sys
import threading

import _swirl

current = contextvars.ContextVar("run")

# How FFmpeg tells a protocol from a file: letters, digits and "+-." up to a colon.
SCHEME = re.compile(rb"([A-Za-z0-9+.-]*):")


def on_this_device(url):
    """Whether an http or https address is this device, which needs no relay: by its number, or as localhost."""
    authority = re.split(rb"[/?#]", url.partition(b"://")[2], maxsplit=1)[0].rpartition(b"@")[2]
    host = authority[1:].partition(b"]")[0] if authority.startswith(b"[") else authority.partition(b":")[0]
    name = host.decode("ascii", "replace").lower()
    # Only the name itself: a stranger's "x.localhost" would be looked up by the system, past the relay.
    if name == "localhost":
        return True
    try:
        return ipaddress.ip_address(name).is_loopback
    except ValueError:
        return False


def through_relay(args, env):
    """FFmpeg runs inside the app, whose environment is everyone's and mustn't change, so the relay that yt-dlp hands it as
    http_proxy becomes an option of each input from the web. FFmpeg passes it on to the parts of HLS and DASH. An input
    that the relay can't carry, such as tcp: or tls:, is refused, and so is the web without the relay."""
    env = env or {}
    proxy = env.get("http_proxy") or env.get("HTTP_PROXY")
    proxy = os.fsencode(proxy) if isinstance(proxy, str) else proxy
    if proxy and not proxy.startswith(b"http://"):
        proxy = None
    result, index = list(args[:1]), 1
    while index < len(args):
        if args[index] != b"-i" or index + 1 == len(args):
            result.append(args[index])
            index += 1
            continue
        source = args[index + 1]
        match = SCHEME.match(source)
        scheme = match.group(1).lower() if match else b"file"
        if scheme in (b"http", b"https"):
            if not on_this_device(source):
                if not proxy:
                    raise PermissionError(13, "Video and audio only go out through Swirl's relay", os.fsdecode(source))
                result += [b"-http_proxy", proxy]
        elif scheme not in (b"file", b"pipe", b"data"):
            raise PermissionError(13, "Swirl's relay can't carry this", os.fsdecode(source))
        result += [b"-i", source]
        index += 2
    return result


class Run:
    def __init__(self, out, err):
        self.out_fd, self.err_fd = out, err
        self.out = io.TextIOWrapper(io.FileIO(out, "w", closefd=False), "utf-8", "replace", write_through=True)
        self.err = io.TextIOWrapper(io.FileIO(err, "w", closefd=False), "utf-8", "replace", write_through=True)


class Stream:
    """sys.stdout and sys.stderr, which lead to whichever run is asking."""

    def __init__(self, name, usual):
        self._name, self._usual = name, usual

    def __getattr__(self, name):
        run = current.get(None)
        return getattr(getattr(run, self._name) if run else self._usual, name)


sys.stdout, sys.stderr = Stream("out", io.StringIO()), Stream("err", io.StringIO())


class Inside:
    """What yt-dlp's Popen does instead of starting a program."""

    ffmpeg_version = None

    def start(self, args, *_, env=None, text=False, shell=False, stdin=None, stdout=None, stderr=None, encoding=None, errors=None,
              universal_newlines=None, **unused):
        self._child_created = False
        self.args, self.returncode, self.pid = args, None, 0
        self._Popen__text_mode = self._is_text = bool(text or encoding or errors or universal_newlines)
        self.stdin = open(os.devnull, "wb") if stdin == subprocess.PIPE else None
        run = current.get()
        self._over, self._job = threading.Event(), _swirl.job()

        def target(wanted, usual):
            if wanted == subprocess.PIPE:
                read, write = os.pipe()
                return open(read, "rb"), write
            if wanted in (None, subprocess.DEVNULL):
                return None, os.dup(usual) if wanted is None else os.open(os.devnull, os.O_WRONLY)
            return None, os.dup(wanted if isinstance(wanted, int) else wanted.fileno())

        self.stdout, out = target(stdout, run.out_fd)
        self.stderr, err = (None, os.dup(out)) if stderr == subprocess.STDOUT else target(stderr, run.err_fd)
        args = [os.fsencode(a) if not isinstance(a, bytes) else a for a in ([args] if isinstance(args, str) else args)]
        tool = os.path.basename(args[0])
        if tool not in (b"ffmpeg", b"qjs"):
            os.close(out)
            os.close(err)
            raise FileNotFoundError(2, "No such program", os.fsdecode(args[0]))
        if tool == b"ffmpeg":
            try:
                args = through_relay(args, env)
            except PermissionError:
                os.close(out)
                os.close(err)
                raise

        def work():
            try:
                self.returncode = _swirl.ffmpeg(self._job, args, out, err) if tool == b"ffmpeg" else _swirl.script(self._job, args, out, err)
            except BaseException:
                self.returncode = 1
            finally:
                os.close(out)
                os.close(err)
                self._over.set()

        # yt-dlp asks for the version with every run. The answer never changes, and FFmpeg may be busy for a while.
        if tool == b"ffmpeg" and args[1:] == [b"-bsfs"] and Inside.ffmpeg_version is not None:
            def work():
                with open(out, "wb") as file:
                    file.write(Inside.ffmpeg_version)
                os.close(err)
                self.returncode = 0
                self._over.set()
        threading.Thread(target=work, daemon=True).start()

    def poll(self):
        return self.returncode if self._over.is_set() else None

    def wait(self, timeout=None):
        # In short steps, so that being stopped is noticed.
        waited = 0.0
        while not self._over.wait(0.1):
            waited += 0.1
            if timeout is not None and waited >= timeout:
                raise subprocess.TimeoutExpired(self.args, timeout)
        return self.returncode

    def communicate(self, input=None, timeout=None):
        results = {}

        def read(name, file):
            with file:
                results[name] = file.read()

        readers = [threading.Thread(target=read, args=(n, f), daemon=True) for n, f in (("out", self.stdout), ("err", self.stderr)) if f]
        for reader in readers:
            reader.start()
        self.wait(timeout)
        for reader in readers:
            reader.join()

        def result(name):
            value = results.get(name)
            return value.decode("utf-8", "replace") if value is not None and self._is_text else value
        return result("out"), result("err")

    def kill(self, *, timeout=0):
        _swirl.cancel(self._job)
        if timeout != 0:
            self.wait(timeout)

    def stop(self, *_):
        _swirl.cancel(self._job)

    def enter(self):
        return self

    def leave(self, *_):
        for file in (self.stdout, self.stderr, self.stdin):
            if file:
                file.close()
        self.wait()

    def forget(self, *_):
        pass


def adopt(popen):
    for name, method in dict(
            __init__=Inside.start, poll=Inside.poll, wait=Inside.wait, communicate=Inside.communicate, kill=Inside.kill, terminate=Inside.stop,
            send_signal=Inside.stop, __enter__=Inside.enter, __exit__=Inside.leave, __del__=Inside.forget).items():
        setattr(popen, name, method)


loading, loaded = threading.Lock(), None


def program(newer):
    """yt-dlp, either the app's or a newer one that was fetched since."""
    global loaded
    with loading:
        if loaded != (newer or ""):
            for name in [n for n in sys.modules if n.partition(".")[0] in ("yt_dlp", "yt_dlp_ejs")]:
                del sys.modules[name]
            sys.path[:] = ([newer] if newer else []) + [p for p in sys.path if not p.endswith("/yt-dlp")]
            import yt_dlp
            from yt_dlp.utils import Popen
            adopt(Popen)
            loaded = newer or ""
            if Inside.ffmpeg_version is None:
                Inside.ffmpeg_version = Popen.run(["ffmpeg", "-bsfs"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)[0]
        return sys.modules["yt_dlp"]


def start(args, out, err):
    current.set(run := Run(out, err))
    try:
        newer = args.pop(1) if args[:1] == ["--modules"] else None
        if newer:
            args.pop(0)
        program(newer).main(args)
        code = 0
    except SystemExit as end:
        code = end.code
        if code is not None and not isinstance(code, int):
            print(code, file=run.err)
            code = 1
    except KeyboardInterrupt:
        code = 1
    except BaseException as error:
        print(f"ERROR: {type(error).__name__}: {error}", file=run.err)
        code = 1
    for stream in (run.out, run.err):
        try:
            stream.flush()
            stream.detach()
        except (OSError, ValueError):
            pass
    return code or 0


def main(args, out, err):
    return contextvars.Context().run(start, args, out, err)
