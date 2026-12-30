// Local diagnostic. Run with PLAYWRIGHT=/path/to/playwright-core CHROMIUM=/path/to/chrome
// node tests/pool-v2-outbound-recovery.browser.mjs.
// Exit 0: no gaps. Exit 2: completed with gaps. Exit 1: harness or assertion failure.
// A future blocked send needs an explicit assertion.
// Only mock handoffs are observed. No proof, chain settlement, or real wallet.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFile } from 'node:fs/promises';

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT || 'playwright-core');
const origin = 'https://outbound.test';
const browser = await chromium.launch({
  executablePath: process.env.CHROMIUM || undefined, headless: true, chromiumSandbox: true,
  args: ['--host-resolver-rules=MAP * ~NOTFOUND'],
});

async function mount(page, failure = '') {
  await page.evaluate(async failure => {
    const { idbStore } = await import('/dapp/pool-v2/card.js');
    const { createPoolV2Wallet } = await import('/dapp/pool-v2/wallet.js');
    const { poolKeys } = await import('/dapp/pool-v2/keys.js');
    const { decodeTxCall } = await import('/dapp/pool-v2/abi.js');
    const { fakeChain, stubProve, stubRelay, RELAYER, ETH } = await import('/tests/wallet-audit/harness.mjs');
    const at = { chainId: 11155111n, pool: '0x' + '79'.repeat(20) };
    const root = new Uint8Array(32).fill(5);
    const keys = poolKeys(root, at);
    const to = poolKeys(new Uint8Array(32).fill(8), at).address;
    const chain = fakeChain();
    chain.shield(5n, 100n, keys.depositInner(0));
    chain.shield(6n, 500n, keys.depositInner(1));
    chain.head = 8n;
    const db = idbStore('tacit-pool-v2', 'scan');
    const faults = [];
    let journalName;
    // Inspect only this synthetic fixture's sealed v1 journal. Compare actual
    // input membership before and after the peer writes, not ciphertext sizes.
    window.journalInputs = async () => {
      const { prf } = await import('/dapp/pool-v2/memo.js');
      const key = await crypto.subtle.importKey('raw', prf(keys.cache, 'tacit-pool-v2-tied-seal'), 'AES-GCM', false, ['decrypt']);
      const b = await db.get(journalName);
      const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: b.subarray(0, 12) }, key, b.subarray(12));
      const j = JSON.parse(new TextDecoder().decode(plain));
      if (j.v !== 1) throw Error('unexpected journal version');
      return j.tied.flatMap(g => g.nfs);
    };
    const scanStore = {};
    for (const op of ['get','set']) {
      scanStore[op] = async (name, ...args) => {
        if (name.startsWith('pool-v2-tied:')) journalName = name;
        if (op === failure && name.startsWith('pool-v2-tied:')) {
          faults.push(op);
          throw new DOMException('synthetic journal failure', op === 'get' ? 'SecurityError' : 'QuotaExceededError');
        }
        return db[op](name, ...args);
      };
    }
    let fee, mode, warned;
    const relay = {
      quote: async () => stubRelay({ fee }).quote(),
      submit: async ({ data }) => {
        const inputs = decodeTxCall(data).tx.nf.filter(n => n !== 0n).map(String);
        // Record acceptance outside the page so closing or reloading it cannot erase the observation.
        await window.handoff({ inputs, warned, faults: [...faults] });
        if (mode === 'hold') {
          window.awaitingReply = true;
          return new Promise(() => {});
        }
        if (mode === 'lost') throw new TypeError('synthetic lost response');
        return { id: 'fixture', state: 'queued' };
      },
    };
    const wallet = createPoolV2Wallet({
      ...at, root, deployBlock: 3n, rpc: chain.rpc, relay, prove: stubProve,
      relayers: [RELAYER], layout: 'bls', scanStore,
      confirm: async info => {
        warned = info.inFlight === true;
        if (mode === 'barrier') await window.meet();
        return mode !== 'cancel';
      },
    });
    await wallet.sync();
    if (wallet.balance(ETH) !== 600n) throw Error('unexpected opening balance');
    window.pay = async (price, action) => {
      fee = BigInt(price);
      mode = action;
      warned = undefined;
      try {
        await wallet.send({ to, asset: ETH, units: 90n });
        return 'queued';
      } catch (e) {
        if (action === 'lost' && e.message === 'synthetic lost response') return 'lost';
        if (action === 'cancel' && e.cancelled) return 'cancelled';
        throw e;
      }
    };
  }, failure);
}

const gaps = [];
let journalLoss = false;
async function scenario(name, run) {
  const context = await browser.newContext({ serviceWorkers: 'block' });
  const events = [], errors = [];
  let arrivals = 0, release;
  const barrier = new Promise(resolve => { release = resolve; });
  let timer;
  try {
    await context.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin && url.pathname === '/') {
        return route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>offline</title>' });
      }
      if (url.origin === origin && /^\/(dapp\/pool-v2\/[\w-]+\.js|dapp\/vendor\/tacit-(deps|pq)\.min\.js|tests\/wallet-audit\/harness\.mjs)$/.test(url.pathname)) {
        return route.fulfill({ contentType: 'text/javascript', body: await readFile(new URL('..' + url.pathname, import.meta.url)) });
      }
      errors.push('unexpected request');
      return route.abort();
    });
    await context.exposeBinding('handoff', (_, event) => { events.push(event); });
    await context.exposeBinding('meet', async () => {
      if (++arrivals === 2) release();
      await barrier;
    });
    const open = async failure => {
      const page = await context.newPage();
      page.on('pageerror', e => errors.push(e.message));
      await page.goto(origin);
      await mount(page, failure);
      return page;
    };
    const limit = new Promise((_, reject) => { timer = setTimeout(() => reject(Error('scenario timed out')), 15000); });
    const expected = await Promise.race([run(open, events), limit]);
    assert.deepEqual(errors, []);
    assert.equal(events.length, 2);
    for (const event of events) {
      assert.equal(typeof event.warned, 'boolean');
      assert.ok(event.inputs.length && event.inputs.every(n => BigInt(n) > 0n));
    }
    const overlap = events[0].inputs.some(n => events[1].inputs.includes(n));
    if (expected !== 'concurrent') assert.equal(events[0].warned, false, name);
    const warned = events.some(e => e.warned);
    if (expected === 'retry') assert.ok(overlap, name);
    if (expected === 'second') assert.ok(events[1].warned, name);
    if (expected === 'concurrent') assert.equal(arrivals, 2);
    if (!overlap && !warned) gaps.push(name);
    console.log(name, { overlap, warned });
  } finally {
    clearTimeout(timer);
    release();
    await context.close();
  }
}
const pay = (page, fee, action = 'queue') => page.evaluate(([f, a]) => window.pay(f, a), [fee, action]);
try {
  await scenario('same tab warns before an additional payment', async (open, events) => {
    const a = await open();
    assert.equal(await pay(a, 10, 'cancel'), 'cancelled');
    assert.equal(events.length, 0);
    await pay(a, 10);
    await pay(a, 12);
    return 'second';
  });
  for (const mode of ['queue', 'lost']) {
    await scenario('reload after ' + mode, async open => {
      const a = await open();
      assert.equal(await pay(a, 10, mode), mode === 'lost' ? 'lost' : 'queued');
      await a.reload();
      await mount(a);
      await pay(a, 12);
      return 'retry';
    });
  }
  for (const action of ['reload', 'close']) {
    await scenario(action + ' during unanswered submit', async (open, events) => {
      const a = await open();
      await a.evaluate(() => {
        window.pay(10, 'hold').then(() => { throw Error('unexpected relay reply'); });
      });
      await a.waitForFunction(() => window.awaitingReply === true, null, { timeout: 5000 });
      assert.equal(events.length, 1);
      if (action === 'reload') {
        await a.reload();
        await mount(a);
        await pay(a, 12);
      } else {
        await a.close();
        await pay(await open(), 12);
      }
      return 'retry';
    });
  }
  for (const op of ['get', 'set']) {
    await scenario('journal ' + op + ' failure across reload', async (open, events) => {
      const a = await open(op === 'set' ? op : '');
      assert.equal(await pay(a, 10, 'lost'), 'lost');
      await a.reload();
      await mount(a, op === 'get' ? op : '');
      await pay(a, 12);
      const faults = events.flatMap(e => e.faults);
      assert.ok(faults.length > 0 && faults.every(f => f === op));
    });
  }
  await scenario('peer opened after lost response', async open => {
    const a = await open();
    assert.equal(await pay(a, 10, 'lost'), 'lost');
    const b = await open();
    await pay(b, 12);
    return 'retry';
  });
  await scenario('previously opened peer tab', async (open, events) => {
    const a = await open(), b = await open();
    assert.equal(await pay(a, 10, 'lost'), 'lost');
    const before = await a.evaluate(() => window.journalInputs());
    assert.ok(events[0].inputs.every(n => before.includes(n)));
    await pay(b, 12);
    const after = await a.evaluate(() => window.journalInputs());
    assert.ok(events[1].inputs.some(n => after.includes(n)));
    const retained = events[0].inputs.some(n => after.includes(n));
    console.log('peer write retained first payment input', retained);
    if (!retained) journalLoss = true;
  });
  await scenario('overlapping confirmations', async open => {
    const a = await open(), b = await open();
    await Promise.all([pay(a, 10, 'barrier'), pay(b, 12, 'barrier')]);
    return 'concurrent';
  });
} finally {
  await browser.close();
}
if (gaps.length) {
  console.error('Unwarned handoffs without a shared input:', gaps.join(', '));
}
if (journalLoss) console.error('Peer write displaced first payment from journal');
if (gaps.length || journalLoss) process.exitCode = 2;
