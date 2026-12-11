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
Write and unlink optionally take "expected": [SHA256, MODE],
[SHA256, MODE, DEV, INO] to check publication identity, or "absent".
A guarded mutation compares the displaced entry, then publishes without
replacing a newer one. A conflict returns "stale": true. Other refusals
that installed no result return "untouched": true. A retained displaced
entry is reported as "preserved": PATH. A write that no longer owns the
published name returns "replaced": true; it must not be rolled back.
Write with "existing_parent": true refuses to create any missing parent.
Writes never reopen anything by name: the directory is walked (creating
missing components with mkdirat), a temporary file is created there with
O_CREAT|O_EXCL|O_NOFOLLOW, written and fchmodded through its descriptor and
renamed over the target within the directory descriptor.
Answers are {"id": I, "ok": true, "pin": N, "path": "/proc/PID/fd/N"},
{"id": I, "ok": true, "identity": [DEV, INO], "created": [[DIR, DEV, INO], ...]}
for a write (the published inode and directories it made, outermost first),
{"id": I, "ok": true, "removed": B}
for an rmdir, or {"id": I, "ok": false, "error": TEXT}.  The helper exits
when stdin closes.
"""

import base64
import errno
import hashlib
import json
import os
import secrets
import stat
import sys
from contextlib import contextmanager

FLAGS = os.O_PATH | os.O_NOFOLLOW | os.O_CLOEXEC


class Refused(Exception):
    """A path the helper will not pin."""


class Stale(Refused):
    """The destination changed and no transaction result was installed."""


class Replaced(Refused):
    """The transaction no longer owns the published name."""


@contextmanager
def before_mutation():
    """Identify a refusal before even attempting to change the destination."""
    try:
        yield
    except (Refused, OSError, ValueError) as error:
        error.untouched = True
        raise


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


def assert_expected(directory, name, path, expected):
    """Refuse when the entry no longer matches the caller's before image."""
    stale = Stale(f"File changed before its transaction write: {path}")
    try:
        fd = os.open(name, FLAGS, dir_fd=directory)
    except FileNotFoundError:
        if expected == "absent":
            return
        raise stale from None
    try:
        before = os.fstat(fd)
        if (expected == "absent" or not stat.S_ISREG(before.st_mode)
                or stat.S_IMODE(before.st_mode) != expected[1]
                or (len(expected) == 4 and [before.st_dev, before.st_ino] != expected[2:])):
            raise stale
        digest = hashlib.sha256()
        with open(f"/proc/self/fd/{fd}", "rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != expected[0]:
            raise stale
        try:
            after = os.stat(name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            raise stale from None
        if any(getattr(before, key) != getattr(after, key) for key in
               ("st_dev", "st_ino", "st_mode", "st_size", "st_mtime_ns", "st_ctime_ns")):
            raise stale
    finally:
        os.close(fd)


def publish_guarded(directory, name, path, temporary):
    """Publish TEMPORARY as NAME without overwriting, or verify NAME is absent."""
    if temporary is None:
        assert_expected(directory, name, path, "absent")
    else:
        try:
            os.link(temporary, name, src_dir_fd=directory, dst_dir_fd=directory,
                    follow_symlinks=False)
        except FileExistsError:
            raise Stale(f"File changed before its transaction write: {path}") from None


def guarded_mutation(directory, name, path, expected, temporary=None):
    """Replace or delete NAME without discarding a competing pathname save."""
    if expected == "absent":
        with before_mutation():
            if temporary is not None:
                assert_expected(directory, name, path, expected)
            publish_guarded(directory, name, path, temporary)
        return

    sibling = ".niwa-displaced-" + secrets.token_hex(8)
    recovery = os.path.join(os.path.dirname(path), sibling, name)
    with before_mutation():
        os.mkdir(sibling, 0o700, dir_fd=directory)
    try:
        with before_mutation():
            backup = os.open(sibling, FLAGS | os.O_DIRECTORY, dir_fd=directory)
        try:
            with before_mutation():
                # The placeholder prevents rename from moving a substituted directory.
                os.close(os.open(name, os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                                 0o600, dir_fd=backup))
                try:
                    os.rename(name, name, src_dir_fd=directory, dst_dir_fd=backup)
                except OSError as error:
                    os.unlink(name, dir_fd=backup)
                    if isinstance(error, (FileNotFoundError, IsADirectoryError)):
                        raise Stale(f"File changed before its transaction write: {path}") from None
                    raise
            try:
                assert_expected(backup, name, path, expected)
                publish_guarded(directory, name, path, temporary)
            except (Refused, OSError) as error:
                # Rollback must not claim a new save, even if it matches our result.
                error.untouched = True
                try:
                    os.link(name, name, src_dir_fd=backup, dst_dir_fd=directory,
                            follow_symlinks=False)
                    os.unlink(name, dir_fd=backup)
                except OSError:
                    error.preserved = recovery
                raise
            try:
                os.unlink(name, dir_fd=backup)
            except OSError as error:
                error.preserved = recovery
                raise
        finally:
            os.close(backup)
    finally:
        try:
            os.rmdir(sibling, dir_fd=directory)
        except OSError:
            pass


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


def write(path, mode, data, keep_link, expected, existing_parent):
    """Replace PATH with DATA at MODE through descriptors only.
    KEEP_LINK refuses to replace a symlink at PATH. Return the publication
    identity and directories created on the way. A failed write removes them
    again and re-raises its own error, carrying any it could not remove as `left'."""
    with before_mutation():
        parent, name = split(path)
        if not isinstance(mode, int) or not 0 <= mode <= 0o7777:
            raise Refused("invalid mode")
    created = []
    try:
        identity = place(parent, name, path, mode, data, keep_link,
                         None if existing_parent else created, expected)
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
    return {"identity": identity, "created": created}


def place(parent, name, path, mode, data, keep_link, created, expected):
    """Write DATA into a temporary file under PARENT and publish it as NAME."""
    directory = temporary = None
    try:
        with before_mutation():
            directory = walk(parent, directory=True, create=created)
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
            with os.fdopen(fd, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fchmod(stream.fileno(), mode)
                written = os.fstat(stream.fileno())
            if expected is None and keep_link:
                refuse_link(directory, name, path)
        if expected is None:
            os.rename(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
            temporary = None
        else:
            guarded_mutation(directory, name, path, expected, temporary)
        # A swap of the temporary name can only move the attacker's own
        # entry into place, never redirect these bytes; report it.
        replaced = Replaced(f"written file was replaced: {path}")
        try:
            placed = os.stat(name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            raise replaced from None
        if (placed.st_dev, placed.st_ino) != (written.st_dev, written.st_ino):
            raise replaced
        return [written.st_dev, written.st_ino]
    finally:
        if temporary is not None:
            try:
                os.unlink(temporary, dir_fd=directory)
            except OSError:
                pass
        if directory is not None:
            os.close(directory)


def unlink(path, keep_link, expected):
    """Remove PATH's final entry without following any symlink.
    KEEP_LINK refuses to remove a symlink at PATH."""
    directory = None
    try:
        with before_mutation():
            parent, name = split(path)
            directory = walk(parent, directory=True)
            if expected is None and keep_link:
                refuse_link(directory, name, path)
        if expected is None:
            os.unlink(name, dir_fd=directory)
        else:
            guarded_mutation(directory, name, path, expected)
    finally:
        if directory is not None:
            os.close(directory)


def answer(request, pins):
    """Return the answer object for REQUEST."""
    op = request.get("op")
    if op == "release":
        fd = pins.pop(request.get("pin"), None)
        if fd is not None:
            os.close(fd)
        return {"ok": True}
    if op in ("write", "unlink"):
        expected = request.get("expected")
        if (expected not in (None, "absent") and
                not (isinstance(expected, list) and len(expected) in (2, 4)
                     and isinstance(expected[0], str)
                     and all(isinstance(value, int) for value in expected[1:]))):
            raise Refused("invalid expected file state")
    if op == "write":
        data = request.get("data")
        if not isinstance(data, str):
            raise Refused("missing data")
        return {"ok": True,
                **write(request.get("path"), request.get("mode"),
                        base64.b64decode(data, validate=True),
                        request.get("keep_link") is True, expected,
                        request.get("existing_parent") is True)}
    if op == "unlink":
        unlink(request.get("path"), request.get("keep_link") is True, expected)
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
            if isinstance(error, Stale):
                reply["stale"] = True
            elif isinstance(error, Replaced):
                reply["replaced"] = True
            elif getattr(error, "untouched", False):
                reply["untouched"] = True
            if getattr(error, "preserved", None):
                reply["preserved"] = error.preserved
            if getattr(error, "left", None):
                reply["left"] = error.left
        reply["id"] = request.get("id") if isinstance(request, dict) else None
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
