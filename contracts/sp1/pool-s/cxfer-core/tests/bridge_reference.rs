//! Native reference vectors for the relay/mint boundary. Run tests/bridge_reference.sh
//! to compare fresh relay output too. The oracle shares hash primitives, not cxfer-core
//! encoders, tree code or domain constants. Fixed zero-blinding commitment coordinates
//! are inputs from pedersen_commit_xy, not an independent test of curve arithmetic.
use cxfer_core::gate_mint::{run_mint, verify_mints, write_mint_stream, MintWitness};
use cxfer_core::gate_stream::{StreamReader, StreamWriter};
use sha2::{Digest, Sha256};
use tiny_keccak::{Hasher, Keccak};

type Word = [u8; 32];
const ZERO: Word = [0; 32];
const GATE: [u8; 20] = [0x5e; 20];

fn hash(parts: &[&[u8]]) -> Word {
    let mut h = Keccak::v256();
    for p in parts {
        h.update(p);
    }
    let mut out = ZERO;
    h.finalize(&mut out);
    out
}
fn word(n: u64) -> Word {
    let mut out = ZERO;
    out[24..].copy_from_slice(&n.to_be_bytes());
    out
}
fn binding() -> Word {
    hash(&[&word(1), &GATE])
}
fn bytes(s: &str) -> Word {
    hex::decode(s).unwrap().try_into().unwrap()
}

// Bitcoin serialization without witness for gate_mirror::tests::minted.
// The raw SHA256d bytes, not the explorer display order, identify the spent output.
fn first() -> MintWitness {
    let auth = bytes("2c0b7cf95324a07d05398b240174dc0c2be444d96b159aa6c7f7b1e668680991");
    let tx = hex::decode(format!(
        "0200000001{}0000000000fdffffff012202000000000000225120{}00000000",
        "01".repeat(32),
        hex::encode(auth)
    ))
    .unwrap();
    MintWitness {
        spent_txid: Sha256::digest(Sha256::digest(tx)).into(),
        spent_vout: 0,
        asset: [0x11; 32],
        auth_key: auth,
        bound: 0,
        target: binding(),
        cx: bytes("0c965e28a96a03c9da868492b448d786f4a8623633c6929aa97c8e9f077b3227"),
        cy: bytes("2b23499a0462f930565657fe339969652774e4287f4b73cb37b8a3129ac1d413"),
        total_units: 1000,
        blinding: ZERO,
        units_out: 900,
        inner: [0x2a; 32],
        memo: vec![0x5a; 1152],
        fee_to: [0xfe; 20],
        note_index: 0,
        note_path: vec![],
        burn_next: ZERO,
        burn_index: 0,
        burn_path: vec![],
    }
}

fn second() -> MintWitness {
    MintWitness {
        spent_txid: [0x72; 32],
        spent_vout: 0x01020304,
        bound: 1,
        cx: bytes("218d9b4d9a18d178e9182678ffb382bd75d68fc7c21bd41a58e9d3534bfe339a"),
        cy: bytes("3d472c6ecb17f597ef1bd6163ceb6d826146e1624ab3b904963e26ffa5f97813"),
        total_units: 1001,
        units_out: 1001,
        inner: [0x33; 32],
        memo: vec![],
        fee_to: [0; 20],
        ..first()
    }
}

fn note(w: &MintWitness) -> Word {
    let base: [&[u8]; 4] = [&w.asset, &w.cx, &w.cy, &w.auth_key];
    let mut parts = base.to_vec();
    match w.bound {
        0 => parts.push(b"tacit-btc-note-v1"),
        1 => {
            parts.push(&w.target);
            parts.push(b"tacit-btc-note-bound");
        }
        _ => unreachable!(),
    }
    hash(&parts)
}

fn id(w: &MintWitness) -> Word {
    hash(&[
        b"tacit-bridge-burn-source-v1",
        &[1],
        &w.spent_txid,
        &w.spent_vout.to_be_bytes(),
        &note(w),
        &w.target,
    ])
}
fn destination(w: &MintWitness) -> Word {
    hash(&[
        b"tacit-gate-dest-v3",
        &w.inner,
        &w.units_out.to_be_bytes(),
        &hash(&[&w.memo]),
        &w.fee_to,
    ])
}

// At most three occupied positions. Build the bottom quartet explicitly,
// then extend its single parent with empty right subtrees.
fn tree(leaves: &[Word], index: usize) -> (Word, Vec<Word>) {
    assert!(index < leaves.len() && leaves.len() <= 4);
    let mut row = [ZERO; 4];
    row[..leaves.len()].copy_from_slice(leaves);
    let pair = |a: &Word, b: &Word| hash(&[a, b]);
    let parents = [pair(&row[0], &row[1]), pair(&row[2], &row[3])];
    let mut path = vec![row[index ^ 1], parents[(index / 2) ^ 1]];
    let mut root = pair(&parents[0], &parents[1]);
    let z = pair(&ZERO, &ZERO);
    let mut empty = pair(&z, &z);
    while path.len() < 32 {
        path.push(empty);
        root = pair(&root, &empty);
        empty = pair(&empty, &empty);
    }
    (root, path)
}

fn prepare(ws: &mut [MintWitness]) -> (Word, Word) {
    let notes: Vec<_> = ws.iter().map(note).collect();
    let ids: Vec<_> = ws.iter().map(id).collect();
    // Physical positions follow insertion order. Successors follow sorted burn IDs.
    let next = |key: Word| {
        ids.iter()
            .copied()
            .filter(|k| *k > key)
            .min()
            .unwrap_or(ZERO)
    };
    let mut burns = vec![hash(&[&ZERO, &next(ZERO), &ZERO])];
    for (i, w) in ws.iter_mut().enumerate() {
        w.note_index = i as u64;
        w.note_path = tree(&notes, i).1;
        w.burn_next = next(ids[i]);
        w.burn_index = (i + 1) as u64;
        burns.push(hash(&[&ids[i], &w.burn_next, &destination(w)]));
    }
    for (i, w) in ws.iter_mut().enumerate() {
        w.burn_path = tree(&burns, i + 1).1;
    }
    (tree(&burns, 0).0, tree(&notes, 0).0)
}

// Solidity BridgeGate.MintPV, one dynamic tuple with a seven-word row per burn.
fn expected(ws: &[MintWitness], burn: Word, pool: Word) -> Vec<u8> {
    let mut words = vec![
        word(32),
        word(1),
        binding(),
        burn,
        pool,
        word(160),
        word(ws.len() as u64),
    ];
    for w in ws {
        let mut payee = ZERO;
        payee[12..].copy_from_slice(&w.fee_to);
        words.extend([
            w.asset,
            id(w),
            word(w.units_out),
            word(w.total_units.checked_sub(w.units_out).unwrap()),
            w.inner,
            hash(&[&w.memo]),
            payee,
        ]);
    }
    words.concat()
}

fn native(ws: &[MintWitness], burn: Word, pool: Word) -> Vec<u8> {
    let mut out = StreamWriter::new();
    write_mint_stream(&mut out, 1, &GATE, &burn, &pool, ws);
    let mut input = StreamReader::new(out.items);
    let pv = run_mint(&mut input);
    input.finish();
    pv
}

#[test]
fn relay_round_trip_matches_reference() {
    let mut ws = [first()];
    let (burn, pool) = prepare(&mut ws);
    let relay =
        hex::decode(include_str!("../../../../poolv2/test/fixtures/relay-pv.hex").trim()).unwrap();
    assert_eq!(relay.len(), 11 * 32);
    let fields: Vec<_> = relay.chunks_exact(32).collect();
    assert_eq!(fields[0], binding());
    assert_eq!(fields[5], word(102));
    assert_eq!(fields[6], pool);
    assert_eq!(fields[7], burn);
    assert_eq!(fields[8], word(1));
    let mint =
        hex::decode(include_str!("../../../../poolv2/test/fixtures/mint-pv-roundtrip.hex").trim())
            .unwrap();
    assert_eq!(mint, expected(&ws, burn, pool));
    assert_eq!(native(&ws, burn, pool), mint);
}

#[test]
fn two_burns_keep_their_fees_and_order() {
    for mut ws in [[first(), second()], [second(), first()]] {
        let (burn, pool) = prepare(&mut ws);

        // Only compare after the reference has built its own roots and paths.
        // The second insertion can change the first burn's successor.
        let mut notes = cxfer_core::KeccakTreeAccumulator::new();
        let mut burns = cxfer_core::UtxoAccumulator::new();
        for w in &ws {
            assert_eq!(w.note_index, notes.next_index());
            notes.append(&note(w));
            burns.insert(&id(w), &destination(w));
        }
        assert_eq!(pool, notes.root());
        assert_eq!(burn, burns.root());
        for w in &ws {
            assert_eq!(
                burns.membership(&id(w)),
                Some((w.burn_index as usize, w.burn_next, destination(w)))
            );
        }

        // Mint order is independent of insertion order.
        for _ in 0..2 {
            assert_eq!(native(&ws, burn, pool), expected(&ws, burn, pool));
            ws.reverse();
        }
    }
}

#[test]
fn isolate_target_membership_and_opening_checks() {
    // The unbound note leaf does not depend on the deployment. Change only
    // the verifier's binding so the original burn ID and both paths stay valid.
    let mut ws = [first()];
    let (burn, pool) = prepare(&mut ws);
    let check = |chain: Word, rows: &[MintWitness]| verify_mints(&chain, &burn, &pool, rows).err();
    assert_eq!(check(binding(), &ws), None);
    let other = hash(&[&word(2), &GATE]);
    assert_eq!(
        check(other, &ws),
        Some("mint: the burn targets another deployment")
    );

    let mut wrong_path = ws.clone();
    wrong_path[0].note_path[0][0] ^= 1;
    assert_eq!(
        check(binding(), &wrong_path),
        Some("mint: burned note is not a member of the attested note tree")
    );

    ws[0].total_units += 1;
    assert_eq!(
        check(binding(), &ws),
        Some("mint: the commitment does not open to the claimed value")
    );
}

#[test]
fn fixed_roots_reject_changed_inputs() {
    let mut ws = [first(), second()];
    let (burn, pool) = prepare(&mut ws);
    let accepts = |rows: &[MintWitness]| verify_mints(&binding(), &burn, &pool, rows).is_ok();
    assert!(accepts(&ws));
    assert!(!accepts(&[ws[0].clone(), ws[0].clone()]));
    for change in [
        (|w: &mut MintWitness| w.target[0] ^= 1) as fn(&mut MintWitness),
        |w| w.spent_vout = w.spent_vout.swap_bytes(),
        |w| w.inner[0] ^= 1,
        |w| w.fee_to[0] ^= 1,
        |w| w.units_out -= 1,
        |w| w.bound = 0,
    ] {
        let mut altered = ws.clone();
        change(&mut altered[1]);
        assert!(!accepts(&altered));
    }
    ws[0].memo[0] ^= 1;
    assert!(!accepts(&ws));
}
