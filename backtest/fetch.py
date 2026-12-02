"""Download every Uniswap v4 Swap for one pool over a block window into data/<name>.csv.gz.

    python fetch.py <name> <poolId> <hours>
"""
import csv, gzip, sys, threading
from concurrent.futures import ThreadPoolExecutor
from rpc import call, logs, decode_swap, SWAP

BLOCKS_PER_HOUR = 36_000  # 100 ms blocks
CHUNK = 20_000

name, pool_id, hours = sys.argv[1], sys.argv[2], float(sys.argv[3])
head = int(call("eth_blockNumber", []), 16)
start = head - int(hours * BLOCKS_PER_HOUR)
windows = [(b, min(b + CHUNK - 1, head)) for b in range(start, head + 1, CHUNK)]

done, lock = [0], threading.Lock()
def grab(w):
    rows = [decode_swap(lg) | {"logIndex": int(lg["logIndex"], 16)} for lg in logs(w[0], w[1], [SWAP, pool_id])]
    with lock:
        done[0] += 1
        if done[0] % 20 == 0 or done[0] == len(windows):
            print(f"  {name}: {done[0]}/{len(windows)} windows", flush=True)
    return rows

with ThreadPoolExecutor(6) as ex:
    rows = [r for chunk in ex.map(grab, windows) for r in chunk]
rows.sort(key=lambda r: (r["block"], r["logIndex"]))

cols = ["block", "logIndex", "amount0", "amount1", "sqrtP", "liquidity", "tick", "fee"]
with gzip.open(f"data/{name}.csv.gz", "wt", newline="") as f:
    w = csv.DictWriter(f, cols)
    w.writeheader()
    w.writerows(rows)
print(f"{name}: {len(rows)} swaps, blocks {start}..{head}")
