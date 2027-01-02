"""Build and check one explicit Bitcoin Core payout. Never log signed material."""
import argparse
from decimal import Decimal
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate JSON field")
    return obj


def parse(data):
    return json.loads(data, parse_float=Decimal, object_pairs_hook=unique)


def sats(value):
    require(type(value) in (Decimal, int) and 0 < value <= 21_000_000, "invalid BTC amount")
    amount = value * 100_000_000
    require(amount == int(amount), "fractional satoshi")
    return int(amount)


def point(row):
    txid, n = row["txid"], row["vout"]
    require(re.fullmatch("[0-9a-f]{64}", txid) and type(n) is int and 0 <= n < 2**32,
            "invalid outpoint")
    return txid, n


def publish_intent(path, data):
    # A complete, durable, no-clobber record must precede any broadcast.
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        try:
            f.write(json.dumps(data, sort_keys=True).encode())
            f.flush()
            os.fsync(f.fileno())
            os.link(f.name, path)
        finally:
            os.unlink(f.name)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def payout(a):
    cli = shlex.split(os.getenv("BITCOIN_CLI", "bitcoin-cli"))
    require(cli and re.fullmatch(r"[0-9]+(?:\.[0-9]{1,3})?", a.rate)
            and Decimal(a.rate) > 0 and a.max_fee > 0 and a.min_net > 0, "invalid payout limits")
    require(all(re.fullmatch("[a-zA-Z0-9]+", s) for s in (a.lock, a.destination)), "invalid address")

    def rpc(method, *params, raw=None, wallet=False):
        args = cli + (["-rpcwallet=" + a.wallet] if wallet else [])
        if raw is not None:
            args.append("-stdin")
        result = subprocess.run([*args, method, *params], capture_output=True,
                                input=None if raw is None else (raw + "\n").encode(), timeout=90)
        require(result.returncode == 0, method + " failed, check node and payout journal")
        if method == "sendrawtransaction":
            return result.stdout.decode().strip()
        return parse(result.stdout)

    def script(address):
        result = rpc("validateaddress", address)
        require(result["isvalid"] is True and re.fullmatch("(?:[0-9a-f]{2})+", result["scriptPubKey"]),
                "invalid address for network")
        return result["scriptPubKey"]

    require(rpc("getblockchaininfo")["chain"] == a.chain, "wrong Bitcoin network")
    lock, dest = script(a.lock), script(a.destination)
    require(re.fullmatch("5120[0-9a-f]{64}", lock) and lock != dest, "invalid lock or self payment")
    selected = {}
    for item in [a.funding, *a.extra]:
        txid, index, value = item.split(":")
        key = point(dict(txid=txid, vout=int(index)))
        require(key not in selected and int(value) > 0, "invalid or duplicate input")
        selected[key] = int(value)
    total = sum(selected.values())
    inputs = [dict(txid=t, vout=n) for t, n in selected]
    intent = dict(chain=a.chain, wallet=a.wallet, lock=lock, destination=dest,
                  coins=[a.funding, *a.extra], rate=a.rate, maximum=a.max_fee, minimum=a.min_net)

    def verify(tx):
        require(re.fullmatch("[0-9a-f]{64}", tx["txid"]), "invalid transaction ID")
        vin, outputs, size = tx["vin"], tx["vout"], tx["vsize"]
        require(len(vin) == len(selected) and {point(i) for i in vin} == set(selected),
                "unexpected inputs")
        require(len(outputs) == 1 and outputs[0]["scriptPubKey"]["hex"] == dest,
                "unexpected payout destination")
        net = sats(outputs[0]["value"])
        fee = total - net
        require(type(size) is int and size > 0 and 0 < fee <= a.max_fee
                and fee <= Decimal(a.rate) * size and net >= a.min_net, "payout outside limits")
        return dict(txid=tx["txid"], net=net, fee=fee)

    if os.path.lexists(a.journal):
        saved = parse(a.journal.read_bytes())
        require(saved["intent"] == intent, "journal belongs to another payout")
        tid = saved["payment"]["txid"]
        require(re.fullmatch("[0-9a-f]{64}", tid), "invalid journal")
        known = rpc("gettransaction", tid, "false", "true", wallet=True)
        require(known["txid"] == tid and type(known["confirmations"]) is int
                and known["confirmations"] >= 0 and not known.get("walletconflicts")
                and not any(d.get("abandoned") for d in known["details"])
                and verify(known["decoded"]) == saved["payment"], "reconcile saved payout manually")
        return tid

    rows = rpc("listunspent", "1", "9999999", json.dumps([a.lock]), "true", wallet=True)
    available = {point(row): row for row in rows}
    require(len(available) == len(rows), "duplicate wallet output")
    if available.keys() - selected.keys():
        print("Other lock outputs excluded. Retain the wallet for separate recovery.", file=sys.stderr)
    for key, value in selected.items():
        row = available.get(key)
        require(row and row["safe"] is True and row["scriptPubKey"] == lock
                and sats(row["amount"]) == value, "expected wallet output unavailable")
        coin = rpc("gettxout", key[0], str(key[1]), "true")
        require(coin and type(coin["confirmations"]) is int and coin["confirmations"] >= 1
                and coin["scriptPubKey"]["hex"] == lock and sats(coin["value"]) == value,
                "funding output unavailable or mismatched")

    candidate = rpc("sendall", json.dumps([a.destination]), "null", "unset", a.rate,
                    json.dumps(dict(inputs=inputs, add_to_wallet=False)), wallet=True)
    require(candidate["complete"] is True, "incomplete payout")
    raw = candidate["hex"]
    require(re.fullmatch("(?:[0-9a-f]{2})+", raw), "invalid transaction encoding")
    payment = verify(rpc("decoderawtransaction", raw=raw))
    tid = payment["txid"]
    require(candidate.get("txid", tid) == tid, "candidate ID mismatch")
    publish_intent(a.journal, dict(intent=intent, payment=payment))
    require(rpc("sendrawtransaction", raw=raw) == tid, "uncertain broadcast, reconcile journal")
    return tid


if __name__ == "__main__":
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("wallet")
    parser.add_argument("destination")
    parser.add_argument("--chain", required=True, choices=["main", "signet", "regtest", "test", "testnet4"])
    parser.add_argument("--lock", required=True)
    parser.add_argument("--funding", required=True, metavar="TXID:VOUT:SATS")
    parser.add_argument("--extra", action="append", default=[], metavar="TXID:VOUT:SATS")
    parser.add_argument("--rate", default="2")
    parser.add_argument("--max-fee", type=int, required=True)
    parser.add_argument("--min-net", type=int, required=True)
    parser.add_argument("--journal", type=Path, required=True)
    try:
        print("txid", payout(parser.parse_args()))
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, LookupError, ArithmeticError):
        sys.exit("Payout stopped. Check node and journal before retrying. Never discard a pending journal.")
