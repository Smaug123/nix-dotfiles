"""Collect a dedicated Maildir for offline review. No message can attest to its own delivery."""

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import sys
from typing import Iterator

SLOTS = (".dmarc-a", ".dmarc-b")


class CollectionError(ValueError):
    """Fixed diagnostics that never include paths or message data."""


@contextmanager
def directory(path: Path) -> Iterator[int]:
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        yield fd
    finally:
        os.close(fd)


def copy_message(folder: int, name: str, messages: Path, expires: float, remaining: int) -> int:
    # A reader can rename new/key to cur/key:2,flags during a scan. Keep distinct
    # deliveries of identical bytes, but only one copy per Maildir unique name.
    key = hashlib.sha256(os.fsencode(name.partition(":")[0])).hexdigest()
    destination = messages / (key + ".eml")
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    with os.fdopen(fd, "rb") as source:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode):
            raise CollectionError("Expected a regular message file.")
        if before.st_mtime <= expires:
            return 0

        existing = destination.exists()
        if not existing and before.st_size > remaining:
            raise CollectionError("Archive byte budget exceeded.")

        # Never hard-link the mailbox. A changed delivery under an existing key
        # would silently replace evidence, so compare it with the retained copy.
        with destination.open("rb" if existing else "xb") as target:
            if not existing:
                os.fchmod(target.fileno(), 0o600)
            left = before.st_size
            while left:
                chunk = source.read(min(left, 65536))
                if not chunk:
                    raise CollectionError("Message changed during collection.")
                if existing:
                    if target.read(len(chunk)) != chunk:
                        raise CollectionError("Maildir key reused for different bytes.")
                else:
                    target.write(chunk)
                left -= len(chunk)
            if existing and target.read(1):
                raise CollectionError("Maildir key reused for different bytes.")
            after = os.fstat(fd)
            if (after.st_size, after.st_mtime_ns) != (before.st_size, before.st_mtime_ns):
                raise CollectionError("Message changed during collection.")

    if existing:
        return 0
    # Maildir mtime is a retention hint only. It is never a trusted receipt.
    os.utime(destination, ns=(before.st_mtime_ns, before.st_mtime_ns))
    return before.st_size


def retain(previous: Path, messages: Path, expires: float, source_id: str) -> int:
    for path in (previous, previous / "messages", previous / "collection.json"):
        if path.is_symlink():
            raise CollectionError("Unexpected link inside the archive.")
    record = json.loads((previous / "collection.json").read_bytes())
    if record["sourceSha256"] != source_id:
        raise CollectionError("This archive belongs to another Maildir.")

    used = 0
    count = 0
    size = 0
    for path in (previous / "messages").iterdir():
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
            raise CollectionError("Expected private regular files in the archive.")
        count += 1
        size += info.st_size
        if info.st_mtime > expires:
            # Only the two private generations share inodes.
            os.link(path, messages / path.name)
            used += info.st_size

    if record["messages"] != count or record["bytes"] != size:
        raise CollectionError("Incomplete previous archive.")
    return used


def inside(path: Path, parent: Path) -> bool:
    # Compare identities, since differently cased names can refer to the same
    # directory on macOS. Some of the state path may not exist on the first run.
    return any(p.exists() and p.samefile(parent) for p in (path, *path.parents))


def collect(maildir: Path, state: Path, days: int, budget: int, now: datetime | None = None) -> None:
    maildir = maildir.resolve(strict=True)
    if state.is_symlink() or inside(state.resolve(), maildir) or (state.exists() and inside(maildir, state)):
        raise CollectionError("Use separate Maildir and state directories without redirecting state.")
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = state.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise CollectionError("Expected private collector-owned state.")
    # One archive per user. Bind it on first publication without logging the path.
    source_id = hashlib.sha256(os.fsencode(maildir)).hexdigest()
    if not 1 <= days <= 36500 or budget <= 0:
        raise CollectionError("Invalid retention or byte budget.")
    expires = ((now or datetime.now(timezone.utc)) - timedelta(days=days)).timestamp()

    with directory(state) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        current = state / "current"
        pending = state / ".dmarc-next"
        active = os.readlink(current) if current.is_symlink() else None
        if active is not None and (active not in SLOTS or not (current / "collection.json").is_file()):
            raise CollectionError("Invalid archive pointer.")
        previous = state / active if active else None
        stage = state / (SLOTS[1] if active == SLOTS[0] else SLOTS[0])

        # Mark the destination before creating it. Publication consumes this
        # link, so an interrupted first run is distinguishable from a restore
        # that lost "current". Never clean up an unrecognised directory.
        if pending.is_symlink():
            if os.readlink(pending) != stage.name or (previous is None and current.exists()):
                raise CollectionError("Invalid pending archive pointer.")
        else:
            if previous is None and any(state.iterdir()):
                raise CollectionError("Archive is missing its current pointer. Check the restore.")
            pending.symlink_to(stage.name)
        if stage.exists():
            shutil.rmtree(stage)
        stage.mkdir(mode=0o700)
        messages = stage / "messages"
        messages.mkdir(mode=0o700)
        try:
            used = retain(previous, messages, expires, source_id) if previous else 0
            if used > budget:
                raise CollectionError("Archive byte budget exceeded.")
            for subdir in ("new", "cur"):
                with directory(maildir / subdir) as folder:
                    for name in os.listdir(folder):
                        if not name.startswith("."):
                            used += copy_message(folder, name, messages, expires, budget - used)

            completed = now or datetime.now(timezone.utc)
            status = {
                "mode": "review",
                "sourceSha256": source_id,
                "lastSuccess": completed.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "messages": sum(1 for _ in messages.iterdir()),
                "bytes": used,
            }
            with (stage / "collection.json").open("x") as output:
                os.fchmod(output.fileno(), 0o600)
                json.dump(status, output)
            os.replace(pending, current)
        except Exception:
            shutil.rmtree(stage)
            pending.unlink()
            raise
        if previous:
            # The new success time is already visible. Cleanup is retried before
            # the next collection can reuse this slot.
            try:
                shutil.rmtree(previous)
            except OSError:
                print("DMARC archive published, cleanup failed. Retry collection.", file=sys.stderr)


def main() -> int:
    if len(sys.argv) != 2:
        print("Usage: dmarc-collect MAILDIR", file=sys.stderr)
        return 2
    os.umask(0o077)
    try:
        state = Path.home() / "Library/Application Support/DMARC Collection"
        collect(Path(sys.argv[1]), state, days=90, budget=512 * 1024 * 1024)
    except CollectionError as error:
        print(f"DMARC collection failed. {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"DMARC collection failed ({type(error).__name__}). Check the Maildir and archive.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
