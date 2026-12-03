#!/bin/sh
# Rebuilds the test fixture wasm (Embedded Swift, linked with --emit-relocs).
set -eu
cd "$(dirname "$0")/SpikeApp"
SDK=${SWIFT_SDK_ID:-swift-6.4.2-RELEASE_wasm-embedded}
swift build -c release --swift-sdk "$SDK" --product App
cp .build/out/Products/Release-webassembly-wasm32/App.wasm ../../Tests/WasmSplitCoreTests/Fixtures/App.wasm
