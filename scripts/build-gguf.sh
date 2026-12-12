#!/usr/bin/env bash
# Pinned upstream Apple framework, with libmtmd and embedded Metal shaders.
set -euo pipefail
REVISION=88aaf325a7026ac1127d0897394b0a3d6413dc2a
OUT=${1:-build/gguf}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
if [[ $(uname -s) != Darwin ]]; then
  echo 'Apple SDK required for the GGUF iOS framework.' >&2
  exit 1
fi
if [[ ! -d "$OUT/source/.git" ]]; then
  git init "$OUT/source"
  git -C "$OUT/source" remote add origin https://github.com/ggml-org/llama.cpp.git
fi
git -C "$OUT/source" fetch --depth 1 origin "$REVISION"
git -C "$OUT/source" checkout --detach FETCH_HEAD
test "$(git -C "$OUT/source" rev-parse HEAD)" = "$REVISION"
cd "$OUT/source"
# The upstream script disables code signing and builds a universal simulator slice.
bash build-xcframework.sh ios-device ios-sim
ditto build-apple/llama.xcframework "$OUT/llama.xcframework"
printf '%s\n' "$REVISION" > "$OUT/REVISION"
for library in "$OUT"/llama.xcframework/*/llama.framework/llama; do
  xcrun nm -gU "$library" > "$OUT/symbols.txt"
  for symbol in _llama_model_load_from_file _mtmd_init_from_file _mtmd_helper_eval_chunk_single; do
    grep -q "$symbol" "$OUT/symbols.txt"
  done
done
cp LICENSE "$OUT/LICENSE-llama.cpp"
