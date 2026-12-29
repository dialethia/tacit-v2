//! The two guest crates are thin SP1 adapters outside this crate, so nothing else in `cargo test` compiles them. This
//! type-checks each one against this crate, with a stand-in `sp1-zkvm` that has the same `io` signatures (no SP1
//! toolchain needed). A change to `GuestIo` or to an entry point that the adapters do not follow fails here.

use std::fs;
use std::path::Path;
use std::process::Command;

const STUB: &str = r#"
#[macro_export]
macro_rules! entrypoint { ($f:path) => { pub fn __entry() { $f() } }; }
pub mod io {
    pub trait Readable: Sized { fn get() -> Self; }
    impl Readable for Vec<u8> { fn get() -> Self { Vec::new() } }
    impl Readable for u64 { fn get() -> Self { 0 } }
    impl Readable for u32 { fn get() -> Self { 0 } }
    impl Readable for u8 { fn get() -> Self { 0 } }
    pub fn read<T: Readable>() -> T { T::get() }
    pub fn read_vec() -> Vec<u8> { Vec::new() }
    pub fn commit_slice(_: &[u8]) {}
}
"#;

fn write(path: &Path, contents: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, contents).unwrap();
}

#[test]
fn both_guest_adapters_compile_against_this_crate() {
    let core = Path::new(env!("CARGO_MANIFEST_DIR"));
    let work = Path::new(env!("CARGO_TARGET_TMPDIR")).join("guest-adapters");
    let path_str = |p: &Path| p.display().to_string();
    write(&work.join("Cargo.toml"), "[workspace]\nresolver = \"2\"\nmembers = [\"stub\", \"relay\", \"mint\"]\n");
    write(&work.join("stub/Cargo.toml"), "[package]\nname = \"sp1-zkvm\"\nversion = \"6.2.0\"\nedition = \"2021\"\n");
    write(&work.join("stub/src/lib.rs"), STUB);
    for guest in ["relay", "mint"] {
        let src = fs::read_to_string(core.join("..").join(guest).join("src/main.rs")).unwrap();
        assert!(src.contains("#![no_main]"));
        write(&work.join(guest).join("src/lib.rs"), &src.replace("#![no_main]", ""));
        write(
            &work.join(guest).join("Cargo.toml"),
            &format!(
                "[package]\nname = \"check-{guest}\"\nversion = \"0.0.0\"\nedition = \"2021\"\n[dependencies]\nsp1-zkvm = {{ path = \"../stub\" }}\ncxfer-core = {{ path = {:?} }}\n",
                path_str(core)
            ),
        );
    }
    let out = Command::new(env!("CARGO"))
        .args(["check", "--workspace", "--manifest-path"])
        .arg(work.join("Cargo.toml"))
        .env("CARGO_TARGET_DIR", work.join("target"))
        .env_remove("RUSTFLAGS")
        .output()
        .expect("run cargo check");
    assert!(out.status.success(), "a guest adapter does not compile:\n{}", String::from_utf8_lossy(&out.stderr));
}
