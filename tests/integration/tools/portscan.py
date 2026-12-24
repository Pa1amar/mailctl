#!/usr/bin/env python3
"""TCP connect scan of all ports. Usage: portscan.py HOST [FIRST LAST]
Prints the open ports as a JSON list. A port counts as open when the
three-way handshake completes."""
import asyncio
import json
import sys


async def probe(host, port, sem, found):
    async with sem:
        for _ in range(2):
            try:
                r, w = await asyncio.wait_for(asyncio.open_connection(host, port), 1.5)
                w.close()
                found.append(port)
                return
            except asyncio.TimeoutError:
                continue  # dropped (or lost): one more try
            except OSError:
                return


async def main():
    host = sys.argv[1]
    first = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    last = int(sys.argv[3]) if len(sys.argv) > 3 else 65535
    sem = asyncio.Semaphore(3000)
    found = []
    await asyncio.gather(*(probe(host, p, sem, found) for p in range(first, last + 1)))
    print(json.dumps(sorted(found)))


asyncio.run(main())
