# Backtest

Replays real Uniswap v4 swaps from Elysium and compares Evergreen's strategy with holding the
tokens, full-range liquidity and fixed ranges. `sim.py` mirrors `EvergreenHook` (base + limit
ranges, re-center on a later block, no swap when re-centering, fees paid out). See its docstring
for the model and its limits.

```
python survey.py 60000                          # busiest pools right now
python fetch.py kntq <poolId> 168               # a week of swaps -> data/kntq.csv.gz
python sim.py data/kntq.csv.gz --spacing 60 --widths 0.06,0.22,0.5 --delays-hours 0,1,6
```

The RPC sits behind Cloudflare, so requests send a `User-Agent`. Data files are git-ignored.
