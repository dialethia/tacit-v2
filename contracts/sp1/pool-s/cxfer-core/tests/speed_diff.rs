//! The three guest speedups held against the code they replace, on the same inputs.
//!   item 5: `gate_stream::vec_from_hint` against bincode's `deserialize::<Vec<u8>>` (what `io::read` runs);
//!   item 6: `sha_lean::double_sha256` (over its software model of the syscalls) against `sha2`;
//!   item 7: `compute_txid`, `extract_inputs_into` and `verify_witness_commitment_with_txids` against the old functions,
//!           copied below verbatim from commit 85699376c.
//! The precompile path itself runs only inside a zkVM and is NOT covered here.
//!
//! `SPEEDDIFF_SECS=n` fuzzes for n seconds in place of the fixed round count; `SPEEDDIFF_BLOCKS=dir` adds every
//! transaction of the raw blocks (`*.bin`) in `dir` to the seeds; `SPEEDDIFF_SEED=n` draws other inputs.

use cxfer_core::bitcoin;
use cxfer_core::gate_stream::vec_from_hint;
use cxfer_core::sha_lean;
use sha2::{Digest, Sha256};
use std::panic::{catch_unwind, AssertUnwindSafe};

// ---- the old code, verbatim ----
mod old {
    use sha2::{Digest, Sha256};

    pub fn double_sha256(data: &[u8]) -> [u8; 32] {
        let first = Sha256::digest(data);
        let second = Sha256::digest(&first);
        second.into()
    }

    fn nonwitness_tx_exact_len(tx: &[u8]) -> bool {
        if tx.len() < 4 {
            return false;
        }
        let mut pos = 4usize;
        let (in_count, vi) = match read_varint(tx, pos) { Some(x) => x, None => return false };
        if in_count == 0 {
            return false;
        }
        pos = match pos.checked_add(vi) { Some(p) => p, None => return false };
        for _ in 0..in_count {
            pos = match pos.checked_add(36) { Some(p) => p, None => return false };
            let (sl, vi) = match read_varint(tx, pos) { Some(x) => x, None => return false };
            pos = match pos.checked_add(vi).and_then(|p| p.checked_add(sl)).and_then(|p| p.checked_add(4)) {
                Some(p) => p,
                None => return false,
            };
        }
        let (out_count, vi) = match read_varint(tx, pos) { Some(x) => x, None => return false };
        if out_count == 0 {
            return false;
        }
        pos = match pos.checked_add(vi) { Some(p) => p, None => return false };
        for _ in 0..out_count {
            pos = match pos.checked_add(8) { Some(p) => p, None => return false };
            let (sl, vi) = match read_varint(tx, pos) { Some(x) => x, None => return false };
            pos = match pos.checked_add(vi).and_then(|p| p.checked_add(sl)) { Some(p) => p, None => return false };
        }
        pos = match pos.checked_add(4) { Some(p) => p, None => return false }; // locktime
        pos == tx.len()
    }

    pub fn compute_txid(tx_data: &[u8]) -> Option<[u8; 32]> {
        // BIP-141 anti-merkle-collision: a 64-byte blob could be a merkle internal
        // node (txid_L ‖ txid_R) masquerading as a tx — a "merge" prover could swap it for the real [L,R] subtree
        // to hide txs from the full-scan completeness check. But a BLANKET 64-byte reject panics the reflection
        // full-scan on a REAL consensus-valid 64-byte tx (a miner can mine one → permanent forward-chain stall).
        // So reject a 64-byte NON-witness blob ONLY if it does NOT parse as a complete, well-formed tx: real
        // 64-byte txs are admitted (liveness), the collision blob is still rejected (soundness).
        if tx_data.len() == 64
            && !(tx_data.len() > 5 && tx_data[4] == 0x00 && tx_data[5] == 0x01)
            && !nonwitness_tx_exact_len(tx_data)
        {
            return None;
        }
        let is_segwit = tx_data.len() > 5 && tx_data[4] == 0x00 && tx_data[5] == 0x01;
        if !is_segwit {
            return Some(double_sha256(tx_data));
        }
        let version = &tx_data[0..4]; // is_segwit ⇒ len > 5
        // checked_add throughout: an attacker-supplied varint length can't wrap `pos` (which would skip a
        // bounds check / make outputs_end < inputs_start → an OOB slice panic). A wrap is a clean None.
        let mut pos = 6usize; // skip version(4) + marker(1) + flag(1)
        let (input_count, vi_len) = read_varint(tx_data, pos)?;
        if input_count == 0 {
            return None; // a segwit tx has ≥ 1 input (matches Bitcoin CheckTransaction)
        }
        let inputs_start = pos;
        pos = pos.checked_add(vi_len)?;
        for _ in 0..input_count {
            pos = pos.checked_add(36)?;
            let (script_len, vi_len) = read_varint(tx_data, pos)?;
            pos = pos.checked_add(vi_len)?.checked_add(script_len)?.checked_add(4)?;
        }
        let (output_count, vi_len) = read_varint(tx_data, pos)?;
        if output_count == 0 {
            return None; // a tx has ≥ 1 output (matches Bitcoin CheckTransaction)
        }
        pos = pos.checked_add(vi_len)?;
        for _ in 0..output_count {
            pos = pos.checked_add(8)?;
            let (script_len, vi_len) = read_varint(tx_data, pos)?;
            pos = pos.checked_add(vi_len)?.checked_add(script_len)?;
        }
        let outputs_end = pos;
        for _ in 0..input_count {
            let (wit_count, vi_len) = read_varint(tx_data, pos)?;
            pos = pos.checked_add(vi_len)?;
            for _ in 0..wit_count {
                let (item_len, vi_len) = read_varint(tx_data, pos)?;
                pos = pos.checked_add(vi_len)?.checked_add(item_len)?;
            }
        }
        // Exact consumption: locktime is the FINAL 4 bytes — `pos + 4 == len` rejects a
        // trailing-byte segwit-shaped serialization (a real confirmed tx consumes exactly; a non-exact form is
        // also caught downstream by the txid-merkle/wtxid-commitment checks, but reject it canonically here).
        if outputs_end > tx_data.len() || pos.checked_add(4)? != tx_data.len() { return None; }
        let locktime = &tx_data[pos..pos + 4];

        let mut stripped = Vec::with_capacity(version.len() + (outputs_end - inputs_start) + 4);
        stripped.extend_from_slice(version);
        stripped.extend_from_slice(&tx_data[inputs_start..outputs_end]);
        stripped.extend_from_slice(locktime);
        // The 64-byte anti-merkle-collision check applies to the STRIPPED
        // serialization (the bytes the txid is hashed over). The stripped form was just walked from a real segwit
        // tx, so it is well-formed by construction — admit it iff it parses (a genuine segwit tx with a 64-byte
        // stripped form flows; the belt-and-suspenders parse still rejects a degenerate collision-shaped form).
        if stripped.len() == 64 && !nonwitness_tx_exact_len(&stripped) {
            return None;
        }
        Some(double_sha256(&stripped))
    }

    pub fn extract_inputs(tx_data: &[u8]) -> Option<Vec<([u8; 32], u32)>> {
        if tx_data.len() < 5 {
            return None;
        }
        // After the 4-byte version: a segwit tx carries the marker(0x00)+flag(0x01) before the input
        // count; a legacy tx carries the input-count varint directly (its first byte can't be 0x00 —
        // that would be zero inputs). Both serialize the inputs (outpoint + scriptSig + sequence)
        // identically; the witness (segwit-only) trails the outputs and is irrelevant to the vin
        // outpoints. Pool UTXOs are P2TR, so a CONFIRMED legacy tx can never spend one — but it must
        // still be WALKED, not rejected: returning None here makes the reflection scan
        // (`scan_tx_spends`) abort on the first legacy tx in a block (a cheap liveness DoS).
        let mut pos = 4;
        if tx_data[4] == 0x00 && tx_data.len() >= 6 && tx_data[5] == 0x01 {
            pos = 6; // skip the segwit marker + flag
        }
        let (input_count, vi_len) = read_varint(tx_data, pos)?;
        if input_count == 0 {
            return None;
        }
        pos = pos.checked_add(vi_len)?;
        // Vec::new (not with_capacity(input_count)): input_count is an attacker-supplied varint, so
        // with_capacity could panic on a runaway count before the loop even bounds-checks it.
        let mut inputs = Vec::new();
        for _ in 0..input_count {
            let outpoint_end = pos.checked_add(36)?;
            if outpoint_end > tx_data.len() {
                return None;
            }
            let mut txid = [0u8; 32];
            txid.copy_from_slice(&tx_data[pos..pos + 32]);
            let vout = u32::from_le_bytes([tx_data[pos + 32], tx_data[pos + 33], tx_data[pos + 34], tx_data[pos + 35]]);
            inputs.push((txid, vout));
            pos = outpoint_end;
            let (script_len, vi_len2) = read_varint(tx_data, pos)?;
            pos = pos.checked_add(vi_len2)?.checked_add(script_len)?.checked_add(4)?; // input script + sequence(4)
        }
        Some(inputs)
    }

    fn read_varint(data: &[u8], pos: usize) -> Option<(usize, usize)> {
        if pos >= data.len() { return None; }
        let first = data[pos];
        if first < 0xfd {
            Some((first as usize, 1))
        } else if first == 0xfd {
            if pos + 2 >= data.len() { return None; }
            Some((u16::from_le_bytes([data[pos + 1], data[pos + 2]]) as usize, 3))
        } else if first == 0xfe {
            if pos + 4 >= data.len() { return None; }
            Some((u32::from_le_bytes([data[pos + 1], data[pos + 2], data[pos + 3], data[pos + 4]]) as usize, 5))
        } else {
            if pos + 8 >= data.len() { return None; }
            let val = u64::from_le_bytes([
                data[pos + 1], data[pos + 2], data[pos + 3], data[pos + 4],
                data[pos + 5], data[pos + 6], data[pos + 7], data[pos + 8],
            ]);
            // `usize` is 32 bits in the Ziren (MIPS32) build and 64 bits in the SP1 (RV64) build, so `val as usize`
            // would truncate a varint above u32::MAX in one build and not the other. A count or length that large is
            // refused, so both builds parse the same bytes the same way.
            if val > u32::MAX as u64 { return None; }
            Some((val as usize, 9))
        }
    }

}

struct Rng(u64);
fn rng(test: u64) -> Rng {
    let seed: u64 = std::env::var("SPEEDDIFF_SEED").ok().and_then(|s| s.parse().ok()).unwrap_or(0);
    Rng(test.wrapping_add(seed.wrapping_mul(0x2545F4914F6CDD1D)))
}
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E3779B97F4A7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n.max(1) as u64) as usize
    }
    fn bytes(&mut self, n: usize) -> Vec<u8> {
        (0..n).map(|_| self.next() as u8).collect()
    }
}

/// Runs `round` a fixed number of times, or for `SPEEDDIFF_SECS`.
fn rounds(fixed: usize, mut round: impl FnMut(usize)) {
    let secs: Option<u64> = std::env::var("SPEEDDIFF_SECS").ok().and_then(|s| s.parse().ok());
    let start = std::time::Instant::now();
    let mut i = 0;
    loop {
        match secs {
            Some(s) if start.elapsed().as_secs() >= s => break,
            None if i >= fixed => break,
            _ => {}
        }
        round(i);
        i += 1;
    }
    eprintln!("{i} rounds");
}

fn varint(out: &mut Vec<u8>, v: u64, width: usize) {
    match width {
        1 if v < 0xfd => out.push(v as u8),
        3 if v <= 0xffff => {
            out.push(0xfd);
            out.extend_from_slice(&(v as u16).to_le_bytes());
        }
        5 if v <= 0xffff_ffff => {
            out.push(0xfe);
            out.extend_from_slice(&(v as u32).to_le_bytes());
        }
        _ => {
            out.push(0xff);
            out.extend_from_slice(&v.to_le_bytes());
        }
    }
}

/// A transaction-shaped buffer: any counts, any (also non-minimal) varint widths, with or without a witness section.
fn random_tx(r: &mut Rng) -> Vec<u8> {
    let segwit = r.below(2) == 0;
    let width = |r: &mut Rng| [1, 1, 1, 1, 3, 5, 9][r.below(7)];
    let small = |r: &mut Rng| if r.below(20) == 0 { r.below(300) } else { r.below(4) };
    let mut t = r.bytes(4);
    if segwit {
        t.extend_from_slice(&[0, 1]);
    }
    let (ni, no) = (small(r), small(r));
    let w = width(r);
    varint(&mut t, ni as u64, w);
    for _ in 0..ni {
        t.extend(r.bytes(36));
        let n = if r.below(3) == 0 { r.below(40) } else { 0 };
        let w = width(r);
        varint(&mut t, n as u64, w);
        t.extend(r.bytes(n));
        t.extend(r.bytes(4));
    }
    let w = width(r);
    varint(&mut t, no as u64, w);
    for _ in 0..no {
        t.extend(r.bytes(8));
        let n = r.below(40);
        let w = width(r);
        varint(&mut t, n as u64, w);
        t.extend(r.bytes(n));
    }
    if segwit {
        for _ in 0..ni {
            let items = r.below(4);
            let w = width(r);
            varint(&mut t, items as u64, w);
            for _ in 0..items {
                let n = r.below(100);
                let w = width(r);
                varint(&mut t, n as u64, w);
                t.extend(r.bytes(n));
            }
        }
    }
    t.extend(r.bytes(4));
    t
}

fn mutate(r: &mut Rng, mut t: Vec<u8>) -> Vec<u8> {
    for _ in 0..r.below(4) {
        match r.below(8) {
            0 => t.truncate(r.below(t.len() + 1)),
            1 if !t.is_empty() => {
                let i = r.below(t.len());
                t[i] ^= 1 << r.below(8);
            }
            2 if !t.is_empty() => {
                let i = r.below(t.len());
                t[i] = [0x00, 0x01, 0x02, 0x40, 0xfc, 0xfd, 0xfe, 0xff][r.below(8)];
            }
            3 => {
                let n = 1 + r.below(8);
                t.extend(r.bytes(n));
            }
            4 if t.len() >= 6 => {
                t.splice(4..4, [0u8, 1]);
            }
            5 if t.len() >= 6 => {
                t.drain(4..6);
            }
            6 => t.resize(64, r.next() as u8),
            _ => {}
        }
    }
    t
}

fn block_txs(block: &[u8]) -> Vec<Vec<u8>> {
    fn vi(b: &[u8], p: &mut usize) -> usize {
        let f = b[*p];
        let n = match f {
            0xfd => 2,
            0xfe => 4,
            0xff => 8,
            _ => {
                *p += 1;
                return f as usize;
            }
        };
        let mut a = [0u8; 8];
        a[..n].copy_from_slice(&b[*p + 1..*p + 1 + n]);
        *p += 1 + n;
        u64::from_le_bytes(a) as usize
    }
    let mut p = 80;
    let n = vi(block, &mut p);
    (0..n)
        .map(|_| {
            let s = p;
            p += 4;
            let segwit = block[p] == 0;
            if segwit {
                p += 2;
            }
            let ni = vi(block, &mut p);
            for _ in 0..ni {
                p += 36;
                let l = vi(block, &mut p);
                p += l + 4;
            }
            let no = vi(block, &mut p);
            for _ in 0..no {
                p += 8;
                let l = vi(block, &mut p);
                p += l;
            }
            if segwit {
                for _ in 0..ni {
                    for _ in 0..vi(block, &mut p) {
                        let l = vi(block, &mut p);
                        p += l;
                    }
                }
            }
            p += 4;
            block[s..p].to_vec()
        })
        .collect()
}

fn real_blocks() -> Vec<Vec<Vec<u8>>> {
    let Ok(dir) = std::env::var("SPEEDDIFF_BLOCKS") else { return Vec::new() };
    let mut paths: Vec<_> = std::fs::read_dir(dir).unwrap().map(|e| e.unwrap().path()).filter(|p| p.extension().is_some_and(|x| x == "bin")).collect();
    paths.sort();
    paths.iter().map(|p| block_txs(&std::fs::read(p).unwrap())).collect()
}

thread_local!(static EXPECTED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) });

/// `None` where `f` panics. Those panics are the refusals under comparison, so they are not printed.
fn outcome<T>(f: impl FnOnce() -> T) -> Option<T> {
    static HOOK: std::sync::Once = std::sync::Once::new();
    HOOK.call_once(|| {
        let print = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            if !EXPECTED.get() {
                print(info)
            }
        }));
    });
    EXPECTED.set(true);
    let r = catch_unwind(AssertUnwindSafe(f)).ok();
    EXPECTED.set(false);
    r
}

fn check_tx(t: &[u8], reused: &mut Vec<([u8; 32], u32)>) {
    assert_eq!(outcome(|| bitcoin::compute_txid(t)), outcome(|| old::compute_txid(t)), "txid of {t:02x?}");
    let new = outcome(|| bitcoin::extract_inputs_into(t, reused).map(|()| reused.clone()));
    let was = outcome(|| old::extract_inputs(t));
    assert_eq!(new, was, "inputs of {t:02x?}");
    assert_eq!(outcome(|| bitcoin::extract_inputs(t)), was, "inputs of {t:02x?}");
}

#[test]
fn item7_txid_and_inputs_match_the_old_code() {
    let mut r = rng(7);
    let seeds: Vec<Vec<u8>> = real_blocks().into_iter().flatten().collect();
    let mut reused = Vec::new();
    for t in &seeds {
        check_tx(t, &mut reused);
    }
    // every truncation and every single-byte change of a few generated transactions
    for _ in 0..60 {
        let t = random_tx(&mut r);
        for n in 0..=t.len().min(600) {
            check_tx(&t[..n], &mut reused);
        }
        for i in 0..t.len().min(600) {
            for v in [0x00, 0x01, 0xfd, 0xfe, 0xff, t[i] ^ 1] {
                let mut m = t.clone();
                m[i] = v;
                check_tx(&m, &mut reused);
            }
        }
    }
    rounds(200_000, |i| {
        let base = match i % 3 {
            0 if !seeds.is_empty() => seeds[r.below(seeds.len())].clone(),
            1 => {
                let n = if r.below(2) == 0 { 64 } else { r.below(300) };
                r.bytes(n)
            }
            _ => random_tx(&mut r),
        };
        check_tx(&base, &mut reused);
        check_tx(&mutate(&mut r, base), &mut reused);
    });
}

/// The stripped form is exactly 64 bytes: the one case where item 7 still joins the slices.
#[test]
fn item7_stripped_64_byte_forms() {
    let mut r = rng(64);
    let mut reused = Vec::new();
    for in_script in 0..5usize {
        // 4 + 1 + 36 + 1 + in_script + 4 + 1 + 8 + 1 + out_script + 4 = 64
        let out_script = 4 - in_script;
        let mut body = vec![1u8];
        body.extend(r.bytes(36));
        body.push(in_script as u8);
        body.extend(r.bytes(in_script));
        body.extend(r.bytes(4));
        body.push(1);
        body.extend(r.bytes(8));
        body.push(out_script as u8);
        body.extend(r.bytes(out_script));
        let mut tx = vec![2, 0, 0, 0, 0, 1];
        tx.extend(&body);
        tx.extend([1, 1, 0xaa]);
        tx.extend([0; 4]);
        assert!(bitcoin::compute_txid(&tx).is_some());
        check_tx(&tx, &mut reused);
        for i in 0..tx.len() {
            for v in 0..=255u8 {
                let mut m = tx.clone();
                m[i] = v;
                check_tx(&m, &mut reused);
            }
        }
    }
}

fn coinbase(commitment: Option<[u8; 32]>, witness_items: &[Vec<u8>], segwit: bool) -> Vec<u8> {
    let mut t = vec![2, 0, 0, 0];
    if segwit {
        t.extend([0, 1]);
    }
    t.push(1);
    t.extend([0u8; 32]);
    t.extend([0xff; 4]);
    t.push(0);
    t.extend([0xff; 4]);
    t.push(1 + commitment.is_some() as u8);
    t.extend([0u8; 8]);
    t.extend([1, 0x51]);
    if let Some(c) = commitment {
        t.extend([0u8; 8]);
        t.extend([38, 0x6a, 0x24, 0xaa, 0x21, 0xa9, 0xed]);
        t.extend(c);
    }
    if segwit {
        t.push(witness_items.len() as u8);
        for w in witness_items {
            t.push(w.len() as u8);
            t.extend(w);
        }
    }
    t.extend([0u8; 4]);
    t
}

/// `verify_witness_commitment` still runs the old loop (no txids given), so it is the old answer.
fn check_block(txs: &[Vec<u8>]) -> Option<Option<bool>> {
    let refs: Vec<&[u8]> = txs.iter().map(|t| t.as_slice()).collect();
    let ids: Option<Vec<[u8; 32]>> = refs.iter().map(|t| old::compute_txid(t)).collect();
    let ids = ids?; // the relay refuses a block with a malformed tx before it gets here
    let was = outcome(|| bitcoin::verify_witness_commitment(&refs));
    let new = outcome(|| bitcoin::verify_witness_commitment_with_txids(&refs, &ids));
    assert_eq!(new, was, "witness commitment of {txs:02x?}");
    was
}

#[test]
fn item7_witness_commitment_with_txids() {
    let mut r = rng(141);
    let (mut yes, mut no, mut none) = (0, 0, 0);
    for block in real_blocks() {
        assert!(matches!(check_block(&block), Some(Some(true) | None)), "a real block verifies, or has no commitment");
        for i in 0..block.len().min(300) {
            let mut b = block.clone();
            let j = r.below(b.len());
            b[j] = mutate(&mut r, b[j].clone());
            check_block(&b);
            let mut b = block.clone();
            if i + 1 < b.len() {
                b.swap(i, i + 1);
                check_block(&b);
            }
        }
    }
    rounds(30_000, |_| {
        let mut txs: Vec<Vec<u8>> = (0..r.below(12))
            .map(|_| loop {
                let t = random_tx(&mut r);
                if old::compute_txid(&t).is_some() {
                    break t;
                }
            })
            .collect();
        if !txs.is_empty() && r.below(4) == 0 {
            let dup = txs[txs.len() - 1].clone();
            txs.push(dup); // duplicate tail
        }
        let reserved = r.bytes(32);
        let mut wtxids = vec![[0u8; 32]];
        wtxids.extend(txs.iter().map(|t| old::double_sha256(t)));
        let mut pre = bitcoin::compute_merkle_root(&wtxids).to_vec();
        pre.extend(&reserved);
        let mut c = old::double_sha256(&pre);
        if r.below(5) == 0 {
            c[r.below(32)] ^= 1;
        }
        let items = if r.below(6) == 0 { vec![reserved.clone(), vec![1]] } else { vec![reserved.clone()] };
        let commitment = (r.below(6) != 0).then_some(c);
        txs.insert(0, coinbase(commitment, &items, r.below(8) != 0));
        if r.below(3) == 0 {
            let j = r.below(txs.len());
            txs[j] = mutate(&mut r, txs[j].clone());
        }
        match check_block(&txs) {
            Some(Some(true)) => yes += 1,
            Some(Some(false)) => no += 1,
            Some(None) => none += 1,
            None => {}
        }
    });
    assert!(yes > 0 && no > 0 && none > 0, "all three answers were exercised: {yes} {no} {none}");
}

fn sha2d(parts: &[&[u8]]) -> [u8; 32] {
    old::double_sha256(&parts.concat())
}

#[test]
fn item6_lean_sha256_matches_sha2() {
    let mut r = rng(256);
    let data = r.bytes(1 << 12);
    for n in 0..=1100 {
        assert_eq!(sha_lean::double_sha256(&[&data[..n]]), sha2d(&[&data[..n]]), "length {n}");
    }
    // every split of a short message into three parts
    for n in 0..=200 {
        for a in 0..=n {
            let b = a + r.below(n - a + 1);
            let p: [&[u8]; 3] = [&data[..a], &data[a..b], &data[b..n]];
            assert_eq!(sha_lean::double_sha256(&p), sha2d(&p), "split {a} {b} {n}");
        }
    }
    rounds(20_000, |_| {
        let owned: Vec<Vec<u8>> = (0..r.below(6))
            .map(|_| {
                let n = if r.below(30) == 0 { r.below(70_000) } else { r.below(200) };
                r.bytes(n)
            })
            .collect();
        let parts: Vec<&[u8]> = owned.iter().map(|v| v.as_slice()).collect();
        assert_eq!(sha_lean::double_sha256(&parts), sha2d(&parts));
        assert_eq!(bitcoin::double_sha256_parts(&parts), sha2d(&parts));
    });
    assert_eq!(&Sha256::digest(Sha256::digest(b""))[..], &sha_lean::double_sha256(&[])[..]);
}

#[test]
fn item5_vec_from_hint_matches_bincode() {
    fn check(h: &[u8]) {
        let was = bincode::deserialize::<Vec<u8>>(h).ok();
        assert_eq!(outcome(|| vec_from_hint(h.to_vec())), was, "hint {h:02x?}");
    }
    let mut r = rng(5);
    for len in 0..40usize {
        for n in (0..45u64).chain([u32::MAX as u64, u32::MAX as u64 + 1, u64::MAX, u64::MAX - 7, 1 << 63]) {
            let mut h = n.to_le_bytes().to_vec();
            h.extend(r.bytes(32));
            h.resize(len, 0x5a);
            check(&h);
        }
    }
    rounds(100_000, |_| {
        let n = r.below(100);
        let mut h = bincode::serialize(&r.bytes(n)).unwrap();
        h = mutate(&mut r, h);
        check(&h);
        let n = r.below(100);
        let h = r.bytes(n);
        check(&h);
    });
}
