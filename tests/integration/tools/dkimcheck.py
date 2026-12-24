#!/usr/bin/env python3
"""Verify every DKIM signature of a message with dkimpy, keys from a DNS server.

Usage: dkimcheck.py FILE.eml --dns 203.0.113.1 --domain example.test
Prints one JSON object. Exit 0 only when the message has a valid rsa-sha256
and a valid ed25519-sha256 signature, both with d= equal to --domain.
"""
import argparse
import json
import re
import sys

import dkim
import dns.resolver


def main():
    p = argparse.ArgumentParser()
    p.add_argument("file")
    p.add_argument("--dns", required=True)
    p.add_argument("--domain", required=True)
    a = p.parse_args()
    res = dns.resolver.Resolver(configure=False)
    res.nameservers = [a.dns]
    res.lifetime = 5
    looked = {}

    def dnsfunc(name, timeout=5):
        n = name.decode() if isinstance(name, bytes) else name
        try:
            ans = res.resolve(n, "TXT")
            txt = b"".join(b"".join(r.strings) for r in ans)
        except Exception as e:  # noqa: BLE001
            looked[n] = "lookup failed: %s" % type(e).__name__
            return None
        looked[n] = txt.decode("ascii", "replace")[:60] + "..."
        return txt

    raw = open(a.file, "rb").read()
    head = raw.split(b"\r\n\r\n", 1)[0] if b"\r\n\r\n" in raw else raw.split(b"\n\n", 1)[0]
    count = len(re.findall(rb"(?im)^dkim-signature:", head))
    sigs = []
    for i in range(count):
        d = dkim.DKIM(raw)
        entry = {"index": i}
        try:
            entry["ok"] = bool(d.verify(idx=i, dnsfunc=dnsfunc))
        except Exception as e:  # noqa: BLE001
            entry["ok"] = False
            entry["error"] = "%s: %s" % (type(e).__name__, e)
        f = getattr(d, "signature_fields", None) or {}
        for k in (b"a", b"d", b"s", b"c"):
            if k in f:
                entry[k.decode()] = f[k].decode("ascii", "replace")
        sigs.append(entry)
    good = {s.get("a") for s in sigs if s["ok"] and s.get("d", "").lower() == a.domain.lower()}
    ok = {"rsa-sha256", "ed25519-sha256"} <= good
    print(json.dumps({"signatures": sigs, "valid_algorithms": sorted(x for x in good if x), "dns": looked, "pass": ok}))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
