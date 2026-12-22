#!/usr/bin/env python3
"""Measure how long a Quick Assist session takes to start (ADR-0080).

It drives N sessions against a test server through the console's own API and prints the time of every step, as the
server recorded it, against the budget. Never point it at a production server: each run makes a link, accepts a
request and ends the session, and all of it is in the audit log.

Two ways to run:

  --runner local   (default) this Linux computer is the user: the script downloads the runner, types YES at its consent
                   prompt and reads its code. Good for the server's and runner's own delays.
  --runner manual  the user is a person at another computer (the Windows 11 test VM): the script prints the link, you
                   click Allow there and type the code here. After the accept it asks you to press Enter when you can
                   move the remote mouse, which is the only step no program on the server's side can see.

The sign-in comes from the environment, never from the command line: EASYRMM_URL, EASYRMM_EMAIL, EASYRMM_PASSWORD and
EASYRMM_TOTP_SECRET (the base32 secret of the test account's authenticator; without it the code is asked for). The
account needs quickassist.view, quickassist.link.create and quickassist.session in the organization.

The server allows 5 runner downloads an hour from one address, then one every 12 minutes. The script waits when it is
told to, so 10 local runs take about an hour.
"""

import argparse
import base64
import getpass
import hashlib
import hmac
import http.cookiejar
import json
import os
import re
import ssl
import statistics
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime

# The steps in order, with the budget in seconds of each step that has one (ADR-0080): the step is due that long after
# the accept. A step before the accept costs the technician no wait, and shows as a negative time.
STEPS = [
    ("allowed", None),
    ("enrolled", None),
    ("downloadStarted", None),
    ("downloadDone", 0.0),
    ("accepted", None),
    ("runnerTold", 0.3),
    ("meshStarted", 0.8),
    ("nodeIdFound", 2.3),
    ("nodeIdSeen", 2.5),
    ("nodeOnline", 4.5),
    ("consoleReady", 5.0),
    ("directStarted", None),
    ("directFirstFrame", 5.0),
]
TARGET = 5.0


class Console:
    """The console's API, with its session cookie and CSRF token."""

    def __init__(self, url, context):
        self.url = url.rstrip("/")
        self.csrf = ""
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPSHandler(context=context),
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()),
        )

    def call(self, method, path, body=None):
        headers = {"Origin": self.url, "User-Agent": "easyrmm-measure"}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if self.csrf:
            headers["X-CSRF-Token"] = self.csrf
        req = urllib.request.Request(self.url + path, data=data, method=method, headers=headers)
        with self.opener.open(req, timeout=60) as resp:
            raw = resp.read()
        out = json.loads(raw) if raw else None
        if isinstance(out, dict) and out.get("csrfToken"):
            self.csrf = out["csrfToken"]
        return out

    def sign_in(self, email, password, secret):
        view = self.call("POST", "/api/v1/auth/login", {"email": email, "password": password})
        if view.get("state") == "mfa_required":
            code = totp(secret) if secret else input("Authenticator code: ").strip()
            view = self.call("POST", "/api/v1/auth/mfa/verify", {"code": code})
        if view.get("state") != "active":
            sys.exit(f"the sign-in did not finish: state {view.get('state')!r}")


def totp(secret, now=None):
    key = base64.b32decode(secret.upper().replace(" ", "") + "=" * (-len(secret.replace(" ", "")) % 8))
    counter = struct.pack(">Q", int((time.time() if now is None else now) // 30))
    digest = hmac.new(key, counter, hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    value = struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF
    return f"{value % 1_000_000:06d}"


def instant(text):
    # Python before 3.11 reads neither Z nor more than six digits of a second.
    text = re.sub(r"(\.\d{6})\d+", r"\1", text.replace("Z", "+00:00"))
    text = re.sub(r"\.(\d{1,5})(?=[+-])", lambda m: "." + m.group(1).ljust(6, "0"), text)
    return datetime.fromisoformat(text).timestamp()


def download(console, context, path, into):
    """Fetches the runner for a link as a user does, waiting out the per-address limit."""
    target = os.path.join(into, "easyrmm-quick-assist")
    while True:
        try:
            with urllib.request.urlopen(console.url + path + "/download?os=linux", context=context, timeout=300) as resp:
                with open(target, "wb") as f:
                    f.write(resp.read())
            os.chmod(target, 0o700)
            return target
        except urllib.error.HTTPError as err:
            if err.code != 429:
                raise
            print("  the server limits downloads from one address; waiting 12 minutes", flush=True)
            time.sleep(12 * 60 + 5)


def start_runner(program, base, ca_file):
    """Starts the runner, says YES to its consent and returns it with the code it showed."""
    args = [program, "quick-assist", "--base-dir", base]
    if ca_file:
        args += ["--ca-file", ca_file]
    proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    seen = []
    found = threading.Event()

    def read():
        for line in proc.stdout:
            seen.append(line)
            if "Your session code:" in line:
                found.set()

    threading.Thread(target=read, daemon=True).start()
    if not found.wait(60):
        proc.kill()
        sys.exit("the runner showed no code:\n" + "".join(seen))
    code = next(re.search(r"Your session code: (\d{6})", x).group(1) for x in seen if "Your session code:" in x)
    proc.stdin.write("YES\n")
    proc.stdin.flush()
    return proc, code, seen


def find(console, org, link, state):
    listed = console.call("GET", f"/api/v1/organizations/{org}/quickassist/sessions?state={state}")
    return next((s for s in listed["sessions"] if s["linkId"] == link), None)


def wait_for(console, org, link, state, ready, seconds):
    deadline = time.time() + seconds
    last = None
    while time.time() < deadline:
        found = find(console, org, link, state)
        if found:
            last = found
            if ready(found):
                return found
        time.sleep(0.5)
    return last


def measure(console, context, args, number):
    made = console.call("POST", f"/api/v1/organizations/{args.org}/quickassist/links", {"kind": "one_time"})
    link = made["link"]["id"]
    with tempfile.TemporaryDirectory(prefix="easyrmm-measure-") as work:
        proc = None
        if args.runner == "local":
            program = download(console, context, made["path"], work)
            proc, code, output = start_runner(program, os.path.join(work, "base"), args.ca_file)
        else:
            print(f"Open on the user's computer: {console.url}{made['path']}\nRun the program and click Allow.")
        try:
            session = wait_for(console, args.org, link, "requested", lambda _: True, 900)
            if not session:
                print(f"run {number}: no request arrived")
                return None
            if args.runner == "manual":
                code = input("Code on the user's screen: ").strip()
            elif args.think:
                time.sleep(args.think)
            session = console.call("POST", f"/api/v1/quickassist/sessions/{session['id']}/accept", {"code": code})
            seen_at = None
            if args.runner == "manual":
                print("Click Connect in the console. Press Enter here when you can move the remote mouse.")
                input()
                seen_at = time.time()
            last = "directFirstFrame" if session["engine"] == "direct" else "nodeOnline"
            session = wait_for(console, args.org, link, "active", lambda s: last in s["steps"], args.timeout) or session
            steps = {k: instant(v) for k, v in session["steps"].items()}
            if seen_at and "accepted" in steps:
                # This computer's clock against the server's: only as good as their time sync.
                print(f"  desktop controllable {seen_at - steps['accepted']:.1f} s after accept (by this computer's clock)")
            console.call("POST", f"/api/v1/quickassist/sessions/{session['id']}/end")
            return steps
        finally:
            if proc:
                try:
                    proc.wait(timeout=90)
                except subprocess.TimeoutExpired:
                    proc.kill()


def after_accept(steps):
    return {k: v - steps["accepted"] for k, v in steps.items()} if "accepted" in steps else {}


def report(runs):
    print(f"\nSeconds after the technician's accept, over {len(runs)} run(s):")
    print(f"{'step':<18}{'median':>8}{'worst':>8}{'budget':>8}  result")
    over = False
    for key, budget in STEPS:
        values = [r[key] for r in runs if key in r]
        if not values:
            continue
        worst = max(values)
        verdict = ""
        if budget is not None:
            verdict = "ok" if worst <= budget else "OVER"
            over = over or worst > budget
        print(f"{key:<18}{statistics.median(values):>8.2f}{worst:>8.2f}{'' if budget is None else f'{budget:.1f}':>8}  {verdict}")
    ready = [r[k] for r in runs for k in ("nodeOnline", "directFirstFrame") if k in r]
    if len(ready) < len(runs):
        print(f"{len(runs) - len(ready)} run(s) never became ready for remote control.")
        return 1
    print(f"Ready after accept: median {statistics.median(ready):.2f} s, worst {max(ready):.2f} s, target {TARGET:.0f} s.")
    return 1 if over or max(ready) > TARGET else 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--org", required=True, help="the organization's id on the test server")
    p.add_argument("--runs", type=int, default=10)
    p.add_argument("--runner", choices=["local", "manual"], default="local")
    p.add_argument("--think", type=float, default=8.0, help="seconds a local run waits before accepting, as a technician typing the code does")
    p.add_argument("--timeout", type=float, default=60.0, help="seconds to wait for a session to become ready")
    p.add_argument("--ca-file", default=os.environ.get("EASYRMM_CA_FILE", ""), help="PEM of a private certificate authority")
    p.add_argument("--json", help="also write each run's step times to this file")
    args = p.parse_args()
    missing = [n for n in ("EASYRMM_URL", "EASYRMM_EMAIL") if not os.environ.get(n)]
    if missing:
        sys.exit("set " + " and ".join(missing))
    context = ssl.create_default_context(cafile=args.ca_file or None)
    console = Console(os.environ["EASYRMM_URL"], context)
    password = os.environ.get("EASYRMM_PASSWORD") or getpass.getpass("Password: ")
    console.sign_in(os.environ["EASYRMM_EMAIL"], password, os.environ.get("EASYRMM_TOTP_SECRET", ""))
    runs = []
    for number in range(1, args.runs + 1):
        print(f"run {number} of {args.runs}", flush=True)
        steps = measure(console, context, args, number)
        if steps is None:
            continue
        rel = after_accept(steps)
        print("  " + "  ".join(f"{k}={rel[k]:+.2f}" for k, _ in STEPS if k in rel), flush=True)
        runs.append(rel)
    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(runs, f, indent=2)
    if not runs:
        sys.exit("no run finished")
    sys.exit(report(runs))


if __name__ == "__main__":
    main()
