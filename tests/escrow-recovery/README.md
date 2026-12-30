# Recovering the refund side of an expired swap

This offline regression uses Node 20.20 or 25. From the V2 root, point the runner
at a populated swap-wallet cache. Alternatively, with the pinned Classic revision
already in a local clone, prepare a temporary cache as follows.

```sh
classic=/path/to/tacit
revision=1483cf6987e2731e52866541eac57065f75690a9
cache=$(mktemp -d)
for name in deps pq; do
  GIT_NO_LAZY_FETCH=1 git -C "$classic" show "$revision:dapp/vendor/tacit-$name.min.js" > "$cache/$name" || exit 1
  mv "$cache/$name" "$cache/$(shasum -a 256 "$cache/$name" | cut -d' ' -f1)"
done
node tests/escrow-recovery/run.mjs "$cache"
```

The runner checks both Classic bundles against pinned SHA-256 digests and stages them with V2 sources in
a temporary directory. No installation, download, wallet connection or transaction.
Fixtures use a fixed synthetic root and the production Scanner. They supply decoded
pool events, ABI-encoded escrow logs and synthetic contract state.

## Reading the result

Start each replay from a fresh pool scan at the escrow snapshot block. Match the first nullifier to a spent
note of the same asset. Match the refund inner to a numbered deposit in the
restored window and require the empty memo commitment before suggesting an action.
A lock at its deadline is still claimable. Only later is refund possible.
Refunded alone does not establish payment. RefundOwed suggests settlement.
A public withdrawal is a separate outcome and does not establish that the wallet
controls the fallback. Never suggest withdrawing publicly. Claimed includes
claim-side funds still owed, since neither permits a refund.

[SwapEscrow](../../contracts/poolv2/src/SwapEscrow.sol#L35-L37) catches a failed
shield. An estimated gas limit can therefore let a refund succeed but leave
funds owed. Until settlement the designated fallback can withdraw them publicly.
The replay checks the outcome events and state instead of assuming a successful
receipt credited a private note.

A Paid refund needs a matching pool note at the event index. Finding that note
does not mean it remains unspent. The pool scanner alone computes balances.
A wider rescan can resolve an unknown destination or missing note. A missing
original input note can hide a lock entirely. Empty results cannot prove absence.

## Trust boundary

Supply complete canonical logs for one known deployment in chain order, lowercase
hex and bigint positions, plus the settled block height (`block`), timestamp and numeric stateOf
entries for every lock at that block. The scanner's last applied height must equal
that height, and logs cannot extend beyond it. A pool index can pay only one lock.
The caller must establish finality and block identity. Heights alone cannot detect
a same-height reorg. Rebuild after a reorg. Missing transitions
or state disagreement reject the snapshot. This does not authenticate the source,
detect simultaneous omissions from both inputs, or check consensus. A live design
would need consistent private reads and coverage guarantees. Do not send matched
lock IDs to a provider. Results stay local and contain no signing data.
This does not exercise Bitcoin settlement, construct transactions, change the live
wallet or verify a deployed service.

## Wallet recovery from offline history

Rows cover locks **funded by this wallet**. A lock funded by someone else
does not appear just because its claim would pay this wallet, even if that
claim is still owed. A shielded payout can still appear in the pool scan.

Call `wallet.escrowRecovery(checkpoint, history, { wide: true })` with trusted,
normalized offline data. Omit the third argument for the ordinary scan.
The method builds a separate Scanner from deployment, so an interrupted wallet
can recover without opening a saved scan or changing any live balance, holds,
deposit numbers or storage. The local deposit counter can extend the initial
window up to 500. Wide mode tries 500 numbers past each discovery. A larger gap
or missing inputs can hide a lock. Empty rows do not establish absence.

- Supply an independent checkpoint with bigint chainId, block, timestamp (seconds)
  and poolRoot, plus lowercase pool, escrow and blockHash. The caller must verify
  the deployment pair, finality and canonical ancestry.
- History repeats those fields except poolRoot. Include bigint from (the wallet's
  deployment block), complete set to true, and stateOf as a Map from every lock
  ID to its numeric state. Provide ordered poolLogs (Shielded and Transacted) and
  logs (the seven escrow events). Each ABI log carries address, topics, data,
  blockHash, transactionHash and bigint blockNumber and logIndex. Use lowercase hex.
- The result contains block, blockHash and rows. Each row gives the local lock ID,
  deadline in seconds, status and a descriptive action label only. Keep it private.
  A claim closes the refund path but says nothing about Bitcoin settlement.
  Discard results if the checkpoint changes. Never sum these rows into balances.

Checks for matching transactions, positions and pool root catch inconsistent inputs.
They cannot authenticate a supplied history or prove it is complete. In particular
a spend with no outputs leaves the pool root unchanged. The low-level discover
function is for scanner regressions only and skips the deployment and log joins.
