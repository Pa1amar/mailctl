#!/usr/bin/env python3
"""Check that a port serves a certificate that chains to the given CA file and
matches the name. Usage:
  tlscheck.py --host 203.0.113.10 --port 993 --name mail.example.test --ca root.pem [--starttls-smtp]
Exit 0 trusted, 1 not trusted (reason printed), 5 cannot connect."""
import argparse
import json
import socket
import ssl
import sys

p = argparse.ArgumentParser()
p.add_argument("--host", required=True)
p.add_argument("--port", type=int, required=True)
p.add_argument("--name", required=True)
p.add_argument("--ca", required=True)
p.add_argument("--starttls-smtp", action="store_true")
a = p.parse_args()
c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
c.load_verify_locations(cafile=a.ca)  # only this file: the system store is not used
try:
    s = socket.create_connection((a.host, a.port), 10)
    if a.starttls_smtp:
        f = s.makefile("rwb", buffering=0)

        def read():
            while True:
                line = f.readline()
                if not line or line[3:4] != b"-":
                    return line

        read()
        f.write(b"EHLO client.other.test\r\n")
        read()
        f.write(b"STARTTLS\r\n")
        if not read().startswith(b"220"):
            print(json.dumps({"trusted": False, "error": "STARTTLS refused"}))
            sys.exit(1)
except OSError as e:
    print(json.dumps({"trusted": False, "error": repr(e)}))
    sys.exit(5)
try:
    t = c.wrap_socket(s, server_hostname=a.name)
except ssl.SSLError as e:
    print(json.dumps({"trusted": False, "error": getattr(e, "verify_message", None) or str(e)}))
    sys.exit(1)
except OSError as e:
    print(json.dumps({"trusted": False, "error": repr(e)}))
    sys.exit(1)
cert = t.getpeercert()
print(json.dumps({
    "trusted": True,
    "version": t.version(),
    "subject": cert.get("subject"),
    "issuer": cert.get("issuer"),
    "san": [v for k, v in cert.get("subjectAltName", ())],
    "notAfter": cert.get("notAfter"),
}))
