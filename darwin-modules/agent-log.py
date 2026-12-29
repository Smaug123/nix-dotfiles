"""Run one launchd service and keep its most recent stdout and stderr."""
import os
from pathlib import Path
import signal
import subprocess
import sys
from threading import Thread


def append(directory, data):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    current = directory / "current"
    if current.exists() and current.stat().st_size + len(data) > 1024 * 1024:
        logs = [current] + [directory / f"current.{i}" for i in range(1, 5)]
        for src, dst in reversed(list(zip(logs, logs[1:]))):
            if src.exists():
                src.replace(dst)
    with current.open("ab") as log:
        log.write(data)


def drain(pipe, directory):
    failed = False
    while data := pipe.read1(65536):
        try:
            append(directory, data)
            failed = False
        except OSError as error:
            # Keep consuming the pipe even if the disk is full. Retry on the
            # next chunk and report once per outage without buffering a backlog.
            if not failed:
                print(f"Dropping service output for {directory}: {error}", file=sys.stderr)
            failed = True


name, *command = sys.argv[1:]
service = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
signal.signal(signal.SIGTERM, lambda *_: service.terminate())
os.umask(0o077)
logger = Thread(target=drain, args=(service.stdout, Path.home() / "Library/Logs/lgtm" / name), daemon=True)
logger.start()
status = service.wait()
# launchd cleans up the process group when we return. Drain the final lines,
# but don't wait forever for a descendant that inherited the pipe.
logger.join(timeout=2)
sys.exit(status if status >= 0 else 128 - status)
