"""Export per-coin replays of the one-way take-profit ladder for the website's Results page.

    python export_web.py "data/active_*.csv.gz" ../web/data/backtest.json
"""
import csv, glob, gzip, json, os, statistics, sys
from sim import Hodl, Shaped, value

SPACING, HW, POINTS = 200, 23_027 // 200 * 200, 160  # bid-ask, x10 range, as in batch.py


def run(path):
    rows = [{k: int(v) for k, v in r.items()} for r in csv.DictReader(gzip.open(path, "rt"))]
    if len(rows) < 20:
        return None
    s0, t0 = rows[0]["sqrtP"] / 2 ** 96, rows[0]["tick"]
    y = 1e12 * s0 * s0  # memecoin amount worth 1 HYPE at the start
    hold, lad = Hodl(0, y), Shaped("bid-ask", 0, y, t0, SPACING, HW, settle=0)
    step = max(1, len(rows) // POINTS)
    path_ = []
    prev, sprev = t0, s0
    for i, r in enumerate(rows[1:], 1):
        s = r["sqrtP"] / 2 ** 96
        lad.before_swap(r["block"], prev, sprev)
        for st in (hold, lad):
            st.on_swap(r, prev, s, r["liquidity"])
        prev, sprev = r["tick"], s
        if i % step == 0 or i == len(rows) - 1:
            v = lambda st: value(*st.holdings(s), s, 0) + value(st.fees[0], st.fees[1], s, 0)
            path_.append([round((s0 / s) ** 2, 5), round(v(hold) / 1e12, 5), round(v(lad) / 1e12, 5)])
    return {"id": os.path.basename(path)[7:15], "swaps": len(rows), "path": path_}


coins = [c for f in sorted(glob.glob(sys.argv[1])) if (c := run(f))]
edges = [c["path"][-1][2] / c["path"][-1][1] - 1 for c in coins]
summary = {"coins": len(coins), "wins": sum(e > 0 for e in edges),
           "meanEdge": statistics.mean(edges), "medianEdge": statistics.median(edges)}
os.makedirs(os.path.dirname(sys.argv[2]), exist_ok=True)
json.dump({"summary": summary, "coins": coins}, open(sys.argv[2], "w"), separators=(",", ":"))
print(summary)
