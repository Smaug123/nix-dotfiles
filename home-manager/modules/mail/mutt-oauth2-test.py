# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Patrick Stevens
#
# This program is free software; you can redistribute it and/or modify it under the terms of the
# GNU General Public License as published by the Free Software Foundation; either version 2 of
# the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY;
# see the GNU General Public License for details.
#
# GPL rather than the repository's MIT licence because it runs mutt-oauth2.py (GPL-2.0-or-later)
# inside its own Python process.

"""Exercise the PassCmd with synthetic credentials and a canned token endpoint."""
import contextlib
import errno
import fcntl
import io
import json
import os
import resource
import runpy
import select
import signal
import stat
import subprocess
import sys
import time
import unittest
import urllib.error
import urllib.request
from datetime import datetime, timedelta
from pathlib import Path
from unittest.mock import patch

script, workdir = sys.argv[1:3]
directory = Path(workdir)
tok = directory / "tok.json"
SECRETS = {"old_access": "OLD-ACCESS-SECRET", "refresh": "REFRESH-SECRET", "new_access": "NEW-ACCESS-SECRET",
           "new_refresh": "NEW-REFRESH-SECRET", "id_token": "ID-TOKEN-SECRET", "client_secret": "CLIENT-SECRET"}
SUCCESS = {"access_token": SECRETS["new_access"], "expires_in": 3600,
           "refresh_token": SECRETS["new_refresh"], "id_token": SECRETS["id_token"]}


def invoke(response=SUCCESS, status=200, *, on_request=None, args=()):
    def fake_urlopen(url, data=None, timeout=None):
        if "--authorize" not in args:
            assert timeout and timeout > 0, "refresh holds the token lock during network I/O"
        if on_request:
            on_request()
        if callable(response):
            return response(url, urllib.parse.parse_qs(data.decode()))
        body = io.BytesIO(response if isinstance(response, bytes) else json.dumps(response).encode())
        if status != 200:
            raise urllib.error.HTTPError(url, status, "Bad Request", {}, body)
        return body

    out, err = io.StringIO(), io.StringIO()
    code = 0
    with patch.object(urllib.request, "urlopen", fake_urlopen), \
            patch.object(sys, "argv", [script, str(tok), "--debug", *args]), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            runpy.run_path(script, run_name="__main__")
        except SystemExit as e:
            code = e.code if isinstance(e.code, int) else 1
            if not isinstance(e.code, int):
                err.write(str(e.code))
    for name, value in SECRETS.items():
        assert value not in err.getvalue(), f"{name} reached stderr"
    assert code == 0 or not out.getvalue(), "failed command wrote to stdout"
    return code, out.getvalue(), err.getvalue()


def waiter():
    # Signal the parent only once we have actually contended for its lock.
    flock = fcntl.flock

    def wait_for_lock(fd, operation):
        try:
            return flock(fd, operation)
        except BlockingIOError:
            fcntl.flock = flock
            print("waiting", file=sys.__stdout__, flush=True)
            raise

    def unexpected_request():
        raise AssertionError("waiter tried to refresh a second time")

    with patch.object(fcntl, "flock", wait_for_lock):
        code, out, _ = invoke(on_request=unexpected_request)
    assert code == 0
    sys.stdout.write(out)


class TokenFileTest(unittest.TestCase):
    def setUp(self):
        (directory / "gmail-client-app.txt").write_text("client-id\n" + SECRETS["client_secret"] + "\n")
        self.saved = {"registration": "google", "authflow": "authcode", "email": "a@example.com",
                      "access_token": SECRETS["old_access"], "refresh_token": SECRETS["refresh"],
                      "access_token_expiration": (datetime.now() - timedelta(hours=1)).isoformat()}
        tok.write_text(json.dumps(self.saved))
        tok.chmod(0o600)

    def tearDown(self):
        self.assertEqual({p.name for p in directory.iterdir()} - {"tok.json.lock"},
                         {"tok.json", "gmail-client-app.txt"})

    def test_cached(self):
        self.saved["access_token_expiration"] = (datetime.now() + timedelta(hours=1)).isoformat()
        tok.write_text(json.dumps(self.saved))
        self.assertEqual(invoke({})[:2], (0, SECRETS["old_access"] + "\n"))

    def test_refresh(self):
        # An open reader must still see the entire previous version after publication.
        with tok.open() as reader:
            self.assertEqual(invoke()[:2], (0, SECRETS["new_access"] + "\n"))
            self.assertEqual(json.load(reader), self.saved)
        self.assertEqual(stat.S_IMODE(tok.stat().st_mode), 0o600)
        updated = json.loads(tok.read_bytes())
        self.assertEqual(updated["access_token"], SECRETS["new_access"])
        self.assertEqual(updated["refresh_token"], SECRETS["new_refresh"])

    def test_refresh_without_rotation(self):
        response = {"access_token": SECRETS["new_access"], "expires_in": 3600}
        self.assertEqual(invoke(response)[:2], (0, SECRETS["new_access"] + "\n"))
        self.assertEqual(json.loads(tok.read_bytes())["refresh_token"], SECRETS["refresh"])

    def test_bad_refresh_does_not_replace_token(self):
        before = tok.read_bytes()
        for field, value in (("access_token", None), ("refresh_token", ""), ("expires_in", 0),
                             ("expires_in", None)):
            with self.subTest(field=field):
                tok.write_bytes(before)
                self.assertEqual(invoke({**SUCCESS, field: value})[0], 1)
                self.assertEqual(tok.read_bytes(), before)

    def test_timeout(self):
        def timeout():
            raise TimeoutError()

        self.assertEqual(invoke(on_request=timeout)[0], 1)
        self.assertEqual(json.loads(tok.read_bytes()), self.saved)

    def test_first_authorization(self):
        tok.unlink()

        def check_unpublished():
            self.assertFalse(tok.exists())

        with patch("builtins.input", side_effect=["google", "authcode", "a@example.com", "code"]):
            result = invoke(args=["--authorize"], on_request=check_unpublished)
        self.assertEqual(result[:2], (0, SECRETS["new_access"] + "\n"))
        self.assertEqual(stat.S_IMODE(tok.stat().st_mode), 0o600)
        self.assertEqual(json.loads(tok.read_bytes())["refresh_token"], SECRETS["new_refresh"])

    def test_authorization_lifetime_starts_after_lock_wait(self):
        # No grant has been issued yet while the lock is busy.
        flock = fcntl.flock
        with patch("datetime.datetime", wraps=datetime) as clock:
            clock.now.return_value = datetime.now()

            def delayed_lock(fd, operation):
                flock(fd, operation)
                clock.now.return_value += timedelta(hours=2)

            with patch.object(fcntl, "flock", delayed_lock), patch("builtins.input", return_value="code"):
                self.assertEqual(invoke(args=["--authorize"])[0], 0)
            saved = json.loads(tok.read_bytes())
            self.assertEqual(datetime.fromisoformat(saved["access_token_expiration"]),
                             clock.now.return_value + timedelta(hours=1))

    def assert_locked(self, expected):
        with (directory / "tok.json.lock").open("a") as probe:
            try:
                fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                self.assertTrue(expected, "held lock across user interaction")
            else:
                self.assertFalse(expected, "grant issued without the lock")

    def test_authorization_exchange_is_locked(self):
        def prompt():
            self.assert_locked(False)
            return "code"

        replace = os.replace

        def publish(src, dst):
            self.assert_locked(True)
            replace(src, dst)

        with patch("builtins.input", prompt), patch.object(os, "replace", publish):
            result = invoke(args=["--authorize"], on_request=lambda: self.assert_locked(True))
        self.assertEqual(result[:2], (0, SECRETS["new_access"] + "\n"))

    def test_device_authorization_locks_only_each_poll(self):
        replies = iter([{"device_code": "device", "interval": 1, "message": "sign in"},
                        {"error": "authorization_pending"}, SUCCESS])

        def endpoint(url, params):
            self.assert_locked("grant_type" in params)
            reply = next(replies)
            body = io.BytesIO(json.dumps(reply).encode())
            if "error" in reply:
                raise urllib.error.HTTPError(url, 400, "Bad Request", {}, body)
            return body

        with patch("time.sleep", side_effect=lambda _: self.assert_locked(False)) as sleep:
            result = invoke(endpoint, args=["--authorize", "--authflow", "devicecode"])
        self.assertEqual(sleep.call_count, 2)
        self.assertEqual(result[:2], (0, SECRETS["new_access"] + "\n"))
        self.assertNotIn("HTTP 400", result[2])

    def test_stalled_lock_prevents_authorization(self):
        def busy(*_):
            raise BlockingIOError()

        with patch.object(fcntl, "flock", busy), patch("builtins.input", return_value="code"), \
                patch("time.monotonic", side_effect=[0, 31]):
            code, _, err = invoke(args=["--authorize"], on_request=lambda: self.fail("grant discarded"))
        self.assertEqual(code, 1)
        self.assertIn("Timed out", err)
        self.assertEqual(json.loads(tok.read_bytes()), self.saved)

    def test_stalled_lock(self):
        before = tok.read_bytes()
        with patch("time.monotonic", return_value=0) as now, patch("time.sleep"):
            def busy(fd, operation):
                self.assertTrue(operation & fcntl.LOCK_NB)
                now.return_value += 60
                self.assertLessEqual(now.return_value, 120)
                raise BlockingIOError()

            with patch.object(fcntl, "flock", busy):
                code, _, err = invoke()
        self.assertEqual(code, 1)
        self.assertIn("Timed out", err)
        self.assertEqual(tok.read_bytes(), before)

    def test_refresh_rejected(self):
        code, _, err = invoke({"error": "invalid_grant", "error_description": "Bad Request"}, 400)
        self.assertEqual(code, 1)
        self.assertIn("HTTP 400", err)
        self.assertIn("invalid_grant", err)
        self.assertEqual(json.loads(tok.read_bytes()), self.saved)

    def test_http_error_diagnostics(self):
        for args in ([], ["--authorize"]):
            for body in (b"<html>PRIVATE BODY</html>", {"message": "PRIVATE BODY"}, SUCCESS):
                with self.subTest(args=args), patch("builtins.input", return_value="code"):
                    code, _, err = invoke(body, 503, args=args)
                    self.assertEqual(code, 1)
                    self.assertIn("HTTP 503", err)
                    self.assertNotIn("PRIVATE BODY", err)
                    self.assertEqual(json.loads(tok.read_bytes()), self.saved)

    def test_request_deadline(self):
        for phase in ("connect", "read", "authorize", "masked"):
            with self.subTest(phase=phase):
                result = subprocess.run([sys.executable, "-I", "-u", __file__, script, workdir, phase],
                                        capture_output=True, timeout=5)
                self.assertEqual(result.returncode, -signal.SIGALRM, result.stderr)
                self.assertEqual(result.stdout, b"")
                self.assertEqual(json.loads(tok.read_bytes()), self.saved)
                self.assert_locked(False)

    def test_unsafe_mode(self):
        tok.chmod(0o644)
        self.assertEqual(invoke()[0], 1)
        self.assertEqual(json.loads(tok.read_bytes()), self.saved)

    def test_malformed(self):
        original = tok.read_bytes()
        bad_date = dict(self.saved, access_token_expiration=SECRETS["refresh"])
        for data in [b"\xff", b"null", b"[]", b'{"registration": "google"}', json.dumps(bad_date).encode(),
                     *(original[:i] for i in range(len(original)))]:
            tok.write_bytes(data)
            code, _, err = invoke()
            self.assertEqual(code, 1)
            self.assertIn("Invalid token file", err)
            self.assertEqual(tok.read_bytes(), data)

    def test_short_write(self):
        # Force real partial writes at several offsets without filling a disk.
        before = tok.read_bytes()
        limits = resource.getrlimit(resource.RLIMIT_FSIZE)
        for size in (0, 1, len(before) // 2):
            with self.subTest(size=size):
                tok.write_bytes(before)
                previous = signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
                try:
                    resource.setrlimit(resource.RLIMIT_FSIZE, (size, limits[1]))
                    code, _, _ = invoke()
                finally:
                    resource.setrlimit(resource.RLIMIT_FSIZE, limits)
                    signal.signal(signal.SIGXFSZ, previous)
                    self.assertEqual(tok.read_bytes(), before)
                self.assertEqual(code, 1)

        # A short write may leave a fragment. Recovery must never publish it.
        self.assertEqual(invoke({"error": "invalid_grant"}, 400)[0], 1)
        self.assertEqual(tok.read_bytes(), before)

    def test_interrupted_publication(self):
        before = tok.read_bytes()

        def interrupt(src, dst):
            pending = Path(src)
            self.assertEqual(pending.parent.resolve(), tok.parent.resolve())
            self.assertEqual(stat.S_IMODE(pending.stat().st_mode), 0o600)
            self.assertEqual(json.loads(pending.read_bytes())["refresh_token"], SECRETS["new_refresh"])
            self.assertEqual(tok.read_bytes(), before)
            raise InterruptedError("interrupted")

        with patch.object(os, "replace", interrupt):
            self.assertEqual(invoke()[0], 1)
        self.assertEqual(tok.read_bytes(), before)
        self.assertEqual(invoke({"error": "invalid_grant"}, 400)[:2], (0, SECRETS["new_access"] + "\n"))

    def test_retry_fsync_before_publishing(self):
        before = tok.read_bytes()
        with patch.object(os, "fsync", side_effect=OSError()):
            self.assertEqual(invoke()[0], 1)
            pending, = directory.glob("*.tmp")
            inode = pending.stat().st_ino
            self.assertEqual(invoke({"error": "invalid_grant"}, 400)[0], 1)
            self.assertEqual(tok.read_bytes(), before)
        self.assertEqual(invoke({"error": "invalid_grant"}, 400)[:2], (0, SECRETS["new_access"] + "\n"))
        self.assertNotEqual(tok.stat().st_ino, inode, "published a file with a failed writeback")

    def test_close_error_preserves_complete_update(self):
        fdopen = os.fdopen

        @contextlib.contextmanager
        def delayed_error(fd, mode):
            with fdopen(fd, mode) as stream:
                yield stream
            if mode == "w":
                raise OSError(errno.EIO, "close failed")

        with patch.object(os, "fdopen", delayed_error):
            self.assertEqual(invoke()[0], 1)
        self.assertEqual(json.loads(tok.read_bytes()), self.saved)
        self.assertEqual(invoke({"error": "invalid_grant"}, 400)[:2], (0, SECRETS["new_access"] + "\n"))

    def test_sync_writing_descriptor(self):
        fdopen, fsync = os.fdopen, os.fsync
        writers = []

        def opened(fd, mode):
            stream = fdopen(fd, mode)
            if mode == "w":
                writers.append(stream)
            return stream

        def sync(fd):
            self.assertFalse(writers[-1].closed)
            self.assertEqual(fd, writers[-1].fileno())
            fsync(fd)

        with patch.object(os, "fdopen", opened), patch.object(os, "fsync", side_effect=sync) as synced:
            self.assertEqual(invoke()[0], 0)
            synced.assert_called_once()

    def test_concurrent_refresh(self):
        def start_waiter():
            self.child = subprocess.Popen(
                [sys.executable, "-I", __file__, script, workdir, "waiter"],
                stdout=subprocess.PIPE, text=True)
            self.addCleanup(self.child.wait)
            self.addCleanup(self.child.kill)
            self.assertTrue(select.select([self.child.stdout], [], [], 15)[0])
            self.assertEqual(self.child.stdout.readline(), "waiting\n")

        expected = SECRETS["new_access"] + "\n"
        self.assertEqual(invoke(on_request=start_waiter)[:2], (0, expected))
        self.assertEqual(self.child.communicate(timeout=15)[0], expected)
        self.assertEqual(self.child.returncode, 0)
        self.assertEqual(json.loads(tok.read_bytes())["refresh_token"], SECRETS["new_refresh"])

    def terminate_writer(self, mode="terminate"):
        before = tok.read_bytes()
        result = subprocess.run([sys.executable, "-I", __file__, script, workdir, mode],
                                stdout=subprocess.PIPE, timeout=15)
        self.assertEqual(result.returncode, -signal.SIGTERM)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(tok.read_bytes(), before)
        pending, = directory.glob("*.tmp")
        return pending

    def test_terminated_writer(self):
        self.terminate_writer()
        # The provider invalidated the old refresh token before we crashed.
        self.assertEqual(invoke({"error": "invalid_grant"}, 400)[:2], (0, SECRETS["new_access"] + "\n"))
        self.assertEqual(json.loads(tok.read_bytes())["refresh_token"], SECRETS["new_refresh"])

    def test_interrupted_recovery(self):
        # A second interruption can leave either copy as the only complete one.
        for damaged in ("original", "rewrite"):
            with self.subTest(damaged=damaged):
                tok.write_text(json.dumps(self.saved))
                pending = self.terminate_writer()
                self.terminate_writer()
                rewrite, = directory.glob("*.retry")
                self.assertEqual(json.loads(pending.read_bytes()), json.loads(rewrite.read_bytes()))
                (pending if damaged == "original" else rewrite).write_bytes(b"{")
                result = invoke({"error": "invalid_grant"}, 400)
                self.assertEqual(result[:2], (0, SECRETS["new_access"] + "\n"))
                self.assertFalse(pending.exists())
                self.assertFalse(rewrite.exists())

    def test_read_failure_preserves_staged_grant(self):
        pending = self.terminate_writer()
        original = Path.open

        def unavailable(path, *args, **kwargs):
            if path.name == pending.name:
                raise PermissionError("temporarily unavailable")
            return original(path, *args, **kwargs)

        with patch.object(Path, "open", unavailable):
            self.assertEqual(invoke({"error": "invalid_grant"}, 400)[0], 1)
        self.assertEqual(invoke({"error": "invalid_grant"}, 400)[:2], (0, SECRETS["new_access"] + "\n"))

    def test_interrupted_first_authorization(self):
        tok.unlink()
        with patch("builtins.input", side_effect=["google", "authcode", "a@example.com", "code"]), \
                patch.object(os, "replace", side_effect=InterruptedError()):
            self.assertEqual(invoke(args=["--authorize"])[0], 1)
        self.assertFalse(tok.exists())
        self.assertEqual(invoke({"error": "invalid_grant"}, 400)[:2], (0, SECRETS["new_access"] + "\n"))

    def test_deleting_first_grant_after_interrupted_recovery(self):
        tok.unlink()
        with patch("builtins.input", side_effect=["google", "authcode", "a@example.com", "code"]), \
                patch.object(os, "replace", side_effect=InterruptedError()):
            self.assertEqual(invoke(args=["--authorize"])[0], 1)

        replace = os.replace

        def stop_after_publication(src, dst):
            replace(src, dst)
            if Path(dst) == tok.resolve():
                raise InterruptedError()

        with patch.object(os, "replace", stop_after_publication):
            self.assertEqual(invoke()[0], 1)
        self.assertEqual(json.loads(tok.read_bytes())["refresh_token"], SECRETS["new_refresh"])
        tok.unlink()
        try:
            self.assertEqual(invoke()[0], 1)
            self.assertFalse(tok.exists())
        finally:
            tok.write_text(json.dumps(self.saved))

    def test_recover_authorization_before_cached_read(self):
        self.saved["access_token_expiration"] = (datetime.now() + timedelta(hours=1)).isoformat()
        tok.write_text(json.dumps(self.saved))
        with patch("builtins.input", return_value="code"), \
                patch.object(os, "replace", side_effect=InterruptedError()):
            self.assertEqual(invoke(args=["--authorize"])[0], 1)
        pending, = directory.glob("*.tmp")
        for method, name in (("stat", "tok.json.lock"), ("lstat", pending.name)):
            original = getattr(Path, method)
            def unavailable(path, *args, **kwargs):
                if path.name == name:
                    raise OSError(errno.EIO, "stat failed")
                return original(path, *args, **kwargs)

            with self.subTest(name=name), patch.object(Path, method, unavailable):
                self.assertEqual(invoke({})[0], 1)
                self.assertEqual(json.loads(tok.read_bytes()), self.saved)
        self.assertEqual(invoke({})[:2], (0, SECRETS["new_access"] + "\n"))

    def test_recover_expired_access_token(self):
        self.saved["access_token_expiration"] = (datetime.now() - timedelta(hours=3)).isoformat()
        tok.write_text(json.dumps(self.saved))
        self.terminate_writer("expired")

        def endpoint(url, params):
            self.assertEqual(params["refresh_token"], [SECRETS["new_refresh"]])
            return io.BytesIO(json.dumps(SUCCESS).encode())

        self.assertEqual(invoke(endpoint)[:2], (0, SECRETS["new_access"] + "\n"))

    def test_recovery_requires_complete_matching_update(self):
        pending = self.terminate_writer()
        data = pending.read_bytes()
        other = dict(self.saved, email="b@example.com")
        newer = dict(self.saved, refresh_token="newer")
        for current, candidate, mode in [
                (other, data, 0o600), (newer, data, 0o600), (self.saved, data, 0o644),
                (self.saved, data.replace(b"a@example", b"b@example"), 0o600),
                (self.saved, data.replace(b"NEW-REFRESH", b"BAD-REFRESH"), 0o600),
                *((self.saved, data[:i], 0o600) for i in range(len(data)))]:
            tok.write_text(json.dumps(current))
            pending.write_bytes(candidate)
            pending.chmod(mode)
            self.assertEqual(invoke({"error": "invalid_grant"}, 400)[0], 1)
            self.assertEqual(json.loads(tok.read_bytes()), current)
            self.assertFalse(pending.exists())


def slow_endpoint(phase):
    if phase == "masked":
        signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGALRM})

    # Compress the real OS deadline. Every individual read can make progress
    # while the total response still exceeds the deadline.
    def alarm(seconds):
        assert seconds in (0, 30)
        signal.setitimer(signal.ITIMER_REAL, seconds / 200)

    class SlowResponse(io.BytesIO):
        def read(self):
            for _ in range(40):
                time.sleep(0.02)
            return super().read()

    def endpoint(url, data, timeout):
        if phase == "connect":
            time.sleep(0.8)
        return SlowResponse(json.dumps(SUCCESS).encode())

    # SIGALRM discards in-memory buffers. Leave stdout connected to the parent.
    args = ["--authorize"] if phase == "authorize" else []
    with patch.object(signal, "alarm", alarm), patch("builtins.input", return_value="code"), \
            patch.object(urllib.request, "urlopen", endpoint), \
            patch.object(sys, "argv", [script, str(tok), *args]):
        runpy.run_path(script, run_name="__main__")


if sys.argv[3:] == ["waiter"]:
    waiter()
elif sys.argv[3:] in (["terminate"], ["expired"]):
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    with patch.object(os, "replace", lambda *_: os.kill(os.getpid(), signal.SIGTERM)), \
            patch("datetime.datetime", wraps=datetime) as clock:
        clock.now.return_value = datetime.now()
        if sys.argv[3] == "expired":
            clock.now.return_value -= timedelta(hours=2)
        invoke()
elif sys.argv[3:]:
    slow_endpoint(sys.argv[3])
else:
    unittest.main(argv=[sys.argv[0]], verbosity=2)
