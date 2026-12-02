"""Backtest Evergreen's strategy on real Uniswap v4 swaps from Elysium.

    python sim.py data/kntq.csv.gz [--numeraire 0|1] [--spacing 60]

Model
  * Our liquidity is a small extra LP inside the real pool. Each swap pays its real fee (from the
    Swap event) on the input amount; we earn  L_ours / (L_pool + L_ours)  of it while in range,
    pro-rated by how much of the swap's price move happened inside our range.
  * We don't move the price or change anyone's routing. That is fair only while we're small.
  * Evergreen mirrors EvergreenHook: base range = floor(tick) - halfWidth .. floor(tick) + spacing
    + halfWidth. Out of range after a swap -> re-center at the first swap in a LATER block. A
    re-center never swaps: whatever doesn't fit the new base range goes one-sided into the limit
    range just above or below the price. Fees are paid out, not compounded.
  * Gas is ignored (re-centers ride on traders' swaps).
Values are in the numeraire token (default token0 = HYPE).
"""
import argparse, csv, gzip, math

MIN_TICK, MAX_TICK = -887272, 887272


def sp(tick):  # sqrt price at a tick, raw units
    return 1.0001 ** (tick / 2)


def amounts(L, lo, hi, s):
    sa, sb = sp(lo), sp(hi)
    if s <= sa:
        return L * (1 / sa - 1 / sb), 0.0
    if s >= sb:
        return 0.0, L * (sb - sa)
    return L * (1 / s - 1 / sb), L * (s - sa)


def liq_for(x, y, lo, hi, s):
    sa, sb = sp(lo), sp(hi)
    if s <= sa:
        return x / (1 / sa - 1 / sb)
    if s >= sb:
        return y / (sb - sa)
    # Inside the range a position needs both tokens, so the scarcer one limits it (0 if one is missing),
    # exactly like LiquidityAmounts.getLiquidityForAmounts.
    return min(x / (1 / s - 1 / sb), y / (s - sa))


def floor_tick(t, spacing):
    return (t // spacing) * spacing


def overlap(t0, t1, lo, hi):
    """Fraction of a move from tick t0 to t1 that happened inside [lo, hi)."""
    a, b = min(t0, t1), max(t0, t1)
    if a == b:
        return 1.0 if lo <= a < hi else 0.0
    return max(0, min(b, hi) - max(a, lo)) / (b - a)


class Position:
    def __init__(self, L, lo, hi):
        self.L, self.lo, self.hi = L, lo, hi


class Strategy:
    """A set of positions plus idle tokens; subclasses decide when to move them."""

    def __init__(self, name):
        self.name = name
        self.pos = []
        self.idle = [0.0, 0.0]
        self.fees = [0.0, 0.0]
        self.rebalances = 0
        self.in_range_swaps = 0

    def holdings(self, s):
        x, y = self.idle
        for p in self.pos:
            a, b = amounts(p.L, p.lo, p.hi, s)
            x, y = x + a, y + b
        return x, y

    def on_swap(self, row, prev_tick, s_after, pool_L):
        tick = row["tick"]
        if pool_L == 0:
            return  # the swap ran through empty ticks; with us there it would have gone differently

        ours = sum(p.L for p in self.pos if p.lo <= tick < p.hi)
        in_tok = 0 if row["amount0"] < 0 else 1
        fee_amt = abs(row["amount0"] if in_tok == 0 else row["amount1"]) * row["fee"] / 1e6
        earned = 0.0
        for p in self.pos:
            frac = overlap(prev_tick, tick, p.lo, p.hi)
            if frac:
                earned += fee_amt * frac * p.L / (pool_L + max(ours, p.L))
        self.fees[in_tok] += earned
        if any(p.lo <= tick < p.hi for p in self.pos):
            self.in_range_swaps += 1


class Hodl(Strategy):
    def __init__(self, x, y):
        super().__init__("hold tokens")
        self.idle = [x, y]


class Static(Strategy):
    def __init__(self, name, x, y, lo, hi, s):
        super().__init__(name)
        L = liq_for(x, y, lo, hi, s)
        self.pos = [Position(L, lo, hi)]
        ux, uy = amounts(L, lo, hi, s)
        self.idle = [x - ux, y - uy]


class Evergreen(Strategy):
    def __init__(self, x, y, tick, s, spacing, half_width, delay=1):
        label = f"Evergreen ±{(1.0001 ** half_width - 1) * 100:.0f}%"
        super().__init__(label if delay == 1 else f"{label} wait {delay / 36_000:g}h")
        self.spacing, self.hw, self.delay = spacing, half_width, delay
        self.out_since = None
        self.idle = [x, y]
        self._place(tick, s)

    def _clamp(self, lo, hi):
        mn, mx = (MIN_TICK // self.spacing) * self.spacing, (MAX_TICK // self.spacing) * self.spacing
        return max(lo, mn), min(hi, mx)

    def _place(self, tick, s):
        x, y = self.holdings(s)
        self.pos, self.idle = [], [x, y]
        f = floor_tick(tick, self.spacing)
        lo, hi = self._clamp(f - self.hw, f + self.spacing + self.hw)
        self.base = (lo, hi)  # the contract tracks the base range even when it holds no liquidity
        L = liq_for(x, y, lo, hi, s)
        if L > 0:
            ux, uy = amounts(L, lo, hi, s)
            self.pos.append(Position(L, lo, hi))
            x, y = x - ux, y - uy
        # leftovers go one-sided: token0 just above the price, token1 just below
        alo, ahi = self._clamp(f + self.spacing, f + self.spacing + 2 * self.hw)
        blo, bhi = self._clamp(f - 2 * self.hw, f)
        la = x / (1 / sp(alo) - 1 / sp(ahi)) if x > 0 and alo > tick else 0
        lb = y / (sp(bhi) - sp(blo)) if y > 0 and bhi <= tick else 0
        if la >= lb and la > 0:
            self.pos.append(Position(la, alo, ahi)); x = 0.0
        elif lb > 0:
            self.pos.append(Position(lb, blo, bhi)); y = 0.0
        self.idle = [max(x, 0.0), max(y, 0.0)]

    def before_swap(self, block, tick, s):
        if self.out_since is not None and block >= self.out_since + self.delay:
            lo, hi = self.base
            if not (lo <= tick < hi):
                self._place(tick, s)
                self.rebalances += 1
            self.out_since = None

    def after_swap(self, block, tick):
        lo, hi = self.base
        if not (lo <= tick < hi):
            if self.out_since is None:
                self.out_since = block
        else:
            self.out_since = None


class Shaped(Strategy):
    """Delta-style ladder, mirroring EvergreenPositions.

    `bins` bins on each side of the price; bins above hold token0, bins below hold token1. The shape
    sets each bin's share by its distance d (1 = nearest): spot equal, curve n + 1 - d, bid-ask d.
    With `wait` (blocks) set, the ladder is rebuilt around the price once the price has been outside
    the whole ladder that long (EvergreenPositions.reshape). Rebuilding never swaps.
    """

    WEIGHTS = {"spot": lambda d, n: 1, "curve": lambda d, n: n + 1 - d, "bid-ask": lambda d, n: d}

    def __init__(self, shape, x, y, tick, spacing, half_width, bins=20, wait=None, label=None, settle=None):
        size = f"×{1.0001 ** half_width:.0f}" if half_width > 7000 else f"±{(1.0001 ** half_width - 1) * 100:.0f}%"
        super().__init__(label or f"{shape} {size}" + (f" trail {wait / 36_000:g}h" if wait else ""))
        self.shape, self.bins, self.spacing, self.wait = shape, bins, spacing, wait
        # settle: pull a bin out once the price has fully crossed it and stayed past it for `settle`
        # blocks, keeping the converted tokens (a one-way limit order). None = never.
        self.settle, self.crossed = settle, {}
        self.width = max(spacing, (half_width // bins) // spacing * spacing)
        self.out_since = None
        self.idle = [x, y]
        self._place(tick)

    def _place(self, tick):
        x, y = self.idle
        f = floor_tick(tick, self.spacing)
        self.span_anchor = f
        self.span = (f - self.bins * self.width, f + self.spacing + self.bins * self.width)
        w = [self.WEIGHTS[self.shape](d, self.bins) for d in range(1, self.bins + 1)]
        self.pos = []
        for d in range(1, self.bins + 1):
            lo, hi = f + self.spacing + (d - 1) * self.width, f + self.spacing + d * self.width
            if x > 0:
                self.pos.append(Position(x * w[d - 1] / sum(w) / (1 / sp(lo) - 1 / sp(hi)), lo, hi))
            lo, hi = f - d * self.width, f - (d - 1) * self.width
            if y > 0:
                self.pos.append(Position(y * w[d - 1] / sum(w) / (sp(hi) - sp(lo)), lo, hi))
        self.idle = [0.0, 0.0]

    def settle_bins(self, block, tick):
        if self.settle is None:
            return
        keep = []
        for p in self.pos:
            done = tick < p.lo if p.hi <= self.span_anchor else tick >= p.hi  # token1 bin sold / token0 bin bought
            if not done:
                self.crossed.pop(id(p), None)
                keep.append(p)
                continue
            since = self.crossed.setdefault(id(p), block)
            if block >= since + self.settle:
                a, b = amounts(p.L, p.lo, p.hi, sp(tick))
                self.idle = [self.idle[0] + a, self.idle[1] + b]
                self.rebalances += 1
            else:
                keep.append(p)
        self.pos = keep

    def before_swap(self, block, tick, s):
        self.settle_bins(block, tick)
        if not self.wait:
            return
        lo, hi = self.span
        if lo <= tick < hi:
            self.out_since = None
        elif self.out_since is None:
            self.out_since = block
        elif block >= self.out_since + self.wait:
            self.idle = list(self.holdings(s))
            self._place(tick)
            self.rebalances += 1
            self.out_since = None


def value(x, y, s, numeraire):
    P = s * s  # token1 per token0, raw
    return x + y / P if numeraire == 0 else x * P + y


def run(path, numeraire, spacing, widths, delays=(1,), shapes=()):
    rows = []
    with gzip.open(path, "rt") as f:
        for r in csv.DictReader(f):
            rows.append({k: int(v) for k, v in r.items()})
    if len(rows) < 2:
        raise SystemExit("not enough swaps")
    s0 = rows[0]["sqrtP"] / 2 ** 96
    t0 = rows[0]["tick"]
    # Start with 1 unit of value split 50/50, in raw token units.
    P0 = s0 * s0
    if numeraire == 0:
        x0, y0 = 0.5, 0.5 * P0
    else:
        x0, y0 = 0.5 / P0, 0.5
    scale = 1e12  # in raw units, so we stay tiny next to the pool's real liquidity
    x0, y0 = x0 * scale, y0 * scale

    strategies = [Hodl(x0, y0),
                  Static("full range", x0, y0, (MIN_TICK // spacing) * spacing, (MAX_TICK // spacing) * spacing, s0)]
    for w in widths:
        hw = max(spacing, round(math.log(1 + w) / math.log(1.0001) / spacing) * spacing)
        f = floor_tick(t0, spacing)
        strategies.append(Static(f"fixed ±{w * 100:.0f}%", x0, y0, f - hw, f + spacing + hw, s0))
        for d in delays:
            strategies.append(Evergreen(x0, y0, t0, s0, spacing, hw, d))
        for shape in shapes:
            strategies.append(Shaped(shape, x0, y0, t0, spacing, hw))

    prev_tick, s_prev = t0, s0
    for r in rows[1:]:
        s = r["sqrtP"] / 2 ** 96
        for st in strategies:
            if isinstance(st, (Evergreen, Shaped)):
                st.before_swap(r["block"], prev_tick, s_prev)
            st.on_swap(r, prev_tick, s, r["liquidity"])
            if isinstance(st, Evergreen):
                st.after_swap(r["block"], r["tick"])
        prev_tick, s_prev = r["tick"], s

    hours = (rows[-1]["block"] - rows[0]["block"]) / 36_000
    price_move = (s_prev / s0) ** 2 - 1
    start_val = value(x0, y0, s0, numeraire)
    hodl_end = value(x0, y0, s_prev, numeraire)
    print(f"\n{path}: {len(rows):,} swaps over {hours:.0f}h, price (token1 per token0) moved {price_move * 100:+.1f}%")
    print(f"{'strategy':<18}{'fees':>9}{'value change':>14}{'vs holding':>12}{'in range':>10}{'re-centers':>12}")
    out = []
    for st in strategies:
        x, y = st.holdings(s_prev)
        fees = value(st.fees[0], st.fees[1], s_prev, numeraire)
        end = value(x, y, s_prev, numeraire) + fees
        pct = lambda v: f"{v * 100:+.2f}%"
        print(f"{st.name:<18}{pct(fees / start_val):>9}{pct(end / start_val - 1):>14}"
              f"{pct(end / hodl_end - 1):>12}{st.in_range_swaps / (len(rows) - 1) * 100:>9.0f}%{st.rebalances:>12}")
        out.append((st.name, fees / start_val, end / hodl_end - 1, st.rebalances))
    return out


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("path")
    ap.add_argument("--numeraire", type=int, default=0)
    ap.add_argument("--spacing", type=int, default=60)
    ap.add_argument("--widths", default="0.06,0.22,0.5")
    ap.add_argument("--delays-hours", default="0", help="extra wait before re-centering, e.g. 0,1,6")
    ap.add_argument("--shapes", default="", help="Delta-style shapes to add, e.g. spot,curve,bid-ask")
    a = ap.parse_args()
    delays = [max(1, int(float(h) * 36_000)) for h in a.delays_hours.split(",")]
    shapes = [s for s in a.shapes.split(",") if s]
    run(a.path, a.numeraire, a.spacing, [float(w) for w in a.widths.split(",")], delays, shapes)
