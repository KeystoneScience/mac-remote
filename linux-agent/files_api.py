"""File exchange for the authenticated Mac Remote phone, confined to one folder."""
import base64
import binascii
from contextlib import contextmanager
import errno
import os
from pathlib import Path
import secrets
import stat
import unicodedata

ROOT = Path.home() / "MacRemote Files"
MAX_BYTES = 8 * 1024 * 1024
MAX_ENTRIES = 500
MAX_DEPTH = 32
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
PRIVATE_NAMES = {"authorized_keys", "known_hosts", "id_rsa", "id_dsa", "id_ed25519",
                 "id_ecdsa", "credentials", "credentials.json", "token", "secrets.json"}
PRIVATE_SUFFIXES = (".key", ".pem", ".p12", ".pfx", ".kdbx", ".env", ".keychain-db")


def permitted(name):
    return (isinstance(name, str) and name and not name.startswith(".")
            and "/" not in name and "\\" not in name and name.strip()
            and name.casefold() not in PRIVATE_NAMES
            and not name.casefold().endswith(PRIVATE_SUFFIXES)
            and all(unicodedata.category(c) not in ("Cc", "Cf", "Cs") for c in name)
            and len(name.encode()) <= 255)


def check_name(name):
    if not permitted(name):
        raise ValueError("Choose a visible file or folder with a valid name.")


@contextmanager
def folder(components):
    if not isinstance(components, list) or len(components) > MAX_DEPTH:
        raise ValueError("Choose a folder inside MacRemote Files.")
    for name in components:
        check_name(name)

    ROOT.mkdir(mode=0o700, exist_ok=True)
    # Pin each parent before resolving its child. Never re-open a joined path.
    fd = os.open(ROOT, DIR_FLAGS)
    try:
        root = os.fstat(fd)
        if root.st_uid != os.getuid() or root.st_mode & 0o022:
            raise ValueError("MacRemote Files must belong to you and be writable only by you.")
        for name in components:
            child = os.open(name, DIR_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = child
            info = os.fstat(fd)
            if info.st_dev != root.st_dev or info.st_uid != root.st_uid or info.st_mode & 0o022:
                raise ValueError("That folder is unavailable.")
        yield fd
    finally:
        os.close(fd)


def available(info, parent):
    if info.st_uid != os.getuid() or info.st_dev != parent.st_dev:
        return False
    if stat.S_ISDIR(info.st_mode):
        return not info.st_mode & 0o022
    return stat.S_ISREG(info.st_mode) and info.st_nlink == 1


def listing(fd):
    entries = []
    parent = os.fstat(fd)
    truncated = False
    with os.scandir(fd) as files:
        for item in files:
            if not permitted(item.name):
                continue
            try:
                info = item.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            if not available(info, parent):
                continue
            if len(entries) >= MAX_ENTRIES:
                truncated = True
                break
            entries.append(dict(name=item.name, directory=stat.S_ISDIR(info.st_mode),
                                size=info.st_size, modified=info.st_mtime))
    entries.sort(key=lambda item: (not item["directory"], item["name"].casefold()))
    return dict(entries=entries, truncated=truncated)


def download(fd, name):
    parent = os.fstat(fd)
    info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    if not stat.S_ISREG(info.st_mode) or not available(info, parent):
        raise ValueError("That file is unavailable.")
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
    with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as source:
        current = os.fstat(source.fileno())
        if not available(current, parent) or not os.path.samestat(info, current):
            raise ValueError("That file changed. Refresh and try again.")
        if current.st_size > MAX_BYTES:
            raise ValueError("Files must be 8 MiB or smaller.")
        data = source.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES:
            raise ValueError("Files must be 8 MiB or smaller.")
        return {"data": base64.b64encode(data).decode("ascii")}


def upload(fd, name, encoded):
    if not isinstance(encoded, str) or len(encoded) > 4 * ((MAX_BYTES + 2) // 3):
        raise ValueError("Files must be 8 MiB or smaller.")
    try:
        data = base64.b64decode(encoded, altchars=b"-_", validate=True)
    except (binascii.Error, ValueError):
        raise ValueError("The upload was incomplete.") from None
    if len(data) > MAX_BYTES:
        raise ValueError("Files must be 8 MiB or smaller.")

    # Publish a complete file without replacing even a dangling symlink.
    temp = ".upload-" + secrets.token_hex(16)
    out = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=fd)
    try:
        with os.fdopen(out, "wb") as destination:
            destination.write(data)
        os.link(temp, name, src_dir_fd=fd, dst_dir_fd=fd, follow_symlinks=False)
    finally:
        os.unlink(temp, dir_fd=fd)
    return {"ok": True}


def handle(method, path, query, body):
    if method != "POST" or path not in ("/linux/files/list", "/linux/files/download",
                                       "/linux/files/upload", "/linux/files/mkdir"):
        return None
    if not isinstance(body, dict):
        raise ValueError("Invalid file request.")
    try:
        with folder(body.get("path", [])) as fd:
            if path == "/linux/files/list":
                return listing(fd)
            name = body.get("name")
            check_name(name)
            if path == "/linux/files/download":
                return download(fd, name)
            if path == "/linux/files/mkdir":
                if len(body.get("path", [])) >= MAX_DEPTH:
                    raise ValueError("This folder is nested too deeply.")
                os.mkdir(name, mode=0o700, dir_fd=fd)
                return {"ok": True}
            return upload(fd, name, body.get("data"))
    except FileExistsError:
        raise ValueError("That name is already in use. Choose a different name.") from None
    except OSError as error:
        if error.errno in (errno.ENOSPC, errno.EDQUOT):
            raise ValueError("The computer has insufficient free space.") from None
        raise ValueError("The file or folder is unavailable. Refresh and try again.") from None
