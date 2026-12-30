// Run the two unmodified wallet suites with pinned Classic inputs outside the checkout.
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

const { values: { offline } } = parseArgs({ options: { offline: { type: 'boolean' } } });
const root = fileURLToPath(new URL('../../', import.meta.url));
const { commit, sha256 } = JSON.parse(readFileSync(new URL('swap-wallet-inputs.json', import.meta.url)));
if (!/^[0-9a-f]{40}$/.test(commit)) throw Error('Expected a full Classic commit SHA');
const cache = join(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'tacit-swap-wallet');
const suites = [
  ['tests/pool-v2-wallet.test.mjs', /^pool-v2 wallet: [1-9]\d* checks passed$/m],
  ['tests/wallet-audit/exit-data.test.mjs', /^exit-data: [1-9]\d* cases passed$/m],
];

async function classic(path, digest) {
  if (!/^[0-9a-f]{64}$/.test(digest) || !/^(dapp|contracts)\/[\w./-]+$/.test(path) || path.includes('..')) {
    throw Error('Invalid pinned input: ' + path);
  }
  const file = join(cache, digest);
  let bytes, downloaded = false;
  try {
    bytes = readFileSync(file);
  } catch (e) {
    if (e.code !== 'ENOENT') throw e;
    if (offline) throw Error('Missing cached input for ' + path + '. Run once without --offline.');
    const url = 'https://raw.githubusercontent.com/z0r0z/tacit/' + commit + '/' + path;
    const res = await fetch(url, { redirect: 'error', signal: AbortSignal.timeout(30000) });
    if (!res.ok) throw Error(url + ' returned ' + res.status);
    bytes = Buffer.from(await res.arrayBuffer());
    downloaded = true;
  }
  if (createHash('sha256').update(bytes).digest('hex') !== digest) {
    throw Error('SHA-256 mismatch for ' + path + '. Check the download or cached file ' + file);
  }
  if (downloaded) {
    mkdirSync(cache, { recursive: true });
    writeFileSync(file, bytes, { flag: 'wx' });
  }
  return bytes;
}

const dir = mkdtempSync(join(tmpdir(), 'tacit-swap-wallet-'));
function stage(path, bytes) {
  const dest = join(dir, path);
  mkdirSync(dirname(dest), { recursive: true });
  writeFileSync(dest, bytes, { flag: 'wx' });
}

try {
  for (const [path, digest] of Object.entries(sha256)) stage(path, await classic(path, digest));
  console.log('Verified Classic inputs at ' + commit);
  stage('package.json', '{"type":"module"}');
  // Keep the source tree layout for imports and the suites’ source and fixture checks.
  for (const path of [
    ...suites.map(([file]) => file), 'tests/wallet-audit/harness.mjs', 'worker/src/pool-v2-relay.js',
    ...readdirSync(join(root, 'dapp/pool-v2')).filter(f => f.endsWith('.js')).map(f => 'dapp/pool-v2/' + f),
    'contracts/poolv2/src/V2DepositRouter.sol', 'contracts/poolv2/script/DeployPoolV2.s.sol',
    'contracts/poolv2/test/runs/PoolV2Scenario.s.sol', 'contracts/poolv2/test/V2DepositRouter.t.sol',
    'contracts/poolv2/test/ShieldedPoolV2.t.sol', 'contracts/poolv2/test/TaxisAdapter.t.sol',
    'taxis/gate/core/tests/fixtures/burn2.json', 'taxis/gate/core/tests/burn_v2.rs',
  ]) stage(path, readFileSync(join(root, path)));

  for (const [file, summary] of suites) {
    const result = spawnSync(process.execPath, [file], { cwd: dir, encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] });
    if (result.error) throw result.error;
    process.stdout.write(result.stdout);
    if (result.status !== 0 || !summary.test(result.stdout)) throw Error('Suite failed or missing summary: ' + file);
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
