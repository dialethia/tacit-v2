// Pool v2 spends for DualMode, offline: the proof bytes (dapp/pool-v2/dualmode.js) against the sealed-key fixture
// (contracts/poolv2/test/fixtures/fast-real/t1.json, written by tools/pool-v2/make-fast-real-fixture.mjs), the length bounds DualMode
// enforces, buildSpend's fast/slow/bls layouts, its refusal of a fast spend once fastOff reads true and the packet alone it then builds
// (mode 'alone': DualMode.sol's tag and bounds, and the bytes DualMode.t.sol's own test takes), the slow branch and its BLS tail against a
// transcription of DualMode's own fold (`publish` and `_slow`, written from the Solidity apart from the encoder) on batches of 1, 2, 3, 5,
// 16, 255 and 256, what the batcher is given per spend, the profile word against DualMode.sol and the slow guest, the relay's size limit and
// gas by mode, and the grind's progress (chunked = unchunked nonce). No chain: tests/pool-v2-dualmode-anvil.test.mjs runs the same bytes
// through the real contracts.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import {
  fastProof, aloneProof, proofShape, leafOf, nodeOf, batchRoot, batchId, slowProof, slowSpendProof, levelsOf, calldataTokens, txCallBytes, maxTokens,
  txGasLimit, txGasUsed, floorGas, forkOf, MAX_PACKET, FAST_MAX_PROOF, MAX_CALLDATA, TXPOOL_MAX_BYTES, ENVELOPE_BYTES, PROFILE, readFastOff, readVerifier,
  batcherSpend, SLOW_MAX_PROOF, FAST, SLOW, ALONE,
} from '../dapp/pool-v2/dualmode.js';
import { R } from '../dapp/pool-v2/poseidon2-bls.js';
import { buildSpend, withSlowProof } from '../dapp/pool-v2/spend.js';
import { poolKeys } from '../dapp/pool-v2/keys.js';
import { Tree, ASSET, innerOf, leafOf as noteLeaf, nullifierOf } from '../dapp/pool-v2/model.js';
import { txCall, decodeTxCall } from '../dapp/pool-v2/abi.js';
import { keccak_256, bytesToHex, hexToBytes, concatBytes } from '../dapp/vendor/tacit-deps.min.js';
import { ceilingGas, feeCeilingWei } from '../dapp/pool-v2/wallet.js';
import * as relay from '../worker/src/pool-v2-relay.js';

let n = 0;
const ok = (name) => { n++; console.log(`ok - ${name}`); };
const hex = (b) => '0x' + bytesToHex(b);
const big = (x) => BigInt(x);
const FIX = JSON.parse(readFileSync(new URL('../contracts/poolv2/test/fixtures/fast-real/t1.json', import.meta.url), 'utf8'));
const fixTx = { ...FIX.tx, root: big(FIX.tx.root), asset: big(FIX.tx.asset), nf: FIX.tx.nf.map(big), out: FIX.tx.out.map(big), exit: big(FIX.tx.exit), fee: big(FIX.tx.fee) };

// ── the fixture, byte for byte ──
{
  const shape = proofShape(FIX.proof);
  assert.equal(shape.mode, 'fast');
  assert.equal(hex(shape.bls), FIX.bls);
  assert.equal(shape.packet.length, FIX.packetBytes);
  const rebuilt = fastProof(FIX.bls, shape.packet);
  assert.equal(hex(rebuilt), FIX.proof, 'fastProof(bls, packet) is the fixture proof');
  assert.equal(rebuilt.length, FIX.proofBytes);
  assert.equal(fastProof(hexToBytes(FIX.bls.slice(2)), shape.packet).length, FIX.proofBytes, 'bytes or hex');
  // the fixture's packet is the garnish's: the 8 public words' leading hash is not in it, but its size is within the cap
  assert.ok(FIX.packetBytes <= MAX_PACKET && FIX.packetBytes > 0);
  // the whole transact call: the layout abi.js writes, the size txCallBytes predicts
  const data = txCall('transact', { ...fixTx, proof: FIX.proof });
  assert.equal((data.length - 2) / 2, txCallBytes({ proofBytes: FIX.proofBytes, exitBytes: 0 }));
  assert.equal(hex(decodeTxCall(data).tx.proof), FIX.proof);
  assert.equal(calldataTokens(data), 488_384, 'the tokens anvil charged the fixture spend (tests/pool-v2-dualmode-anvil.test.mjs)');
  ok('the sealed-key fixture: 0x00 || BLS || packet rebuilt byte for byte; its transact call is the size the gas model counts');
}

// ── length bounds and modes ──
{
  const bls = new Uint8Array(512).fill(7);
  assert.throws(() => fastProof(new Uint8Array(511), new Uint8Array(1)), /512/);
  assert.throws(() => fastProof(new Uint8Array(513), new Uint8Array(1)), /512/);
  assert.throws(() => fastProof(bls, new Uint8Array(0)), /packet/);
  assert.throws(() => fastProof(bls, new Uint8Array(MAX_PACKET + 1)), /packet/);
  const top = fastProof(bls, new Uint8Array(MAX_PACKET).fill(1));
  assert.equal(top.length, 1 + FAST_MAX_PROOF);
  assert.equal(FAST_MAX_PROOF, 124_476, 'DualMode.FAST_MAX_PROOF');
  const at = (len, first) => { const b = new Uint8Array(len).fill(3); if (len) b[0] = first; return b; };
  assert.equal(proofShape(new Uint8Array(0)), null);
  assert.equal(proofShape(at(512, 0)).mode, 'bls', 'the bare BLS proof: exactly 512 bytes');
  assert.equal(proofShape(at(513, 0)), null, 'a fast proof with no packet');
  assert.equal(proofShape(at(514, 0)).mode, 'fast');
  assert.equal(proofShape(at(1 + FAST_MAX_PROOF, 0)).mode, 'fast');
  assert.equal(proofShape(at(2 + FAST_MAX_PROOF, 0)), null, 'one byte over FAST_MAX_PROOF');
  for (const b of [3, 0xff, 0x80]) assert.equal(proofShape(at(600, b)), null, `first byte ${b}`);
  // alone: 0x02 || the packet, 1..MAX_PACKET bytes of it (DualMode.ALONE), whatever the length, 512 included
  for (const len of [2, 512, 600, 1 + MAX_PACKET]) assert.equal(proofShape(at(len, 2)).mode, 'alone', `alone, ${len} bytes`);
  assert.equal(proofShape(at(1, 2)), null, 'the mode byte with no packet');
  assert.equal(proofShape(at(2 + MAX_PACKET, 2)), null, 'one byte over MAX_PACKET');
  assert.equal(hex(aloneProof(Uint8Array.of(9, 8))), '0x020908');
  assert.equal(hex(proofShape(aloneProof(new Uint8Array(700).fill(6))).packet), hex(new Uint8Array(700).fill(6)));
  assert.throws(() => aloneProof(new Uint8Array(0)), /packet/);
  assert.throws(() => aloneProof(new Uint8Array(MAX_PACKET + 1)), /packet/);
  // slow: 5 + 32 x levels(count), then nothing or a 512-byte tail; count 1..256, index < count
  assert.equal(proofShape(Uint8Array.of(1, 0, 1, 0, 0)).mode, 'slow');
  assert.equal(proofShape(Uint8Array.of(1, 0, 1, 0, 0)).bls, null, 'no tail');
  assert.equal(SLOW_MAX_PROOF, 4 + 32 * 8 + 512, 'DualMode.SLOW_MAX_PROOF: 772');
  const tailed = concatBytes(Uint8Array.of(1, 1, 0, 0, 255), new Uint8Array(32 * 8), new Uint8Array(512).fill(7));
  assert.equal(tailed.length, 1 + SLOW_MAX_PROOF);
  assert.equal(hex(proofShape(tailed).bls), hex(new Uint8Array(512).fill(7)), 'the largest: 256 statements and the BLS proof');
  assert.equal(proofShape(concatBytes(Uint8Array.of(1, 0, 1, 0, 0), new Uint8Array(512))).bls.length, 512, 'a batch of one with its proof: 517 bytes');
  for (const tail of [1, 31, 511, 513]) assert.equal(proofShape(concatBytes(Uint8Array.of(1, 0, 1, 0, 0), new Uint8Array(tail))), null, `a tail of ${tail}`);
  assert.equal(proofShape(Uint8Array.of(1, 0, 1, 0, 1)), null, 'index = count');
  assert.equal(proofShape(Uint8Array.of(1, 0, 0, 0, 0)), null, 'count 0');
  assert.equal(proofShape(concatBytes(Uint8Array.of(1, 1, 1, 0, 0), new Uint8Array(32 * 9))), null, 'count 257');
  assert.equal(proofShape(concatBytes(Uint8Array.of(1, 1, 0, 0, 255), new Uint8Array(32 * 8))).mode, 'slow', 'count 256: 261 bytes, 773 with the BLS proof');
  assert.equal(proofShape(concatBytes(Uint8Array.of(1, 0, 3, 0, 2), new Uint8Array(32 * 1))), null, 'count 3 needs two siblings');
  assert.equal(proofShape(concatBytes(Uint8Array.of(1, 0, 3, 0, 2), new Uint8Array(32 * 3))), null, 'and no more');
  for (const [c, l] of [[1, 0], [2, 1], [3, 2], [4, 2], [5, 3], [16, 4], [17, 5], [255, 8], [256, 8]]) assert.equal(levelsOf(c), l, `levels(${c})`);
  // the transaction: the largest fast spend's call is 127,428 bytes, under the txpool limit with the envelope's room
  assert.equal(txCallBytes({ proofBytes: 1 + FAST_MAX_PROOF }), 127_428);
  assert.equal(MAX_CALLDATA, TXPOOL_MAX_BYTES - ENVELOPE_BYTES);
  assert.ok(127_428 + ENVELOPE_BYTES <= TXPOOL_MAX_BYTES);
  assert.equal(relay.MAX_DATA, MAX_CALLDATA);
  ok('length bounds: fast 514..124,477 bytes, alone 2..123,965, slow 5 + 32 x levels with or without the 512-byte BLS tail (5..773), the bare BLS proof 512; calldata under the 128 KiB txpool limit');
}

// ── DualMode's fold, transcribed from DualMode.sol apart from the encoder ──
// publish: leaves[i / 2] = _node(leaves[i], leaves[i + 1 < w ? i + 1 : i]) for each level w; _slow: the branch walk with (i ^ 1) >= w => sibling == h
const solNode = (l, r) => keccak_256(concatBytes(Uint8Array.of(1), l, r));
function solPublishRoot(original) {
  const leaves = original.map((x) => x.slice());
  for (let w = leaves.length; w > 1; w = Math.floor((w + 1) / 2)) {
    for (let i = 0; i < w; i += 2) leaves[i / 2] = solNode(leaves[i], leaves[i + 1 < w ? i + 1 : i]);
  }
  return leaves[0];
}
function solSlow(proof, pub, accepted, sender, ctx) {
  // `proof` is the bytes after the mode byte, as DualMode._slow gets them; ctx.fastOff the flag, ctx.bls the BLS leg's answer
  if (proof.length < 4 || proof.length > 772) return false;
  const n = (proof[0] << 8) | proof[1];
  let i = (proof[2] << 8) | proof[3];
  if (i >= n || n > 256) return false;
  let h = keccak_256(concatBytes(Uint8Array.of(0), ...pub.map((x) => hexToBytes(big(x).toString(16).padStart(64, '0')))));
  let p = 4;
  for (let w = n; w > 1; w = Math.floor((w + 1) / 2)) {
    if (p + 32 > proof.length) return false;
    const sibling = proof.subarray(p, p + 32);
    if ((i ^ 1) >= w && bytesToHex(sibling) !== bytesToHex(h)) return false;
    h = i % 2 === 0 ? solNode(h, sibling) : solNode(sibling, h);
    i >>= 1;
    p += 32;
  }
  const tail = proof.length - p, off = !!ctx.fastOff;
  if (tail !== 512 && !(off && tail === 0)) return false;
  const id = keccak_256(concatBytes(PROFILE, ...[ctx.chainId, big(ctx.dualMode), big(sender), big(n)].map((x) => hexToBytes(big(x).toString(16).padStart(64, '0'))), h));
  if (!accepted.has(bytesToHex(id))) return false;
  return off || ctx.bls(proof.subarray(p), pub);
}
{
  const at = { chainId: 31337n, dualMode: '0x' + '4d'.repeat(20), pool: '0x' + '5e'.repeat(20) };
  const stmt = (k) => [k + 1n, 2n, 3n, 4n, 5n, 6n, 7n, 8n * k];
  // a BLS leg for these statements: one 512-byte proof per statement, taken for that statement alone
  const proofOf = (words) => new Uint8Array(512).map((_, j) => Number((big(words[0]) + BigInt(j)) % 251n));
  const bls = (tail, words) => bytesToHex(tail) === bytesToHex(proofOf(words));
  const on = { ...at, fastOff: false, bls }, off = { ...at, fastOff: true, bls };
  let checked = 0;
  for (const count of [1, 2, 3, 5, 16, 255, 256]) {
    const pubs = Array.from({ length: count }, (_, k) => stmt(BigInt(k)));
    const leaves = pubs.map(leafOf);
    const root = batchRoot(leaves);
    assert.equal(bytesToHex(root), bytesToHex(solPublishRoot(leaves)), `root of ${count}`);
    const id = batchId({ ...at, count, root });
    const accepted = new Set([bytesToHex(id)]);
    const idxs = count <= 16 ? pubs.map((_, k) => k) : [0, 1, count - 2, count - 1, 127];
    for (const k of idxs) {
      const alone = slowProof(leaves, k), proof = slowProof(leaves, k, proofOf(pubs[k]));
      assert.equal(alone.length, 5 + 32 * levelsOf(count));
      assert.equal(proof.length, alone.length + 512);
      assert.equal(hex(proof.subarray(0, alone.length)), hex(alone), 'the tail is all that differs');
      assert.equal(hex(slowProof(leaves, k, hex(proofOf(pubs[k])))), hex(proof), 'bytes or hex');
      assert.equal(proofShape(proof).mode, 'slow'); assert.equal(proofShape(alone).mode, 'slow');
      const takes = (p, c, words = pubs[k], from = at.pool) => solSlow(p.subarray(1), words, accepted, from, c);
      // until the switch: the branch and this statement's BLS proof
      assert.ok(takes(proof, on), `count ${count} index ${k}`);
      assert.ok(!takes(alone, on), 'the branch alone while fast mode is on');
      assert.ok(!takes(slowProof(leaves, k, proofOf(stmt(9999n))), on), 'another statement\'s BLS proof');
      // once off: with the tail (not read) or without it
      assert.ok(takes(alone, off) && takes(proof, off), `count ${count} index ${k} once off`);
      assert.ok(takes(slowProof(leaves, k, new Uint8Array(512)), off), 'a tail nobody reads');
      for (const c of [on, off]) {
        const good = c.fastOff ? alone : proof;
        // refused: another pool, another statement, another index, a flipped sibling, a byte more or less
        assert.ok(!takes(good, c, pubs[k], '0x' + '99'.repeat(20)));
        assert.ok(!takes(good, c, stmt(9999n)));
        if (count > 1) {
          const other = good.slice(); other[4] ^= 1;
          assert.ok(!takes(other, c), 'another index');
          const flip = good.slice(); flip[5] ^= 0x80;
          assert.ok(!takes(flip, c), 'a flipped sibling');
        }
        assert.ok(!takes(concatBytes(good, Uint8Array.of(0)), c), 'a byte more');
        if (good.length > 5) assert.ok(!takes(good.subarray(0, good.length - 1), c), 'a byte less');
      }
      const s = slowSpendProof({ leaves, pub: pubs[k], ...at, id });
      assert.equal(hex(s.proof), hex(alone));
      assert.equal(hex(slowSpendProof({ leaves, pub: pubs[k], ...at, id, bls: proofOf(pubs[k]) }).proof), hex(proof));
      checked++;
    }
    assert.throws(() => slowSpendProof({ leaves, pub: stmt(9999n), ...at }), /not in the batch/);
    assert.throws(() => slowSpendProof({ leaves, pub: pubs[0], ...at, id: new Uint8Array(32) }), /batch id/);
    assert.throws(() => slowSpendProof({ leaves, pub: pubs[0], ...at, pool: '0x' + '77'.repeat(20), id }), /batch id/);
  }
  assert.throws(() => batchRoot([]), /1 to 256/);
  assert.throws(() => batchRoot(Array(257).fill(new Uint8Array(32))), /1 to 256/);
  assert.throws(() => slowProof([new Uint8Array(32)], 1), /index/);
  for (const len of [511, 513]) assert.throws(() => slowProof([new Uint8Array(32)], 0, new Uint8Array(len)), /512/);
  // nodeOf is DualMode._node
  assert.equal(bytesToHex(nodeOf(new Uint8Array(32), new Uint8Array(32).fill(1))), bytesToHex(solNode(new Uint8Array(32), new Uint8Array(32).fill(1))));
  ok(`slow branch: ${checked} statements over batches of 1, 2, 3, 5, 16, 255, 256 verify under DualMode's fold and id, with their BLS proof until the switch and with or without it after; other pool, statement, index, sibling, length refused`);
}

// ── the batcher's input, and the profile word both sides hash ──
{
  const pub = [1n, 2n, 3n, 4n, 5n, 6n, 7n, R - 1n], packet = new Uint8Array(70_000).map((_, i) => i % 256);
  const b = batcherSpend(pub, packet);
  assert.equal(b.length, 8 * 32 + 4 + packet.length);
  pub.forEach((x, i) => assert.equal(BigInt('0x' + bytesToHex(b.subarray(32 * i, 32 * i + 32))), x, `word ${i}, big-endian`));
  assert.equal(new DataView(b.buffer, b.byteOffset).getUint32(256), packet.length, 'the packet\'s length, four bytes big-endian');
  assert.equal(hex(b.subarray(260)), hex(packet));
  assert.throws(() => batcherSpend([...pub.slice(0, 7), R], packet), /field element/);
  assert.throws(() => batcherSpend(pub.slice(1), packet), /eight public words/);
  assert.throws(() => batcherSpend(pub, new Uint8Array(0)), /packet/);
  assert.throws(() => batcherSpend(pub, new Uint8Array(MAX_PACKET + 1)), /packet/);
  const word = (path, re) => readFileSync(new URL(path, import.meta.url), 'utf8').match(re)?.[1];
  const sol = word('../contracts/poolv2/src/DualMode.sol', /PROFILE = keccak256\("([^"]+)"\)/);
  const guest = word('../contracts/poolv2/ziren-fri72/core/src/relation.rs', /pub const PROFILE: &str = "([^"]+)"/);
  assert.equal(guest, sol, 'the guest hashes the contract\'s profile');
  assert.equal(bytesToHex(PROFILE), bytesToHex(keccak_256(new TextEncoder().encode(sol))), 'and so does the wallet');
  ok('the batcher\'s input: eight words, the packet\'s length, the packet, nothing of the witness; the profile word is DualMode.sol\'s and the guest\'s');
}

// ── buildSpend: the layouts, and fast mode refused once it is off ──
{
  const chainId = 31337n, pool = '0x' + '5e'.repeat(20), ETH = ASSET.ETH;
  const keys = poolKeys(new Uint8Array(32).fill(4), { chainId, pool });
  const tree = new Tree();
  const rho = 77n, v = 10_000_000n, leaf = noteLeaf(ETH, v, innerOf(keys.npk, rho));
  const index = tree.insertPair(leaf, 0n);
  const note = { v, leaf, index, rho, nf: nullifierOf(keys.nk, leaf, index) };
  const scanner = { tree, unspent: () => [note], balance: () => v };
  let proved = 0, garnished = 0;
  const prove = async (input) => {
    proved++;
    const pub = [input.root, input.asset, ...input.nf, ...input.out, input.publicOut, input.extHash];
    return { proof: { pi_a: ['1', '2', '1'], pi_b: [['1', '0'], ['2', '0'], ['1', '0']], pi_c: ['3', '4', '1'] }, publicSignals: pub };
  };
  const packet = new Uint8Array(2048).fill(9);
  const garnish = { prove: async (input, pub, { onProgress } = {}) => { garnished++; onProgress?.({ stage: 'grind', tries: 1, expected: 2 }); return packet; } };
  const base = { keys, scanner, chainId, pool, asset: ETH, exit: 1_000_000n, recipient: '0x' + '11'.repeat(20), fee: 1000n, relayer: '0x' + '22'.repeat(20), prove };
  // the bare BLS layout: 512 bytes, as before
  const b = await buildSpend({ ...base, layout: 'bls' });
  assert.equal(proofShape(b.tx.proof).mode, 'bls');
  // fast: 0x00 || BLS || the packet, the same statement both legs
  let offReads = 0, off = false;
  const fastOff = async () => { offReads++; return off; };
  const seen = [];
  const f = await buildSpend({ ...base, garnish, fastOff, onProgress: (p) => seen.push(p) });
  const sh = proofShape(f.tx.proof);
  assert.equal(sh.mode, 'fast'); assert.equal(hex(sh.packet), hex(packet)); assert.equal(hex(sh.bls), b.tx.proof, 'the BLS leg is the bare proof');
  assert.equal(offReads, 2, 'fastOff read before anything is proven and again after');
  assert.deepEqual(seen, [{ stage: 'grind', tries: 1, expected: 2 }]);
  assert.deepEqual(f.pub, b.pub);
  // refused: fast mode off before proving (nothing proven), or switched off while proving (nothing returned)
  proved = 0; garnished = 0; off = true;
  await assert.rejects(buildSpend({ ...base, garnish, fastOff }), (e) => e.fastOff === true);
  assert.equal(proved + garnished, 0, 'nothing is proven once fastOff reads true');
  off = false;
  let reads = 0;
  await assert.rejects(buildSpend({ ...base, garnish, fastOff: async () => (reads++ > 0) }), (e) => e.fastOff === true);
  // a fast spend without the garnish or the read is refused before anything
  await assert.rejects(buildSpend({ ...base, fastOff }), /garnish prover/);
  await assert.rejects(buildSpend({ ...base, garnish }), /garnish prover/);
  // alone: once fastOff reads true the packet goes by itself, 0x02 || the packet: the same statement, and no BLS proof is made
  proved = 0; garnished = 0; offReads = 0; off = true;
  const seenAlone = [];
  const al = await buildSpend({ ...base, garnish, fastOff, mode: 'alone', onProgress: (p) => seenAlone.push(p) });
  assert.equal(al.mode, 'alone');
  assert.equal(al.tx.proof, '0x02' + bytesToHex(packet), 'the tag, then the packet, and nothing else');
  assert.equal(al.tx.proof, hex(aloneProof(packet)));
  assert.equal(proofShape(al.tx.proof).mode, 'alone'); assert.equal(hex(proofShape(al.tx.proof).packet), hex(packet));
  assert.deepEqual([proved, garnished, offReads], [0, 1, 1], 'no BLS proof, one packet, the switch read once before it is made');
  assert.deepEqual(seenAlone, [{ stage: 'grind', tries: 1, expected: 2 }]);
  assert.deepEqual(al.pub, b.pub, 'one statement whichever mode spends it');
  assert.deepEqual(Object.keys(al).sort(), ['inputs', 'mode', 'outputs', 'pub', 'tx'], 'no circuit input here either');
  { const { proof: p1, ...fastTx } = f.tx, { proof: p2, ...aloneTx } = al.tx; assert.deepEqual(aloneTx, fastTx, 'the Transaction differs from the fast one in its proof only'); }
  // through the call the pool is sent: the proof field is those bytes, and the call is 512 bytes (16 words) shorter than the fast one
  const aloneCall = txCall('transact', al.tx);
  assert.equal(hex(decodeTxCall(aloneCall).tx.proof), al.tx.proof);
  assert.equal((aloneCall.length - 2) / 2, txCallBytes({ proofBytes: 1 + packet.length, memos: al.outputs.length }));
  assert.equal((txCall('transact', f.tx).length - aloneCall.length) / 2, 512);
  // refused while fast mode is on (the pool takes no packet alone until the switch), before anything is proven
  off = false; proved = 0; garnished = 0;
  await assert.rejects(buildSpend({ ...base, garnish, fastOff, mode: 'alone' }), (e) => e.fastOn === true && !e.fastOff);
  assert.equal(proved + garnished, 0, 'nothing is proven while fastOff reads false');
  await assert.rejects(buildSpend({ ...base, fastOff, mode: 'alone' }), /garnish prover/);
  await assert.rejects(buildSpend({ ...base, garnish, mode: 'alone' }), /garnish prover/);
  await assert.rejects(buildSpend({ ...base, layout: 'bls', mode: 'alone' }), /no packet alone/);
  await assert.rejects(buildSpend({ ...base, garnish, fastOff, mode: 'both' }), /no proof mode both/);
  // a packet the prover hands back out of bounds is not sent (DualMode._garnish refuses none and more than MAX_PACKET)
  off = true;
  for (const bad of [new Uint8Array(0), new Uint8Array(MAX_PACKET + 1)]) await assert.rejects(buildSpend({ ...base, garnish: { prove: async () => bad }, fastOff, mode: 'alone' }), /packet/);
  // DualMode.t.sol's own vector (test_thePacketAloneIsTakenOnlyOnceFastIsOff): its fixture is 512 bytes of BLS proof and then a real packet,
  // and what it hands DualMode after the switch is bytes.concat(hex"02", _tail(proof, 512)). With that packet from the prover, buildSpend's
  // proof is those bytes. (The statement here is another one: that DualMode takes the wallet's own packets is tests/pool-v2-dualmode-anvil.test.mjs.)
  const tsol = readFileSync(new URL('../contracts/poolv2/test/DualMode.t.sol', import.meta.url), 'utf8');
  assert.ok(tsol.includes('proof = vm.readFileBinary("test/fixtures/garnish/fast-0.bin");') && tsol.includes('bytes memory packet = _tail(proof, 512);')
    && tsol.includes('bytes memory alone = bytes.concat(hex"02", packet);') && tsol.includes('assertTrue(known.verifyProof(alone, pub), "taken once fast mode is off");'), 'DualMode.t.sol builds its vector that way');
  const fast0 = new Uint8Array(readFileSync(new URL('../contracts/poolv2/test/fixtures/garnish/fast-0.bin', import.meta.url)));
  const realPacket = fast0.subarray(512), vector = concatBytes(Uint8Array.of(2), realPacket);
  assert.equal(realPacket.length, 120_044);
  assert.equal(hex(realPacket), hex(new Uint8Array(readFileSync(new URL('../contracts/poolv2/test/fixtures/garnish/job-0.bin', import.meta.url)))), 'the packet is the garnish job\'s own file');
  assert.equal(hex(aloneProof(realPacket)), hex(vector));
  const real = await buildSpend({ ...base, garnish: { prove: async () => realPacket }, fastOff, mode: 'alone' });
  assert.equal(real.tx.proof, hex(vector), 'byte for byte the proof the contract\'s test takes');
  assert.equal(hex(decodeTxCall(txCall('transact', real.tx)).tx.proof), hex(vector));
  // the sealed-key fixture's packet the same way (the bytes tests/pool-v2-dualmode-anvil.test.mjs lands through the real contracts)
  assert.equal(hex(aloneProof(proofShape(FIX.proof).packet)), '0x02' + FIX.proof.slice(2 + 2 * 513));
  off = false;
  // slow: the BLS proof the contract checks and the packet the batcher checks, no witness; its proof from a published batch
  await assert.rejects(buildSpend({ ...base, mode: 'slow' }), /garnish prover/);
  await assert.rejects(buildSpend({ ...base, mode: 'slow', garnish }), /garnish prover/);
  proved = 0; garnished = 0; offReads = 0;
  const s = await buildSpend({ ...base, garnish, fastOff, mode: 'slow' });
  assert.equal(s.tx.proof, null); assert.equal(proved, 1); assert.equal(garnished, 1); assert.equal(offReads, 1);
  assert.equal(s.bls, b.tx.proof, 'the BLS proof a BLS-only pool would take');
  assert.equal(hex(s.packet), hex(packet));
  assert.equal(hex(s.batcher), hex(batcherSpend(s.pub, packet)));
  assert.deepEqual(Object.keys(s).sort(), ['batcher', 'bls', 'inputs', 'mode', 'outputs', 'packet', 'pub', 'tx'], 'no circuit input, which holds the spending key');
  assert.deepEqual(s.pub, b.pub, 'one statement whichever mode spends it');
  const leaves = [leafOf([1n, 2n, 3n, 4n, 5n, 6n, 7n, 8n]), leafOf(s.pub), leafOf([9n, 2n, 3n, 4n, 5n, 6n, 7n, 8n])];
  const dualMode = '0x' + '4d'.repeat(20);
  const id = batchId({ chainId, dualMode, pool, count: 3, root: batchRoot(leaves) });
  const tx = withSlowProof(s, { leaves, id }, { chainId, dualMode, pool });
  assert.equal(tx.proof, hex(slowProof(leaves, 1, s.bls)));
  const accepted = new Set([bytesToHex(id)]), leg = (tail) => hex(tail) === s.bls;
  assert.ok(solSlow(hexToBytes(tx.proof.slice(4)), s.pub, accepted, pool, { chainId, dualMode, fastOff: false, bls: leg }));
  const after = withSlowProof(s, { leaves, id }, { chainId, dualMode, pool, fastOff: true });
  assert.equal(after.proof, hex(slowProof(leaves, 1)), 'once fast mode is off: the branch alone');
  assert.ok(solSlow(hexToBytes(after.proof.slice(4)), s.pub, accepted, pool, { chainId, dualMode, fastOff: true, bls: leg }));
  assert.throws(() => withSlowProof(s, { leaves }, { chainId, dualMode, pool, fastOff: 1 }), /true or false/);
  assert.throws(() => withSlowProof(f, { leaves }, { chainId, dualMode, pool }), /unproven slow/);
  // built once fast mode is off: no BLS proof is made, and the branch alone is its proof
  off = true; proved = 0; garnished = 0;
  const lateOne = await buildSpend({ ...base, garnish, fastOff, mode: 'slow' });
  assert.equal(proved, 0); assert.equal(garnished, 1); assert.equal(lateOne.bls, null);
  assert.throws(() => withSlowProof(lateOne, { leaves }, { chainId, dualMode, pool }), /pass fastOff: true/);
  assert.equal(withSlowProof(lateOne, { leaves }, { chainId, dualMode, pool, fastOff: true }).proof, after.proof);
  off = false;
  await assert.rejects(buildSpend({ ...base, layout: 'bls', mode: 'slow' }), /no slow mode/);
  ok('buildSpend: bare BLS for a BLS-only pool, 0x00 || BLS || packet behind DualMode, fastOff read before and after proving and refused when on; alone = 0x02 || packet with no BLS proof, only once fastOff reads true, byte for byte DualMode.t.sol\'s vector; slow = the BLS proof and the packet, then the branch, with the proof behind it until the switch');
}

// ── the packet alone against DualMode.sol: the tag, the bounds, and who is asked what ──
{
  const src = readFileSync(new URL('../contracts/poolv2/src/DualMode.sol', import.meta.url), 'utf8');
  const num = (re) => Number(src.match(re)?.[1]);
  assert.deepEqual([num(/uint8 public constant FAST = (\d+);/), num(/uint8 public constant SLOW = (\d+);/), num(/uint8 public constant ALONE = (\d+);/)], [FAST, SLOW, ALONE]);
  assert.equal(ALONE, 2);
  assert.equal(num(/uint256 public constant MAX_PACKET = (\d+);/), MAX_PACKET);
  assert.equal(num(/uint256 public constant FAST_MAX_PROOF = (\d+);/), FAST_MAX_PROOF);
  // the lines transcribed below, as they stand in the contract
  for (const line of ['if (proof.length == 0) return false;', 'if (mode == FAST) return !fastOff && _fast(proof[1:], pub);', 'if (mode == SLOW) return _slow(proof[1:], pub);',
    'if (mode == ALONE) return fastOff && _garnish(proof[1:], pub);', 'if (packet.length == 0 || packet.length > MAX_PACKET) return false;',
    'calldatacopy(ptr, pub, 256)', 'calldatacopy(add(ptr, 256), packet.offset, packet.length)']) assert.ok(src.includes(line), `DualMode.sol: ${line}`);
  // DualMode.verifyProof and _garnish, written from those lines apart from the encoder: `judge` stands for the garnish runtime, which is
  // given the eight words (256 bytes) and then the packet
  const word = (x) => hexToBytes(BigInt(x).toString(16).padStart(64, '0'));
  const solGarnish = (packet, pub, judge) => packet.length !== 0 && packet.length <= 123964 && judge(concatBytes(...pub.map(word), packet));
  const solVerify = (proof, pub, { fastOff, judge, fast = () => { throw new Error('not modelled'); }, slow = () => { throw new Error('not modelled'); } }) => {
    if (proof.length === 0) return false;
    const mode = proof[0];
    if (mode === 0) return !fastOff && fast(proof.subarray(1), pub);
    if (mode === 1) return slow(proof.subarray(1), pub);
    if (mode === 2) return fastOff && solGarnish(proof.subarray(1), pub, judge);
    return false;
  };
  // the fixture's statement and packet: a stand-in runtime that takes that packet for those words and nothing else
  const pub = FIX.pub.map(big), packet = proofShape(FIX.proof).packet;
  const wants = hex(concatBytes(...pub.map(word), packet));
  const judge = (input) => hex(input) === wants;
  const alone = aloneProof(packet);
  assert.ok(!solVerify(alone, pub, { fastOff: false, judge }), 'refused until the switch');
  assert.ok(solVerify(alone, pub, { fastOff: true, judge }), 'taken once fast mode is off: the runtime is given the words and then the packet');
  assert.ok(!solVerify(hexToBytes(FIX.proof.slice(2)), pub, { fastOff: true, judge }), 'the fast proof is refused from then on');
  const refused = {
    'the fast proof under the tag': concatBytes(Uint8Array.of(2), hexToBytes(FIX.proof.slice(4))),
    'the tag only': Uint8Array.of(2),
    'a trailing byte': concatBytes(alone, Uint8Array.of(0)),
    'one bit of the packet': (() => { const x = alone.slice(); x[1 + (packet.length >> 1)] ^= 1; return x; })(),
    'the packet with no tag': packet,
    'tag 3': concatBytes(Uint8Array.of(3), packet),
    'empty': new Uint8Array(0),
  };
  for (const [why, x] of Object.entries(refused)) assert.ok(!solVerify(x, pub, { fastOff: true, judge, slow: () => false }), why);
  assert.ok(!solVerify(alone, pub.map((x, i) => (i === 7 ? x ^ 1n : x)), { fastOff: true, judge }), 'another statement');
  // the cap is the contract's, whatever the runtime says; proofShape reads the same bounds
  const yes = () => true;
  assert.ok(solVerify(concatBytes(Uint8Array.of(2), new Uint8Array(MAX_PACKET)), pub, { fastOff: true, judge: yes }), 'at the cap');
  assert.ok(!solVerify(concatBytes(Uint8Array.of(2), new Uint8Array(MAX_PACKET + 1)), pub, { fastOff: true, judge: yes }), 'over the cap');
  assert.equal(proofShape(concatBytes(Uint8Array.of(2), new Uint8Array(MAX_PACKET))).mode, 'alone');
  assert.equal(proofShape(concatBytes(Uint8Array.of(2), new Uint8Array(MAX_PACKET + 1))), null);
  // what it costs to carry: 512 bytes under the fast spend, so the wallet's ceiling for a fast spend (wallet.js ceilingGas) holds for it
  assert.equal(maxTokens('alone', 0), 4 * txCallBytes({ proofBytes: 1 + MAX_PACKET }));
  for (const exitBytes of [0, 416, 1024]) assert.equal(maxTokens('fast', exitBytes) - maxTokens('alone', exitBytes), 4 * 512);
  const t1Alone = txCall('transact', { ...fixTx, proof: alone });
  assert.equal((t1Alone.length - 2) / 2, txCallBytes({ proofBytes: 1 + FIX.packetBytes, exitBytes: 0 }));
  assert.ok(calldataTokens(t1Alone) < 488_384, 'fewer tokens than the same spend sent fast');
  ok('the packet alone: DualMode.sol\'s tag 0x02 and MAX_PACKET are the wallet\'s; under a transcription of verifyProof and _garnish the fixture\'s packet is taken for its statement only once fast mode is off, and seven malformed proofs, another statement and one byte over the cap are refused');
}

// ── chain reads ──
{
  const V = '0x' + '4d'.repeat(20);
  const answers = { ['0x2b7ac3f3']: '0x' + '0'.repeat(24) + '4d'.repeat(20), ['0xfc0790c2']: '0x' + '0'.repeat(63) + '1' };
  const rpc = async (m, [c]) => answers[c.data];
  assert.equal(await readVerifier(rpc, '0x' + '5e'.repeat(20)), V);
  assert.equal(await readFastOff(rpc, V), true);
  answers['0xfc0790c2'] = '0x' + '0'.repeat(64);
  assert.equal(await readFastOff(rpc, V), false);
  answers['0xfc0790c2'] = '0x' + '0'.repeat(63) + '2';
  await assert.rejects(readFastOff(rpc, V), /bool/);
  answers['0xfc0790c2'] = '0x';
  await assert.rejects(readFastOff(rpc, V), /bool/, 'a reverted or empty answer is not "on"');
  ok('chain reads: verifier(), fastOff() true / false, anything else an error');
}

// ── the relay: size, mode and gas ──
{
  const UNIT = 10n ** 10n;
  const info = {
    chainId: '31337', address: '0x' + '22'.repeat(20), contracts: { pool: '0x' + '5e'.repeat(20) }, assets: { [String(ASSET.ETH)]: { weiPerUnit: String(UNIT) } },
    gasPriceWei: String(3n * 10n ** 9n), needPriceWei: String(2n * 10n ** 9n), maxFeeWei: String(4n * 10n ** 9n), tip: '1000000000',
  };
  // T1 with its packet alone on anvil --hardfork osaka, fast mode off (tests/pool-v2-dualmode-anvil.test.mjs section 4): its calldata's
  // tokens, its metered execution and the gas its transaction used
  const ALONE_T1_TOKENS = 486_726, ALONE_T1_EXEC = 2_025_598n, ALONE_T1_USED = 4_888_260n;
  // a quote without a mode is the old one exactly
  const q0 = relay.quoteOf(info, { to: info.contracts.pool, asset: String(ASSET.ETH) }, 0);
  const old = (o) => relay.feeFor(info, ASSET.ETH, relay.limitOf(relay.gasOf(info, 'pool', o)), 12_500, info.gasPriceWei);
  assert.deepEqual(q0.fees, [0, 1, 2].map((o) => String(old(o))));
  assert.equal(q0.mode, 'bls');
  // fast: priced at the largest packet, every byte counting 4; the floor or the execution x 1.2, whichever is more
  const qf = relay.quoteOf(info, { to: info.contracts.pool, asset: String(ASSET.ETH), mode: 'fast' }, 0);
  const T = maxTokens('fast', 0);
  assert.equal(T, 4 * 127_428);
  const exec2 = relay.execOf(info, 'pool', 2, 'fast');
  assert.equal(exec2, BigInt(relay.gasOf(info, 'pool', 2)) + 1_433_624n);
  const lim = relay.limitFor(info, 'pool', 2, 'fast');
  assert.equal(lim, txGasLimit(T, exec2, 12_000));
  assert.ok(lim >= 21_000n + 10n * BigInt(T), 'never under the floor');
  assert.equal(qf.fees[2], String(relay.feeFor(info, ASSET.ETH, lim, 12_500, info.gasPriceWei)));
  // the fixture spend (T1, a real packet) at submit: its own tokens; its limit within the quote's, its measured gas within its limit
  const data = txCall('transact', { ...fixTx, proof: FIX.proof, relayer: info.address, fee: BigInt(qf.fees[2]) });
  const job = relay.checkSubmit(info, { chainId: '31337', to: info.contracts.pool, data });
  assert.equal(job.mode, 'fast'); assert.equal(job.tokens, calldataTokens(data));
  assert.ok(job.gasLimit <= lim, 'a real fast spend is checked at no more than it was quoted at');
  assert.ok(job.gasLimit >= 4_904_840n, 'and its limit holds the gas anvil measured for it (4,904,840: the floor)');
  // the sender's limit from an estimate: the floor binding (the estimate is the floor) keeps the table's execution; execution binding uses it
  const floor = 21_000n + 10n * BigInt(job.tokens);
  const fromFloor = relay.limitFor(info, 'pool', 2, 'fast', { tokens: job.tokens, estimate: floor });
  assert.equal(fromFloor, job.gasLimit, 'an estimate at the floor: the same limit the API checked');
  const big2 = 21_000n + 4n * BigInt(job.tokens) + 4_000_000n;
  assert.equal(relay.limitFor(info, 'pool', 2, 'fast', { tokens: job.tokens, estimate: big2 }), txGasLimit(job.tokens, 4_000_000n, 12_000));
  // a fee that covered the quote's limit at the quote's price covers the check at the price a spend is checked at
  const tx = { ...fixTx, proof: FIX.proof, relayer: info.address, fee: BigInt(qf.fees[2]) };
  relay.checkSubmit(info, { chainId: '31337', to: info.contracts.pool, data: txCall('transact', tx) });
  // slow: a small spend, execution binding; it carries the BLS check and the branch, so it is over a BLS-only one and far under a fast one
  const qs = relay.quoteOf(info, { to: info.contracts.pool, asset: String(ASSET.ETH), mode: 'slow' }, 0);
  assert.ok(BigInt(qs.fees[2]) > BigInt(q0.fees[2]) && BigInt(qs.fees[2]) < BigInt(qf.fees[2]), 'a slow spend is quoted between the two');
  assert.ok(relay.limitFor(info, 'pool', 2, 'slow') >= 922_199n, 'and above what T1 slow (n = 256, with its BLS proof) used on anvil');
  // refused: a proof of no mode, calldata over the limit; exitBytes and mode checked
  for (const proof of [new Uint8Array(513), Uint8Array.of(3, 1, 2), Uint8Array.of(2), new Uint8Array(0), new Uint8Array(1 + MAX_PACKET + 1).fill(2)]) {
    assert.throws(() => relay.checkSubmit(info, { chainId: '31337', to: info.contracts.pool, data: txCall('transact', { ...tx, proof }) }), /not a fast proof, a packet alone, a slow or a BLS-only/);
  }
  // the packet alone (0x02 || the packet: what every spend carries once fastOff is thrown) is a mode of its own: quoted at the largest
  // packet with no BLS proof beside it, under the fast quote and over the slow one
  assert.deepEqual([...relay.MODES], ['bls', 'fast', 'alone', 'slow']);
  const qa = relay.quoteOf(info, { to: info.contracts.pool, asset: String(ASSET.ETH), mode: 'alone' }, 0);
  assert.equal(qa.mode, 'alone');
  const TA = maxTokens('alone', 0);
  assert.equal(TA, 4 * (127_428 - 512));
  const execA = relay.execOf(info, 'pool', 2, 'alone');
  assert.equal(execA, BigInt(relay.gasOf(info, 'pool', 2)) + BigInt(relay.VERIFY_EXTRA.alone));
  assert.ok(relay.VERIFY_EXTRA.alone > relay.VERIFY_EXTRA.slow && relay.VERIFY_EXTRA.alone < relay.VERIFY_EXTRA.fast, 'the packet check without the BLS check');
  const limA = relay.limitFor(info, 'pool', 2, 'alone');
  assert.equal(limA, txGasLimit(TA, execA, 12_000));
  assert.ok(limA >= 21_000n + 10n * BigInt(TA), 'never under the floor');
  assert.deepEqual(qa.fees, [0, 1, 2].map((o) => String(relay.feeFor(info, ASSET.ETH, relay.limitFor(info, 'pool', o, 'alone'), 12_500, info.gasPriceWei))));
  assert.equal(qa.gas, Number(txGasUsed(TA, execA)));
  for (const o of [0, 1, 2]) assert.ok(BigInt(qs.fees[o]) < BigInt(qa.fees[o]) && BigInt(qa.fees[o]) < BigInt(qf.fees[o]), `alone quoted between slow and fast (${o} notes out)`);
  for (const exitBytes of [0, 32, 416]) assert.ok(relay.limitFor(info, 'gate', 2, 'alone', { exitBytes }) < relay.limitFor(info, 'gate', 2, 'fast', { exitBytes }), 'with exit data too');
  // T1's packet alone at submit: read as 'alone' off its bytes, checked at its own calldata within the quote, and at no more than the
  // same spend sent fast
  const alone = aloneProof(proofShape(FIX.proof).packet);
  const sub = (proof, fee) => relay.checkSubmit(info, { chainId: '31337', to: info.contracts.pool, data: txCall('transact', { ...fixTx, proof, relayer: info.address, fee: BigInt(fee) }) });
  const jobA = sub(alone, qa.fees[2]);
  assert.equal(jobA.mode, 'alone'); assert.equal(jobA.outs, 2);
  assert.equal(jobA.tokens, calldataTokens(txCall('transact', { ...fixTx, proof: alone, relayer: info.address, fee: BigInt(qa.fees[2]) })));
  assert.equal(jobA.gasLimit, relay.limitFor(info, 'pool', 2, 'alone', { tokens: jobA.tokens }));
  assert.ok(jobA.gasLimit <= limA, 'a real packet alone is checked at no more than it was quoted at');
  assert.ok(jobA.gasLimit < job.gasLimit, 'and under the same spend sent fast');
  assert.ok(jobA.gasLimit >= ALONE_T1_USED, 'and its limit holds the gas anvil measured for it');
  assert.equal(relay.limitFor(info, 'pool', 2, 'alone', { tokens: jobA.tokens, estimate: 21_000n + 10n * BigInt(jobA.tokens) }), jobA.gasLimit, 'an estimate at the floor: the same limit the API checked');
  assert.equal(relay.limitFor(info, 'pool', 2, 'alone', { tokens: jobA.tokens, estimate: 21_000n + 4n * BigInt(jobA.tokens) + 4_000_000n }), txGasLimit(jobA.tokens, 4_000_000n, 12_000));
  assert.ok(BigInt(relay.simGas(info, 'pool', 2, 'alone', jobA.tokens)) >= 21_000n + 10n * BigInt(jobA.tokens), 'the simulation never runs under the floor');
  // A submission is priced by what its own proof bytes are, whatever it was quoted as. `needAt(mode, proof, fee)`: the least fee the relayer
  // takes for that very calldata (the fee's own bytes are part of it), written out here from the mode's formula and not through limitFor
  const dataOf = (proof, fee) => txCall('transact', { ...fixTx, proof, relayer: info.address, fee: BigInt(fee) });
  const needAt = (mode, proof, fee) => {
    const tokens = calldataTokens(dataOf(proof, fee)), table = BigInt(relay.gasOf(info, 'pool', 2));
    const limit = mode === 'bls' ? (table * 12n + 9n) / 10n : txGasLimit(tokens, table + BigInt(relay.VERIFY_EXTRA[mode]), 12_000);
    return (limit * BigInt(info.needPriceWei) + UNIT - 1n) / UNIT;
  };
  const slowT1 = slowProof([leafOf(FIX.pub.map(big))], 0, FIX.bls);
  const shapes = { bls: hexToBytes(FIX.bls.slice(2)), slow: slowT1, alone, fast: hexToBytes(FIX.proof.slice(2)) };
  const base = Object.fromEntries(Object.entries(shapes).map(([m, p]) => [m, needAt(m, p, 0n)]));
  assert.ok(base.bls < base.slow && base.slow < base.alone && base.alone < base.fast, 'a spend costs more in each mode: bare, slow, alone, fast');
  let taken = 0, short = 0;
  for (const [m, proof] of Object.entries(shapes)) {
    // every fee a quote or a need could name, and those around them: taken only when it covers this spend's own need, and then as its own mode
    for (const fee of [0n, ...Object.values(base).flatMap((x) => [x - 9n, x - 1n, x, x + 1n, x + 9n, x + 100n]), ...[q0, qs, qa, qf].map((q) => BigInt(q.fees[2]))]) {
      const want = needAt(m, proof, fee);
      const out = (() => { try { return sub(proof, fee); } catch (e) { return e; } })();
      if (fee < want) { short++; assert.equal(out.status, 402, `${m} at ${fee}`); assert.equal(BigInt(out.needFee), want, `${m} at ${fee}: the need is its own mode's`); } else {
        taken++;
        assert.equal(out.mode, m, `${m} at ${fee}`);
        assert.ok(BigInt(out.fee) * UNIT >= out.gasLimit * BigInt(info.needPriceWei), 'its fee pays its own gas limit at the price a spend is checked at');
        assert.equal(out.budgetWei, (fee * UNIT) / out.gasLimit);
      }
    }
  }
  assert.ok(taken >= 30 && short >= 30, `${taken} taken, ${short} short`);
  // so: a fee the packet alone is taken at is refused for the same spend sent fast while it is short for that; a slow or a bare quote's
  // fee is short for a packet alone; and a fast quote's fee carries the packet alone (the wallet's case when the switch is thrown between
  // its quote and its proof)
  let fa = base.alone;
  while (fa < needAt('alone', alone, fa)) fa = needAt('alone', alone, fa);
  assert.equal(sub(alone, fa).mode, 'alone');
  assert.ok(fa < needAt('fast', shapes.fast, fa));
  assert.throws(() => sub(shapes.fast, fa), (e) => e.status === 402 && BigInt(e.needFee) === needAt('fast', shapes.fast, fa));
  for (const q of [q0, qs]) assert.throws(() => sub(alone, q.fees[2]), (e) => e.status === 402 && BigInt(e.needFee) === needAt('alone', alone, q.fees[2]));
  assert.equal(sub(alone, qf.fees[2]).mode, 'alone');
  assert.equal(sub(shapes.fast, qf.fees[2]).mode, 'fast');
  // with no margin between a quote and a check (one price, margin 1), an 'alone' quote is short for the same largest packet sent fast
  {
    const flat = { ...info, gasPriceWei: info.needPriceWei, quoteMarginBps: 10_000 };
    const subF = (proof, fee) => relay.checkSubmit(flat, { chainId: '31337', to: flat.contracts.pool, data: txCall('transact', { ...fixTx, proof, relayer: flat.address, fee: BigInt(fee) }) });
    const big5 = new Uint8Array(MAX_PACKET).fill(5), fa = relay.quoteOf(flat, { to: flat.contracts.pool, asset: String(ASSET.ETH), mode: 'alone' }, 0).fees[2];
    assert.equal(subF(concatBytes(Uint8Array.of(2), big5), fa).mode, 'alone', 'the largest packet alone is taken at exactly its quote');
    assert.throws(() => subF(concatBytes(Uint8Array.of(0), new Uint8Array(512).fill(5), big5), fa), (e) => e.status === 402, 'and the same packet sent fast is not');
  }
  const maxProof = concatBytes(Uint8Array.of(0), new Uint8Array(512 + MAX_PACKET).fill(5));
  // the largest packet leaves 3,388 bytes, so 3,360 of exitData (105 words) fit and 3,361 do not
  const huge = txCall('transact', { ...tx, proof: maxProof, exitData: new Uint8Array(3_361) });
  assert.ok((huge.length - 2) / 2 > MAX_CALLDATA);
  assert.throws(() => relay.checkSubmit(info, { chainId: '31337', to: info.contracts.pool, data: huge }), /data must be the call/);
  const edge = txCall('transact', { ...tx, proof: maxProof, exitData: new Uint8Array(3_360), fee: 10n ** 15n });
  assert.equal((edge.length - 2) / 2, 127_428 + 3_360);
  assert.equal(relay.checkSubmit(info, { chainId: '31337', to: info.contracts.pool, data: edge }).mode, 'fast', 'the largest packet with the most exitData fits');
  assert.throws(() => relay.quoteOf(info, { to: info.contracts.pool, asset: String(ASSET.ETH), mode: 'turbo' }), (e) => e.status === 400 && e.message === 'mode is bls, fast, alone or slow');
  assert.throws(() => relay.limitFor(info, 'pool', 2, 'turbo'), (e) => e.status === 400 && e.message === 'mode is bls, fast, alone or slow');
  assert.throws(() => relay.quoteOf(info, { to: info.contracts.pool, asset: String(ASSET.ETH), mode: 'fast', exitBytes: MAX_CALLDATA + 1 }), /exitBytes/);
  // the simulation's gas: never under the floor for a fast spend
  assert.ok(BigInt(relay.simGas(info, 'pool', 2, 'fast', job.tokens)) >= floor);
  assert.equal(relay.simGas(info, 'pool', 2), Math.ceil(relay.gasOf(info, 'pool', 2) * 1.5), 'bls: as before');
  // the wallet's ceiling sits over an honest fast quote for every kind, and over an honest slow one, at any base fee
  const { pricesOf } = relay;
  for (const base of [0n, 10n ** 7n, 10n ** 9n, 3n * 10n ** 10n, 5n * 10n ** 11n]) {
    const p = pricesOf(base, 2n * 10n ** 9n).gasPriceWei;
    for (const kind of Object.keys(relay.DEFAULT_GAS)) {
      const fn = kind === 'pool' ? 'transact' : 'other';
      for (const exitBytes of [0, 416, 1024]) {
        const honest = (relay.limitFor(null, kind, 2, 'fast', { exitBytes }) * p * 12_500n) / 10_000n;
        assert.ok(honest < feeCeilingWei(base, ceilingGas(fn, { layout: 'dual', exitBytes })), `fast ${kind} ${exitBytes} ${base}`);
      }
      const slow = (relay.limitFor(null, kind, 2, 'slow') * p * 12_500n) / 10_000n;
      assert.ok(slow < feeCeilingWei(base, ceilingGas(fn, { layout: 'bls' })), `slow ${kind} ${base}`);
      // the packet alone: under the fast quote for the same exit data, so under the wallet's ceiling (which stays the fast spend's)
      for (const exitBytes of [0, 416, 1024]) {
        const lone = relay.limitFor(null, kind, 2, 'alone', { exitBytes });
        assert.ok(lone < relay.limitFor(null, kind, 2, 'fast', { exitBytes }), `alone under fast ${kind} ${exitBytes}`);
        assert.ok((lone * p * 12_500n) / 10_000n < feeCeilingWei(base, ceilingGas(fn, { layout: 'dual', exitBytes })), `alone ${kind} ${exitBytes} ${base}`);
      }
    }
  }
  assert.ok(ceilingGas('transact', { layout: 'dual' }) < 5_500_000n, 'and is no blank cheque');
  // the gas a transaction uses, EIP-7623: the anvil measurements of T1
  assert.equal(txGasUsed(488_384, 2_264_049n), 4_904_840n, 'fast: the floor binds');
  assert.equal(txGasUsed(13_108, 848_767n), 922_199n, 'slow n = 256: execution binds');
  assert.equal(txGasUsed(ALONE_T1_TOKENS, ALONE_T1_EXEC), ALONE_T1_USED, 'the packet alone: the floor binds');
  assert.equal(calldataTokens(txCall('transact', { ...fixTx, proof: alone })), ALONE_T1_TOKENS, 'the fixture spend with its packet alone');
  assert.equal(BigInt(relay.VERIFY_EXTRA.alone), ALONE_T1_EXEC - 830_425n, 'the table is the metered execution less the BLS-only figure');
  ok('relay: MAX_DATA 130,816; bls quotes unchanged; fast priced at the largest packet over the floor and checked at its own calldata within the quote; the packet alone a mode of its own, quoted under fast and over slow; a submission priced by its own proof bytes whatever it was quoted as; bad proofs and sizes refused; wallet ceilings hold');
}

// ── the grind's progress: the same nonce with and without chunks, the threads report and find a valid one ──
{
  await import('../contracts/poolv2/garnish/tools/web-worker.mjs');
  const { grind, setPow } = await import('../contracts/poolv2/garnish/grind.mjs');
  const pins = JSON.parse(readFileSync(new URL('../contracts/poolv2/garnish/pins.json', import.meta.url), 'utf8'));
  const pow = readFileSync(new URL('../contracts/poolv2/garnish/pow.wasm', import.meta.url));
  assert.equal(createHash('sha256').update(pow).digest('hex'), pins.sha256.pow);
  setPow(await WebAssembly.compile(pow));
  const good = (s, nonce, bits) => {
    const w = new Uint8Array(32); new DataView(w.buffer).setBigUint64(24, BigInt(nonce));
    const h = createHash('sha256').update(concatBytes(s, w, Uint8Array.of(13))).digest();
    return BigInt('0x' + h.toString('hex')) >> BigInt(256 - bits) === 0n;
  };
  for (let k = 0; k < 4; k++) {
    const s = keccak_256(Uint8Array.of(k));
    const plain = await grind(s, 18);
    const calls = [];
    const chunked = await grind(s, 18, 1, (t) => calls.push(t), 1 << 12);
    assert.equal(chunked, plain, 'chunks find the same first nonce');
    assert.ok(good(s, plain, 18));
    assert.ok(calls.length === Math.floor(Number(plain) / 4096), `progress after each full chunk (${calls.length})`);
    assert.ok(calls.every((t, i) => t === (i + 1) * 4096));
  }
  const s = keccak_256(Uint8Array.of(99));
  const seen = [];
  const nonce = await grind(s, 19, 2, (t) => seen.push(t), 1 << 12);
  assert.ok(good(s, nonce, 19), 'two threads: a valid nonce');
  assert.ok(seen.length > 0 && seen.every((t, i) => i === 0 || t > seen[i - 1]), 'progress counts up across threads');
  ok('grind: chunked serial search = unchunked nonce, progress after every chunk; two worker threads report and find a valid nonce');
}

// ── after Glamsterdam: the floor is by the byte and new storage costs more, read off the head block ──
{
  assert.equal(forkOf({ baseFeePerGas: '0x1', requestsHash: '0x' + '00'.repeat(32) }), 'prague');
  assert.equal(forkOf({ blockAccessListHash: '0x' + '00'.repeat(32) }), 'amsterdam');
  assert.equal(forkOf({ slotNumber: '0x1' }), 'amsterdam');
  // figures from go-ethereum's t8n under Amsterdam: a fast spend of 122,948 bytes uses 7,883,672; a slow spend (batch of 1) 1,513,479
  assert.equal(floorGas(4 * 122_948, { fork: 'amsterdam', bytes: 122_948 }), 7_883_672n);
  assert.equal(floorGas(122_948, { fork: 'amsterdam', bytes: 122_948 }), 7_883_672n, 'a zero byte costs the same');
  assert.equal(txGasLimit(4 * 122_948, 2_600_000n, 12_000, { fork: 'amsterdam', bytes: 122_948 }), 7_883_672n);
  const UNIT = 10n ** 10n, price = relay.pricesOf(10n ** 9n, 10n ** 9n);
  const info = {
    chainId: '31337', address: '0x' + '22'.repeat(20), contracts: { pool: '0x' + '5e'.repeat(20) }, assets: { [String(ASSET.ETH)]: { weiPerUnit: String(UNIT) } },
    gasPriceWei: String(price.gasPriceWei), needPriceWei: String(price.needPriceWei), maxFeeWei: String(price.maxFeeWei), tip: '1000000000', fork: 'amsterdam',
  };
  const to = info.contracts.pool, asset = String(ASSET.ETH);
  const qf = relay.quoteOf(info, { to, asset, mode: 'fast' }, 0);
  assert.equal(BigInt(qf.gas), 15_000n + 64n * 127_428n, 'quoted at the floor of the largest packet');
  const lim = relay.limitFor(info, 'pool', 2, 'fast');
  const tx = { ...fixTx, proof: FIX.proof, relayer: info.address, fee: BigInt(qf.fees[2]) };
  const data = txCall('transact', tx);
  const job = relay.checkSubmit(info, { chainId: '31337', to, data });
  const bytes = (data.length - 2) / 2;
  assert.equal(job.gasLimit, 15_000n + 64n * BigInt(bytes), 'a real fast spend: its own bytes');
  assert.ok(job.gasLimit <= lim);
  // the same fee the old rule would have asked is refused after the fork
  const before = relay.quoteOf({ ...info, fork: 'prague' }, { to, asset, mode: 'fast' }, 0);
  assert.throws(() => relay.checkSubmit(info, { chainId: '31337', to, data: txCall('transact', { ...tx, fee: BigInt(before.fees[2]) }) }), /no longer covers the gas/);
  // a node's estimate just over the floor is the floor, not execution; the limit is never under the estimate
  const est = job.gasLimit + job.gasLimit / 100n;
  assert.equal(relay.limitFor(info, 'pool', 2, 'fast', { tokens: job.tokens, bytes, estimate: est }), est);
  // a slow spend's table figure holds the new storage
  assert.ok(relay.limitFor(info, 'pool', 2, 'slow') >= 1_513_479n);
  // the wallet's own ceiling still covers the quote
  const own = feeCeilingWei(10n ** 9n, ceilingGas('transact', { layout: 'dual', fork: 'amsterdam' })) / UNIT;
  assert.ok(own >= BigInt(qf.fees[2]), 'the ceiling is above the relayer\'s quote');
  assert.ok(BigInt(relay.simGas(info, 'pool', 2, 'fast')) >= 15_000n + 64n * 127_428n, 'a simulation is never under the floor');
  ok('after Glamsterdam: fork read off the block, floor by the byte, new storage priced, the wallet ceiling covers the quote');
}

console.log(`pool-v2 dualmode: ${n} checks passed`);
process.exit(0);
