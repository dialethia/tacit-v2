//! Double SHA-256 straight on the zkVM's SHA-256 precompile, without the `sha2` crate's block buffering, word-state
//! copies and zeroed message schedule. `bitcoin::double_sha256` uses it in the SP1 (riscv64) and Ziren (mips) guest
//! builds; every other build keeps `sha2`, and runs this file over a software model of the two syscalls in its tests.

use core::mem::MaybeUninit;

/// One slot of the message schedule and of the state, as the precompile reads it: SP1 takes a 32-bit word in a 64-bit
/// slot, Ziren in a 32-bit slot.
#[cfg(not(target_arch = "mips"))]
type Word = u64;
#[cfg(target_arch = "mips")]
type Word = u32;

#[cfg(all(target_os = "zkvm", any(target_arch = "riscv64", target_arch = "mips")))]
extern "C" {
    // defined by sp1-zkvm / zkm-zkvm, which every guest links
    fn syscall_sha256_extend(w: *mut [Word; 64]);
    fn syscall_sha256_compress(w: *mut [Word; 64], state: *mut [Word; 8]);
}

/// What the two syscalls compute, for native tests.
#[cfg(not(all(target_os = "zkvm", any(target_arch = "riscv64", target_arch = "mips"))))]
unsafe fn syscall_sha256_extend(w: *mut [Word; 64]) {
    let p = w as *mut Word;
    for i in 16..64 {
        let at = |j: usize| unsafe { p.add(j).read() } as u32;
        let (a, b) = (at(i - 15), at(i - 2));
        let s0 = a.rotate_right(7) ^ a.rotate_right(18) ^ (a >> 3);
        let s1 = b.rotate_right(17) ^ b.rotate_right(19) ^ (b >> 10);
        let v = at(i - 16).wrapping_add(s0).wrapping_add(at(i - 7)).wrapping_add(s1);
        unsafe { p.add(i).write(v as Word) };
    }
}

#[cfg(not(all(target_os = "zkvm", any(target_arch = "riscv64", target_arch = "mips"))))]
unsafe fn syscall_sha256_compress(w: *mut [Word; 64], state: *mut [Word; 8]) {
    #[rustfmt::skip]
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    let w = unsafe { &*w };
    let state = unsafe { &mut *state };
    let mut v = state.map(|x| x as u32);
    for i in 0..64 {
        let [a, b, c, d, e, f, g, h] = v;
        let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
        let t1 = h.wrapping_add(s1).wrapping_add((e & f) ^ (!e & g)).wrapping_add(K[i]).wrapping_add(w[i] as u32);
        let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
        let t2 = s0.wrapping_add((a & b) ^ (a & c) ^ (b & c));
        v = [t1.wrapping_add(t2), a, b, c, d.wrapping_add(t1), e, f, g];
    }
    for i in 0..8 {
        state[i] = (state[i] as u32).wrapping_add(v[i]) as Word;
    }
}

const IV: [u32; 8] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];

/// The message schedule. Only slots 0..16 are written here; `extend` writes 16..64 before anything reads them, and it is
/// never read from Rust, so it is left uninitialized rather than zeroed for every block.
type Schedule = MaybeUninit<[Word; 64]>;

#[inline(always)]
fn set(w: &mut Schedule, i: usize, v: u32) {
    assert!(i < 16);
    unsafe { (w.as_mut_ptr() as *mut Word).add(i).write(v as Word) }
}

/// One compression of the 16 words already in `w`.
#[inline(always)]
fn compress(state: &mut [Word; 8], w: &mut Schedule) {
    unsafe {
        syscall_sha256_extend(w.as_mut_ptr());
        syscall_sha256_compress(w.as_mut_ptr(), state);
    }
    for s in state.iter_mut() {
        *s = *s as u32 as Word;
    }
}

fn block(state: &mut [Word; 8], w: &mut Schedule, bytes: &[u8; 64]) {
    for (i, c) in bytes.chunks_exact(4).enumerate() {
        set(w, i, u32::from_be_bytes([c[0], c[1], c[2], c[3]]));
    }
    compress(state, w);
}

/// `SHA256(SHA256(parts[0] || parts[1] || ...))`.
pub fn double_sha256(parts: &[&[u8]]) -> [u8; 32] {
    let mut w: Schedule = MaybeUninit::uninit();
    let mut state: [Word; 8] = IV.map(|x| x as Word);
    let mut buf = [0u8; 64];
    let (mut fill, mut len) = (0usize, 0u64);
    for &part in parts {
        len += part.len() as u64;
        let mut p = part;
        if fill > 0 {
            let take = p.len().min(64 - fill);
            buf[fill..fill + take].copy_from_slice(&p[..take]);
            fill += take;
            p = &p[take..];
            if fill == 64 {
                block(&mut state, &mut w, &buf);
                fill = 0;
            }
        }
        let mut blocks = p.chunks_exact(64);
        for b in &mut blocks {
            block(&mut state, &mut w, b.try_into().unwrap());
        }
        let rest = blocks.remainder();
        if !rest.is_empty() {
            // `fill` is 0 here: a part that left the buffer unfilled has nothing left
            buf[fill..fill + rest.len()].copy_from_slice(rest);
            fill += rest.len();
        }
    }
    // padding of the first hash: 0x80, zeros, the bit length
    buf[fill] = 0x80;
    buf[fill + 1..].fill(0);
    if fill >= 56 {
        block(&mut state, &mut w, &buf);
        buf.fill(0);
    }
    buf[56..].copy_from_slice(&(len * 8).to_be_bytes());
    block(&mut state, &mut w, &buf);
    // the second hash is one block: the 32-byte digest, as words, and its padding
    for i in 0..8 {
        set(&mut w, i, state[i] as u32);
    }
    set(&mut w, 8, 0x8000_0000);
    for i in 9..15 {
        set(&mut w, i, 0);
    }
    set(&mut w, 15, 256);
    let mut state: [Word; 8] = IV.map(|x| x as Word);
    compress(&mut state, &mut w);
    let mut out = [0u8; 32];
    for (o, s) in out.chunks_exact_mut(4).zip(state) {
        o.copy_from_slice(&(s as u32).to_be_bytes());
    }
    out
}
