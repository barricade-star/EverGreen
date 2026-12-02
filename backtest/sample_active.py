"""Like sample_launches.py, but only from launches with real first-day trading (>= min_swaps)."""
import collections, csv, gzip, random, sys
from concurrent.futures import ThreadPoolExecutor
from rpc import call, logs, decode_swap, SWAP, INITIALIZE

LAUNCHPAD_HOOK = "0x6b1216a40b65c83e9c9e18a562c446697b8cf8ec"
BPD = 864_000
start_ago, end_ago, count, min_swaps = float(sys.argv[1]), float(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
head = int(call("eth_blockNumber", []), 16)
lo, hi = head - int(start_ago * BPD), head - int(end_ago * BPD)

born = {}
for b in range(lo, hi, 50_000):
    for lg in logs(b, min(b + 49_999, hi), [INITIALIZE]):
        if "0x" + lg["data"][2:][152:192] == LAUNCHPAD_HOOK:
            born[lg["topics"][1]] = int(lg["blockNumber"], 16)

counts = collections.Counter()
windows = [(b, min(b + 9_999, hi + BPD)) for b in range(lo, hi + BPD, 10_000)]
def count_window(w):
    return [lg["topics"][1] for lg in logs(w[0], w[1], [SWAP]) if lg["topics"][1] in born]
with ThreadPoolExecutor(6) as ex:
    for ids in ex.map(count_window, windows):
        counts.update(ids)
active = [p for p, n in counts.items() if n >= min_swaps]
print(f"{len(born)} launches; {len(active)} had >= {min_swaps} swaps in their first ~day "
      f"({len(active) / max(1, len(born)) * 100:.2f}%)")
random.seed(11)
picked = random.sample(active, min(count, len(active)))

def grab(pid):
    rows = []
    for b in range(born[pid], head + 1, 100_000):
        rows += [decode_swap(lg) | {"logIndex": int(lg["logIndex"], 16)} for lg in logs(b, min(b + 99_999, head), [SWAP, pid])]
    rows.sort(key=lambda r: (r["block"], r["logIndex"]))
    name = f"active_{pid[2:10]}"
    with gzip.open(f"data/{name}.csv.gz", "wt", newline="") as f:
        w = csv.DictWriter(f, ["block", "logIndex", "amount0", "amount1", "sqrtP", "liquidity", "tick", "fee"])
        w.writeheader(); w.writerows(rows)
    return name, len(rows)

with ThreadPoolExecutor(6) as ex:
    for name, n in ex.map(grab, picked):
        print(f"  {name}: {n} swaps")
