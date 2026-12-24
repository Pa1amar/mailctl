#!/usr/bin/env python3
"""Runs inside the machine: records every distinct process command line (and
the environment of mailctl's own children is NOT read: only arguments).
Usage: pssample.py OUTFILE   stop it with SIGTERM; the set is written then."""
import os
import signal
import sys
import time

seen = set()
stop = False


def term(*_):
    global stop
    stop = True


signal.signal(signal.SIGTERM, term)
me = os.getpid()
while not stop:
    for p in os.listdir("/proc"):
        if not p.isdigit() or int(p) == me:
            continue
        try:
            with open("/proc/%s/cmdline" % p, "rb") as f:
                c = f.read()
        except OSError:
            continue
        if c:
            seen.add(c)
    time.sleep(0.004)
with open(sys.argv[1], "wb") as f:
    for c in sorted(seen):
        f.write(c.replace(b"\0", b" ") + b"\n")
