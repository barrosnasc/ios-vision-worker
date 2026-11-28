use std::{env, path::PathBuf};

fn main() {
    // This dependency supplies pinned libjxl sources and build tooling only;
    // neither its Rust helper nor a GPL wrapper is linked into the application.
    jpegxl_src::build();
    let prefix = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    cc::Build::new()
        .cpp(true)
        .std("c++17")
        .include(prefix.join("include"))
        .file("src/codec.cc")
        .compile("visionworker_jxl_codec");
    println!("cargo:rerun-if-changed=src/codec.cc");
}
