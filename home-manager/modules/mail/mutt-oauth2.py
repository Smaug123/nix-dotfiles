#!/usr/bin/env python3
#
# Mutt OAuth2 token management script, version 2020-08-07
# Written against python 3.7.3, not tried with earlier python versions.
#
#   Copyright (C) 2020 Alexander Perlis
#
#   This program is free software; you can redistribute it and/or
#   modify it under the terms of the GNU General Public License as
#   published by the Free Software Foundation; either version 2 of the
#   License, or (at your option) any later version.
#
#   This program is distributed in the hope that it will be useful,
#   but WITHOUT ANY WARRANTY; without even the implied warranty of
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
#   General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program; if not, write to the Free Software
#   Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
#   02110-1301, USA.

# Changes from the original, by Patrick Stevens (distributed under the same
# licence as the original):
#
# 2024-04-05: Read the Gmail client app's configuration from a file called
#   gmail-client-app.txt that lives next to the token file.
# 2026-12-12: Make stdout carry nothing but the access token, because mbsync
#   runs this as a PassCmd and takes whatever it prints there as the
#   password. Everything else, including errors and interactive prompts,
#   goes to stderr.
# 2026-12-12: Redact credentials from --debug output.
# 2026-12-12: On authorisation errors, print a full working --authorize
#   command.
# 2026-12-29: Serialize refreshes and replace the token file atomically.
# 2026-12-29: Recover staged grants and serialize bounded token exchanges.

'''Mutt OAuth2 token management'''

import sys
import json
import argparse
import urllib.error
import urllib.parse
import urllib.request
import imaplib
import poplib
import smtplib
import base64
import secrets
import hashlib
import time
import fcntl
import os
import signal
import stat
from contextlib import contextmanager
from datetime import timedelta, datetime
from pathlib import Path
import socket
import http.server


def log(*args, **kwargs):
    '''Like print, but to stderr: stdout is reserved for the access token.'''
    print(*args, file=sys.stderr, **kwargs)


# Values that grant access to the account, and so must never reach stderr, which mbsync's
# launchd job keeps in a log and ships to Loki.
SECRET_KEYS = ('access_token', 'refresh_token', 'id_token', 'device_code', '_update_id')


def redacted(d):
    '''A copy of a token file or token-endpoint response that is safe to log.'''
    return {k: '<redacted>' if k in SECRET_KEYS and v else v for k, v in d.items()}


def ask(prompt):
    '''Like input, but prompts on stderr: stdout is reserved for the access token.'''
    log(prompt, end='', flush=True)
    return input()

ap = argparse.ArgumentParser(epilog='''
This script obtains and prints a valid OAuth2 access token.  State is maintained in a
mode-0600 JSON TOKENFILE.  Run with "--verbose --authorize" to get started or whenever all
tokens have expired, optionally with "--authflow" to override the default authorization
flow.  To truly start over from scratch, first delete TOKENFILE.  Use "--verbose --test"
to test the IMAP/POP/SMTP endpoints.
''')
ap.add_argument('-v', '--verbose', action='store_true', help='increase verbosity')
ap.add_argument('-d', '--debug', action='store_true', help='enable debug output')
ap.add_argument('tokenfile', help='persistent token storage')
ap.add_argument('-a', '--authorize', action='store_true', help='manually authorize new tokens')
ap.add_argument('--authflow', help='authcode | localhostauthcode | devicecode')
ap.add_argument('-t', '--test', action='store_true', help='test IMAP/POP/SMTP endpoints')
args = ap.parse_args()

# The script isn't executable in the store, and Google no longer accepts the `authcode` flow's
# redirect URI, so spell out a command that works.
path = Path(args.tokenfile).resolve()
REAUTHORIZE = (f'python3 {Path(sys.argv[0]).resolve()} {path} '
               '--authorize --authflow localhostauthcode --verbose')


lock_path = Path(str(path) + '.lock')


def staging_paths(inode):
    pending = path.with_name(f'.{path.name}.mutt-oauth2-{inode}.tmp')
    return pending, pending.with_suffix('.retry')


class UnsafeTokenFile(ValueError):
    pass


def read_private(file):
    with file.open('rb') as source:
        info = os.fstat(source.fileno())
        if stat.S_IMODE(info.st_mode) != 0o600 or info.st_uid != os.geteuid():
            raise UnsafeTokenFile('Token file has unsafe owner or mode. Expected private 0600.')
        saved = json.load(source)
    fields = ('registration', 'authflow', 'email', 'access_token',
              'access_token_expiration', 'refresh_token')
    if not isinstance(saved, dict) or not all(isinstance(saved.get(k), str) for k in fields):
        raise ValueError
    if saved['access_token_expiration']:
        datetime.fromisoformat(saved['access_token_expiration'])
    return saved


def read_tokenfile():
    try:
        return read_private(path)
    except FileNotFoundError:
        return {}
    except (UnsafeTokenFile, OSError) as err:
        sys.exit(str(err))
    except ValueError:
        sys.exit('Invalid token file. Restore a valid copy or move it aside and authorize again.')


def same_account(a, b):
    return a['registration'] == b['registration'] and a['email'] == b['email']


def update_id(previous, updated):
    # Bind the complete update to the exact prior version, including its own
    # update ID. The checksum detects stale or torn writes, not malicious edits.
    contents = {k: v for k, v in updated.items() if k != '_update_id'}
    return hashlib.sha256(json.dumps([previous, contents], sort_keys=True).encode()).hexdigest()


def publish(pending, updated, *, recovered_from=None):
    try:
        fd = os.open(pending, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as output:
            os.fchmod(fd, 0o600)
            json.dump(updated, output)
            output.flush()
            os.fsync(fd)
        if recovered_from is not None:
            # Collapse the two copies before publishing. Even a crash just
            # after publication must leave no first grant to replay on deletion.
            os.replace(pending, recovered_from)
            pending = recovered_from
        os.replace(pending, path)
    except OSError as err:
        # Even close can report an error after writing a complete grant.
        # Let the next lock holder verify the file before discarding it.
        sys.exit(f'Could not save token file: {err.strerror}')


def recover(pending, retry, previous):
    # After failed writeback, re-syncing the same inode might only validate
    # cached bytes. Rewrite to a fresh inode, retaining the source until the
    # replacement succeeds. A second crash can leave either copy complete.
    for source, destination in ((pending, retry), (retry, pending)):
        try:
            if not stat.S_ISREG(source.lstat().st_mode):
                raise ValueError
            staged = read_private(source)
        except FileNotFoundError:
            continue
        except ValueError:
            source.unlink()
            continue
        except OSError as err:
            sys.exit(f'Could not read staged token file: {err.strerror}')
        if ((previous and not same_account(previous, staged))
                or staged.get('_update_id') != update_id(previous, staged)):
            source.unlink()
            continue
        destination.unlink(missing_ok=True)
        publish(destination, staged, recovered_from=source)
        return staged
    return previous


@contextmanager
def token_lock():
    # Keep a stable lock file. Replacing the token changes its inode.
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
    with os.fdopen(fd, 'rb') as lock:
        deadline = time.monotonic() + 30
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    sys.exit('Timed out waiting for token file lock.')
                time.sleep(0.1)
        pending, retry = staging_paths(os.fstat(fd).st_ino)
        yield pending, recover(pending, retry, read_tokenfile())


def initial_token():
    # Check for interrupted authorization even on a cache hit or a first
    # grant. Normal cached reads stay lock-free. Only ENOENT means missing.
    try:
        for candidate in staging_paths(lock_path.stat().st_ino):
            try:
                candidate.lstat()
            except FileNotFoundError:
                continue
            with token_lock() as (_, saved):
                return saved
    except FileNotFoundError:
        pass
    except OSError as err:
        sys.exit(f'Could not check for an interrupted token update: {err.strerror}')
    return read_tokenfile()


token = initial_token()
if not token and not args.authorize:
    sys.exit(f'You must authorize at least once: {REAUTHORIZE}')
client_id, client_secret = (Path(args.tokenfile).parent / "gmail-client-app.txt").read_text().strip().split('\n')

registrations = {
    'google': {
        'authorize_endpoint': 'https://accounts.google.com/o/oauth2/auth',
        'devicecode_endpoint': 'https://oauth2.googleapis.com/device/code',
        'token_endpoint': 'https://accounts.google.com/o/oauth2/token',
        'redirect_uri': 'urn:ietf:wg:oauth:2.0:oob',
        'imap_endpoint': 'imap.gmail.com',
        'pop_endpoint': 'pop.gmail.com',
        'smtp_endpoint': 'smtp.gmail.com',
        'sasl_method': 'OAUTHBEARER',
        'scope': 'https://mail.google.com/',
        'client_id': client_id,
        'client_secret': client_secret,
    },
}


if args.debug:
    log('Obtained from token file:', json.dumps(redacted(token)))
if not token:
    log('Available app and endpoint registrations:', *registrations)
    token['registration'] = ask('OAuth2 registration: ')
    token['authflow'] = ask('Preferred OAuth2 flow ("authcode" or "localhostauthcode" '
                            'or "devicecode"): ')
    token['email'] = ask('Account e-mail address: ')
    token['access_token'] = ''
    token['access_token_expiration'] = ''
    token['refresh_token'] = ''

if token['registration'] not in registrations:
    sys.exit(f'ERROR: Unknown registration "{token["registration"]}". Delete token file '
             f'and start over.')
registration = registrations[token['registration']]

authflow = token['authflow']
if args.authflow:
    authflow = args.authflow

baseparams = {'client_id': registration['client_id']}
# Microsoft uses 'tenant' but Google does not
if 'tenant' in registration:
    baseparams['tenant'] = registration['tenant']


def access_token_valid(token):
    '''Returns True when stored access token exists and is still valid at this time.'''
    token_exp = token['access_token_expiration']
    if not token['access_token'] or not token_exp:
        return False
    expiry = datetime.fromisoformat(token_exp)
    return datetime.now(expiry.tzinfo) < expiry


def token_changes(r):
    '''Compute the absolute expiry when the response arrives.'''
    if not isinstance(r.get('access_token'), str) or not r['access_token']:
        sys.exit('Invalid access token in response.')
    if 'refresh_token' in r and (not isinstance(r['refresh_token'], str) or not r['refresh_token']):
        sys.exit('Invalid refresh token in response.')
    try:
        lifetime = int(r['expires_in'])
        if lifetime <= 0:
            raise ValueError
        expiry = datetime.now() + timedelta(seconds=lifetime)
    except (KeyError, ValueError, TypeError, OverflowError):
        sys.exit('Invalid expiry in token response.')
    changes = {'access_token': r['access_token'], 'access_token_expiration': expiry.isoformat()}
    if 'refresh_token' in r:
        changes['refresh_token'] = r['refresh_token']
    return changes


def request(endpoint, params):
    # A socket timeout cannot bound DNS or a trickling response. This is a
    # single-use POSIX command. Let the kernel terminate it (and release flock)
    # even inside a blocked resolver, before we start any file publication.
    signal.signal(signal.SIGALRM, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGALRM})
    http_error = None
    signal.alarm(30)
    try:
        try:
            stream = urllib.request.urlopen(endpoint, urllib.parse.urlencode(params).encode(), timeout=30)
        except urllib.error.HTTPError as err:
            http_error = err.code
            stream = err  # OAuth can return e.g. authorization_pending with HTTP 400.
        with stream:
            response = json.load(stream)
        if not isinstance(response, dict):
            raise ValueError
    except (TimeoutError, urllib.error.URLError):
        sys.exit('Could not reach token endpoint.')
    except ValueError:
        if http_error:
            sys.exit(f'Token endpoint returned HTTP {http_error}.')
        sys.exit('Invalid response from token endpoint.')
    finally:
        signal.alarm(0)
    if ('device_code' in params and http_error in (None, 400)
            and response.get('error') == 'authorization_pending'):
        return None
    if http_error:
        log(f'Token endpoint returned HTTP {http_error}.')
        if 'error' not in response:
            sys.exit(1)
    if 'error' in response:
        log(response['error'])
        if not args.authorize:
            log(f'Perhaps refresh token invalid. Authorize again with: {REAUTHORIZE}')
        sys.exit(1)
    if args.debug:
        log('Response:', json.dumps(redacted(response)))
    return response


def exchange(account, authorization=None):
    # Each request that can issue a grant owns the lock through publication.
    # A pending device-code poll releases it before the next sleep.
    with token_lock() as (pending, previous):
        if previous and not same_account(previous, account):
            sys.exit('Token file changed accounts. Please retry.')
        if authorization is None:
            if not previous:
                sys.exit(f'You must authorize at least once: {REAUTHORIZE}')
            if access_token_valid(previous):
                return previous
            if not previous['refresh_token']:
                sys.exit(f'ERROR: No refresh token. Authorize with: {REAUTHORIZE}')
            if args.verbose:
                log('NOTICE: Refreshing expired access token.')
            params = dict(baseparams, client_secret=registration['client_secret'],
                          refresh_token=previous['refresh_token'], grant_type='refresh_token')
        else:
            params = authorization
        response = request(registration['token_endpoint'], params)
        if response is None:
            return None
        updated = {**(previous or account), **token_changes(response)}
        updated['_update_id'] = update_id(previous, updated)
        publish(pending, updated)
        if args.verbose:
            log(f'NOTICE: Obtained new access token, expires {updated["access_token_expiration"]}.')
        return updated


if args.authorize:
    p = baseparams.copy()
    p['scope'] = registration['scope']

    if authflow in ('authcode', 'localhostauthcode'):
        verifier = secrets.token_urlsafe(90)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest())[:-1]
        redirect_uri = registration['redirect_uri']
        listen_port = 0
        if authflow == 'localhostauthcode':
            # Find an available port to listen on
            s = socket.socket()
            s.bind(('127.0.0.1', 0))
            listen_port = s.getsockname()[1]
            s.close()
            redirect_uri = 'http://localhost:'+str(listen_port)+'/'
            # Probably should edit the port number into the actual redirect URL.

        p.update({'login_hint': token['email'],
                  'response_type': 'code',
                  'redirect_uri': redirect_uri,
                  'code_challenge': challenge,
                  'code_challenge_method': 'S256'})
        log(registration["authorize_endpoint"] + '?' +
            urllib.parse.urlencode(p, quote_via=urllib.parse.quote))

        authcode = ''
        if authflow == 'authcode':
            authcode = ask('Visit displayed URL to retrieve authorization code. Enter '
                           'code from server (might be in browser address bar): ')
        else:
            log('Visit displayed URL to authorize this application. Waiting...',
                end='', flush=True)

            class MyHandler(http.server.BaseHTTPRequestHandler):
                '''Handles the browser query resulting from redirect to redirect_uri.'''

                # pylint: disable=C0103
                def do_HEAD(self):
                    '''Response to a HEAD requests.'''
                    self.send_response(200)
                    self.send_header('Content-type', 'text/html')
                    self.end_headers()

                def do_GET(self):
                    '''For GET request, extract code parameter from URL.'''
                    # pylint: disable=W0603
                    global authcode
                    querystring = urllib.parse.urlparse(self.path).query
                    querydict = urllib.parse.parse_qs(querystring)
                    if 'code' in querydict:
                        authcode = querydict['code'][0]
                    self.do_HEAD()
                    self.wfile.write(b'<html><head><title>Authorizaton result</title></head>')
                    self.wfile.write(b'<body><p>Authorization redirect completed. You may '
                                     b'close this window.</p></body></html>')
            with http.server.HTTPServer(('127.0.0.1', listen_port), MyHandler) as httpd:
                try:
                    httpd.handle_request()
                except KeyboardInterrupt:
                    pass

        if not authcode:
            sys.exit('Did not obtain an authcode.')

        for k in 'response_type', 'login_hint', 'code_challenge', 'code_challenge_method':
            del p[k]
        p.update({'grant_type': 'authorization_code',
                  'code': authcode,
                  'client_secret': registration['client_secret'],
                  'code_verifier': verifier})
        log('Exchanging the authorization code for an access token')
        token = exchange(token, p)

    elif authflow == 'devicecode':
        response = request(registration['devicecode_endpoint'], p)
        log(response['message'])
        del p['scope']
        p.update({'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
                  'client_secret': registration['client_secret'],
                  'device_code': response['device_code']})
        interval = int(response['interval'])
        log('Polling...', end='', flush=True)
        while True:
            time.sleep(interval)
            log('.', end='', flush=True)
            updated = exchange(token, p)
            if updated is not None:
                token = updated
                break
        log()

    else:
        sys.exit(f'ERROR: Unknown OAuth2 flow "{authflow}". Delete token file and start over.')

elif not access_token_valid(token):
    token = exchange(token)


if not access_token_valid(token):
    sys.exit('ERROR: No valid access token. This should not be able to happen.')


if args.verbose:
    log('Access Token: ', end='')
print(token['access_token'])


def build_sasl_string(user, host, port, bearer_token):
    '''Build appropriate SASL string, which depends on cloud server's supported SASL method.'''
    if registration['sasl_method'] == 'OAUTHBEARER':
        return f'n,a={user},\1host={host}\1port={port}\1auth=Bearer {bearer_token}\1\1'
    if registration['sasl_method'] == 'XOAUTH2':
        return f'user={user}\1auth=Bearer {bearer_token}\1\1'
    sys.exit(f'Unknown SASL method {registration["sasl_method"]}.')


if args.test:
    errors = False

    imap_conn = imaplib.IMAP4_SSL(registration['imap_endpoint'])
    sasl_string = build_sasl_string(token['email'], registration['imap_endpoint'], 993,
                                    token['access_token'])
    if args.debug:
        imap_conn.debug = 4
    try:
        imap_conn.authenticate(registration['sasl_method'], lambda _: sasl_string.encode())
        # Microsoft has a bug wherein a mismatch between username and token can still report a
        # successful login... (Try a consumer login with the token from a work/school account.)
        # Fortunately subsequent commands fail with an error. Thus we follow AUTH with another
        # IMAP command before reporting success.
        imap_conn.list()
        if args.verbose:
            log('IMAP authentication succeeded')
    except imaplib.IMAP4.error as e:
        log('IMAP authentication FAILED (does your account allow IMAP?):', e)
        errors = True

    pop_conn = poplib.POP3_SSL(registration['pop_endpoint'])
    sasl_string = build_sasl_string(token['email'], registration['pop_endpoint'], 995,
                                    token['access_token'])
    if args.debug:
        pop_conn.set_debuglevel(2)
    try:
        # poplib doesn't have an auth command taking an authenticator object
        # Microsoft requires a two-line SASL for POP
        # pylint: disable=W0212
        pop_conn._shortcmd('AUTH ' + registration['sasl_method'])
        pop_conn._shortcmd(base64.standard_b64encode(sasl_string.encode()).decode())
        if args.verbose:
            log('POP authentication succeeded')
    except poplib.error_proto as e:
        log('POP authentication FAILED (does your account allow POP?):', e.args[0].decode())
        errors = True

    # SMTP_SSL would be simpler but Microsoft does not answer on port 465.
    smtp_conn = smtplib.SMTP(registration['smtp_endpoint'], 587)
    sasl_string = build_sasl_string(token['email'], registration['smtp_endpoint'], 587,
                                    token['access_token'])
    smtp_conn.ehlo('test')
    smtp_conn.starttls()
    smtp_conn.ehlo('test')
    if args.debug:
        smtp_conn.set_debuglevel(2)
    try:
        smtp_conn.auth(registration['sasl_method'], lambda _=None: sasl_string)
        if args.verbose:
            log('SMTP authentication succeeded')
    except smtplib.SMTPAuthenticationError as e:
        log('SMTP authentication FAILED:', e)
        errors = True

    if errors:
        sys.exit(1)

