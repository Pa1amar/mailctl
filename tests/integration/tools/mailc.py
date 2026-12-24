#!/usr/bin/env python3
"""Mail client for tests: an outside user or an outside mail server.

Passwords come from --password-file or the MAILC_PASSWORD variable, never
from the command line. Exit codes: 0 done, 3 the server refused, 4 not found
or timed out, 5 TLS or connection error.
"""
import argparse
import email
import imaplib
import json
import os
import smtplib
import socket
import ssl
import sys
import time
import uuid


def ctx(a):
    if a.insecure:
        c = ssl.create_default_context()
        c.check_hostname = False
        c.verify_mode = ssl.CERT_NONE
        return c
    c = ssl.create_default_context(cafile=a.ca)
    return c


def password(a):
    if a.password_file:
        with open(a.password_file) as f:
            return f.read().rstrip("\n")
    return os.environ.get("MAILC_PASSWORD", "")


class SMTPS(smtplib.SMTP_SSL):
    """SMTP over TLS to an IP address while checking the certificate for a name."""

    def __init__(self, host, port, sni, context, **kw):
        self._sni = sni
        super().__init__(host, port, context=context, **kw)

    def _get_socket(self, host, port, timeout):
        s = socket.create_connection((host, port), timeout)
        return self.context.wrap_socket(s, server_hostname=self._sni)


def out(obj, code=0):
    print(json.dumps(obj))
    sys.exit(code)


def cmd_send(a):
    """Submit as a user (465, implicit TLS, AUTH) or deliver as a server (25)."""
    msgid = "<%s@%s>" % (uuid.uuid4().hex, a.sender.rsplit("@", 1)[-1])
    body = a.body or "test body\r\n"
    msg = (
        "From: %s\r\nTo: %s\r\nSubject: %s\r\nMessage-ID: %s\r\nDate: %s\r\n"
        "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n%s\r\n"
        % (a.header_from or a.sender, ", ".join(a.to), a.subject, msgid, email.utils.formatdate(), body)
    )
    res = {"port": a.port, "tls": False, "auth": None, "accepted": False, "stage": "connect"}
    try:
        if a.implicit_tls:
            s = SMTPS(a.host, a.port, a.sni, ctx(a), timeout=a.timeout)
            res["tls"] = True
        else:
            s = smtplib.SMTP(a.host, a.port, timeout=a.timeout)
        s.ehlo(a.helo)
        if a.starttls:
            res["stage"] = "starttls"
            if not s.has_extn("starttls"):
                out(dict(res, error="STARTTLS not offered"), 5)
            s.starttls(context=ctx(a))
            # smtplib passes the connect host as SNI; with --insecure that is fine
            s.ehlo(a.helo)
            res["tls"] = True
        res["extensions"] = sorted(s.esmtp_features)
        if a.user:
            res["stage"] = "auth"
            try:
                s.login(a.user, password(a))
                res["auth"] = "ok"
            except smtplib.SMTPException as e:
                res["auth"] = "refused"
                res["error"] = repr(e)
                if not a.continue_without_auth:
                    out(res, 3)
        res["stage"] = "mail"
        code, text = s.mail(a.sender)
        res["mail"] = [code, text.decode("utf-8", "replace")]
        if code >= 400:
            out(res, 3)
        res["stage"] = "rcpt"
        res["rcpt"] = {}
        okc = 0
        for r in a.to:
            code, text = s.rcpt(r)
            res["rcpt"][r] = [code, text.decode("utf-8", "replace")]
            okc += code < 400
        if okc == 0:
            out(res, 3)
        res["stage"] = "data"
        code, text = s.data(msg.encode())
        res["data"] = [code, text.decode("utf-8", "replace")]
        res["accepted"] = code < 400
        res["message_id"] = msgid
        try:
            s.quit()
        except Exception:  # noqa: BLE001
            pass
        out(res, 0 if res["accepted"] else 3)
    except ssl.SSLError as e:
        out(dict(res, error=repr(e)), 5)
    except smtplib.SMTPResponseException as e:
        out(dict(res, error=[e.smtp_code, str(e.smtp_error)]), 3)
    except (OSError, smtplib.SMTPException) as e:
        out(dict(res, error=repr(e)), 5)


def imap(a):
    c = ctx(a)

    class I(imaplib.IMAP4_SSL):
        # connect to the address, verify the certificate for the name
        def _create_socket(self, timeout):
            s = socket.create_connection((a.host, a.port), timeout)
            return c.wrap_socket(s, server_hostname=a.sni)

    conn = I(a.host, a.port, ssl_context=c, timeout=a.timeout)
    conn.login(a.user, password(a))
    return conn


def find(conn, a):
    hits = []
    typ, boxes = conn.list()
    names = []
    for b in boxes or []:
        line = b.decode("utf-8", "replace")
        if "\\Noselect" in line:
            continue
        nm = line.rsplit(' "', 1)[-1].rstrip('"') if line.endswith('"') else line.split()[-1]
        names.append(nm)
    for nm in names:
        try:
            typ, _ = conn.select('"%s"' % nm, readonly=True)
        except imaplib.IMAP4.error:
            continue
        if typ != "OK":
            continue
        typ, data = conn.search(None, "SUBJECT", '"%s"' % a.subject)
        for num in (data[0] or b"").split():
            hits.append((nm, num.decode()))
    return hits


def cmd_login(a):
    try:
        conn = imap(a)
        conn.logout()
        out({"login": "ok"})
    except imaplib.IMAP4.error as e:
        out({"login": "refused", "error": str(e)}, 3)
    except (OSError, ssl.SSLError) as e:
        out({"login": "error", "error": repr(e)}, 5)


def cmd_find(a):
    """Wait until a message with the subject is in any mailbox; optionally save it."""
    end = time.time() + a.wait
    last = None
    while True:
        try:
            conn = imap(a)
            hits = find(conn, a)
            if hits:
                res = {"found": len(hits), "mailboxes": sorted({h[0] for h in hits})}
                if a.save:
                    conn.select('"%s"' % hits[0][0], readonly=True)
                    typ, data = conn.fetch(hits[0][1], "(RFC822)")
                    with open(a.save, "wb") as f:
                        f.write(data[0][1])
                conn.logout()
                out(res)
            conn.logout()
        except imaplib.IMAP4.error as e:
            out({"found": 0, "error": str(e)}, 3)
        except (OSError, ssl.SSLError) as e:
            last = repr(e)
        if time.time() >= end:
            out({"found": 0, "error": last}, 4)
        time.sleep(1)


def cmd_delete(a):
    conn = imap(a)
    n = 0
    for nm, num in find(conn, a):
        conn.select('"%s"' % nm)
        conn.store(num, "+FLAGS", "\\Deleted")
        conn.expunge()
        n += 1
    conn.logout()
    out({"deleted": n}, 0 if n else 4)


def cmd_findall(a):
    """Every subject listed in --subjects-file must be in some mailbox."""
    want = [l.strip() for l in open(a.subjects_file) if l.strip()]
    end = time.time() + a.wait
    while True:
        seen = set()
        try:
            conn = imap(a)
            typ, boxes = conn.list()
            for b in boxes or []:
                line = b.decode("utf-8", "replace")
                if "\\Noselect" in line:
                    continue
                nm = line.rsplit(' "', 1)[-1].rstrip('"') if line.endswith('"') else line.split()[-1]
                try:
                    typ, d = conn.select('"%s"' % nm, readonly=True)
                except imaplib.IMAP4.error:
                    continue
                if typ != "OK" or not int(d[0] or 0):
                    continue
                typ, data = conn.fetch("1:*", "(BODY.PEEK[HEADER.FIELDS (SUBJECT)])")
                for part in data or []:
                    if isinstance(part, tuple):
                        h = email.message_from_bytes(part[1])
                        seen.add(str(h.get("Subject", "")).strip())
            conn.logout()
        except imaplib.IMAP4.error as e:
            out({"error": str(e)}, 3)
        except (OSError, ssl.SSLError):
            pass
        missing = [w for w in want if w not in seen]
        if not missing:
            out({"wanted": len(want), "missing": []})
        if time.time() >= end:
            out({"wanted": len(want), "missing": missing}, 4)
        time.sleep(2)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="203.0.113.10")
    p.add_argument("--sni", default="mail.example.test")
    p.add_argument("--ca")
    p.add_argument("--insecure", action="store_true")
    p.add_argument("--user")
    p.add_argument("--password-file")
    p.add_argument("--timeout", type=float, default=20)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("send")
    s.add_argument("--port", type=int, default=465)
    s.add_argument("--implicit-tls", action="store_true")
    s.add_argument("--starttls", action="store_true")
    s.add_argument("--helo", default="client.other.test")
    s.add_argument("--from", dest="sender", required=True)
    s.add_argument("--header-from")
    s.add_argument("--to", action="append", required=True)
    s.add_argument("--subject", required=True)
    s.add_argument("--body")
    s.add_argument("--continue-without-auth", action="store_true")
    s.set_defaults(fn=cmd_send)
    for name, fn in (("login", cmd_login), ("find", cmd_find), ("delete", cmd_delete)):
        s = sub.add_parser(name)
        s.add_argument("--port", type=int, default=993)
        if name != "login":
            s.add_argument("--subject", required=True)
        if name == "find":
            s.add_argument("--wait", type=float, default=30)
            s.add_argument("--save")
        s.set_defaults(fn=fn)
    s = sub.add_parser("findall")
    s.add_argument("--port", type=int, default=993)
    s.add_argument("--subjects-file", required=True)
    s.add_argument("--wait", type=float, default=30)
    s.set_defaults(fn=cmd_findall)
    a = p.parse_args()
    if not a.ca and not a.insecure:
        p.error("--ca or --insecure is required")
    a.fn(a)


if __name__ == "__main__":
    main()
