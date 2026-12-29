import assert from 'node:assert/strict';
import { bytesToHex, hexToBytes, keccak_256, sha256 } from '../../dapp/vendor/tacit-deps.min.js';
import { poolKeys } from '../../dapp/pool-v2/keys.js';
import { ASSET, leafOf } from '../../dapp/pool-v2/model.js';
import { Scanner, WIDE_GAP } from '../../dapp/pool-v2/scan.js';
import { word, topicOf, escrowTerms } from '../../dapp/pool-v2/abi.js';
import { discover } from './discover.mjs';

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
