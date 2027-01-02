// Offline multipart downloads. No RPC, credentials or real maker data.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync, renameSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

const digest = b => createHash('sha256').update(b).digest('hex');
async function fixture(t, jobs = 2) {
  const dir = mkdtempSync(join(tmpdir(), 'share-parts-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const settings = { SHARE_BYTES: '13', PART_BYTES: '4', TRIES: '1', JOBS: String(jobs) };
  const old = Object.fromEntries(Object.keys(settings).map(k => [k, process.env[k]]));
  Object.assign(process.env, settings);
  t.after(() => {
    for (const k of Object.keys(settings)) {
      if (old[k] === undefined) delete process.env[k];
      else process.env[k] = old[k];
    }
  });
  const { fetchShare } = await import('./share-parts.mjs?jobs=' + jobs);
  const full = join(dir, 'share.lock'), tmp = full + '.part', list = join(dir, 'parts.txt');
  const chunks = ['abcd', 'abcd', 'efgh', 'i'].map(x => Buffer.from(x));
  const expected = Buffer.concat(chunks);
  const bodies = [...chunks, Buffer.alloc(1041), Buffer.alloc(512)];
  const rows = bodies.map((b, i) => {
    const name = i < 4 ? 'share.lock ' + i : i === 4 ? 'checked.bin 0' : 'proof.bin 0';
    return [name, b.length, digest(b), 'https://fixture.invalid/' + i].join(' ');
  });
  writeFileSync(list, rows.join('\n'));
  const calls = [];
  t.mock.method(globalThis, 'fetch', async url => {
    const i = Number(new URL(url).pathname.slice(1));
    if (i < 4) calls.push(i);
    return new Response(bodies[i]);
  });
  const run = async (...wanted) => {
    calls.length = 0;
    await fetchShare(list, 0, dir);
    assert.deepEqual(calls.sort(), wanted);
    assert.ok(readFileSync(full).equals(expected));
    assert.ok(!existsSync(tmp));
  };
  return { run, dir, full, tmp, bodies, expected, list, rows };
}

test('a repeated digest does not complete another offset after interruption', async t => {
  const { run, full, tmp, bodies, dir } = await fixture(t, 1);
  const good = bodies[1];
  bodies[1] = Buffer.from('xxxx');
  await assert.rejects(run(), /could not fetch share.lock 1/);
  assert.ok(!existsSync(full) && existsSync(tmp));
  writeFileSync(join(dir, '.parts', digest(good)), ''); // legacy completion marker
  bodies[1] = good;
  await run(1, 2, 3);
});

test('reuse intact ranges, repair damaged or truncated files and remove trailing bytes', async t => {
  const { run, full, tmp, expected } = await fixture(t);
  await run(0, 1, 2, 3);
  await run();
  const damaged = Buffer.from(expected);
  damaged[4] ^= 1;
  writeFileSync(full, damaged);
  await run(1);
  writeFileSync(full, expected.subarray(0, 9));
  await run(2, 3);
  writeFileSync(full, Buffer.concat([expected, expected]));
  await run();
  renameSync(full, tmp);
  writeFileSync(tmp, damaged);
  await run(1);
});

test('failed repair stays partial and a changed manifest starts over', async t => {
  const { run, full, tmp, bodies, list, rows } = await fixture(t);
  await run(0, 1, 2, 3);
  writeFileSync(full, Buffer.alloc(13));
  bodies[3] = Buffer.from('x');
  await assert.rejects(run(), /could not fetch share.lock 3/);
  assert.ok(!existsSync(full) && existsSync(tmp));
  bodies[3] = Buffer.from('i');
  await run(3);
  bodies[5].fill(1);
  rows[5] = rows[5].replace(digest(Buffer.alloc(512)), digest(bodies[5]));
  writeFileSync(list, rows.join('\n'));
  await run(0, 1, 2, 3);
});

test('restart after the last write promotes the complete partial without downloading any range', async t => {
  const { run, full, tmp } = await fixture(t);
  await run(0, 1, 2, 3);
  renameSync(full, tmp);
  await run();
  await run();
});

test('short writes finish each range before it counts as downloaded', async t => {
  const { run, full, dir, bodies } = await fixture(t);
  const { open } = await import('node:fs/promises');
  const handle = await open(full, 'w');
  const proto = Object.getPrototypeOf(handle);
  await handle.close();
  const write = proto.write;
  let shortened = 0;
  t.mock.method(proto, 'write', function (buf, offset, length, position) {
    if (length > 2) shortened++;
    return write.call(this, buf, offset, Math.min(length, 2), position);
  });
  await run(0, 1, 2, 3);
  assert.ok(shortened > 0);
  assert.deepEqual(readFileSync(join(dir, 'checked.bin')), bodies[4]);
  assert.deepEqual(readFileSync(join(dir, 'proof.bin')), bodies[5]);
});
