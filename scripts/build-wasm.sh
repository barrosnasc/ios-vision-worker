#!/usr/bin/env bash
# Reproducible, dependency-free examples. All generated binaries stay untracked.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-"$root/build/wasm"}
mkdir -p "$out"
rustc --version
rustc --edition=2021 --test "$root/ios/VisionWorker/Examples/image-metadata.rs" -o "$out/metadata-tests"
"$out/metadata-tests"
rustc --edition=2021 --test "$root/ios/VisionWorker/Examples/ui-transparent-hud.rs" -o "$out/hud-tests"
"$out/hud-tests"
export RUSTFLAGS='-C link-arg=--initial-memory=2097152 -C link-arg=--max-memory=4194304'
cargo build --locked --release --target wasm32-unknown-unknown \
  --manifest-path "$root/ios/VisionWorker/Examples/Cargo.toml" --target-dir "$out/target"
cp "$out/target/wasm32-unknown-unknown/release/visionworker_metadata.wasm" "$out/analyze.wasm"
rustc --edition=2021 --target wasm32-unknown-unknown --crate-type=cdylib \
  -C opt-level=s -C panic=abort -C strip=symbols \
  -C link-arg=--initial-memory=2097152 -C link-arg=--max-memory=4194304 \
  "$root/ios/VisionWorker/Examples/ui-transparent-hud.rs" -o "$out/ui.wasm"
for module in analyze ui; do
  if command -v wasm-opt >/dev/null 2>&1; then
    wasm-opt -Os "$out/$module.wasm" -o "$out/$module.optimized.wasm"
    mv "$out/$module.optimized.wasm" "$out/$module.wasm"
  fi
  test "$(wc -c < "$out/$module.wasm")" -le 262144
  if command -v wasm-tools >/dev/null 2>&1; then wasm-tools validate "$out/$module.wasm"; fi
  wc -c "$out/$module.wasm"
done
