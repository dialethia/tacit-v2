//! Pool S relay guest, Ziren build. The SAME program as contracts/sp1/pool-s/relay (see that file for what it proves and the
//! exact witness stream): `cxfer_core::gate_relay::run_relay` over the witness, its returned `ReflectionPV` bytes committed as
//! the public values. Only the reader and the commit call are Ziren's here; `io::read::<T>()` deserializes each item with
//! bincode exactly as SP1's does, so one item stream drives both builds and both must commit identical bytes.
#![no_main]
zkm_zkvm::entrypoint!(main);

use cxfer_core::gate_relay::run_relay;
use cxfer_core::gate_stream::{vec_from_hint, GuestIo};
use zkm_zkvm::io;

/// The Ziren-backed witness reader.
struct ZirenIo;

impl GuestIo for ZirenIo {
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
    let pv = run_relay(&mut ZirenIo);
    io::commit_slice(&pv);
}
