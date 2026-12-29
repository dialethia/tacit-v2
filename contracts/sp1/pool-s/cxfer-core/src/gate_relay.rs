//! Pool S relay: the Bitcoin-side reflection `BridgeGate.attestReflection` consumes, written ONCE, generically over
//! [`GuestIo`]. The real guest (`pool-s/relay`) runs [`run_relay`] with an SP1-backed reader; the native tests and the
//! assembler's parity check run the SAME function with a [`crate::gate_stream::StreamReader`], so the stream the host
//! writes is, by construction, read by the guest the way the tests read it. See `pool-s/relay/src/main.rs` for the
//! witness stream's documented order; this function is the authority for it.
//!
//! Panics abort the proof (a guest that cannot honestly fold must not produce a proof); `expect`/`assert` are the intended
//! failure mode.

use crate::gate_live::LiveTree;
use crate::gate_scan::{gate_chain_binding, spend_chain, CrossOutEntry, Cursor, GateScan, KvInsert, KvPresence};
use crate::gate_stream::{read_each, GuestIo};
use crate::{
    bind_spent_note, bind_spent_note_bound, bitcoin, bridge_burn_id, btc_note_leaf, btc_note_leaf_bound, from_affine_xy,
    outpoint_key, utxo_membership, DetectedSpend, Point, BURN_SOURCE_REFLECTED,
};

/// What a proof did, which decides what its public values show.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// Folded whole blocks up to `tip`: the pool root and burn root are committed.
    Blocks { prev: [u8; 32], tip: [u8; 32] },
    /// Stopped inside block `tip`. Both roots are committed as zero, which is how the gate knows the state is not one to use.
    Partial { prev: [u8; 32], tip: [u8; 32] },
    /// Took in log entries and folded no Bitcoin data. Roots, hashes and the cutoff are zero.
    LogOnly,
}

/// `BridgeGate.ReflectionPV`: 11 static ABI words (no offset: a static struct encodes as its words). The last three are the
/// cross-out log position the state has taken in (count, running hash) and the cutoff the gate checks that position against.
pub fn encode_reflection_pv(chain_binding: &[u8; 32], prior_digest: &[u8; 32], state: &mut GateScan, outcome: &Outcome) -> Vec<u8> {
    use crate::gate_scan::time_word as word_u64;
    const Z: [u8; 32] = [0u8; 32];
    assert_eq!(state.cursor.is_some(), matches!(outcome, Outcome::Partial { .. }), "a state is partial iff it holds a cursor");
    let (prev, tip, pool, burn, cutoff) = match outcome {
        Outcome::Blocks { prev, tip } => (*prev, *tip, state.pool_root, state.burn_root, state.cutoff),
        Outcome::Partial { prev, tip } => (*prev, *tip, Z, Z, state.cutoff),
        Outcome::LogOnly => (Z, Z, Z, Z, 0),
    };
    let mut out = Vec::with_capacity(11 * 32);
    out.extend_from_slice(chain_binding);
    out.extend_from_slice(prior_digest);
    out.extend_from_slice(&state.digest());
    out.extend_from_slice(&prev);
    out.extend_from_slice(&tip);
    out.extend_from_slice(&word_u64(state.height));
    out.extend_from_slice(&pool);
    out.extend_from_slice(&burn);
    out.extend_from_slice(&word_u64(state.crossout_count));
    out.extend_from_slice(&state.crossout_hash);
    out.extend_from_slice(&word_u64(cutoff));
    out
}

/// The spend authority (x-only P2TR key) of every output a 0x39 declares, at the canonical `vouts`; `None` when any of them
/// cannot carry one: no such output, not a P2TR program, or a key that is not on the curve ([`crate::xonly_key_valid`]; the
/// zero key is not). A note homed at such an output would have no owner, and (such an output being free to create) would
/// only bloat the live set, so a transfer with one onboards
/// NOTHING. The relay guest and the host assembler both decide with this, so they cannot disagree about it.
pub fn bound_output_auths(tx: &[u8], vouts: &[u32]) -> Option<Vec<[u8; 32]>> {
    let outputs = bitcoin::extract_outputs(tx)?;
    vouts.iter().map(|v| outputs.get(*v as usize).and_then(|(_, spk)| bitcoin::p2tr_xonly(spk)).filter(crate::xonly_key_valid)).collect()
}

/// The most 0x2B envelopes, among those that name a note the transaction spends, whose signature is checked in one
/// transaction. A transaction therefore burns at most this many notes.
pub const MAX_BURN_SIG_CHECKS: u32 = 16;

/// The most 0x2B envelopes for this deployment that are read in one transaction, whether or not they name a note it
/// spends. Each one read is compared with every spent note, so without this a transaction full of envelopes that name
/// no note would cost the relay envelopes times notes comparisons and check no signature. A transaction that burns
/// notes carries one envelope for each, so this is the same number as [`MAX_BURN_SIG_CHECKS`]: later envelopes are
/// not read.
pub const MAX_BURN_ENVELOPES: u32 = MAX_BURN_SIG_CHECKS;

/// The burns a transaction records, in the input order of the notes it spends: one for each spent note whose owner signed
/// a 0x2B envelope that names the note, its asset and this deployment. The envelope may sit on any input that is not a note
/// (a note input is a key-path spend and carries no envelope). Burns are read only when every note input is a Taproot
/// key-path spend that signs the whole transaction (SIGHASH_DEFAULT or SIGHASH_ALL, [`bitcoin::note_inputs_sign_whole_tx`]):
/// the note owners then fixed every input of the transaction, so nobody can add an input to it afterwards. They did not
/// fix the witness of an input that is not theirs: its owner chooses that witness and the envelope it carries, which is why
/// authority comes from the signature inside the envelope and from nothing else. Envelopes are read in input order; the first one with a valid signature for a note is that note's burn,
/// at most [`MAX_BURN_ENVELOPES`] envelopes that name this deployment are read, and at most [`MAX_BURN_SIG_CHECKS`]
/// signatures are checked. Authority comes from the signature alone. A transaction whose spends were not all kept (more than [`MAX_ENVELOPE_SPENDS`]) records no burn.
/// Returns (spend index, dest commitment, target) for each burn.
pub fn tx_burns(tx: &[u8], spent: &TxSpends, chain_binding: &[u8; 32]) -> Vec<(usize, [u8; 32], [u8; 32])> {
    let spends = &spent.kept;
    if spent.n == 0 || spent.n > MAX_ENVELOPE_SPENDS || spends.len() != spent.n as usize {
        return Vec::new();
    }
    let vins: Vec<usize> = spends.iter().map(|s| s.vin_index).collect();
    if !bitcoin::note_inputs_sign_whole_tx(tx, &vins) {
        return Vec::new();
    }
    let mut found: Vec<Option<([u8; 32], [u8; 32])>> = vec![None; spends.len()];
    let mut checks = 0u32;
    let mut read = 0u32;
    bitcoin::for_each_taproot_envelope(tx, |env| {
        let Some((asset, nu, dest, target, sig)) = bitcoin::parse_burn_envelope(env) else { return true };
        if target != *chain_binding {
            return true;
        }
        read += 1;
        // Spent notes with one nullifier and asset (one commitment, key and asset) are told apart by the burned outpoint in
        // the signed message, so an envelope is tried against each such note that has no burn yet, in input order.
        for j in 0..spends.len() {
            if spends[j].nu != nu || spends[j].asset != asset || found[j].is_some() {
                continue;
            }
            checks += 1;
            if burn_envelope_authorized(&spends[j], chain_binding, &env[..bitcoin::BURN_BODY_LEN], &sig) {
                found[j] = Some((dest, target));
                break;
            }
            if checks >= MAX_BURN_SIG_CHECKS {
                break;
            }
        }
        checks < MAX_BURN_SIG_CHECKS && read < MAX_BURN_ENVELOPES
    });
    found.into_iter().enumerate().filter_map(|(j, f)| f.map(|(d, t)| (j, d, t))).collect()
}

/// Whether a 0x2B burn envelope speaks for the note `spend` burns. The envelope sits on an input that is not a note, and
/// that input's owner chooses its witness (a tapscript can carry arbitrary opcodes after its last push), so neither the
/// input that carries it nor the key its tapscript names says anything about who owns the note.
/// Authority comes from one thing: the BIP-340 signature inside the envelope, by the note's own non-zero spend-authority
/// key, over `burn_auth_message` (the envelope body, the deployment's chain binding and the burned outpoint). `body` is the
/// envelope's first `BURN_BODY_LEN` bytes. Anything else (a co-signer, an observer planting an envelope that names
/// someone else's note, a replay of a signed envelope on another outpoint, chain or destination) is not that note's burn;
/// the spend still retires the note, and no burn is recorded. The relay guest and the host assembler decide with this
/// one function.
pub fn burn_envelope_authorized(spend: &crate::DetectedSpend, chain_binding: &[u8; 32], body: &[u8], sig: &[u8; 64]) -> bool {
    if spend.auth_key == [0u8; 32] || body.len() != bitcoin::BURN_BODY_LEN {
        return false;
    }
    let msg = crate::burn_auth_message(chain_binding, body, &spend.prev_txid, spend.prev_vout);
    crate::bip340_verify(sig, &msg, &spend.auth_key)
}

/// Whether a 0x39 bound transfer speaks for every note it spends: one BIP-340 signature per spent note, in vin order, by
/// that note's own non-zero spend-authority key over `bound_auth_message` (the envelope body, the deployment's chain
/// binding, every spent outpoint and the keys the new notes are homed to). The envelope is read from input 0 and Bitcoin
/// lets another input's owner author it, so nothing but these signatures says the notes' owners meant this transfer. A
/// transfer that fails is a hostile-but-canonical tx like any other failed 0x39: its spends are already nullified and
/// nothing is onboarded. The relay guest and the host assembler decide with this one function.
pub fn bound_transfer_authorized(
    spends: &[crate::DetectedSpend],
    chain_binding: &[u8; 32],
    body: &[u8],
    sigs: &[[u8; 64]],
    output_auths: &[[u8; 32]],
) -> bool {
    if spends.is_empty() || sigs.len() != spends.len() || spends.len() > 255 || output_auths.len() > 255 {
        return false;
    }
    let outpoints: Vec<([u8; 32], u32)> = spends.iter().map(|s| (s.prev_txid, s.prev_vout)).collect();
    let msg = crate::bound_auth_message(chain_binding, body, &outpoints, output_auths);
    spends.iter().zip(sigs).all(|(s, sig)| s.auth_key != [0u8; 32] && crate::bip340_verify(sig, &msg, &s.auth_key))
}

/// One spent-set (or consumed-claim) IMT insert witness: low leaf value + next + index, its path, the new leaf's path.
fn read_spent_insert<I: GuestIo>(io: &mut I) -> ([u8; 32], [u8; 32], u64, Vec<[u8; 32]>, Vec<[u8; 32]>) {
    let low_value = io.r32();
    let low_next = io.r32();
    let low_index = io.u64();
    let low_path = io.path();
    let new_path = io.path();
    (low_value, low_next, low_index, low_path, new_path)
}

/// One insert witness for a key -> value set (burn set, cross-out set).
fn read_burn_insert<I: GuestIo>(io: &mut I) -> ([u8; 32], [u8; 32], [u8; 32], u64, Vec<[u8; 32]>, Vec<[u8; 32]>) {
    let low_key = io.r32();
    let low_next = io.r32();
    let low_value = io.r32();
    let low_index = io.u64();
    let low_path = io.path();
    let new_path = io.path();
    (low_key, low_next, low_value, low_index, low_path, new_path)
}

/// The most spent notes a transaction's envelope can speak for (the kernel and the signature list count them in a byte). A
/// transaction that spends more retires them and does nothing else.
pub const MAX_ENVELOPE_SPENDS: u32 = 255;

/// The spends detected so far in the transaction being folded. Only as many as an envelope can speak for are kept.
#[derive(Clone, Default)]
pub struct TxSpends {
    pub n: u32,
    pub hash: [u8; 32],
    pub kept: Vec<DetectedSpend>,
}

impl TxSpends {
    pub fn push(&mut self, s: DetectedSpend) {
        self.hash = spend_chain(&self.hash, &s);
        self.n += 1;
        if self.n <= MAX_ENVELOPE_SPENDS {
            self.kept.push(s);
        } else {
            self.kept.clear();
        }
    }
}

/// Resolves one input against the live set. A hit is removed from the set and returned with its nullifier, derived from the
/// opening `opening` supplies and bound to the commitment the set holds.
pub fn spend_input(
    state: &mut GateScan,
    chain_binding: &[u8; 32],
    input: &([u8; 32], u32),
    vin_index: usize,
    opening: impl FnOnce(&[u8; 32]) -> ([u8; 32], [u8; 32]),
) -> Option<DetectedSpend> {
    let key = outpoint_key(&input.0, input.1);
    let (stored, asset, auth_key, bound) = state.live.get(&key)?;
    let (cx, cy) = opening(&key);
    let nu = if bound == 1 {
        bind_spent_note_bound(&stored, &asset, &cx, &cy, &auth_key, chain_binding)
    } else {
        bind_spent_note(&stored, &asset, &cx, &cy, &auth_key)
    }
    .expect("vin scan / opening bind");
    state.live.remove(&key);
    Some(DetectedSpend { outpoint: key, nu, prev_txid: input.0, prev_vout: input.1, cx, cy, asset, auth_key, bound, vin_index })
}

/// Resume state: every field of `GateScan`. The live set arrives as its root and size (the paths come later, as a witness).
/// The digest re-derivation pins all of it, and the contract chains the digest.
pub fn read_prior_state<I: GuestIo>(io: &mut I) -> GateScan {
    let pool_root = io.r32();
    let note_count = io.u64();
    let spent_root = io.r32();
    let spent_count = io.u64();
    let live_root = io.r32();
    let live_count = io.u64();
    let live = LiveTree::from_witness(&live_root, live_count, &[]);
    let burn_root = io.r32();
    let burn_count = io.u64();
    let height = io.u64();
    let crossout_set_root = io.r32();
    let crossout_set_count = io.u64();
    let crossout_count = io.u64();
    let crossout_hash = io.r32();
    let mut block_times = [0u32; crate::gate_scan::MTP_WINDOW];
    for t in &mut block_times {
        *t = io.u32();
    }
    let cutoff = io.u64();
    let consumed_crossout_root = io.r32();
    let consumed_crossout_count = io.u64();
    let cursor = match io.u32() {
        0 => None,
        1 => {
            let c = Cursor { block_hash: io.r32(), n_tx: io.u32(), tx: io.u32(), vin: io.u32(), n_spends: io.u32(), spends_hash: io.r32() };
            // the digest hashes no cursor as all zeros, so an all-zero cursor must not exist
            assert!(c.n_tx != 0 && c.block_hash != [0u8; 32], "a cursor names a block and its transaction count");
            Some(c)
        }
        _ => panic!("cursor flag is 0 or 1"),
    };
    GateScan {
        pool_root,
        note_count,
        spent_root,
        spent_count,
        live,
        burn_root,
        burn_count,
        height,
        crossout_set_root,
        crossout_set_count,
        crossout_count,
        crossout_hash,
        block_times,
        cutoff,
        consumed_crossout_root,
        consumed_crossout_count,
        cursor,
    }
}

/// The spends a resumed transaction had already detected, read back and checked against the cursor. More than an envelope can
/// speak for are not needed again: only their count and hash carry on.
fn read_tx_spends<I: GuestIo>(io: &mut I, c: &Cursor) -> TxSpends {
    if c.n_spends > MAX_ENVELOPE_SPENDS {
        return TxSpends { n: c.n_spends, hash: c.spends_hash, kept: Vec::new() };
    }
    let mut t = TxSpends::default();
    for _ in 0..c.n_spends {
        let (prev_txid, prev_vout, vin_index) = (io.r32(), io.u32(), io.u32() as usize);
        let (nu, cx, cy, asset, auth_key, bound) = (io.r32(), io.r32(), io.r32(), io.r32(), io.r32(), io.u8());
        let outpoint = outpoint_key(&prev_txid, prev_vout);
        t.push(DetectedSpend { outpoint, nu, prev_txid, prev_vout, cx, cy, asset, auth_key, bound, vin_index });
    }
    assert!(t.hash == c.spends_hash, "the resumed transaction's spends are not the ones the cursor holds");
    t
}

/// Folds what a transaction's envelopes do, once all its inputs have been scanned. Transfers and cross-out mints are read
/// from input 0's envelope; burns ([`tx_burns`]) may be on any input, and are not looked for when a transfer took the spent
/// notes.
#[allow(clippy::too_many_arguments)]
fn fold_envelope<I: GuestIo>(
    io: &mut I,
    state: &mut GateScan,
    chain_binding: &[u8; 32],
    tx: &[u8],
    txid: &[u8; 32],
    spent: &TxSpends,
) {
    let spends = &spent.kept;
    let env = bitcoin::extract_taproot_envelope(tx);
    let env = env.as_deref().unwrap_or(&[]);
    let mut transferred = false;

    // 0x39 BOUND TRANSFER: its outputs are new bound notes, but only if it conserves value and preserves the asset, targets
    // THIS deployment, has canonical vouts and every note-spend input commits to all outputs. A failing tx onboards nothing
    // (its spends are already nullified) and reads no output witnesses.
    if let Some(((target, asset, kernel_sig, commitments, range_proof), body_len, auth_sigs)) =
        bitcoin::parse_cxfer_bound_envelope_signed(env)
    {
        if spent.n >= 1 && spent.n <= MAX_ENVELOPE_SPENDS && target == *chain_binding && spends.iter().all(|s| s.asset == asset) {
            let in_outpoints: Vec<([u8; 32], u32)> = spends.iter().map(|s| (s.prev_txid, s.prev_vout)).collect();
            let vins: Vec<usize> = spends.iter().map(|s| s.vin_index).collect();
            let canon_vouts: Option<Vec<u32>> =
                (0..commitments.len()).map(|i| crate::canonical_output_vout(0x39, i, commitments.len())).collect();
            // Every output must be able to carry a key (see `bound_output_auths`); otherwise the whole transfer is a failed
            // 0x39 like any other: nothing onboarded, no output witnesses read.
            if let Some((vouts, output_auths)) = canon_vouts.and_then(|v| bound_output_auths(tx, &v).map(|a| (v, a))) {
                if bitcoin::note_inputs_sign_whole_tx(tx, &vins)
                    && bound_transfer_authorized(spends, chain_binding, &env[..body_len], &auth_sigs, &output_auths)
                {
                    let in_points: Vec<Point> = spends.iter().map(|s| from_affine_xy(&s.cx, &s.cy).expect("input commitment xy")).collect();
                    if crate::verify_cxfer_bound_conservation(&asset, &in_outpoints, &in_points, &commitments, &range_proof, &kernel_sig) {
                        let in_assets: Vec<[u8; 32]> = spends.iter().map(|s| s.asset).collect();
                        let paths: Vec<Vec<[u8; 32]>> = (0..commitments.len()).map(|_| io.path()).collect();
                        state
                            .fold_cxfer_bound_conservation_checked(
                                &asset, chain_binding, &in_outpoints, &in_points, &in_assets, txid, &commitments, &paths, &vouts,
                                &output_auths, &range_proof, &kernel_sig,
                            )
                            .expect("cxfer-bound fold");
                        transferred = true;
                    }
                }
            }
        }
    }

    // 0x6F CROSS-OUT MINT: fold the minted note ONLY if it is an entry of the gate's log admissible at this block. The four
    // steps of `GateScan::fold_crossout`, each reading its witness only when the step before it passed, so a transaction
    // pays for what it forces: every 0x6F reads the presence witness and nothing else (a non-member folds nothing, a lying
    // presence claim aborts); an entry this block admits reads the consumed set's leaf (a replay stops there, on hashes);
    // only a fresh, admitted claim reaches the curve work, and only a good note reads the two append paths.
    if let Some((co_asset, claim_id, cx, cy, _owner, units)) = bitcoin::parse_crossout_mint_envelope(env) {
        let presence = KvPresence {
            is_member: io.u32() != 0,
            low_key: io.r32(),
            next: io.r32(),
            value: io.r32(),
            index: io.u64(),
            path: io.path(),
        };
        let dest_auth_key = bitcoin::output_p2tr_xonly(tx, 0).unwrap_or([0u8; 32]);
        if let Some(dest_commitment) = state.crossout_entry(&co_asset, &claim_id, &cx, &cy, units, &presence, &dest_auth_key) {
            let (clv, cln, cli, clp) = (io.r32(), io.r32(), io.u64(), io.path());
            if !state.crossout_replayed(&claim_id, &clv, &cln, cli, &clp)
                && GateScan::crossout_note_ok(&cx, &cy, units, &dest_auth_key).is_ok()
            {
                let cnp = io.path();
                let note_path = io.path();
                state.crossout_mint(
                    &co_asset, &claim_id, &cx, &cy, &dest_commitment, txid, 0, &dest_auth_key, &note_path, &clv, &cln, cli, &clp,
                    &cnp,
                );
            }
        }
    }

    // 0x2B REFLECTED BURNS: one for each spent note its owner burned (`tx_burns`). A spent note with no such burn is retired
    // and records nothing; nothing here aborts.
    if !transferred {
        for (j, env_dest, env_target) in tx_burns(tx, spent, chain_binding) {
            let s = &spends[j];
            let src_leaf = match s.bound {
                1 => btc_note_leaf_bound(&s.asset, &s.cx, &s.cy, &s.auth_key, chain_binding),
                0 => btc_note_leaf(&s.asset, &s.cx, &s.cy, &s.auth_key),
                _ => panic!("fold_burn: unknown live-set generation domain — mint cannot reconstruct"),
            };
            let burn_id = bridge_burn_id(BURN_SOURCE_REFLECTED, &s.prev_txid, s.prev_vout, &src_leaf, &env_target);
            let (bk, bn, bv, bi, bp, bnew) = read_burn_insert(io);
            if bk == burn_id {
                assert!(
                    utxo_membership(&state.burn_root, &burn_id, &bn, &bv, bi, &bp),
                    "burn-set fold: claimed-duplicate burnId is not a member of burn_root"
                );
            } else {
                state.fold_burn(&burn_id, &env_dest, &bk, &bn, &bv, bi, &bp, &bnew).expect("burn-set fold");
            }
        }
    }
}

/// One proof. Returns the committed `ReflectionPV` bytes.
///
/// A proof takes in the next entries of the gate's cross-out log, then folds Bitcoin blocks from where the prior state left
/// off. It may stop inside its first block, before any input or before any envelope; the state then holds a [`Cursor`] and a
/// later proof continues from it, re-reading and re-checking the same block. The work of one proof is therefore the prover's
/// choice, down to a single input or a single envelope plus the cost of checking one block's bytes. With no headers, a proof
/// takes in log entries only.
pub fn run_relay<I: GuestIo>(io: &mut I) -> Vec<u8> {
    // DEPLOYMENT BINDING, derived (not read): the gate's CHAIN_BINDING is keccak(chainid, address(this)); the gate
    // compares the committed value to it, so by preimage resistance the witnessed (chain, gate) are the real ones.
    let gate_chain_id = io.u64();
    let gate_address: [u8; 20] = io.fixed::<20>();
    let chain_binding = gate_chain_binding(gate_chain_id, &gate_address);

    let mut state = read_prior_state(io);
    let prior_digest = state.digest();

    // ── The next entries of the gate's cross-out log, in log order. They are input: what makes them the gate's is the
    // committed (count, hash), which the gate compares with its own, together with the cutoff, against which the gate
    // checks that no entry this proof could admit was left out.
    let n_entries = io.u32();
    for _ in 0..n_entries {
        let entry = CrossOutEntry { claim_id: io.r32(), dest_commitment: io.r32(), bridge_id: io.r32(), units: io.u64(), time: io.u64() };
        let (low_key, low_next, low_value, low_index, low_path, new_path) = read_burn_insert(io);
        state
            .ingest_crossout(&chain_binding, &entry, &KvInsert { low_key, low_next, low_value, low_index, low_path, new_path })
            .expect("cross-out log fold");
    }

    let anchor_height = io.u64();
    let num_headers = io.u32();
    if num_headers == 0 {
        assert!(n_entries > 0, "a proof with no blocks takes in at least one log entry");
        assert!(state.cursor.is_none(), "a proof with no blocks starts between blocks");
        return encode_reflection_pv(&chain_binding, &prior_digest, &mut state, &Outcome::LogOnly);
    }

    // ── Header chain: links + valid PoW; the guest EXPOSES its anchor (headers[0]'s prev) and tip so the contract pins them
    // to the canonical relay.
    let headers: Vec<Vec<u8>> = read_each(num_headers, || io.bytes());
    let refs: Vec<&[u8]> = headers.iter().map(|h| h.as_slice()).collect();
    let tip_hash = bitcoin::verify_header_chain(&refs).expect("invalid Bitcoin header chain");
    let prev_hash: [u8; 32] = headers[0][4..36].try_into().expect("header prev field");
    let first_hash = bitcoin::double_sha256(&headers[0]);
    let resume = state.cursor.take();
    match &resume {
        // Strict append-only: the first scanned block is exactly the one after the last reflected block,
        None => assert_eq!(anchor_height, state.height + 1, "reflection must append exactly (anchor_height == prior reflected height + 1)"),
        // or exactly the block the prior state stopped in.
        Some(c) => {
            assert_eq!(anchor_height, state.height, "a resumed proof starts at the height it stopped in");
            assert!(first_hash == c.block_hash, "a resumed proof starts with the block it stopped in");
        }
    }

    let witness = io.bytes();
    state.live = LiveTree::from_witness(&state.live.root(), state.live.len(), &witness);
    drop(witness);
    let stop: Option<(u32, u32)> = match io.u32() {
        0 => None,
        1 => Some((io.u32(), io.u32())),
        _ => panic!("stop flag is 0 or 1"),
    };
    assert!(stop.is_none() || num_headers == 1, "a proof that stops inside a block holds that block only");

    // ── FULL SCAN: every tx of every block, in order.
    let mut stopped: Option<Cursor> = None;
    for block_index in 0..(num_headers as usize) {
        let resumed = if block_index == 0 { resume } else { None };
        let merkle_root = bitcoin::extract_merkle_root(&headers[block_index]);
        let n_tx = io.u32();
        let txs: Vec<Vec<u8>> = read_each(n_tx, || io.bytes());
        // Completeness: the provided txs ARE the whole block (their txid merkle root equals the header's), so no tx,
        // hence no spend of a tracked note, can be silently omitted. Checked again by every proof that reads the block.
        let txids: Vec<[u8; 32]> =
            txs.iter().map(|t| bitcoin::compute_txid(t)).collect::<Option<_>>().expect("malformed tx in block");
        assert_eq!(
            bitcoin::compute_merkle_root_checked(&txids),
            Some(merkle_root),
            "provided txs are not the complete block" // checked: a duplicate-tail alias fails here
        );
        // Block-body shape: tx[0] is a real coinbase and no later tx is one.
        assert!(n_tx > 0, "empty block");
        assert!(bitcoin::is_coinbase(&txs[0]), "block tx[0] is not a coinbase");
        for t in txs.iter().skip(1) {
            assert!(!bitcoin::is_coinbase(t), "non-first coinbase in block");
        }
        // BIP141 witness commitment: Tacit envelopes live in the Taproot WITNESS, which the txid merkle root does not
        // commit. A present commitment that does not match is tampering (hard reject).
        let tx_refs: Vec<&[u8]> = txs.iter().map(|t| t.as_slice()).collect();
        let witness_committed = match bitcoin::verify_witness_commitment_with_txids(&tx_refs, &txids) {
            Some(true) => true,
            Some(false) => panic!("block witness commitment mismatch (tampered witnesses)"),
            None => false, // non-segwit block: no commitment, hence no witness envelopes to fold
        };
        if let Some(c) = &resumed {
            assert!(n_tx == c.n_tx, "a resumed block has the transaction count it stopped with");
        }
        if resumed.is_none() {
            state.height = anchor_height + block_index as u64;
            state.advance_block_time(&headers[block_index]);
        }

        let first_tx = resumed.map_or(0, |c| c.tx);
        assert!(first_tx < n_tx, "cursor is outside the block");
        let mut inputs = Vec::new(); // one buffer for the block's transactions
        'txs: for ti in first_tx..n_tx {
            let tx = &txs[ti as usize];
            bitcoin::extract_inputs_into(tx, &mut inputs).expect("tx inputs");
            let n_in = u32::try_from(inputs.len()).expect("input count");
            let (mut spent, first_vin) = match resumed {
                Some(c) if ti == c.tx => (read_tx_spends(io, &c), c.vin),
                _ => (TxSpends::default(), 0),
            };
            assert!(first_vin <= n_in, "cursor is outside the transaction");
            let cursor_at = |vin: u32, spent: &TxSpends| Cursor { block_hash: first_hash, n_tx, tx: ti, vin, n_spends: spent.n, spends_hash: spent.hash };

            // Every input that hits a live note is a spend that MUST be folded: the opening (Cx, Cy), bound to the stored
            // commitment, then its nullifier into the spent set. An already-spent nu arrives with low_value == nu, a
            // membership-GATED no-op.
            for vi in first_vin..n_in {
                if stop == Some((ti, vi)) {
                    stopped = Some(cursor_at(vi, &spent));
                    break 'txs;
                }
                let Some(s) = spend_input(&mut state, &chain_binding, &inputs[vi as usize], vi as usize, |_| (io.r32(), io.r32())) else {
                    continue;
                };
                let (sv, sn, si, sp, snew) = read_spent_insert(io);
                if sv == s.nu {
                    assert!(
                        crate::imt_membership(&state.spent_root, &s.nu, &sn, si, &sp),
                        "spent-set fold: claimed-duplicate nu is not a member of spent_root"
                    );
                } else {
                    state.fold_spent(&s.nu, &sv, &sn, si, &sp, &snew).expect("spent-set fold");
                }
                spent.push(s);
            }
            if stop == Some((ti, n_in)) {
                stopped = Some(cursor_at(n_in, &spent));
                break 'txs;
            }

            // The Taproot envelope, consensus-bound only when the witness commitment verified. The coinbase is NEVER an
            // envelope source.
            if witness_committed && ti != 0 {
                fold_envelope(io, &mut state, &chain_binding, tx, &txids[ti as usize], &spent);
            }
        }
    }
    assert!(stop.is_none() || stopped.is_some(), "the stop point is not ahead in this block");

    state.cursor = stopped;
    let outcome = if stopped.is_some() {
        Outcome::Partial { prev: prev_hash, tip: tip_hash }
    } else {
        Outcome::Blocks { prev: prev_hash, tip: tip_hash }
    };
    encode_reflection_pv(&chain_binding, &prior_digest, &mut state, &outcome)
}
