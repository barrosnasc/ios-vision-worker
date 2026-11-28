# Static JPEG XL codec

`jpegxl-src = 0.13.0` is a build-only source bundle/helper, pinned with the
registry archive checksum in Cargo.lock. It includes libjxl 0.13.0 and its
Highway, Brotli and skcms sources. No system libjxl or network submodule fetch is
used. The previous lossless-only zune dependency and local patch are removed.

`build.rs` uses the helper to build/install static libraries, then compiles our
`src/codec.cc` against the installed public C headers. No jpegxl-rs/jpegxl-sys
wrapper or build helper Rust code is linked into the application. Runtime
notices are bundled in `Resources/JXLEncoder-Licenses.txt`.

`scripts/build-jxl.sh` runs release host Rust tests plus a C ABI link smoke test,
then on macOS builds device arm64 and simulator arm64/x86_64. The explicit
`scripts/jxl-ios.cmake` toolchain selects iOS 18, SDK and architecture without
signing or running target executables. Compile/link probes remain enabled:
static-only probes incorrectly enable libjxl fuzzers and detect Emscripten on
Apple targets. Fuzzer/developer executables are explicitly disabled for iOS. Cargo bundles dependent static archives
into `libvisionworker_jxl.a`; the app must link system libc++ (project.yml).
The output is one XCFramework with a universal simulator slice. CMake and a C++
compiler are build prerequisites; SDK Apple/Xcode is required for iOS slices.

Each call creates/destroys one encoder with no parallel runner, effort 3 and
explicit VarDCT + XYB for q < 0.99. Quality uses libjxl's standard distance
mapping (Q80 => 1.9). q >= 0.99 explicitly enables lossless Modular and original
profile. There is no shared codec/model state. Rust owns output buffers; the
public C ABI is unchanged apart from accepting the full finite q range 0..1.

The independent jxl-oxide test decoder checks actual frame mode, dimensions,
lossless pixels and lossy size/PSNR. Swift tests use the default renderer and
ImageIO decoder, and continue verifying shared decode, EXIF and the ML slot.
