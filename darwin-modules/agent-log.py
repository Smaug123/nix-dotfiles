"""Run one launchd service and keep its most recent stdout and stderr."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import syslog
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


def report_drop(service, reason):
    # launchd discards stderr. Report the service and filesystem error only.
    try:
        syslog.syslog(syslog.LOG_ERR, f"lgtm: dropping log output for {service} ({reason})")
    except OSError:
        pass


def drain(pipe, directory):
    failed = False
    reporter = None
    while data := pipe.read1(65536):
        try:
            append(directory, data)
            failed = False
        except OSError as error:
            # Keep consuming the pipe even if the disk is full. Retry on the
            # next chunk and report once per outage without buffering a backlog.
            if not failed and (reporter is None or not reporter.is_alive()):
                # Never wait for syslog or queue messages behind a stuck reporter.
                reporter = Thread(target=report_drop, args=(directory.name, error.strerror), daemon=True)
                try:
                    reporter.start()
                except RuntimeError:
                    pass  # Thread creation failed. Keep draining.
            failed = True


if __name__ == "__main__":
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
