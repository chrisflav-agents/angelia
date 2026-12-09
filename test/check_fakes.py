#!/usr/bin/env python3
"""Smoke-checks the fake servers in this directory, so that a change that breaks one shows up
in CI rather than in the next end-to-end session. Starts each on a free local port, talks to it
with the standard library's clients, and stops it. No network beyond 127.0.0.1.

    check_fakes.py

Exits non-zero, naming what failed, if any check fails.
"""

import imaplib
import json
import os
import smtplib
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
failures = []


def check(name, cond, detail=""):
    print(f"  {'ok  ' if cond else 'FAIL'} {name} {'' if cond else detail}")
    if not cond:
        failures.append(name)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Fake:
    """A fake server running in a subprocess for the duration of a `with` block."""

    def __init__(self, script, *args):
        self.port = free_port()
        self.argv = [sys.executable, "-I", os.path.join(HERE, script), *args, str(self.port)]

    def __enter__(self):
        self.proc = subprocess.Popen(self.argv, stderr=subprocess.DEVNULL)
        deadline = time.time() + 10
        while time.time() < deadline:
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=1).close()
                return self
            except OSError:
                if self.proc.poll() is not None:
                    raise RuntimeError(f"{self.argv[2]} exited with {self.proc.returncode}")
                time.sleep(0.05)
        raise RuntimeError(f"{self.argv[2]} did not listen on {self.port}")

    def __exit__(self, *exc):
        self.proc.kill()
        self.proc.wait()

    def http(self, method, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", data=data, method=method,
                                     headers={"Content-Type": "application/json"} if data else {})
        with urllib.request.urlopen(req, timeout=10) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None


def imap_checks():
    print("fake_imap")
    with tempfile.TemporaryDirectory() as maildir:
        with open(os.path.join(maildir, "1.eml"), "w") as f:
            f.write("From: a@example.org\nSubject: hi\n\nbody\n")
        with Fake("fake_imap.py", maildir) as fake:
            imap = imaplib.IMAP4("127.0.0.1", fake.port, timeout=10)
            typ, _ = imap.authenticate("PLAIN", lambda _: b"\0me@example.org\0secret")
            check("AUTHENTICATE PLAIN", typ == "OK")
            _, boxes = imap.list()
            check("LIST names INBOX and Sent", any(b'"INBOX"' in b for b in boxes)
                  and any(b'\\Sent' in b and b'"Sent"' in b for b in boxes), boxes)
            deadline = time.time() + 10  # the watcher scans the directory every 0.2 s
            while True:
                typ, count = imap.select("INBOX", readonly=True)
                if count != [b"0"] or time.time() > deadline:
                    break
                time.sleep(0.1)
            check("INBOX holds the .eml file", typ == "OK" and count == [b"1"], (typ, count))
            typ, data = imap.uid("FETCH", "1:*", "(BODY.PEEK[])")
            check("UID FETCH returns the message", typ == "OK"
                  and any(isinstance(d, tuple) and b"Subject: hi" in d[1] for d in data), data)
            typ, _ = imap.append("Sent", "(\\Seen)", None, b"Subject: sent\r\n\r\nx\r\n")
            check("APPEND to Sent", typ == "OK")
            typ, count = imap.select("Sent", readonly=True)
            check("Sent holds the appended message", count == [b"1"], count)
            check("LOGOUT", imap.logout()[0] == "BYE")


def smtp_checks():
    print("fake_smtp")
    with tempfile.TemporaryDirectory() as outdir, Fake("fake_smtp.py", outdir) as fake:
        with smtplib.SMTP("127.0.0.1", fake.port, timeout=10) as smtp:
            smtp.login("me", "secret")
            refused = smtp.sendmail("me@example.org", ["you@example.org", "reject@example.org"],
                                    "Subject: hi\r\n\r\n.dot\r\n")
            check("a recipient containing 'reject' is refused", list(refused) == ["reject@example.org"],
                  refused)
        with open(os.path.join(outdir, "1.envelope")) as f:
            check("envelope written", f.read() == "me@example.org\nyou@example.org\n")
        with open(os.path.join(outdir, "1.eml"), "rb") as f:
            check("message written, dot-unstuffed", f.read().endswith(b"\r\n.dot\r\n"))


def github_checks():
    print("fake_github")
    with Fake("fake_github.py") as fake:
        _, threads = fake.http("GET", "/notifications")
        check("two unread threads", sorted(t["id"] for t in threads) == ["1001", "1002"], threads)
        status, _ = fake.http("PATCH", "/notifications/threads/1001")
        check("PATCH marks read", status == 205, status)
        _, threads = fake.http("GET", "/notifications")
        check("one unread thread left", [t["id"] for t in threads] == ["1002"], threads)


def zulip_checks():
    print("fake_zulip")
    with Fake("fake_zulip.py") as fake:
        _, me = fake.http("GET", "/api/v1/users/me")
        check("users/me", me.get("email") == "me@example.org", me)
        _, reply = fake.http("POST", "/test/message",
                             {"from": 7, "type": "private", "content": "hello"})
        _, state = fake.http("GET", "/test/state")
        check("a test message is stored", any(m["id"] == reply["id"] and m["content"] == "hello"
                                              for m in state["messages"]), state)


def main():
    for checks in (imap_checks, smtp_checks, github_checks, zulip_checks):
        try:
            checks()
        except Exception as e:  # noqa: BLE001 -- report and go on with the others
            check(checks.__name__, False, repr(e))
    if failures:
        print(f"{len(failures)} failure(s): {failures}")
        return 1
    print("all fake-server checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
