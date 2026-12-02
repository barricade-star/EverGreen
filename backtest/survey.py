"""Rank Uniswap v4 pools on Elysium by recent swap count and describe the top ones."""
import collections, sys
from rpc import call, logs, SWAP, INITIALIZE

span = int(sys.argv[1]) if len(sys.argv) > 1 else 60_000
head = int(call("eth_blockNumber", []), 16)
counts = collections.Counter()
for start in range(head - span, head, 5_000):
    for lg in logs(start, min(start + 4_999, head), [SWAP]):
        counts[lg["topics"][1]] += 1

def symbol(addr):
    if int(addr, 16) == 0:
        return "HYPE"
    try:
        r = call("eth_call", [{"to": addr, "data": "0x95d89b41"}, "latest"])
        n = int(r[66:130], 16)
        return bytes.fromhex(r[130:130 + 2 * n]).decode(errors="replace")
    except Exception:
        return addr[:10]

print(f"{sum(counts.values())} swaps in the last {span} blocks across {len(counts)} pools\n")
for pid, n in counts.most_common(12):
    init = logs(0, head, [INITIALIZE, pid])
    if not init:
        print(pid, n, "(no Initialize found)"); continue
    t = init[0]["topics"]; d = init[0]["data"][2:]
    c0, c1 = "0x" + t[2][-40:], "0x" + t[3][-40:]
    fee, spacing, hooks = int(d[0:64], 16), int(d[64:128], 16), "0x" + d[128 + 24:192]
    print(f"{n:6d}  {symbol(c0)}/{symbol(c1)}  fee={fee}  spacing={spacing}  hooks={hooks}  id={pid}")
