"""Run one strategy set over many pools and summarise. Values are in HYPE (token0).

    python batch.py "data/active_*.csv.gz"
"""
import csv, glob, gzip, statistics, sys
from sim import Hodl, Shaped, Evergreen, value, floor_tick

SPACING = 200
HW = {"×10": 23_027, "×100": 46_054, "×1000": 69_081}
WAIT_1H = 36_000


def strategies(x0, y0, t0, s0):
    out = [("hold both", Hodl(x0, y0), "both")]
    for size, hw in HW.items():
        hw = hw // SPACING * SPACING
        for shape in ("spot", "curve", "bid-ask"):
            out.append((f"{shape} {size} two-sided", Shaped(shape, x0, y0, t0, SPACING, hw), "both"))
        out.append((f"bid-ask {size} two-sided trail 1h", Shaped("bid-ask", x0, y0, t0, SPACING, hw, wait=WAIT_1H), "both"))
        # One-sided: put everything in one token (same total value), compare with holding that token.
        out.append((f"bid-ask {size} MEME-only (take profit)", Shaped("bid-ask", 0, 2 * y0, t0, SPACING, hw), "meme"))
        out.append((f"bid-ask {size} MEME-only trail 1h", Shaped("bid-ask", 0, 2 * y0, t0, SPACING, hw, wait=WAIT_1H), "meme"))
        out.append((f"bid-ask {size} HYPE-only (buy dips)", Shaped("bid-ask", 2 * x0, 0, t0, SPACING, hw), "hype"))
    for size in ("×10", "×100"):
        hw = HW[size] // SPACING * SPACING
        for label, delay in (("same block", 0), ("1 second", 10), ("1 minute", 600)):
            out.append((f"one-way {size} MEME-only, pull {label}", Shaped("bid-ask", 0, 2 * y0, t0, SPACING, hw, settle=delay), "meme"))
    out.append(("Evergreen v1 ±22% wait 1h", Evergreen(x0, y0, t0, s0, SPACING, 2000, WAIT_1H), "both"))
    return out


def run(path):
    rows = [{k: int(v) for k, v in r.items()} for r in csv.DictReader(gzip.open(path, "rt"))]
    if len(rows) < 20:
        return None
    s0 = rows[0]["sqrtP"] / 2 ** 96
    t0 = rows[0]["tick"]
    x0, y0 = 0.5e12, 0.5e12 * s0 * s0
    strats = strategies(x0, y0, t0, s0)
    prev, sprev = t0, s0
    for r in rows[1:]:
        s = r["sqrtP"] / 2 ** 96
        for _, st, _ in strats:
            if isinstance(st, (Evergreen, Shaped)):
                st.before_swap(r["block"], prev, sprev)
            st.on_swap(r, prev, s, r["liquidity"])
            if isinstance(st, Evergreen):
                st.after_swap(r["block"], r["tick"])
        prev, sprev = r["tick"], s
    base = {"both": value(x0, y0, sprev, 0), "meme": value(0, 2 * y0, sprev, 0), "hype": 2 * x0}
    meme_move = (s0 / sprev) ** 2 - 1  # memecoin price in HYPE
    res = {}
    for name, st, bench in strats:
        hx, hy = st.holdings(sprev)
        end = value(hx, hy, sprev, 0) + value(st.fees[0], st.fees[1], sprev, 0)
        res[name] = (end / 1e12 - 1, end / base[bench] - 1)
    return meme_move, len(rows), res


files = sorted(glob.glob(sys.argv[1]))
results = [(f, r) for f in files if (r := run(f))]
print(f"{len(results)} pools. Memecoin price change over each pool's life (in HYPE):")
print("  " + ", ".join(f"{m * 100:+.0f}%" for _, (m, _, _) in results))
names = list(results[0][1][2].keys())
pct = lambda v: f"{v * 100:+.0f}%"
print(f"\n{'strategy':<38}{'median value':>13}{'median vs its hold':>20}{'beats hold in':>15}")
for n in names:
    vals = [r[2][n][0] for _, r in results]
    vs = [r[2][n][1] for _, r in results]
    wins = sum(v > 0 for v in vs)
    print(f"{n:<38}{pct(statistics.median(vals)):>13}{pct(statistics.median(vs)):>20}{wins:>9}/{len(vs)}")
