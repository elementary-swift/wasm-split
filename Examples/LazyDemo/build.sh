#!/bin/bash
# Builds dist/ (split) and dist-nosplit/ (the same app in one wasm file, for comparison):
#   1. `swift package js --no-optimize`: raw wasm, linked with --emit-relocs (wasm-opt would drop the relocations)
#   2. `swift package wasm-split`: a copy of that package with the wasm split, wasm-opt run on every file, and
#      instantiate.js wrapped so the package's usual init() loads split modules on demand
set -euo pipefail
cd "$(dirname "$0")"

SDK=${SWIFT_SDK_ID:-swift-6.4.2-RELEASE_wasm-embedded}
OUT=.build/plugins/WasmSplitPlugin/outputs

swift package --swift-sdk "$SDK" js -c release --no-optimize --wasi-runtime uwasi
swift package wasm-split --verbose
swift package wasm-split --no-split --output "$OUT/Package-nosplit"

rm -rf dist dist-nosplit
cp -R "$OUT/Package" dist
cp -R "$OUT/Package-nosplit" dist-nosplit

echo
echo "Sizes (bytes):"
for file in dist-nosplit/App.wasm dist/*.wasm; do
    printf "  %-24s %8d\n" "$file" "$(wc -c < "$file")"
done
