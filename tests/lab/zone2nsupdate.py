#!/usr/bin/env python3
"""stdin: zone text as printed by `mailctl dns show`; stdout: nsupdate lines.

Usage: zone2nsupdate.py ORIGIN TTL
Each name+type in the input replaces the RRset in the lab zone. Records
outside ORIGIN (for example PTR) are skipped by the zone reader.
"""
import sys

import dns.name
import dns.rdatatype
import dns.zone

origin = dns.name.from_text(sys.argv[1])
ttl = int(sys.argv[2])
text = sys.stdin.read()
try:
    zone = dns.zone.from_text(text, origin=origin, relativize=False, check_origin=False)
except Exception as e:  # noqa: BLE001
    print("zone2nsupdate: not a zone file: %s: %s" % (type(e).__name__, e), file=sys.stderr)
    sys.exit(1)
count = 0
for name, node in sorted(zone.nodes.items()):
    for rds in node.rdatasets:
        if rds.rdtype == dns.rdatatype.SOA or (rds.rdtype == dns.rdatatype.NS and name == origin):
            continue
        t = dns.rdatatype.to_text(rds.rdtype)
        print("update delete %s %s" % (name, t))
        for rd in rds:
            print("update add %s %d %s %s" % (name, ttl, t, rd.to_text()))
            count += 1
print("zone2nsupdate: %d records" % count, file=sys.stderr)
