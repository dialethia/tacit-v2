import assert from 'node:assert/strict';
import { bytesToHex, hexToBytes, keccak_256, sha256 } from '../../dapp/vendor/tacit-deps.min.js';
import { poolKeys } from '../../dapp/pool-v2/keys.js';
import { ASSET, leafOf } from '../../dapp/pool-v2/model.js';
import { Scanner, WIDE_GAP } from '../../dapp/pool-v2/scan.js';
import { createPoolV2Wallet } from '../../dapp/pool-v2/wallet.js';
import { TOPIC, word, topicOf, escrowTerms } from '../../dapp/pool-v2/abi.js';
import { discover } from '../../dapp/pool-v2/escrow-recovery.js';

const at = { chainId: 31337n, pool: '0x' + '22'.repeat(20) };
const escrow = '0x' + '33'.repeat(20), asset = ASSET.ETH, units = 7n;
const keys = () => poolKeys(new Uint8Array(32).fill(42), at);
const inner = keys().depositInner(1);
const shield = (index, dest) => ({ kind: 'Shielded', asset, index, units, inner: dest,
  leaf: leafOf(asset, units, dest), memo: new Uint8Array() });
const deposit = shield(0n, keys().depositInner(0));
const before = new Scanner(keys());
before.apply(deposit);
const nf = before.notes[0].nf;
const spent = { kind: 'Transacted', asset, nf: [nf, 0n], out: [0n, 0n] };
function restore(gap, events = [deposit, spent]) {
  const scanner = new Scanner(keys(), { gap });
  for (const e of events) scanner.apply(e);
  // apply() replays individual events. Supply the fixture's scan height as sync() would.
  scanner.block = 15n;
  return scanner;
}
const destination = '0x' + '44'.repeat(20);
const terms = { asset, units, deadline: 1000n, claimInner: 77n, refundInner: inner,
  hashlock: '0x' + bytesToHex(sha256(hexToBytes(word(12n)))),
  claimMemoHash: topicOf(''), refundMemoHash: topicOf(''),
  refundFallback: destination, claimFallback: '0x' + '55'.repeat(20) };
const refund = ['Refunded(bytes32)'], owed = ['Owed(bytes32,bool)', 0n];
const paid = ['Paid(bytes32,bool,uint256)', 0n, 2n];
const claim = ['ClaimedHash(bytes32,bytes32)', 12n];
const withdrawal = ['Withdrawn(bytes32,address)', destination];
// Locked topic independently generated with cast keccak over the Solidity signature.
function snapshot(events = [], state = 1, changes = {}, first = nf) {
  const data = word(first) + escrowTerms({ ...terms, ...changes });
  const id = '0x' + bytesToHex(keccak_256(hexToBytes(data)));
  const log = (topic, payload, i) => ({ address: escrow, topics: [topic, id], data: '0x' + payload,
    blockNumber: i === 0 ? 10n : i <= 2 ? 12n : 13n, logIndex: BigInt(i) });
  const logs = [log('0x5b6738a3f765c67fbb29aa49db8ab04bf3d8f48734dee03d6d165a079154373c', data, 0),
    ...events.map(([sig, ...args], i) => log(topicOf(sig), args.map(word).join(''), i + 1))];
  return { escrow, block: 15n, logs, stateOf: new Map([[id, state]]), timestamp: 1001n };
}

const wallet = restore();
let count = 0;
function check(history, status, action = 'none', scan = wallet) {
  const balance = scan.balance(asset);
  const expected = [{ id: history.logs[0].topics[1], deadline: 1000n, status, action }];
  for (let i = 0; i < 2; i++) assert.deepEqual(discover(scan, history), expected);
  assert.equal(scan.balance(asset), balance);
  count++;
}
check({ ...snapshot(), timestamp: 999n }, 'active');
check({ ...snapshot(), timestamp: 1000n }, 'active');
check(snapshot(), 'expired', 'refund');
check(snapshot([], 1, { hashlock: 0n, adaptorX: 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798n }), 'expired', 'refund');
check(snapshot([refund, owed], 3), 'refund-owed', 'settle');
check(snapshot([refund, owed, withdrawal], 4), 'public-withdrawal');
check(snapshot([claim, ['Owed(bytes32,bool)', 1n]], 2), 'claimed');
check(snapshot([claim, ['Paid(bytes32,bool,uint256)', 1n, 2n]], 4), 'claimed');
check(snapshot([refund, paid], 4), 'check-pool-scan');
check(snapshot([], 1, { refundMemoHash: 1n }), 'check-destination');
const distant = keys().depositInner(23);
check(snapshot([], 1, { refundInner: distant }), 'check-destination');
check(snapshot([], 1, { refundInner: distant }), 'expired', 'refund', restore(WIDE_GAP));
assert.deepEqual(discover(wallet, snapshot([], 1, {}, nf + 1n)), []);
assert.deepEqual(discover(restore(undefined, [deposit]), snapshot()), []);
assert.equal(wallet.balance(asset), 0n);
const credited = restore(undefined, [deposit, spent, shield(2n, inner), shield(2n, inner)]);
check(snapshot([refund, paid], 4), 'refund-note-found', 'none', credited);
check(snapshot([refund, owed, paid], 4), 'refund-note-found', 'none', credited);
assert.equal(credited.balance(asset), units);
credited.apply({ ...spent, nf: [credited.notes[1].nf, 0n] });
check(snapshot([refund, paid], 4), 'refund-note-found', 'none', credited);
assert.equal(credited.balance(asset), 0n);

const late = snapshot([refund, paid], 4, { refundInner: distant });
const lateEvents = [deposit, spent, shield(2n, distant)];
check(late, 'check-pool-scan', 'none', restore(undefined, lateEvents));
check(late, 'refund-note-found', 'none', restore(WIDE_GAP, lateEvents));
const mixed = snapshot();
const foreign = snapshot([], 1, {}, nf + 1n);
mixed.logs.push({ ...foreign.logs[0], logIndex: 1n });
mixed.stateOf = new Map([...mixed.stateOf, ...foreign.stateOf]);
check(mixed, 'expired', 'refund');
const wrongLeaf = restore(undefined, [deposit, spent, shield(2n, distant)]);
check(snapshot([refund, paid], 4), 'check-pool-scan', 'none', wrongLeaf);

// Distinguish the right note at the wrong index from a different note at the right index.
check(snapshot([refund, ['Paid(bytes32,bool,uint256)', 0n, 4n]], 4), 'check-pool-scan', 'none', credited);
const otherNote = restore(undefined, [deposit, spent, shield(2n, keys().depositInner(2))]);
check(snapshot([refund, paid], 4), 'check-pool-scan', 'none', otherNote);
const claimOwed = [claim, ['Owed(bytes32,bool)', 1n]];
check(snapshot([...claimOwed, ['Withdrawn(bytes32,address)', terms.claimFallback]], 4), 'claimed');
assert.deepEqual(discover(wallet, snapshot([], 1, { asset: ASSET.TXBTC })), []);
const broken = restore();
broken.broken = true;
assert.throws(() => discover(broken, snapshot()), /inconsistent escrow/);

const bad = [
  { ...snapshot(), block: 14n }, { ...snapshot(), block: 16n }, { ...snapshot(), block: undefined },
  { ...snapshot(), logs: [] }, snapshot([], 1, { units: 0n }),
  snapshot([...claimOwed, withdrawal], 4), snapshot([refund], 4),
  snapshot([], 4), snapshot([refund], 3), snapshot([refund, owed], 1),
  snapshot([refund, paid, paid], 4), snapshot([refund, owed, ['Withdrawn(bytes32,address)', 8n]], 4),
  snapshot([claim, owed], 2), snapshot([paid], 4), snapshot([refund, claim], 4),
  { ...snapshot([refund, paid], 4), timestamp: 1000n }];
for (const edit of [{ removed: true }, { address: at.pool }, { data: '0x' }, { data: '0x' + word(0).repeat(13) }]) {
  const h = snapshot();
  Object.assign(h.logs[0], edit);
  bad.push(h);
}
// Keep other fields valid so only the targeted guard rejects each history.
const future = snapshot();
future.logs[0].blockNumber = 16n;
bad.push(future);
const wrongId = snapshot();
const forged = '0x' + 'ff'.repeat(32);
wrongId.logs[0].topics[1] = forged;
wrongId.stateOf = new Map([[forged, 1]]);
bad.push(wrongId);
const repeated = snapshot();
repeated.logs.push({ ...repeated.logs[0], logIndex: 1n });
bad.push(repeated);
const tied = structuredClone(mixed);
tied.logs[1].logIndex = 0n;
bad.push(tied);
const unordered = snapshot([refund, paid], 4);
unordered.logs.reverse();
bad.push(unordered);
const duplicate = snapshot();
duplicate.logs.push(duplicate.logs[0]);
bad.push(duplicate);
// A foreign claim and a wallet refund must not reuse a pool index.
function twoPayouts(index) {
  const ours = snapshot([refund, paid], 4);
  const theirs = snapshot([claim, ['Paid(bytes32,bool,uint256)', 1n, index]], 4, {}, nf + 1n);
  ours.logs.push(...theirs.logs.map(e => ({ ...e, blockNumber: e.blockNumber + 3n })));
  ours.stateOf = new Map([...ours.stateOf, ...theirs.stateOf]);
  return ours;
}
check(twoPayouts(4n), 'refund-note-found', 'none', credited);
bad.push(twoPayouts(2n));
for (const h of bad) assert.throws(() => discover(wallet, h), /inconsistent escrow/);
console.log(count, 'replayed outcomes, 3 excluded inputs, broken scanner refused,', bad.length, 'invalid snapshots rejected');

// Exercise the public wallet with ABI logs, independent of its live scan and RPC.
const hash = n => '0x' + word(n);
const position = (blockNumber, logIndex) => ({ blockNumber, logIndex,
  blockHash: hash(blockNumber), transactionHash: hash(blockNumber + 100n) });
const poolLog = (topic, height, index, words) => ({
  ...position(height, index), address: at.pool, data: '0x' + words.map(word).join(''),
  topics: topic === TOPIC.Shielded ? [topic, hash(asset), hash(1n)] : [topic, hash(asset)],
});
const shieldLog = (e, height, index) => poolLog(TOPIC.Shielded, height, index,
  [e.leaf, e.index, e.units, e.inner, 160, 0]);
function history(h = snapshot(), payout) {
  const poolLogs = [shieldLog(deposit, 8n, 0n),
    poolLog(TOPIC.Transacted, 10n, 0n, [nf, 0, 0, 0, 2, 224, 256, 0, 0])];
  const logs = h.logs.map(l => ({ ...l, ...position(l.blockNumber, l.logIndex * 2n + 1n) }));
  if (payout) poolLogs.push(shieldLog(payout, logs.at(-1).blockNumber, logs.at(-1).logIndex - 1n));
  return { ...at, ...h, from: 5n, blockHash: hash(h.block), complete: true, poolLogs, logs };
}
const anchor = { ...at, escrow, block: 15n, blockHash: hash(15n), timestamp: 1001n, poolRoot: wallet.tree.root() };
const forbidden = () => assert.fail('unexpected side effect');
const openWallet = (n = 42, store = null) => createPoolV2Wallet({
  ...at, root: new Uint8Array(32).fill(n), deployBlock: 5n, rpc: forbidden,
  relay: forbidden, prove: forbidden, confirm: forbidden, store,
});
const device = openWallet();
const view = w => [w.block, w.balance(asset), w.notes(asset), w.nextDeposit()];
const untouched = view(device);
const source = history(), original = structuredClone(source);
const result = device.escrowRecovery(anchor, source);
assert.deepEqual(result, { block: 15n, blockHash: hash(15n), rows: [
  { id: source.logs[0].topics[1], deadline: 1000n, status: 'expired', action: 'refund' },
] });
assert.deepEqual(openWallet().escrowRecovery(anchor, source), result);
assert.deepEqual(openWallet(43).escrowRecovery(anchor, source).rows, []);
assert.deepEqual(source, original);
const status = (h, a = anchor, w = device, opts) => w.escrowRecovery(a, h, opts).rows[0].status;
assert.equal(status({ ...source, timestamp: 1000n }, { ...anchor, timestamp: 1000n }), 'active');
assert.equal(status(history(snapshot([refund, owed], 3))), 'refund-owed');
assert.equal(status(history(snapshot([refund, owed, withdrawal], 4))), 'public-withdrawal');
assert.equal(status(history(snapshot(claimOwed, 2))), 'claimed');
const payout = shield(2n, inner), settled = history(snapshot([refund, owed, paid], 4), payout);
const paidAnchor = { ...anchor, poolRoot: credited.tree.root() };
assert.equal(status(history(snapshot([refund, paid], 4), payout), paidAnchor), 'refund-note-found');
const claimed = history(snapshot([claim, ['Paid(bytes32,bool,uint256)', 1n, 2n]], 4), shield(2n, terms.claimInner));
const claimRoot = restore(undefined, [deposit, spent, shield(2n, terms.claimInner)]).tree.root();
assert.equal(status(claimed, { ...anchor, poolRoot: claimRoot }), 'claimed');
assert.equal(status(settled, paidAnchor), 'refund-note-found');
const gapHistory = history(snapshot([], 1, { refundInner: distant }));
assert.equal(status(gapHistory), 'check-destination');
assert.equal(status(gapHistory, anchor, device, { wide: true }), 'expired');
const restarted = openWallet(42, { get: k => k.startsWith('pool-v2-deposit:') ? '24' : null, set: forbidden });
assert.equal(status(gapHistory, anchor, restarted), 'expired');
assert.deepEqual(view(device), untouched);
const invalid = [
  { complete: false }, { from: 6n }, { chainId: 1n }, { pool: escrow }, { escrow: destination },
  { timestamp: 1002n }, { blockHash: hash(16n) }, { block: 16n }, { poolLogs: [] },
  { poolLogs: source.poolLogs.slice(0, 1) }, { poolLogs: [...source.poolLogs].reverse() },
].map(change => ({ ...source, ...change }));
for (const change of [{ transactionHash: hash(123n) }, { blockHash: hash(123n) }, { logIndex: 1n },
  { address: escrow }, { removed: true }, { blockNumber: 16n }]) {
  const h = history();
  Object.assign(h.poolLogs[1], change);
  invalid.push(h);
}
const split = history(snapshot([refund, owed], 3));
split.logs[2].transactionHash = hash(200n);
invalid.push(split);
const duplicatedSpend = history();
duplicatedSpend.poolLogs.push({ ...duplicatedSpend.poolLogs[1], ...position(11n, 1n) });
invalid.push(duplicatedSpend);
for (const h of invalid) assert.throws(() => device.escrowRecovery(anchor, h));
assert.throws(() => device.escrowRecovery(paidAnchor, source));
assert.throws(() => device.escrowRecovery(anchor, history(snapshot([refund, paid], 4))));
assert.deepEqual(view(device), untouched);
console.log('Wallet restore, restart, wider scan, lifecycle and isolation passed,', invalid.length + 2, 'inconsistent histories rejected');

// Isolate each guard: when replacing a shield, supply the root for its actual leaf.
let rejected = 0;
function reject(h, checkpoint = anchor) {
  assert.throws(() => device.escrowRecovery(checkpoint, h), /inconsistent escrow/);
  rejected++;
}
reject(source, { ...anchor, chainId: 1n });
reject(source, { ...anchor, pool: destination });
const sameContract = history();
sameContract.escrow = sameContract.logs[0].address = at.pool;
reject(sameContract, { ...anchor, escrow: at.pool });
const capped = openWallet(42, { get: k => k.startsWith('pool-v2-deposit:') ? String(WIDE_GAP + 1) : null, set: forbidden });
const beyond = history(snapshot([], 1, { refundInner: keys().depositInner(WIDE_GAP) }));
assert.equal(status(beyond, anchor, capped), 'check-destination');

const twice = history(), other = history(snapshot([], 1, { deadline: 1002n }));
twice.logs.push({ ...other.logs[0], logIndex: 2n });
twice.stateOf = new Map([...twice.stateOf, ...other.stateOf]);
reject(twice);
const wrongAsset = history();
wrongAsset.poolLogs[1].topics[1] = hash(ASSET.TXBTC);
reject(wrongAsset);
for (const [first, second] of [[0n, 0n], [nf + 1n, nf]]) {
  const h = history();
  h.poolLogs.push(poolLog(TOPIC.Transacted, 11n, 0n, [first, second, 0, 0, 2, 224, 256, 0, 0]));
  reject(h);
}
const inconsistentLeaf = history();
inconsistentLeaf.poolLogs[0] = shieldLog({ ...deposit, units: units + 1n }, 8n, 0n);
reject(inconsistentLeaf);
const collision = history(snapshot([refund, owed], 3));
collision.poolLogs.push(poolLog(TOPIC.Transacted, 12n, collision.logs[1].logIndex, [nf + 1n, 0, 0, 0, 2, 224, 256, 0, 0]));
reject(collision);
for (const change of [{ inner: terms.claimInner }, { units: units + 1n }, { asset: ASSET.TXBTC }]) {
  const e = { ...payout, ...change };
  e.leaf = leafOf(e.asset, e.units, e.inner);
  const h = history(snapshot([refund, paid], 4), e);
  h.poolLogs.at(-1).topics[1] = hash(e.asset);
  reject(h, { ...anchor, poolRoot: restore(undefined, [deposit, spent, e]).tree.root() });
}
const wrongSide = history(snapshot([claim, ['Paid(bytes32,bool,uint256)', 1n, 2n]], 4), payout);
reject(wrongSide, paidAnchor);
const splitPayout = structuredClone(settled);
splitPayout.poolLogs.at(-1).transactionHash = hash(999n);
reject(splitPayout, paidAnchor);
const early = history(snapshot([refund, paid], 4), payout);
early.poolLogs.at(-1).logIndex = 0n;
reject(early, paidAnchor);

const reusedTx = history();
reusedTx.poolLogs[0].transactionHash = reusedTx.logs[0].transactionHash;
reject(reusedTx);
// Incremental Scanner scans tolerate overlapping reads. A full replay must insert each pair once.
const outOfOrder = history();
outOfOrder.poolLogs.push(poolLog(TOPIC.Transacted, 9n, 0n, [nf + 1n, 0, 0, 0, 2, 224, 256, 0, 0]));
reject(outOfOrder);
const wrongNext = history();
wrongNext.poolLogs.push(poolLog(TOPIC.Transacted, 11n, 0n, [nf + 1n, 0, 0, 0, 0, 224, 256, 0, 0]));
reject(wrongNext);
const repeatedPair = history();
repeatedPair.poolLogs.push(poolLog(TOPIC.Transacted, 11n, 0n, [nf + 1n, 0, deposit.leaf, 0, 0, 224, 256, 0, 0]));
reject(repeatedPair);
console.log(rejected, 'additional contradictory histories rejected, stored counter capped');
