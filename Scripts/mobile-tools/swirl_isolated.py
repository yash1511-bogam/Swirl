"""yt-dlp in the process that Android isolates for it (ToolService.kt, started by Scripts/mobile-tools/ytdlp-sandbox.c).

That process has a user of its own: it can't open any of the app's files, and it can't make connections. What yt-dlp needs
of either it asks the program that started it for, over the socket in SWIRL_BROKER, and that program checks every request
again: files in the run's own folder, the download's folder and the cache, and the one lookup it reads; connections to
Swirl's relay and nowhere else; and FFmpeg and QuickJS, which it starts in their own sandboxes. This replaces the few calls
of Python's that reach files, connections and programs, before yt-dlp is imported (launcher.c). The device's certificates
and a newer yt-dlp come already open, only for reading (SWIRL_CA, SWIRL_MODULES).

The requests: a letter, the length of what follows, and that. Each answer is an error number (0 for none), a length and that,
with the descriptors it hands over.
"""
import builtins
import errno
import importlib.abc
import importlib.resources.abc
import importlib.util
import io
import os
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import threading
import zipfile

_channel = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0, int(os.environ.pop("SWIRL_BROKER")))
# One request at a time: yt-dlp's threads share the channel, and each program it starts gets one of its own.
_lock = threading.Lock()
_WRITABLE = tuple(os.path.normpath(path) for path in map(os.environ.get, ("SWIRL_SCRATCH", "SWIRL_FOLDER", "SWIRL_CACHE")) if path)
_READ = os.path.normpath(os.environ["SWIRL_READ"]) if os.environ.get("SWIRL_READ") else None
_BROKEN = "Swirl's sandbox for yt-dlp stopped answering"


def _rest(data, size):
    while len(data) < size:
        more = _channel.recv(min(size - len(data), 1 << 16))
        if not more:
            raise OSError(errno.EPIPE, _BROKEN)
        data += more
    return data


def _ask(letter, payload=b"", name=None):
    with _lock:
        _channel.sendall(letter + struct.pack(">I", len(payload)) + payload)
        data, ancillary, _, _ = _channel.recvmsg(5, socket.CMSG_SPACE(4 * 4), socket.MSG_CMSG_CLOEXEC)
        if not data:
            raise OSError(errno.EPIPE, _BROKEN)
        handed = []
        for level, kind, value in ancillary:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                handed += struct.unpack(f"{len(value) // 4}i", value[: len(value) - len(value) % 4])
        data = _rest(data, 5)
        code, length = data[0], struct.unpack(">I", data[1:5])[0]
        body = _rest(b"", length)
    if code:
        for fd in handed:
            os.close(fd)
        raise OSError(code, os.strerror(code), name)
    return body, handed


def _ours(path):
    """The path the sandbox answers for, normalized, or None: one in its folders, or the lookup."""
    if path is None or isinstance(path, int):
        return None
    try:
        path = os.fspath(path)
    except TypeError:
        return None
    if isinstance(path, bytes):
        path = os.fsdecode(path)
    if not path.startswith("/"):
        return None
    path = os.path.normpath(path)
    if path == _READ or any(path == root or path.startswith(root + "/") for root in _WRITABLE):
        return path
    return None


def _one(handed, name):
    if len(handed) != 1:
        for fd in handed:
            os.close(fd)
        raise OSError(errno.EIO, _BROKEN, name)
    return handed[0]


# Files.

_real = {name: getattr(os, name) for name in ("open", "stat", "lstat", "access", "mkdir", "remove", "rmdir", "rename", "replace", "listdir", "scandir", "utime")}
_real_open = io.open
_real_rmtree = shutil.rmtree


def _open_descriptor(path, flags, mode, name):
    _, handed = _ask(b"o", struct.pack(">II", flags & 0xFFFFFFFF, mode & 0o7777) + os.fsencode(path), name)
    return _one(handed, name)


def _flags(mode):
    both = "+" in mode
    if "r" in mode:
        return os.O_RDWR if both else os.O_RDONLY
    kind = os.O_RDWR if both else os.O_WRONLY
    if "w" in mode:
        return kind | os.O_CREAT | os.O_TRUNC
    if "a" in mode:
        return kind | os.O_CREAT | os.O_APPEND
    if "x" in mode:
        return kind | os.O_CREAT | os.O_EXCL
    raise ValueError(f"invalid mode: {mode!r}")


def _os_open(path, flags, mode=0o777, *, dir_fd=None):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        return _real["open"](path, flags, mode, dir_fd=dir_fd)
    return _open_descriptor(ours, flags, mode, path)


def _open(file, mode="r", buffering=-1, encoding=None, errors=None, newline=None, closefd=True, opener=None):
    ours = _ours(file) if opener is None else None
    if ours is None:
        return _real_open(file, mode, buffering, encoding, errors, newline, closefd, opener)
    fd = _open_descriptor(ours, _flags(mode), 0o666, file)
    try:
        result = _real_open(fd, mode, buffering, encoding, errors, newline, True)
    except BaseException:
        os.close(fd)
        raise
    # Its name, as the file would have had, for yt-dlp's messages.
    buffered = getattr(result, "buffer", result)
    try:
        getattr(buffered, "raw", buffered).name = os.fspath(file)
    except (AttributeError, TypeError):
        pass
    return result


def _stat_of(path, name):
    body, _ = _ask(b"s", os.fsencode(path), name)
    mode, inode, device, links, user, group, size, accessed, modified, changed = struct.unpack(">7Q3q", body)
    return os.stat_result(
        (mode, inode, device, links, user, group, size, accessed // 10**9, modified // 10**9, changed // 10**9,
         accessed / 1e9, modified / 1e9, changed / 1e9, accessed, modified, changed))


def _os_stat(path, *, dir_fd=None, follow_symlinks=True):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        return _real["stat"](path, dir_fd=dir_fd, follow_symlinks=follow_symlinks)
    return _stat_of(ours, path)


def _os_lstat(path, *, dir_fd=None):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        return _real["lstat"](path, dir_fd=dir_fd)
    return _stat_of(ours, path)


def _os_access(path, mode, *, dir_fd=None, effective_ids=False, follow_symlinks=True):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        return _real["access"](path, mode, dir_fd=dir_fd, effective_ids=effective_ids, follow_symlinks=follow_symlinks)
    try:
        _stat_of(ours, path)
    except OSError:
        return False
    # Nothing there is a program, and the lookup is only read.
    return not mode & os.X_OK and (not mode & os.W_OK or ours != _READ)


def _os_mkdir(path, mode=0o777, *, dir_fd=None):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        return _real["mkdir"](path, mode, dir_fd=dir_fd)
    _ask(b"m", struct.pack(">I", mode & 0o7777) + os.fsencode(ours), path)


def _os_remove(path, *, dir_fd=None):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        return _real["remove"](path, dir_fd=dir_fd)
    _ask(b"u", os.fsencode(ours), path)


def _os_rmdir(path, *, dir_fd=None):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        return _real["rmdir"](path, dir_fd=dir_fd)
    _ask(b"r", os.fsencode(ours), path)


def _moving(real):
    def move(src, dst, *, src_dir_fd=None, dst_dir_fd=None):
        given = src_dir_fd is None and dst_dir_fd is None
        first, second = (_ours(src), _ours(dst)) if given else (None, None)
        if first is None and second is None:
            return real(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)
        if first is None or second is None:
            raise OSError(errno.EXDEV, os.strerror(errno.EXDEV), src, None, dst)
        encoded = os.fsencode(first)
        _ask(b"n", struct.pack(">I", len(encoded)) + encoded + os.fsencode(second), src)
    return move


def _entries(path, name):
    body, _ = _ask(b"d", os.fsencode(path), name)
    found, at = [], 0
    while at + 3 <= len(body):
        kind, length = body[at], struct.unpack(">H", body[at + 1:at + 3])[0]
        found.append((body[at + 3:at + 3 + length], kind))
        at += 3 + length
    return found


def _os_listdir(path="."):
    ours = _ours(path)
    if ours is None:
        return _real["listdir"](path)
    names = [name for name, _ in _entries(ours, path)]
    return names if isinstance(path, bytes) else [os.fsdecode(name) for name in names]


class _Entry:
    """What os.scandir gives, for a folder the sandbox listed. The kind is the folder entry's (DT_DIR, DT_REG, DT_LNK)."""

    def __init__(self, folder, name, kind):
        self.name = name if isinstance(folder, bytes) else os.fsdecode(name)
        self.path = os.path.join(folder, self.name)
        self._kind = kind

    def is_dir(self, *, follow_symlinks=True):
        return self._kind == 4

    def is_file(self, *, follow_symlinks=True):
        return self._kind == 8

    def is_symlink(self):
        return self._kind == 10

    def is_junction(self):
        return False

    def stat(self, *, follow_symlinks=True):
        return _os_stat(self.path)

    def inode(self):
        return self.stat().st_ino

    def __fspath__(self):
        return self.path

    def __repr__(self):
        return f"<DirEntry {self.name!r}>"


class _Listing:
    def __init__(self, entries):
        self._entries = iter(entries)

    def __iter__(self):
        return self

    def __next__(self):
        return next(self._entries)

    def __enter__(self):
        return self

    def __exit__(self, *problem):
        self.close()

    def close(self):
        self._entries = iter(())


def _os_scandir(path="."):
    ours = _ours(path)
    if ours is None:
        return _real["scandir"](path)
    folder = os.fspath(path)
    return _Listing([_Entry(folder, name, kind) for name, kind in _entries(ours, path)])


def _os_utime(path, times=None, *, ns=None, dir_fd=None, follow_symlinks=True):
    ours = _ours(path) if dir_fd is None else None
    if ours is None:
        options = {"dir_fd": dir_fd, "follow_symlinks": follow_symlinks}
        if ns is not None:
            options["ns"] = ns
        return _real["utime"](path, times, **options)
    if ns is not None:
        accessed, modified = ns
    elif times is not None:
        accessed, modified = (int(value * 1e9) for value in times)
    else:
        accessed = modified = -1
    _ask(b"t", struct.pack(">qq", accessed, modified) + os.fsencode(ours), path)


def _remove_tree(path):
    for name, kind in _entries(path, path):
        inside = os.path.join(path, os.fsdecode(name))
        if kind == 4:
            _remove_tree(inside)
        else:
            _ask(b"u", os.fsencode(inside), inside)
    _ask(b"r", os.fsencode(path), path)


def _rmtree(path, *more, **options):
    ours = _ours(path) if options.get("dir_fd") is None else None
    if ours is None:
        return _real_rmtree(path, *more, **options)
    try:
        _remove_tree(ours)
    except OSError:
        if not (more[0] if more else options.get("ignore_errors", False)):
            raise


builtins.open = io.open = _open
os.open, os.stat, os.lstat, os.access, os.mkdir = _os_open, _os_stat, _os_lstat, _os_access, _os_mkdir
os.remove = os.unlink = _os_remove
os.rmdir, os.listdir, os.scandir, os.utime = _os_rmdir, _os_listdir, _os_scandir, _os_utime
os.rename, os.replace = _moving(_real["rename"]), _moving(_real["replace"])
shutil.rmtree = _rmtree


# Programs: FFmpeg and QuickJS run as stand-ins here, which hand their work to the sandbox over a channel of their own.

_real_popen = subprocess.Popen.__init__


def _popen(self, args, *more, **options):
    _, handed = _ask(b"h")
    channel = _one(handed, None)
    try:
        given = options.get("env")
        environment = dict(os.environ if given is None else given)
        environment["SWIRL_BROKER"] = str(channel)
        options["env"] = environment
        options["pass_fds"] = tuple(options.get("pass_fds", ())) + (channel,)
        _real_popen(self, args, *more, **options)
    finally:
        os.close(channel)


subprocess.Popen.__init__ = _popen


# Connections: only to the relay, which yt-dlp is told to use. A socket can't be made here, so a stand-in takes its place
# until it connects, and the connection the sandbox makes then takes the stand-in's number.

_real_socket = socket.socket.__init__
_real_connect = socket.socket.connect
_real_connect_ex = socket.socket.connect_ex
_real_getaddrinfo = socket.getaddrinfo


def _socket(self, family=-1, type=-1, proto=-1, fileno=None):
    if fileno is None and family in (-1, socket.AF_INET, socket.AF_INET6) and (type == -1 or type & 0xF == socket.SOCK_STREAM):
        stand_in, other = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        other.close()
        fileno = stand_in.detach()
        family = socket.AF_INET if family == -1 else family
        type = socket.SOCK_STREAM if type == -1 else type
        proto = 0 if proto == -1 else proto
    _real_socket(self, family, type, proto, fileno)


def _is_stand_in(sock):
    return sock.family in (socket.AF_INET, socket.AF_INET6) and sock.getsockopt(socket.SOL_SOCKET, socket.SO_DOMAIN) == socket.AF_UNIX


def _reach(sock, address):
    host, port = str(address[0]), int(address[1])
    _, handed = _ask(b"c", struct.pack(">H", port & 0xFFFF) + host.encode("ascii", "replace"), f"{host}:{port}")
    fd = _one(handed, host)
    timeout = sock.gettimeout()
    try:
        os.dup2(fd, sock.fileno(), inheritable=False)
    finally:
        os.close(fd)
    sock.settimeout(timeout)


def _connect(self, address):
    if not _is_stand_in(self):
        return _real_connect(self, address)
    _reach(self, address)


def _connect_ex(self, address):
    if not _is_stand_in(self):
        return _real_connect_ex(self, address)
    try:
        _reach(self, address)
    except OSError as error:
        return error.errno or errno.EIO
    return 0


def _getaddrinfo(host, port, family=0, type=0, proto=0, flags=0):
    # The relay's own address, without asking the system, which this process can't.
    if host in ("127.0.0.1", "localhost", b"127.0.0.1", b"localhost") and family in (0, socket.AF_INET):
        try:
            number = int(port or 0)
        except (TypeError, ValueError):
            number = None
        if number is not None:
            return [(socket.AF_INET, socket.SOCK_STREAM, socket.IPPROTO_TCP, "", ("127.0.0.1", number))]
    return _real_getaddrinfo(host, port, family, type, proto, flags)


socket.socket.__init__ = _socket
socket.socket.connect = _connect
socket.socket.connect_ex = _connect_ex
socket.getaddrinfo = _getaddrinfo


# Certificates: the device's, which the app collected, come already open. The file they're in can't be opened here.

_certificates = None
if os.environ.get("SWIRL_CA"):
    with os.fdopen(int(os.environ.pop("SWIRL_CA")), "rb") as file:
        _certificates = file.read(16 << 20).decode("ascii", "replace")
_real_verify = ssl.SSLContext.load_verify_locations


def _load_verify_locations(self, cafile=None, capath=None, cadata=None):
    if cadata is None and _certificates is not None:
        return _real_verify(self, cadata=_certificates)
    return _real_verify(self, cafile, capath, cadata)


def _set_default_verify_paths(self):
    if _certificates is not None:
        _real_verify(self, cadata=_certificates)


ssl.SSLContext.load_verify_locations = _load_verify_locations
ssl.SSLContext.set_default_verify_paths = _set_default_verify_paths


# A newer yt-dlp, as yt-dlp's own release has it (a zip of its code), open only for reading: it goes before the app's.

class _Resources(importlib.resources.abc.TraversableResources):
    def __init__(self, root):
        self._root = root

    def files(self):
        return self._root


class _Newer(importlib.abc.MetaPathFinder, importlib.abc.Loader):
    def __init__(self, fd):
        self._zip = zipfile.ZipFile(os.fdopen(fd, "rb"))
        self._names = set(self._zip.namelist())
        self._files = {}

    def find_spec(self, name, path=None, target=None):
        base = name.replace(".", "/")
        for file, is_package in ((base + "/__init__.py", True), (base + ".py", False)):
            if file in self._names:
                self._files[name] = file
                spec = importlib.util.spec_from_loader(name, self, origin="/newer-yt-dlp/" + file, is_package=is_package)
                spec.has_location = True
                return spec
        return None

    def create_module(self, spec):
        return None

    def exec_module(self, module):
        file = self._files[module.__name__]
        exec(compile(self._zip.read(file), "/newer-yt-dlp/" + file, "exec", dont_inherit=True), module.__dict__)

    def get_resource_reader(self, name):
        return _Resources(zipfile.Path(self._zip, name.replace(".", "/") + "/"))


if os.environ.get("SWIRL_MODULES"):
    # After the finder for Python's own modules in C, before the app's code.
    sys.meta_path.insert(1, _Newer(int(os.environ.pop("SWIRL_MODULES"))))
