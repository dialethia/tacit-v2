// Offline experiment. Consume complete, trusted, single-deployment snapshots only.
// Never mutate the scanner, add balances, return secrets, or request wallet-specific logs.
import { bytesToHex, hexToBytes, keccak_256 } from '../../dapp/vendor/tacit-deps.min.js';
import { topicOf } from '../../dapp/pool-v2/abi.js';
import { leafOf } from '../../dapp/pool-v2/model.js';

const events = new Map([
  ['Locked(bytes32,uint256,(uint256,uint64,uint256,uint8,bytes32,uint64,uint256,bytes32,address,uint256,bytes32,address))', 13],
  ['Refunded(bytes32)', 0], ['Claimed(bytes32,uint256)', 1], ['ClaimedHash(bytes32,bytes32)', 1],
  ['Paid(bytes32,bool,uint256)', 2], ['Owed(bytes32,bool)', 1], ['Withdrawn(bytes32,address)', 1],
].map(([sig, words]) => [topicOf(sig), [sig.split('(')[0], words]]));
const emptyMemo = BigInt(topicOf(''));
const requireEvidence = ok => { if (!ok) throw Error('Incomplete or inconsistent escrow snapshot'); };
const address = x => x > 0n && x < 1n << 160n;

// Logs are filtered to the seven events above. stateOf is a Map of numeric enum
// values for ALL locks at the same settled block, supplied offline, never queried here.
export function discover(scanner, { escrow, block, timestamp, logs, stateOf }) {
  requireEvidence(typeof block === 'bigint' && block >= 0n && scanner.block === block);
  requireEvidence(!scanner.broken && /^0x[0-9a-f]{40}$/.test(escrow) && BigInt(escrow) > 0n
    && typeof timestamp === 'bigint' && timestamp >= 0n);
  const locks = new Map();
  const paidIndices = new Set();
  let last = -1n;
  for (const { address: source, topics, data, blockNumber, logIndex, removed } of logs) {
    requireEvidence(source === escrow && !removed && topics.length === 2
      && /^0x[0-9a-f]{64}$/.test(topics[1]) && typeof blockNumber === 'bigint' && blockNumber >= 0n && blockNumber <= block
      && typeof logIndex === 'bigint' && logIndex >= 0n && logIndex < 1n << 64n);
    const position = (blockNumber << 64n) + logIndex;
    requireEvidence(position > last);
    last = position;
    const [topic, id] = topics;
    const [kind, count] = events.get(topic) ?? [];
    requireEvidence(kind && /^0x[0-9a-f]*$/.test(data) && data.length === 2 + 64 * count);
    const args = Array.from({ length: count }, (_, i) => BigInt('0x' + data.slice(2 + i * 64, 66 + i * 64)));
    const lock = locks.get(id);
    if (kind === 'Locked') {
      requireEvidence(!lock && '0x' + bytesToHex(keccak_256(hexToBytes(data.slice(2)))) === id);
      const [nf, asset, units, , , , deadline, , , claimTo, inner, memo, refundTo] = args;
      requireEvidence(units > 0n && units < 1n << 64n && deadline < 1n << 64n && address(claimTo) && address(refundTo));
      locks.set(id, { nf, asset, units, deadline, claimTo, inner, memo, refundTo, phase: 'locked' });
      continue;
    }
    requireEvidence(lock);
    if (kind === 'Refunded' || kind === 'Claimed' || kind === 'ClaimedHash') {
      requireEvidence(lock.phase === 'locked');
      lock.claim = kind !== 'Refunded';
      requireEvidence(lock.claim || timestamp > lock.deadline);
      lock.phase = 'pending';
    } else if (kind === 'Withdrawn') {
      requireEvidence(lock.phase === 'owed' && args[0] === (lock.claim ? lock.claimTo : lock.refundTo));
      lock.phase = 'withdrawn';
    } else {
      requireEvidence(args[0] === BigInt(lock.claim ?? false)
        && (lock.phase === 'pending' || (kind === 'Paid' && lock.phase === 'owed')));
      lock.phase = kind === 'Paid' ? 'paid' : 'owed';
      if (kind === 'Paid') {
        // One pool leaf cannot have paid two locks, even on different sides.
        requireEvidence(!paidIndices.has(args[1]));
        paidIndices.add(args[1]);
        lock.index = args[1];
      }
    }
  }

  requireEvidence(locks.size === stateOf.size);
  const rows = [];
  for (const [id, l] of locks) {
    const state = l.phase === 'locked' ? 1 : l.phase === 'owed' ? (l.claim ? 2 : 3) : 4;
    requireEvidence(l.phase !== 'pending' && stateOf.get(id) === state);
    const input = scanner.byNf.get(l.nf);
    if (!input?.spent || input.asset !== l.asset) continue;
    const row = { id, deadline: l.deadline, status: 'check-destination', action: 'none' };
    rows.push(row);
    if (l.claim) row.status = 'claimed';
    else if (l.phase === 'withdrawn') row.status = 'public-withdrawal';
    else if (l.phase === 'paid') {
      const leaf = leafOf(l.asset, l.units, l.inner);
      row.status = scanner.notes.some(n => n.index === l.index && n.leaf === leaf)
        ? 'refund-note-found' : 'check-pool-scan';
    } else if (scanner.window.has(l.inner) && l.memo === emptyMemo) {
      if (l.phase === 'owed') {
        row.status = 'refund-owed';
        row.action = 'settle';
      } else if (timestamp > l.deadline) {
        row.status = 'expired';
        row.action = 'refund';
      } else row.status = 'active';
    }
  }
  return rows;
}
