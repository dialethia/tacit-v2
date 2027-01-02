#!/usr/bin/env node
// A share's three files in parts of 1 GB, for hosts that do not serve a 31 GB object. Node 18 or later, no dependencies.
//
//   share-parts.mjs fetch  <manifest: a file or an address> <slot> <dir>      get one slot's files, each part checked, and join them
//   share-parts.mjs upload <dir> <coordinator> <gate> <chain id> <seed> <slot>  put your own three files up; prints the address to send
//
// A manifest is text, one line a part: `<slot> <file> <part or -> <bytes> <sha256> <cid>`. share.lock has parts 0, 1, 2, ...;
// checked.bin and proof.bin are whole (`-`). A maker's own `parts.txt` says the same of its one slot with web addresses:
// `<file> <part, from 0> <bytes> <sha256> <http(s) address>`. An address is ipfs://<cid> or http(s)://...
// `fetch` trusts nothing in a manifest but its shape: what decides is checker-check.sh, which reads the joined files.
// `upload` signs each request with the maker's key (KEY_FILE, through `cast`) and sends the three public files and nothing else.
// It remembers in <dir>/.upload which parts are up, so run it again to go on.
// SHARE_BYTES is share.lock's size (31,440,932,032 unless a test gate says otherwise), PART_BYTES a part's (1,000,000,000).
// GATEWAYS: IPFS gateways to try in turn. JOBS: parts at once (6).
import { createHash } from 'node:crypto';
import { createReadStream, existsSync, mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { open } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { request as httpRequest } from 'node:http';
import { request as httpsRequest } from 'node:https';
import { pathToFileURL } from 'node:url';

export const SHARE_BYTES = Number(process.env.SHARE_BYTES || 31_440_932_032);
export const PART_BYTES = Number(process.env.PART_BYTES || 1_000_000_000);
const GATEWAYS = (process.env.GATEWAYS || 'https://ipfs.filebase.io/ipfs https://dweb.link/ipfs https://ipfs.io/ipfs').split(/\s+/).filter(Boolean);
const JOBS = Math.max(1, Math.min(16, Number(process.env.JOBS || 6)));
const TRIES = Number(process.env.TRIES || 8);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const gone = (f) => { if (existsSync(f)) unlinkSync(f); };
const sha256 = (b) => createHash('sha256').update(b).digest('hex');

// what a share's files are, in order: [{ file, part, size }]
export function shape(shareBytes = SHARE_BYTES, partBytes = PART_BYTES) {
  const out = [{ file: 'checked.bin', part: '-', size: 1041 }, { file: 'proof.bin', part: '-', size: 512 }];
  for (let i = 0, at = 0; at < shareBytes; i++, at += partBytes) out.push({ file: 'share.lock', part: String(i), size: Math.min(partBytes, shareBytes - at) });
  return out;
}
export const listing = (parts) => parts.map((p) => `${p.file} ${p.part} ${p.size} ${p.sha256}\n`).join('');
export const listingHash = (parts) => sha256(listing(parts));
// the text a request to the coordinator signs: this lock, this slot, these files, this minute
export const message = ({ action, gate, chainId, seed, slot, files, at }) =>
  `tacit txBTC round: ${action}\ngate ${String(gate).toLowerCase()}\nchain ${chainId}\nseed ${String(seed).toLowerCase()}\nslot ${slot}\nfiles ${files}\nat ${at}`;

// one slot's parts out of a manifest, held to the shape a share has; throws on anything else
export function readManifest(text, slot, want = shape()) {
  if (text.length > 400_000) throw new Error('the manifest is too long');
  const got = new Map();
  for (const line of text.split('\n')) {
    const m = /^(\d{1,2}) (share\.lock|checked\.bin|proof\.bin) (\d{1,4}|-) (\d{1,12}) ([0-9a-f]{64}) ([A-Za-z0-9]{40,120})$/.exec(line);
    const w = m ? null : /^(share\.lock|checked\.bin|proof\.bin) (\d{1,4}) (\d{1,12}) ([0-9a-f]{64}) (https?:\/\/[A-Za-z0-9._~:/%-]{4,500})$/.exec(line);
    if (!w && (!m || Number(m[1]) !== Number(slot))) continue;
    const p = m ? { file: m[2], part: m[3], size: Number(m[4]), sha256: m[5], cid: m[6] } : { file: w[1], part: w[1] === 'share.lock' ? String(Number(w[2])) : w[2] === '0' ? '-' : w[2], size: Number(w[3]), sha256: w[4], url: w[5] };
    const k = `${p.file} ${p.part}`;
    if (got.has(k)) throw new Error(`the manifest names ${k} twice`);
    got.set(k, p);
  }
  if (got.size !== want.length) throw new Error(`the manifest has ${got.size} parts for slot ${slot}, not ${want.length}`);
  return want.map((w) => {
    const p = got.get(`${w.file} ${w.part}`);
    if (!p || p.size !== w.size) throw new Error(`the manifest's ${w.file} ${w.part} is ${p ? `${p.size} bytes, not ${w.size}` : 'missing'}`);
    return p;
  });
}

async function small(url, max) {
  const r = await fetch(url, { signal: AbortSignal.timeout(60_000) });
  if (!r.ok) throw new Error(`http ${r.status}`);
  const chunks = []; let n = 0;
  for await (const c of r.body) { n += c.length; if (n > max) throw new Error('longer than it may be'); chunks.push(c); }
  return Buffer.concat(chunks);
}
async function fromGateways(cid, max) {
  let last;
  for (let k = 0; k < 3 * GATEWAYS.length; k++) {
    try { return await small(`${GATEWAYS[k % GATEWAYS.length]}/${cid}`, max); } catch (e) { last = e; await sleep(1000 * Math.min(k, 5)); }
  }
  throw new Error(`no gateway gave ${cid}: ${last.message}`);
}
async function manifestText(from) {
  if (existsSync(from)) return readFileSync(from, 'utf8');
  const cid = /^ipfs:\/\/([A-Za-z0-9]{40,120})$/.exec(from)?.[1];
  if (!cid) throw new Error('a manifest is a file or ipfs://<cid>');
  return (await fromGateways(cid, 400_000)).toString();
}

async function pool(items, n, fn) {
  const queue = [...items]; let bad = null;
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, async () => { while (queue.length && !bad) { try { await fn(queue.shift()); } catch (e) { bad ||= e; } } }));
  if (bad) throw bad;
}

// ---- fetch: each part goes straight to its place in one file, so no second copy is on disk
async function fetchPart(p, fh, at) {
  let hash = createHash('sha256'), got = 0, last = null;
  const again = (why) => { hash = createHash('sha256'); got = 0; throw new Error(why); };
  for (let k = 0; k < TRIES; k++) {
    const stop = new AbortController(); let idle = null;
    const alive = () => { clearTimeout(idle); idle = setTimeout(() => stop.abort(new Error('no bytes for two minutes')), 120_000); };
    try {
      alive();
      const r = await fetch(p.url || `${GATEWAYS[k % GATEWAYS.length]}/${p.cid}`, { headers: got ? { range: `bytes=${got}-` } : {}, signal: stop.signal });
      if (!r.ok) throw new Error(`http ${r.status}`);
      if (got && r.status !== 206) { hash = createHash('sha256'); got = 0; }
      for await (const c of r.body) {
        alive();
        if (got + c.length > p.size) again('longer than the manifest says');
        for (let offset = 0; offset < c.length;) {
          const { bytesWritten } = await fh.write(c, offset, c.length - offset, at + got + offset);
          if (!bytesWritten) throw new Error('write made no progress');
          offset += bytesWritten;
        }
        hash.update(c); got += c.length;
      }
      if (got < p.size) throw new Error(`stopped at ${got} of ${p.size} bytes`);
      if (hash.digest('hex') === p.sha256) return;
      again('its sha256 is not the one the manifest names');
    } catch (e) { last = e; } finally { clearTimeout(idle); }
    await sleep(Math.min(30_000, 1000 * 2 ** k));
  }
  throw new Error(`could not fetch ${p.file} ${p.part}: ${last.cause?.code || last.message}`);
}
export async function fetchShare(from, slot, dir) {
  if (![SHARE_BYTES, PART_BYTES, JOBS, TRIES].every(n => Number.isSafeInteger(n) && n > 0)) throw new Error('invalid fetch settings');
  const parts = readManifest(await manifestText(from), slot), share = parts.filter((p) => p.file === 'share.lock');
  const mark = join(dir, '.parts'), want = listingHash(parts), tmp = join(dir, 'share.lock.part'), full = join(dir, 'share.lock');
  mkdirSync(mark, { recursive: true });

  // a folder begun with another manifest is begun again
  const of = join(mark, 'of');
  if (!existsSync(of) || readFileSync(of, 'utf8') !== want) { gone(tmp); gone(full); writeFileSync(of, want); }
  // A digest alone cannot identify a position. Ignore old completion markers:
  // reuse a range only after hashing the bytes at that offset, even after rename.
  const cached = existsSync(full) ? full : tmp;
  const file = cached === full ? 'share.lock' : 'share.lock.part';
  const size = existsSync(cached) ? statSync(cached).size : 0;
  const missing = [];
  for (const p of share) {
    if (span(p).end >= size || await hashPart(dir, { ...p, file }) !== p.sha256) {
      missing.push(p);
    }
  }
  if (cached === tmp || missing.length || size !== SHARE_BYTES) {
    if (cached === full) renameSync(full, tmp);
    const fh = await open(tmp, existsSync(tmp) ? 'r+' : 'w');
    try {
      if (size > SHARE_BYTES) await fh.truncate(SHARE_BYTES);
      let n = share.length - missing.length;
      await pool(missing, JOBS, async (p) => {
        await fetchPart(p, fh, Number(p.part) * PART_BYTES);
        console.log(`part ${p.part}: ${++n} of ${share.length}`);
      });
      if ((await fh.stat()).size !== SHARE_BYTES) throw new Error('wrong assembled share size');
      await fh.datasync();
    } finally { await fh.close(); }
    renameSync(tmp, full);
  }
  for (const p of parts.filter((x) => x.part === '-')) {
    const fh = await open(join(dir, p.file), 'w'); try { await fetchPart(p, fh, 0); } finally { await fh.close(); }
  }
  console.log(`slot ${slot}: ${statSync(full).size} bytes in ${full}, every part's sha256 is the manifest's`);
}

// ---- upload
const span = (p) => { const start = p.part === '-' ? 0 : Number(p.part) * PART_BYTES; return { start, end: start + p.size - 1 }; };
const hashPart = async (dir, p) => { const h = createHash('sha256'); for await (const c of createReadStream(join(dir, p.file), span(p))) h.update(c); return h.digest('hex'); };
const putPart = (dir, p, link) => new Promise((resolve, reject) => {
  const u = new URL(link.url);
  if (u.protocol !== 'https:' && u.hostname !== '127.0.0.1') return reject(new Error('the link is not https'));
  const r = (u.protocol === 'https:' ? httpsRequest : httpRequest)(u, { method: 'PUT', headers: { ...link.headers, 'content-length': p.size }, timeout: 300_000 }, (res) => {
    let text = ''; res.on('data', (c) => { if (text.length < 300) text += c; });
    res.on('end', () => (res.statusCode === 200 ? resolve() : reject(new Error(`http ${res.statusCode} ${text.replace(/\s+/g, ' ').slice(0, 200)}`))));
  });
  r.on('timeout', () => r.destroy(new Error('no answer for five minutes'))); r.on('error', reject);
  createReadStream(join(dir, p.file), span(p)).on('error', (e) => r.destroy(e)).pipe(r);
});
// the error of a failed `cast` would carry its arguments, the key among them: it is not passed on
const sign = (text) => {
  try { return execFileSync('cast', ['wallet', 'sign', '--private-key', readFileSync(process.env.KEY_FILE, 'utf8').trim(), text], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(); }
  catch { throw Object.assign(new Error('could not sign with KEY_FILE'), { final: true }); }
};

export async function uploadShare(dir, coordinator, gate, chainId, seed, slot) {
  const base = coordinator.replace(/\/$/, ''), mark = join(dir, '.upload'), want = shape(), FILES = ['checked.bin', 'proof.bin', 'share.lock'];
  mkdirSync(mark, { recursive: true });
  for (const f of FILES) {
    const size = statSync(join(dir, f)).size, need = want.filter((p) => p.file === f).reduce((s, p) => s + p.size, 0);
    if (size !== need) throw new Error(`${f} is ${size} bytes, not ${need}`);
  }
  // hashed once: the files do not change after they are made (the list is kept under their sizes and times)
  const key = FILES.map((f) => { const s = statSync(join(dir, f)); return `${s.size}:${s.mtimeMs}`; }).join(), list = join(mark, 'list.json');
  let parts = null;
  try { const k = JSON.parse(readFileSync(list, 'utf8')); if (k.key === key) parts = k.parts; } catch { /* hashed below */ }
  if (!parts) { parts = []; for (const p of want) parts.push({ ...p, sha256: await hashPart(dir, p) }); writeFileSync(list, JSON.stringify({ key, parts })); }
  const files = listingHash(parts), up = (p) => join(mark, `${p.sha256}.up`);
  let lastAt = 0;
  const ask = async (action) => {
    const at = lastAt = Math.max(lastAt + 1, Math.floor(Date.now() / 1000));
    const body = JSON.stringify({ seed, slot: Number(slot), at, parts, sig: sign(message({ action, gate, chainId, seed, slot, files, at })) });
    const r = await fetch(`${base}/${action}`, { method: 'POST', headers: { 'content-type': 'application/json' }, body, signal: AbortSignal.timeout(180_000) });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw Object.assign(new Error(`the coordinator said ${r.status}: ${String(j.error || 'no reason').slice(0, 200)}`), { final: [400, 401, 403, 410].includes(r.status) });
    return j;
  };
  let last = null;
  for (let k = 0; k < TRIES; k++) {
    try {
      const left = parts.filter((p) => !existsSync(up(p)));
      if (left.length) {
        const { links } = await ask('links'), of = new Map(links.map((l) => [`${l.file} ${l.part}`, l]));
        let n = parts.length - left.length;
        await pool(left, JOBS, async (p) => { await putPart(dir, p, of.get(`${p.file} ${p.part}`)); writeFileSync(up(p), ''); console.error(`up ${p.file} ${p.part}: ${++n} of ${parts.length}`); });
      }
      const { uri, missing } = await ask('done');
      if (missing?.length) { for (const m of missing) { const p = parts.find((x) => x.file === m.file && x.part === m.part); if (p) gone(up(p)); } throw new Error(`${missing.length} parts are not there yet`); }
      // what others will read, read back: the manifest must name this folder's parts and no others
      if (!/^ipfs:\/\/[A-Za-z0-9]{40,120}$/.test(uri)) throw new Error('the coordinator gave no address');
      const back = readManifest(await manifestText(uri), slot);
      if (listingHash(back) !== files) throw Object.assign(new Error('the published manifest is not of these files'), { final: true });
      const first = back.find((p) => p.file === 'checked.bin');
      if (sha256(await fromGateways(first.cid, 2000)) !== first.sha256) throw new Error('checked.bin does not read back');
      return uri;
    } catch (e) { last = e; if (e.final) break; console.error(`upload: ${e.message}; trying again`); await sleep(Math.min(60_000, 2000 * 2 ** k)); }
  }
  throw last;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [cmd, ...a] = process.argv.slice(2);
  try {
    if (cmd === 'fetch' && a.length === 3) await fetchShare(...a);
    else if (cmd === 'upload' && a.length === 6) console.log(await uploadShare(...a));
    else throw new Error('usage: share-parts.mjs fetch <manifest> <slot> <dir> | upload <dir> <coordinator> <gate> <chain id> <seed> <slot>');
  } catch (e) { console.error(String(e.message || e)); process.exit(1); }
}
