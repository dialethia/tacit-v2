//! Pool S mint guest, Ziren build. The SAME program as contracts/sp1/pool-s/mint (see that file for what it proves and the
//! exact witness stream): `cxfer_core::gate_mint::run_mint` over the witness, its returned bytes committed as the public
//! values. Only the reader and the commit call are Ziren's here (see the relay guest).
#![no_main]
zkm_zkvm::entrypoint!(main);

use cxfer_core::gate_mint::run_mint;
use cxfer_core::gate_stream::{vec_from_hint, GuestIo};
use zkm_zkvm::io;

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
    io::commit_slice(&run_mint(&mut ZirenIo));
}
