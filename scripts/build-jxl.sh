#!/usr/bin/env bash
# Host tests everywhere; on macOS, create a static device + universal simulator XCFramework.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-"$root/build/jxl"}
manifest="$root/ios/VisionWorker/JXLEncoder/Cargo.toml"
export CARGO_TARGET_DIR="$out/target"
cargo test --release --locked --manifest-path "$manifest"
cargo build --locked --release --manifest-path "$manifest"
if [[ $(uname -s) == Darwin ]]; then
  native_libs=(-lc++ -liconv -lresolv)
else
  native_libs=(-lstdc++ -ldl -lpthread -lm)
fi
cc -std=c11 -Wall -Wextra -Werror -I "$root/ios/VisionWorker/JXLEncoder/include" \
  "$root/scripts/test-jxl-ffi.c" "$out/target/release/libvisionworker_jxl.a" \
  "${native_libs[@]}" -o "$out/jxl-ffi-test"
"$out/jxl-ffi-test"
if [[ $(uname -s) != Darwin ]]; then exit 0; fi
export IPHONEOS_DEPLOYMENT_TARGET=18.0
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
for target in aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios; do
  case "$target" in
    aarch64-apple-ios) export VW_JXL_ARCH=arm64 VW_JXL_SDK=iphoneos ;;
    aarch64-apple-ios-sim) export VW_JXL_ARCH=arm64 VW_JXL_SDK=iphonesimulator ;;
    x86_64-apple-ios) export VW_JXL_ARCH=x86_64 VW_JXL_SDK=iphonesimulator ;;
  esac
  CMAKE_TOOLCHAIN_FILE="$root/scripts/jxl-ios.cmake" \
    cargo build --locked --release --target "$target" --manifest-path "$manifest"
done
mkdir -p "$out/simulator"
lipo -create "$out/target/aarch64-apple-ios-sim/release/libvisionworker_jxl.a" \
  "$out/target/x86_64-apple-ios/release/libvisionworker_jxl.a" -output "$out/simulator/libvisionworker_jxl.a"
rm -rf "$out/VisionWorkerJXL.xcframework"
xcodebuild -create-xcframework \
  -library "$out/target/aarch64-apple-ios/release/libvisionworker_jxl.a" \
  -headers "$root/ios/VisionWorker/JXLEncoder/include" \
  -library "$out/simulator/libvisionworker_jxl.a" \
  -headers "$root/ios/VisionWorker/JXLEncoder/include" \
  -output "$out/VisionWorkerJXL.xcframework"
