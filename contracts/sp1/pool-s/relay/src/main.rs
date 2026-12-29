//! Pool S relay guest: the Bitcoin-side reflection `BridgeGate.attestReflection` consumes.
//!
//! What the gate's Bitcoin lane does:
//!   * FULL SCAN. Every tx of every block is walked, the provided txs must re-hash to the header's merkle root, and
//!     every vin is resolved against the live UTXO set, so no spend of a tracked note can be omitted;
//!   * `0x6F` cross-out mint (an Ethereum cross-out becomes a Bitcoin note), folded only if the cross-out is an entry of
//!     the gate's log whose time is not later than the block's median time past less two hours. Entries are witness input; the guest
//!     commits the running hash of what it took in and the gate compares it with its own;
//!   * `0x39` bound transfer between Bitcoin holders (kernel + BP+ range re-verified before any output is onboarded);
//!   * `0x2B` reflected burn, the way back: records burnId -> destCommitment, which the gate's mint proves membership of.
//! Every other Bitcoin op type is unrecognised: a tx of such a type that spends a tracked note still retires it through
//! the vin scan (fail-closed), and it onboards nothing. See `cxfer_core::gate_scan` for the state and the folds, which are
//! natively tested; this file is only the SP1 wiring around them.
//!
//! COST OF ONE PROOF. A proof may stop inside its first block, before any input or before any envelope, and a later proof
//! continues from the cursor the state then holds (`cxfer_core::gate_scan::Cursor`), so a proof's work is chosen by the prover
//! whatever a block contains. What cannot be split: checking one block's bytes against its header and witness commitment (paid
//! by every proof that reads the block) and the envelope of a single transaction. The live set is a tree
//! (`cxfer_core::gate_live`): a proof pays for the paths it touches and not for the number of live notes. A long run of log
//! entries is split with proofs that read no blocks. The guest adds no rule that refuses a transfer for its size: a `0x39` it
//! refused would retire its inputs and strand the notes of an honest sender.
//!
//! WITNESS STREAM (the host/assembler must emit exactly this order):
//!   u64 gate_chain_id, Vec<u8> gate_address (read as 20 fixed bytes: any other length aborts) -> chainBinding = keccak(be32(chainid) || gate), derived not witnessed
//!   resume state: r32 pool_root, u64 note_count, r32 spent_root, u64 spent_count, r32 live_root, u64 live_count,
//!                 r32 burn_root, u64 burn_count, u64 height, r32 crossout_set_root, u64 crossout_set_count, u64 crossout_count,
//!                 r32 crossout_hash, 11 x u32 block_times, u64 cutoff, r32 consumed_crossout_root, u64 consumed_crossout_count,
//!                 u32 has_cursor, and if 1: r32 block_hash, u32 n_tx, u32 tx, u32 vin, u32 n_spends, r32 spends_hash
//!   u32 n_entries, then per entry of the gate's log (log order): r32 claim_id, r32 dest_commitment, r32 bridge_id,
//!     u64 units, u64 time, and the set insert witness [r32 low_key, r32 low_next, r32 low_value, u64 low_index, path, new_path]
//!   u64 anchor_height, u32 num_headers. With num_headers = 0 the stream ends here (a proof that only takes in log entries).
//!   num_headers x Vec<u8> header
//!   Vec<u8> live-set witness (`LiveTree::from_witness`), u32 has_stop, and if 1: u32 stop_tx, u32 stop_vin (one header only)
//!   per block: u32 n_tx, n_tx x Vec<u8> tx; then, per tx from the cursor (or 0) to the stop (or the end):
//!     on resuming inside a tx that had 1..=255 spends, per spend: r32 prev_txid, u32 prev_vout, u32 vin, r32 nu, r32 cx, r32 cy,
//!       r32 asset, r32 auth_key, u8 bound
//!     per input that hits a live note, in input order: r32 cx, r32 cy (the opening, bound to the stored commitment), then the
//!       spent-set insert witness [r32 low_value, r32 low_next, u64 low_index, path, new_path]
//!       (low_value == nu flags an already-spent nu: low_next/index/path then prove membership)
//!     0x39 that conserves and whose every output is a P2TR key: one note-append path per output (any keyless output: none)
//!     0x6F: u32 is_member, r32 low_key, r32 next, r32 value, u64 index, path, path note_path, then the
//!       consumed-claim insert witness [r32 low_value, r32 low_next, u64 low_index, path, new_path]
//!     per 0x2B reflected burn, in the input order of the notes (`cxfer_core::gate_relay::tx_burns`: every note input a
//!       whole-transaction key-path spend, and for the note a 225-byte envelope signed by its own key): burn insert witness
//!       [r32 low_key, r32 low_next, r32 low_value, u64 low_index, path, new_path]
//! (a `path` is one Vec<u8> of 32 x 32 bytes).
//!
//! THE LOGIC LIVES IN `cxfer_core::gate_relay::run_relay`, generic over the witness source. This file is only the SP1
//! adapter: the reader, the pinned constants and the recursion call. The native tests and the host assembler
//! (`cxfer_core::gate_mirror`) run that SAME function over a typed stream, so the stream order above is enforced by a test,
//! not by hand.
#![no_main]
sp1_zkvm::entrypoint!(main);

use cxfer_core::gate_relay::run_relay;
use cxfer_core::gate_stream::{vec_from_hint, GuestIo};
use sp1_zkvm::io;

/// The SP1-backed witness reader.
struct Sp1Io;

impl GuestIo for Sp1Io {
    fn bytes(&mut self) -> Vec<u8> {
        vec_from_hint(io::read_vec())
    }
    fn u64(&mut self) -> u64 {
        io::read::<u64>()
    }
    fn u32(&mut self) -> u32 {
        io::read::<u32>()
    }
    fn u8(&mut self) -> u8 {
        io::read::<u8>()
    }
}

pub fn main() {
    let pv = run_relay(&mut Sp1Io);
    io::commit_slice(&pv);
}
