// Stage only the two public bundles needed by the real scanner, from an offline cache.
import { createHash } from 'node:crypto';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, cpSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { execFileSync } from 'node:child_process';

const dir = mkdtempSync(join(tmpdir(), 'escrow-replay-'));
try {
  mkdirSync(join(dir, 'dapp/vendor'), { recursive: true });
  for (const [name, digest] of Object.entries({
    deps: '97254d69fbde8ef54c107f9e1326ac3ab296d14cf4912c5ff0aa438f6a6e81fe',
    pq: 'feb038a52d2961de84794c1637bc0d4ad600b65167b555f6fb9ee4fed91708aa',
  })) {
    const bytes = readFileSync(join(process.argv[2], digest));
    if (createHash('sha256').update(bytes).digest('hex') !== digest) throw Error('Invalid cached ' + name);
    writeFileSync(join(dir, 'dapp/vendor/tacit-' + name + '.min.js'), bytes);
  }
  writeFileSync(join(dir, 'package.json'), '{"type":"module"}');
  for (const path of ['dapp/pool-v2', 'tests/escrow-recovery']) {
    cpSync(new URL('../../' + path, import.meta.url), join(dir, path), { recursive: true });
  }
  execFileSync(process.execPath, ['tests/escrow-recovery/replay.mjs'], { cwd: dir, stdio: 'inherit' });
} finally {
  rmSync(dir, { recursive: true, force: true });
}
