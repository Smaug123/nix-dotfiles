"""Exercise the deployed launchd command, including shutdown and failed rotation."""
import io
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import syslog
from threading import Event, Thread
import time
import unittest
from unittest.mock import patch


logger = sys.argv.pop(1)
drain = runpy.run_path(sys.argv.pop(1))["drain"]
root = Path.home() / "Library/Logs/lgtm"


def run(name, script, *, terminate=False, drain_timeout=None):
    # launchd cleans up the remaining process group as soon as its job exits.
    def timed_out(*_):
        raise TimeoutError(name)

    signal.signal(signal.SIGALRM, timed_out)
    proc = subprocess.Popen([logger, name, "sh", "-c", script], start_new_session=True)
    try:
        # A timed wait polls with backoff, masking the race with the logger.
        # Allow for process startup and several MiB of I/O in a busy builder.
        signal.alarm(120)
        if terminate or drain_timeout is not None:
            while not (root / name / "current").exists() and proc.poll() is None:
                time.sleep(0.01)
        if drain_timeout is not None:
            # The first output proves both the service and the logger started.
            signal.alarm(drain_timeout)
        if terminate:
            proc.terminate()
        return proc.wait()
    finally:
        signal.alarm(0)
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()


class AgentLogs(unittest.TestCase):
    def test_stalled_system_logger(self):
        # Even an unavailable log directory and a stuck diagnostic sink must
        # not prevent the service from writing the rest of its output.
        blocked = root / "broken"
        blocked.parent.mkdir(parents=True, exist_ok=True)
        blocked.touch()
        entered, release = Event(), Event()

        def stalled(*_):
            entered.set()
            release.wait(30)

        pipe = io.BytesIO(b"private contents" * 20000)
        with patch.object(syslog, "syslog", side_effect=stalled) as report:
            reader = Thread(target=drain, args=(pipe, blocked), daemon=True)
            reader.start()
            try:
                reader.join(5)
                self.assertFalse(reader.is_alive())
                self.assertTrue(entered.wait(5))
                report.assert_called_once()
                priority, message = report.call_args.args
                self.assertEqual(priority, syslog.LOG_ERR)
                self.assertIn("broken", message)
                self.assertNotIn("private contents", message)
                self.assertEqual(pipe.read(), b"")
            finally:
                release.set()
                reader.join(5)

    def test_rotation_and_exit(self):
        # Force more rotations than the archive limit with one open writer.
        status = run("probe", "yes message | head -c 8388608; echo finished >&2; exit 7")
        self.assertEqual(status, 7)
        directory = root / "probe"
        self.assertTrue((directory / "current").read_bytes().endswith(b"finished\n"))
        logs = [p for p in directory.glob("*") if p.stat().st_size]
        self.assertEqual(len(logs), 5)
        self.assertLess(sum(p.stat().st_size for p in logs), 5500 * 1024)

    def test_rotation_failure(self):
        directory = root / "full"
        directory.mkdir(parents=True)
        try:
            # Wait until the first file is open, then prevent the next rename.
            status = run("full", """
                echo ready
                cd "$HOME/Library/Logs/lgtm/full" || exit 1
                while [ ! -s current ]; do sleep 0.05; done
                chmod 500 .
                yes message | head -c 4194304
                chmod 700 .
                echo recovered
                exit 9
            """)
            self.assertEqual(status, 9)
            self.assertLessEqual((directory / "current").stat().st_size, 1048576)
        finally:
            directory.chmod(0o700)
        self.assertTrue((directory / "current").read_bytes().endswith(b"recovered\n"))

    def test_termination(self):
        script = """trap 'echo stopping >&2; exit 13' TERM
            echo ready
            while true; do sleep 0.05; done"""
        self.assertEqual(run("stop", script, terminate=True), 13)
        self.assertEqual((root / "stop/current").read_text(), "ready\nstopping\n")

    def test_inherited_pipe(self):
        # A descendant holding the pipe open must not keep launchd waiting.
        self.assertEqual(run("child", "sleep 60 & echo done; exit 3", drain_timeout=6), 3)
        self.assertEqual((root / "child/current").read_text(), "done\n")


if __name__ == "__main__":
    unittest.main()
