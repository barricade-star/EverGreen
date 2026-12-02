"""Minimal JSON-RPC helpers for reading Elysium logs (stdlib only)."""
import json, time, urllib.request

RPC = "https://rpc.elysium.kinetiq.xyz"
POOL_MANAGER = "0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1"
SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
# Initialize(bytes32 indexed id, address indexed currency0, address indexed currency1, uint24 fee, int24 tickSpacing, address hooks, uint160 sqrtPriceX96, int24 tick)
INITIALIZE = "0xdd466e674ea557f56295e2d0218a125ea4b4f0f6f3307b95f85e6110838d6438"


def call(method, params, retries=6):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for i in range(retries):
        try:
            req = urllib.request.Request(RPC, body, {"Content-Type": "application/json", "User-Agent": "evergreen-backtest/0.1"})
            res = json.loads(urllib.request.urlopen(req, timeout=60).read())
            if "error" in res:
                raise RuntimeError(res["error"])
            return res["result"]
        except RuntimeError as e:
            if "limit exceeded" in str(e):
                raise
            time.sleep(1 + i * 2)
        except Exception:
            time.sleep(1 + i * 2)
    raise RuntimeError(f"{method} failed after {retries} tries")


def logs(from_block, to_block, topics):
    """Fetch logs, halving the window whenever the node's 10k-result cap is hit."""
    try:
        return call("eth_getLogs", [{"address": POOL_MANAGER, "fromBlock": hex(from_block),
                                     "toBlock": hex(to_block), "topics": topics}])
    except RuntimeError as e:
        if "limit exceeded" not in str(e) or to_block == from_block:
            raise
        mid = (from_block + to_block) // 2
        return logs(from_block, mid, topics) + logs(mid + 1, to_block, topics)


def int_from(word, bits=256):
    v = int(word, 16)
    return v - (1 << bits) if v >> (bits - 1) else v


def decode_swap(log):
    d = log["data"][2:]
    w = [d[i:i + 64] for i in range(0, len(d), 64)]
    return {
        "block": int(log["blockNumber"], 16),
        "amount0": int_from(w[0]),
        "amount1": int_from(w[1]),
        "sqrtP": int(w[2], 16),
        "liquidity": int(w[3], 16),
        "tick": int_from(w[4]),
        "fee": int(w[5], 16),
    }
