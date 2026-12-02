"""Evergreen keeper: settles filled one-way bins and keeps auto-trail positions moving.

Anyone can run this; every action it takes is open to anyone and only executes the position
owner's own rules. It reads over JSON-RPC and sends through Foundry's `cast` (stdlib only).

    python keeper.py --positions 0x... --rpc https://rpc.elysium.kinetiq.xyz --account evg-keeper
    python keeper.py --positions 0x... --rpc http://127.0.0.1:8545 --unlocked 0xf39F...   # local Anvil

Each round, for every position:
  settleable(id) > 0   -> settle(id)   sells/buys the bins the price has fully crossed
  needsMark(id)        -> mark(id)     starts or clears an auto-trail position's clock
  reshape(id) succeeds -> reshape(id)  rebuilds a trailing ladder once its wait has passed
"""
import argparse, json, os, subprocess, sys, time, urllib.request

SEL = {"nextId": "0x61b8ce8c", "settleable": "0xd378d5d8", "needsMark": "0xceeac61b", "reshape": "0x3dff1382"}
CAST = os.path.join(os.path.expanduser("~"), ".foundry", "bin", "cast.exe" if os.name == "nt" else "cast")


def rpc(url, method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(url, body, {"Content-Type": "application/json", "User-Agent": "evergreen-keeper/0.1"})
    res = json.loads(urllib.request.urlopen(req, timeout=30).read())
    if "error" in res:
        raise RuntimeError(res["error"])
    return res["result"]


def call(url, to, data, sender=None):
    tx = {"to": to, "data": data}
    if sender:
        tx["from"] = sender
    return rpc(url, "eth_call", [tx, "latest"])


def arg(n):
    return hex(n)[2:].rjust(64, "0")


def send(a, fn, pid):
    cmd = [CAST, "send", a.positions, f"{fn}(uint256)", str(pid), "--rpc-url", a.rpc]
    cmd += ["--unlocked", "--from", a.unlocked] if a.unlocked else ["--account", a.account]
    if a.password_file:
        cmd += ["--password-file", a.password_file]
    out = subprocess.run(cmd, capture_output=True, text=True)
    ok = out.returncode == 0 and "status               1" in out.stdout
    print(f"  {fn}({pid}) {'ok' if ok else 'FAILED: ' + (out.stderr or out.stdout).strip()[-200:]}", flush=True)


def sender_address(a):
    if a.unlocked:
        return a.unlocked
    cmd = [CAST, "wallet", "address", "--account", a.account]
    if a.password_file:
        cmd += ["--password-file", a.password_file]
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


def round_once(a, me):
    n = int(call(a.rpc, a.positions, SEL["nextId"]), 16)
    for pid in range(1, n):
        try:
            if int(call(a.rpc, a.positions, SEL["settleable"] + arg(pid)), 16) > 0:
                send(a, "settle", pid)
            if int(call(a.rpc, a.positions, SEL["needsMark"] + arg(pid)), 16):
                send(a, "mark", pid)
            try:  # reshape only goes through for a non-owner when it is due
                call(a.rpc, a.positions, SEL["reshape"] + arg(pid), me)
                send(a, "reshape", pid)
            except RuntimeError:
                pass
        except RuntimeError:
            continue  # closed position, or a read hiccup; try again next round


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--positions", required=True)
    ap.add_argument("--rpc", required=True)
    ap.add_argument("--account", help="Foundry keystore name")
    ap.add_argument("--password-file")
    ap.add_argument("--unlocked", help="local Anvil only: an unlocked address to send from")
    ap.add_argument("--every", type=float, default=2.0, help="seconds between rounds")
    ap.add_argument("--once", action="store_true")
    a = ap.parse_args()
    if not (a.account or a.unlocked):
        sys.exit("give --account (a Foundry keystore) or --unlocked (local Anvil)")
    me = sender_address(a)
    print(f"keeper {me} watching {a.positions}", flush=True)
    while True:
        try:
            round_once(a, me)
        except Exception as e:  # keep running through RPC blips
            print("round failed:", e, flush=True)
        if a.once:
            break
        time.sleep(a.every)


if __name__ == "__main__":
    main()
