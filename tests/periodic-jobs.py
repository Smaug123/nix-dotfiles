"""Run the deployed launchd wrapper with synthetic commands in a disposable home."""
import itertools
import os
import resource
from pathlib import Path
import subprocess
import sys
import tempfile
import time

runner = sys.argv[1]
home = tempfile.TemporaryDirectory()
os.environ["HOME"] = home.name
directory = Path.home() / "Library/Application Support/periodic-jobs"
directory.mkdir(parents=True)


def run(name, status):
    start = int(time.time())
    result = subprocess.run([runner, name, "sh", "-c", f"exit {status}"], capture_output=True, text=True)
    assert result.returncode == status, result
    assert result.stdout.startswith(f"periodic_job={name} exit_status={status} time="), result
    return start


# Every success must atomically replace just its own timestamp. Failures leave it alone.
for index, statuses in enumerate(itertools.product((0, 7), repeat=3)):
    name = f"job-{index}"
    path = directory / f"{name}.prom"
    for status in statuses:
        previous = path.read_bytes() if path.exists() else None
        before = path.stat().st_ino if path.exists() else None
        start = run(name, status)
        if status:
            assert (path.read_bytes() if path.exists() else None) == previous
        else:
            assert path.exists(), f"missing last-success file for {name}"
            assert path.stat().st_ino != before
            metric, timestamp = path.read_text().strip().split()
            assert metric == f'periodic_job_last_success_timestamp_seconds{{periodic_job="{name}"}}'
            assert start <= int(timestamp) <= int(time.time())

# Fail a write after one byte and check the previous good file survives.
path = directory / "job-0.prom"
previous = path.read_bytes()
limits = resource.getrlimit(resource.RLIMIT_FSIZE)
try:
    resource.setrlimit(resource.RLIMIT_FSIZE, (1, limits[1]))
    run("job-0", 0)
finally:
    resource.setrlimit(resource.RLIMIT_FSIZE, limits)
assert path.read_bytes() == previous

# Force publication to fail. A successful workload must still report its own exit status.
(directory / "blocked.prom").mkdir()
run("blocked", 0)
assert (directory / "blocked.prom").is_dir()
assert {p.name for p in directory.iterdir()} == {f"job-{i}.prom" for i in range(7)} | {"blocked.prom"}
assert not list((directory / "blocked.prom").iterdir())
