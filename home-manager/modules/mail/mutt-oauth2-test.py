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

"""Runs mutt-oauth2.py --debug in-process with a canned token endpoint, and checks that no secret
reaches stderr and that stdout is exactly the access token."""
import contextlib, io, json, os, runpy, sys, urllib.request, urllib.error
from datetime import datetime, timedelta

script, workdir = sys.argv[1], sys.argv[2]
SECRETS = {"old_access": "OLD-ACCESS-SECRET", "refresh": "REFRESH-SECRET", "new_access": "NEW-ACCESS-SECRET",
           "new_refresh": "NEW-REFRESH-SECRET", "id_token": "ID-TOKEN-SECRET", "client_secret": "CLIENT-SECRET"}

def run(expiry, response_body, status=200):
    tok = os.path.join(workdir, "tok.json")
    with open(os.path.join(workdir, "gmail-client-app.txt"), "w") as f:
        f.write("client-id\n" + SECRETS["client_secret"] + "\n")
    with open(tok, "w") as f:
        json.dump({"registration": "google", "authflow": "authcode", "email": "a@example.com",
                   "access_token": SECRETS["old_access"], "access_token_expiration": expiry,
                   "refresh_token": SECRETS["refresh"]}, f)
    os.chmod(tok, 0o600)
    def fake_urlopen(url, data=None):
        body = io.BytesIO(json.dumps(response_body).encode())
        if status != 200:
            raise urllib.error.HTTPError(url, status, "Bad Request", {}, body)
        return body
    urllib.request.urlopen = fake_urlopen
    out, err = io.StringIO(), io.StringIO()
    sys.argv = [script, tok, "--debug"]
    code = 0
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            runpy.run_path(script, run_name="__main__")
        except SystemExit as e:
            code = e.code if isinstance(e.code, int) else 1
            if not isinstance(e.code, int): err.write(str(e.code))
    return code, out.getvalue(), err.getvalue()

future = (datetime.now() + timedelta(hours=1)).isoformat()
past = (datetime.now() - timedelta(hours=1)).isoformat()
cases = {
    "valid stored token": (future, {}, 200, 0, SECRETS["old_access"]),
    "refresh succeeds": (past, {"access_token": SECRETS["new_access"], "expires_in": 3600,
                                "refresh_token": SECRETS["new_refresh"], "id_token": SECRETS["id_token"]}, 200, 0, SECRETS["new_access"]),
    "refresh rejected": (past, {"error": "invalid_grant", "error_description": "Bad Request"}, 400, 1, None),
}
failures = 0
for name, (expiry, body, status, want_code, want_token) in cases.items():
    code, out, err = run(expiry, body, status)
    leaked = [k for k, v in SECRETS.items() if v in err]
    want_out = want_token + "\n" if want_token else ""
    ok = code == want_code and out == want_out and not leaked
    failures += not ok
    print(("PASS" if ok else "FAIL"), name, f"exit={code}", f"stdout_ok={out == want_out}", f"leaked={leaked}")
    if name == "refresh rejected" and "invalid_grant" not in err:
        failures += 1; print("FAIL refresh rejected: error not on stderr")
sys.exit(1 if failures else 0)
