// tools/pool-v2/deployment-entry.mjs against the Suite DeployPoolV2.s.sol returns (tools/pool-v2/suite-shape.mjs, held to the script's
// struct here), with a local JSON-RPC server for the chain. No network.
//   node tests/pool-v2-deployment-entry.test.mjs
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { writeFileSync, mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { keccak_256, bytesToHex, hexToBytes } from '../dapp/vendor/tacit-deps.min.js';
import { SUITE, SALT_NAME, suiteOfScript, suiteProblems, vanitySalts } from '../tools/pool-v2/suite-shape.mjs';

const strip = (h) => String(h).replace(/^0x/, '').toLowerCase();
const kec = (...parts) => bytesToHex(keccak_256(hexToBytes(parts.map(strip).join(''))));
const utf = (s) => bytesToHex(new TextEncoder().encode(s));
const CREATEX = '0xba5ed099633d3b313e4d5f7bdc1305d3c28ba5ed';
const PROXY_HASH = '21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f';
const deployer = '0x6967e9196cfeda6502d0910b66c528922411304f', tag = 'dev1', taxisGate = '0x00000000000000000000000000000000000000a5';
const txbtc = '0x00000000000000000000000000000000000000b7';
const predict = (name) => {
  const salt = strip(deployer) + '00' + kec(utf(`tacit.pool-v2.${tag}.${name}`)).slice(0, 22);
  const proxy = kec('ff', CREATEX, kec('0'.repeat(24) + strip(deployer), salt), PROXY_HASH).slice(24);
  return '0x' + kec('d694', proxy, '01').slice(24);
};
// DeployPoolV2.Suite, in the order the script declares it
const FIELDS = SUITE.map((f) => [f, SALT_NAME[f]]);
const ZERO = '0x' + '0'.repeat(40);
const suite = {};
for (const [f, salt] of FIELDS) suite[f] = salt ? predict(salt) : ZERO;
suite.deployer = deployer; suite.taxisGate = taxisGate; suite.v2Router = ZERO; suite.tacitBlocks = ZERO;
suite.stream = '0x00000000000000000000000000000000000000c3'; // CREATE2 through the factory: no salt name, no CreateX log

const CREATED = '0x' + bytesToHex(keccak_256(new TextEncoder().encode('ContractCreation(address)')));
const created = FIELDS.map(([f, salt]) => salt && suite[f] !== ZERO && f !== 'v2Router' ? f : null).filter(Boolean);
const record = (only = created) => ({
  chain: '11155111', commit: 'x',
  returns: { s: { value: '(' + FIELDS.map(([f]) => suite[f]).join(', ') + ')' } },
  receipts: only.map((f, i) => ({ status: '0x1', transactionHash: '0x' + String(i).padStart(64, '0'), blockNumber: '0x' + (1000 + i).toString(16),
    logs: [{ address: CREATEX, topics: [CREATED, '0x' + '0'.repeat(24) + strip(suite[f])] }] })),
});

// the chain: code everywhere, pool() pointing at the pool, the adapter's gate() at the gate, asset() 5 and token() the pool's asset 5
// (`wrongToken`: another token), the pool's unitOf(5) `unit`; head 1100, finalized 1090 (the deployment blocks are 1000..)
function chain({ finalized = 1090, wrongToken = false, unit = 1n, btc = 5n, chainId = 11155111, pool = null } = {}) {
  return http.createServer((req, res) => {
    let b = ''; req.on('data', (d) => { b += d; });
    req.on('end', () => {
      const { id, method, params } = JSON.parse(b);
      const word = (a) => '0x' + '0'.repeat(24) + strip(a);
      let result = null, error = null;
      if (method === 'eth_chainId') result = '0x' + chainId.toString(16);
      else if (method === 'eth_getCode') result = /^0x[0-9a-f]+$/.test(params[1]) && parseInt(params[1], 16) < 1005 ? '0x' : '0x6001'; // the pool's first block is 1005 in the resumed case
      else if (method === 'eth_blockNumber') result = '0x44c';
      else if (method === 'eth_getBlockByNumber') result = { number: '0x' + (params[0] === 'finalized' ? finalized : 1100).toString(16) };
      else if (method === 'eth_call') {
        const sel = params[0].data.slice(0, 10);
        const of = (s) => '0x' + bytesToHex(keccak_256(new TextEncoder().encode(s))).slice(0, 8);
        const w = (v) => '0x' + BigInt(v).toString(16).padStart(64, '0');
        if (sel === of('gate()')) result = word(suite.taxisGate);
        else if (sel === of('asset()')) result = w(btc);
        else if (sel === of('token()')) result = word(wrongToken ? '0x' + 'ee'.repeat(20) : txbtc);
        else if (sel === of('tokenOf(uint256)')) result = word(BigInt('0x' + params[0].data.slice(10)) === btc ? txbtc : ZERO);
        else if (sel === of('unitOf(uint256)')) result = w(unit);
        else result = word(pool ?? suite.pool);
      }
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify(error ? { jsonrpc: '2.0', id, error: { code: 3, message: error } } : { jsonrpc: '2.0', id, result }));
    });
  });
}

async function run(rec, extra = [], srvOpts) {
  const srv = chain(srvOpts);
  await new Promise((ok) => srv.listen(0, '127.0.0.1', ok));
  const dir = mkdtempSync(tmpdir() + '/pool-v2-');
  const file = dir + '/run-latest.json';
  writeFileSync(file, JSON.stringify(rec));
  const p = spawn(process.execPath, ['tools/pool-v2/deployment-entry.mjs', file, `http://127.0.0.1:${srv.address().port}`, srvOpts?.tag ?? tag, ...extra], { stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '', err = '';
  p.stdout.on('data', (d) => { out += d; }); p.stderr.on('data', (d) => { err += d; });
  const code = await new Promise((ok) => p.on('close', ok));
  srv.close();
  return { code, out, err };
}

let n = 0;
const t = async (name, f) => { await f(); n++; console.log(`ok - ${name}`); };

await t('the readback accepts the Suite the deploy script returns today', async () => {
  const r = await run(record());
  assert.equal(r.code, 0, `exit ${r.code}\n${r.err}`);
  const j = JSON.parse(r.out);
  assert.equal(j.contracts.pool.toLowerCase(), suite.pool);
  assert.equal(j.deployBlock, 1000 + created.indexOf('pool'));
});

await t('the mainnet deployer\'s v1 suite is taken at its mined salts and the bought pool address, and nowhere else', async () => {
  const v = vanitySalts(readFileSync('contracts/poolv2/script/VanitySalts.sol', 'utf8'));
  assert.equal(Object.keys(v.salts).length, 7);
  const at = (salt) => '0x' + kec('d694', kec('ff', CREATEX, kec('0'.repeat(24) + strip(v.DEPLOYER), salt), PROXY_HASH).slice(24), '01').slice(24);
  const real = {};
  for (const [f, name] of FIELDS) real[f] = name ? at(v.salts[name] ?? strip(v.DEPLOYER) + '00' + kec(utf(`tacit.pool-v2.v1.${name}`)).slice(0, 22)) : suite[f];
  Object.assign(real, { deployer: v.DEPLOYER, pool: v.POOL, adapter: ZERO, taxisGate: ZERO, v2Router: ZERO });
  const names = ['hasher', 'hasherH2', 'hasherH3', 'hasherClimb', 'bls', 'garnish', 'verifier', 'escrow', 'swapRouter', 'boxes', 'sp1Verifier'];
  const rec = (pool) => ({
    chain: '1', commit: 'x', returns: { s: { value: '(' + FIELDS.map(([f]) => f === 'pool' ? pool : real[f]).join(', ') + ')' } },
    receipts: [
      ...names.map((f, i) => ({ status: '0x1', transactionHash: '0x' + String(i).padStart(64, '0'), blockNumber: '0x3e8', logs: [{ address: CREATEX, topics: [CREATED, '0x' + '0'.repeat(24) + strip(real[f])] }] })),
      { status: '0x1', transactionHash: '0x' + 'ab'.repeat(32), blockNumber: '0x3ed', from: v.DEPLOYER.toLowerCase(), to: v.MARKET.toLowerCase(), logs: [] },
    ],
  });
  const r = await run(rec(v.POOL), [], { chainId: 1, pool: v.POOL, tag: 'v1' });
  assert.equal(r.code, 0, `exit ${r.code}\n${r.err}`);
  const j = JSON.parse(r.out);
  assert.equal(j.contracts.pool, v.POOL);
  assert.equal(j.deployBlock, 0x3ed);
  const other = await run(rec(suite.pool), [], { chainId: 1, pool: suite.pool, tag: 'v1' });
  assert.notEqual(other.code, 0);
  assert.match(other.err, /pool is not the address bought/);
});

await t('suite-shape.mjs is the script\'s Suite, member for member, and every salt name is one plan predicts', () => {
  const src = readFileSync('contracts/poolv2/script/DeployPoolV2.s.sol', 'utf8');
  assert.deepEqual(suiteOfScript(src), [...SUITE]);
  assert.deepEqual(suiteProblems(src), []);
  // a member added to the struct, or a salt renamed in plan, is caught
  const added = src.replace('address sp1Verifier;', 'address sp1Verifier;\n        address extra;');
  assert.match(suiteProblems(added).join('\n'), /SUITE is/);
  const renamed = src.replace('saltOf(deployer, tag, "txbtc-adapter")', 'saltOf(deployer, tag, "other-adapter")');
  assert.match(suiteProblems(renamed).join('\n'), /adapter at salt "txbtc-adapter"/);
});

await t('the txBTC adapter is held to the gate and the pool\'s token and unit for its asset, which the entry names', async () => {
  const j = JSON.parse((await run(record())).out);
  assert.equal(j.txbtcAsset, '5');
  const seven = JSON.parse((await run(record(), [], { btc: 7n })).out);
  assert.equal(seven.txbtcAsset, '7');
  assert.equal(seven.read.tokenOf['7'].toLowerCase(), txbtc);
  assert.equal(j.taxisGate.toLowerCase(), taxisGate);
  assert.equal(j.read.tokenOf['5'].toLowerCase(), txbtc);
  const token = await run(record(), [], { wrongToken: true });
  assert.notEqual(token.code, 0);
  assert.match(token.err, /adapter.token\(\) is not the pool's asset 5/);
  const unit = await run(record(), [], { unit: 10n ** 10n });
  assert.notEqual(unit.code, 0);
  assert.match(unit.err, /txBTC unit is not one base unit per satoshi/);
});

await t('a resumed run (the pool landed in an earlier run, so its receipt is not in this record) is read back, not refused for a missing log', async () => {
  const r = await run(record(created.filter((f) => f !== 'pool' && f !== 'hasher')), ['--pool-block', '1005']);
  assert.equal(r.code, 0, `exit ${r.code}\n${r.err}`);
});

await t('a deployment block that is not final yet is refused (a reorg of it strands ETH shielded to the predicted address)', async () => {
  const r = await run(record(), [], { finalized: 990 });
  assert.notEqual(r.code, 0, 'the tool accepted a deployment that is above the finalized block');
  assert.match(r.err, /not finalized/);
  const ok = await run(record(), ['--allow-unfinalized'], { finalized: 990 });
  assert.equal(ok.code, 0, ok.err);
});

console.log(`${n} passed`);
