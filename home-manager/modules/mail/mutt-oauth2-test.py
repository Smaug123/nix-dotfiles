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
        body = io.BytesIO(json.dumps(response).encode())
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

    def test_authorization_cannot_gain_lifetime_waiting_for_lock(self):
        before = tok.read_bytes()
        flock = fcntl.flock
        with patch("datetime.datetime", wraps=datetime) as clock:
            clock.now.return_value = datetime.now()

            def delayed_lock(fd, operation):
                flock(fd, operation)
                clock.now.return_value += timedelta(hours=2)

            with patch.object(fcntl, "flock", delayed_lock), patch("builtins.input", return_value="code"):
                self.assertEqual(invoke(args=["--authorize"])[0], 1)
        self.assertEqual(tok.read_bytes(), before)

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
        self.assertIn("invalid_grant", err)
        self.assertEqual(json.loads(tok.read_bytes()), self.saved)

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

    def test_terminated_writer(self):
        before = tok.read_bytes()
        result = subprocess.run([sys.executable, "-I", __file__, script, workdir, "terminate"],
                                stdout=subprocess.PIPE, timeout=15)
        self.assertEqual(result.returncode, -signal.SIGTERM)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(tok.read_bytes(), before)
        # A subsequent writer must recover without leaving a second copy of the credentials.
        self.assertEqual(invoke()[:2], (0, SECRETS["new_access"] + "\n"))


if sys.argv[3:] == ["waiter"]:
    waiter()
elif sys.argv[3:] == ["terminate"]:
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    with patch.object(os, "replace", lambda *_: os.kill(os.getpid(), signal.SIGTERM)):
        invoke()
else:
    unittest.main(argv=[sys.argv[0]], verbosity=2)
