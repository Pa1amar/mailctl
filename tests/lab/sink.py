#!/usr/bin/env python3
"""SMTP sink for the lab's fake internet.

Port 25 (MX of other.test): STARTTLS offered, not required; accepts only
recipients in the listed domains, so it is not itself an open relay.
Port 587 (smarthost): STARTTLS and AUTH required; accepts any recipient.

Every accepted message is stored as NNNN.eml (raw bytes) and NNNN.json
(envelope, TLS and AUTH facts) in the output directory.
"""
import argparse
import json
import os
import ssl
import threading
import time

from aiosmtpd.controller import Controller
from aiosmtpd.smtp import AuthResult, LoginPassword

LOCK = threading.Lock()


class Sink:
    def __init__(self, outdir, role, domains, port):
        self.outdir, self.role, self.domains, self.port = outdir, role, domains, port

    async def handle_RCPT(self, server, session, envelope, address, rcpt_options):
        if self.role == "mx":
            dom = address.rsplit("@", 1)[-1].lower().rstrip(">")
            if dom not in self.domains:
                return "550 5.7.1 relaying denied"
        envelope.rcpt_tos.append(address)
        return "250 OK"

    async def handle_DATA(self, server, session, envelope):
        tr = server.transport
        sslobj = tr.get_extra_info("ssl_object") if tr else None
        rec = {
            "time": time.time(),
            "role": self.role,
            "port": self.port,
            "peer": list(session.peer[:2]) if session.peer else None,
            "helo": session.host_name,
            "mail_from": envelope.mail_from,
            "rcpt_tos": list(envelope.rcpt_tos),
            "tls": bool(session.ssl) or sslobj is not None,
            "tls_version": sslobj.version() if sslobj else None,
            "tls_cipher": sslobj.cipher()[0] if sslobj and sslobj.cipher() else None,
            "auth_user": None,
        }
        auth = getattr(session, "auth_data", None)
        if isinstance(auth, LoginPassword):
            rec["auth_user"] = auth.login.decode("utf-8", "replace")
        elif auth:
            rec["auth_user"] = str(auth)
        raw = envelope.original_content or b""
        with LOCK:
            n = 1 + len([f for f in os.listdir(self.outdir) if f.endswith(".json")])
            base = os.path.join(self.outdir, "%04d" % n)
            with open(base + ".eml", "wb") as f:
                f.write(raw)
            tmp = base + ".json.tmp"
            with open(tmp, "w") as f:
                json.dump(rec, f)
            os.replace(tmp, base + ".json")
        return "250 2.0.0 stored as %04d" % n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--cert", required=True)
    ap.add_argument("--key", required=True)
    ap.add_argument("--listen", action="append", required=True, help="address, repeatable")
    ap.add_argument("--domain", action="append", required=True)
    ap.add_argument("--mx-name", default="mx.other.test")
    ap.add_argument("--relay-name", default="relay.other.test")
    ap.add_argument("--relay-user", required=True)
    ap.add_argument("--relay-password-file", required=True)
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    with open(a.relay_password_file) as f:
        relay_password = f.read().strip()

    def tls():
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(a.cert, a.key)
        return ctx

    def authenticator(server, session, envelope, mechanism, auth_data):
        if (
            isinstance(auth_data, LoginPassword)
            and auth_data.login.decode() == a.relay_user
            and auth_data.password.decode() == relay_password
        ):
            return AuthResult(success=True, auth_data=auth_data)
        return AuthResult(success=False, handled=False)

    domains = [d.lower() for d in a.domain]
    ctrls = []
    for addr in a.listen:
        ctrls.append(
            Controller(
                Sink(a.out, "mx", domains, 25),
                hostname=addr,
                port=25,
                server_hostname=a.mx_name,
                tls_context=tls(),
                require_starttls=False,
                data_size_limit=50 * 1024 * 1024,
            )
        )
        ctrls.append(
            Controller(
                Sink(a.out, "relay", domains, 587),
                hostname=addr,
                port=587,
                server_hostname=a.relay_name,
                tls_context=tls(),
                require_starttls=True,
                authenticator=authenticator,
                auth_required=True,
                auth_require_tls=True,
                data_size_limit=50 * 1024 * 1024,
            )
        )
    for c in ctrls:
        c.start()
    print("sink: listening on", a.listen, "ports 25 and 587", flush=True)
    threading.Event().wait()


if __name__ == "__main__":
    main()
