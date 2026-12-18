import { defineConfig } from "vite";
import swiftWasm from "@elementary-swift/vite-plugin-swift-wasm";
import wasmSplit from "./vite-plugin-wasm-split.js";

export default defineConfig({
  plugins: [
    swiftWasm({
      useEmbeddedSDK: true,
      // wasm-opt drops the relocations wasm-split needs; wasm-split runs it after splitting.
      useWasmOpt: false,
      // Its preload would be the unsplit wasm, which the page no longer loads.
      preloadWasm: false,
      js: { wasiRuntime: "uwasi" },
    }),
    wasmSplit(),
  ],
});
