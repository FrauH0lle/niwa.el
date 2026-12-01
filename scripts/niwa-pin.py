#!/usr/bin/env python3
"""Pin authorized canonical paths without following symlinks.

niwa authorizes a file tool on a canonical path, then opens it.  A
concurrent confined process can replace a directory on that path with a
symlink between the two, so an ordinary open would follow it into a
protected tree.  This helper walks each requested path from the root with
openat(O_PATH | O_NOFOLLOW), refuses any symlink component, and keeps the
descriptor open.  Emacs then opens or writes through /proc/PID/fd/N, which
names the pinned inode whatever happens to the path afterwards.

Protocol: one JSON object per line on stdin, one answer per line on stdout.
  {"id": I, "op": "file", "path": P}                    pin an existing file
  {"id": I, "op": "write", "path": P, "mode": M, "data": B64, "keep_link": K}
                                                        atomically replace P;
                                                        K refuses a link at P
  {"id": I, "op": "unlink", "path": P, "keep_link": K}  remove P; K refuses a link
  {"id": I, "op": "rmdir", "path": P, "dev": D, "ino": N}
                                                        remove empty directory P
                                                        if it is still (D, N)
  {"id": I, "op": "release", "pin": N}                  close pin N
Writes never reopen anything by name: the directory is walked (creating
missing components with mkdirat), a temporary file is created there with
O_CREAT|O_EXCL|O_NOFOLLOW, written and fchmodded through its descriptor and
renamed over the target within the directory descriptor.
Answers are {"id": I, "ok": true, "pin": N, "path": "/proc/PID/fd/N"},
{"id": I, "ok": true, "created": [[DIR, DEV, INO], ...]} for a write (the
directories it made, outermost first), {"id": I, "ok": true, "removed": B}
for an rmdir, or {"id": I, "ok": false, "error": TEXT}.  The helper exits
when stdin closes.
"""

import base64
import errno
import json
import os
import re
import secrets
import shutil
import stat
import sys
from contextlib import ExitStack

FLAGS = os.O_PATH | os.O_NOFOLLOW | os.O_CLOEXEC


class Refused(Exception):
    """A path the helper will not pin."""


def components(path):
    """Return PATH's components, refusing a non-canonical spelling."""
    if not isinstance(path, str) or not path.startswith("/"):
        raise Refused("path is not absolute")
    parts = [part for part in path.split("/") if part]
    if any(part in (".", "..") for part in parts):
        raise Refused("path is not canonical")
    return parts


def step(parent, name, shown):
    """Open NAME below PARENT without following it; refuse a symlink."""
    child = os.open(name, FLAGS, dir_fd=parent)
    if stat.S_ISLNK(os.fstat(child).st_mode):
        os.close(child)
        raise Refused(f"symlink in authorized path: {shown}")
    return child


def walk(path, directory=False, create=None):
    """Return a descriptor for PATH reached without symlinks.
    With a CREATE list, make missing components and append each one this
    call made as [PATH, DEV, INO]; a component another writer made is not ours."""
    parts = components(path)
    fd = os.open("/", FLAGS | os.O_DIRECTORY)
    try:
        for index, name in enumerate(parts):
            shown = "/" + "/".join(parts[:index + 1])
            made = False
            try:
                child = step(fd, name, shown)
            except FileNotFoundError:
                if create is None:
                    raise Refused(f"no such file: {shown}") from None
                try:
                    os.mkdir(name, 0o777, dir_fd=fd)
                    made = True
                except FileExistsError:
                    pass
                child = step(fd, name, shown)
            if made:
                info = os.fstat(child)
                create.append([shown, info.st_dev, info.st_ino])
            last = index == len(parts) - 1
            if (not last or directory) and not stat.S_ISDIR(os.fstat(child).st_mode):
                os.close(child)
                raise Refused(f"not a directory: {shown}")
            os.close(fd)
            fd = child
        return fd
    except BaseException:
        os.close(fd)
        raise


def split(path):
    """Return PATH's parent and final component."""
    parts = components(path)
    if not parts:
        raise Refused("path names the root")
    return "/" + "/".join(parts[:-1]), parts[-1]


def refuse_link(directory, name, path):
    """Refuse when NAME in the pinned DIRECTORY is a symlink."""
    # shortcut: a link planted between this check and the caller's rename or
    # unlink is still replaced or removed (never followed); renameat2 would close it.
    try:
        present = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(present.st_mode):
        raise Refused(f"symlink in authorized path: {path}")


def rmdir(path, dev, ino):
    """Remove PATH relative to its pinned parent if it is the empty directory
    (DEV, INO).  Return whether it is gone; a non-empty one is left.  Refuse
    when its identity cannot be established.  POSIX cannot remove by
    identity, so an empty directory swapped in at the same name between the
    check and the removal could be removed instead; a non-empty one never."""
    parent, name = split(path)
    directory = walk(parent, directory=True)
    try:
        try:
            info = os.stat(name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            return True
        if not stat.S_ISDIR(info.st_mode) or (info.st_dev, info.st_ino) != (dev, ino):
            raise Refused(f"directory was replaced: {path}")
        try:
            # shortcut: an empty directory swapped in between the stat above
            # and this rmdir is removed instead; no POSIX call removes by identity.
            os.rmdir(name, dir_fd=directory)
        except OSError as error:
            if error.errno in (errno.ENOTEMPTY, errno.EEXIST):
                return False
            raise
        return True
    finally:
        os.close(directory)


def write(path, mode, data, keep_link=False):
    """Atomically replace PATH with DATA at MODE through descriptors only.
    KEEP_LINK refuses to replace a symlink at PATH.  Return the directories
    created on the way.  A failed write removes them again and re-raises its
    own error, carrying any it could not remove as `left'."""
    parent, name = split(path)
    if not isinstance(mode, int) or not 0 <= mode <= 0o7777:
        raise Refused("invalid mode")
    created = []
    try:
        place(parent, name, path, mode, data, keep_link, created)
    except BaseException:
        left = []
        for entry in reversed(created):
            try:
                if not rmdir(*entry):
                    left.append(entry[0])
            except (Refused, OSError):
                left.append(entry[0])
        if left:
            error = sys.exc_info()[1]
            error.left = left
        raise
    return created


def place(parent, name, path, mode, data, keep_link, created):
    """Write DATA into a temporary file under PARENT and rename it to NAME."""
    directory = walk(parent, directory=True, create=created)
    try:
        temporary = None
        for _ in range(16):
            candidate = ".niwa-write-" + secrets.token_hex(8)
            try:
                fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                             | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=directory)
            except FileExistsError:
                continue
            temporary = candidate
            break
        if temporary is None:
            raise Refused("could not create a temporary file")
        try:
            with os.fdopen(fd, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fchmod(stream.fileno(), mode)
                written = os.fstat(stream.fileno())
            if keep_link:
                refuse_link(directory, name, path)
            os.rename(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
            temporary = None
            # A swap of the temporary name can only move the attacker's own
            # entry into place, never redirect these bytes; report it.
            placed = os.stat(name, dir_fd=directory, follow_symlinks=False)
            if (placed.st_dev, placed.st_ino) != (written.st_dev, written.st_ino):
                raise Refused(f"written file was replaced: {path}")
        finally:
            if temporary is not None:
                try:
                    os.unlink(temporary, dir_fd=directory)
                except OSError:
                    pass
    finally:
        os.close(directory)


def unlink(path, keep_link=False):
    """Remove PATH's final entry without following any symlink.
    KEEP_LINK refuses to remove a symlink at PATH."""
    parent, name = split(path)
    directory = walk(parent, directory=True)
    try:
        if keep_link:
            refuse_link(directory, name, path)
        os.unlink(name, dir_fd=directory)
    finally:
        os.close(directory)


def proposal_snapshot(checkout, destination, git_id, objects_id, mode):
    """Copy only Git data from a host-recorded checkout into a trusted scratch repo."""
    def directory(parent, name):
        return os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)

    def opened(stack, descriptor):
        stack.callback(os.close, descriptor)
        return descriptor

    def copy(parent, name, target, optional=False, limit=None):
        try:
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        except FileNotFoundError:
            if optional:
                return False
            raise
        with os.fdopen(fd, "rb") as source:
            before = os.fstat(fd)
            if (not stat.S_ISREG(before.st_mode) or before.st_nlink != 1
                    or (limit is not None and before.st_size > limit)):
                raise Refused("not a private Git file")
            with open(target, "wb") as output:
                if limit is None:
                    shutil.copyfileobj(source, output)
                else:
                    output.write(source.read(limit + 1))
            after = os.fstat(fd)
            if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                    after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                raise Refused("Git file changed during import")
        return True

    with ExitStack() as stack:
        git = opened(stack, walk(os.path.join(checkout, ".git"), directory=True))
        objects = opened(stack, directory(git, "objects"))
        for descriptor, expected in ((git, git_id), (objects, objects_id)):
            info = os.fstat(descriptor)
            if f"{info.st_ino}:{info.st_dev}" != expected:
                raise Refused("private Git directory changed")
        try:
            os.stat("commondir", dir_fd=git, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise Refused("private Git directory cannot have a commondir")

        head = os.path.join(destination, "HEAD")
        copy(git, "HEAD", head, limit=4096)
        with open(head, "rb") as stream:
            ref = stream.read().rstrip(b"\r\n")
        if ref.startswith(b"ref: "):
            ref = os.fsdecode(ref[5:])
            names = ref.split("/")
            if names[:2] != ["refs", "heads"] or len(names) < 3 or any(
                    name in ("", ".", "..") for name in names):
                raise Refused("invalid private HEAD ref")
            target = os.path.join(destination, ref)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with ExitStack() as parents:
                parent = git
                try:
                    for name in names[:-1]:
                        parent = opened(parents, directory(parent, name))
                except FileNotFoundError:
                    parent = None
                if parent is None or not copy(parent, names[-1], target, True, 4096):
                    copy(git, "packed-refs", os.path.join(destination, "packed-refs"), limit=8 << 20)
        if mode == "index":
            copy(git, "index", os.path.join(destination, "index"), True, 8 << 20)
        elif mode == "objects":
            for name in os.listdir(objects):
                if name != "pack" and not re.fullmatch(r"[0-9a-f]{2}", name):
                    continue
                with ExitStack() as files:
                    source = opened(files, directory(objects, name))
                    target = os.path.join(destination, "objects", name)
                    os.makedirs(target, exist_ok=True)
                    pattern = r"pack-[0-9a-f]{40}\.(?:pack|idx)" if name == "pack" else r"[0-9a-f]{38}"
                    for entry in os.listdir(source):
                        if re.fullmatch(pattern, entry):
                            copy(source, entry, os.path.join(target, entry))


def answer(request, pins):
    """Return the answer object for REQUEST."""
    op = request.get("op")
    if op == "release":
        fd = pins.pop(request.get("pin"), None)
        if fd is not None:
            os.close(fd)
        return {"ok": True}
    if op == "write":
        data = request.get("data")
        if not isinstance(data, str):
            raise Refused("missing data")
        return {"ok": True,
                "created": write(request.get("path"), request.get("mode"),
                                 base64.b64decode(data, validate=True),
                                 request.get("keep_link") is True)}
    if op == "unlink":
        unlink(request.get("path"), request.get("keep_link") is True)
        return {"ok": True}
    if op == "rmdir":
        dev, ino = request.get("dev"), request.get("ino")
        if not isinstance(dev, int) or not isinstance(ino, int):
            raise Refused("invalid directory identity")
        return {"ok": True, "removed": rmdir(request.get("path"), dev, ino)}
    if op != "file":
        raise Refused("unknown operation")
    fd = walk(request.get("path"))
    pins[fd] = fd
    return {"ok": True, "pin": fd, "path": f"/proc/{os.getpid()}/fd/{fd}"}


def main():
    pins = {}
    for line in sys.stdin:
        request = {}
        try:
            request = json.loads(line)
            reply = answer(request, pins)
        except (Refused, OSError, ValueError) as error:
            text = str(error) if isinstance(error, Refused) else (
                f"{type(error).__name__}: {error.strerror or error}"
                if isinstance(error, OSError) else "malformed request")
            reply = {"ok": False, "error": text}
            if getattr(error, "left", None):
                reply["left"] = error.left
        reply["id"] = request.get("id") if isinstance(request, dict) else None
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    if len(sys.argv) == 7 and sys.argv[1] == "--proposal-snapshot":
        try:
            proposal_snapshot(*sys.argv[2:])
        except (Refused, OSError, ValueError):
            sys.exit(1)
    else:
        main()
