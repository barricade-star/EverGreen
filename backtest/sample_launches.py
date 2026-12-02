"""Pick launchpad pools created in a past window at random and save each one's full swap history.

    python sample_launches.py <days_ago_start> <days_ago_end> <count>

A random sample (not the biggest winners) avoids survivorship bias: most memecoins die.
"""
import csv, gzip, random, sys
from concurrent.futures import ThreadPoolExecutor
from rpc import call, logs, decode_swap, SWAP, INITIALIZE

LAUNCHPAD_HOOK = "0x6b1216a40b65c83e9c9e18a562c446697b8cf8ec"
BPD = 864_000  # blocks per day at 100 ms
start_ago, end_ago, count = float(sys.argv[1]), float(sys.argv[2]), int(sys.argv[3])
head = int(call("eth_blockNumber", []), 16)
lo, hi = head - int(start_ago * BPD), head - int(end_ago * BPD)

inits = []
for b in range(lo, hi, 50_000):
    for lg in logs(b, min(b + 49_999, hi), [INITIALIZE]):
        d = lg["data"][2:]
        if "0x" + d[152:192] == LAUNCHPAD_HOOK:
            inits.append((lg["topics"][1], int(lg["blockNumber"], 16)))
print(f"{len(inits)} launchpad pools created in that window")
random.seed(7)
picked = random.sample(inits, min(count, len(inits)))

def grab(item):
    pid, born = item
    rows = []
    for b in range(born, head + 1, 200_000):
        rows += [decode_swap(lg) | {"logIndex": int(lg["logIndex"], 16)} for lg in logs(b, min(b + 199_999, head), [SWAP, pid])]
    rows.sort(key=lambda r: (r["block"], r["logIndex"]))
    name = f"launch_{pid[2:10]}"
    with gzip.open(f"data/{name}.csv.gz", "wt", newline="") as f:
        w = csv.DictWriter(f, ["block", "logIndex", "amount0", "amount1", "sqrtP", "liquidity", "tick", "fee"])
        w.writeheader(); w.writerows(rows)
    return name, len(rows)

with ThreadPoolExecutor(6) as ex:
    for name, n in ex.map(grab, picked):
        print(f"  {name}: {n} swaps")
