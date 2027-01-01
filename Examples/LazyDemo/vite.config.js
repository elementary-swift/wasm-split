import { defineConfig } from "vite";
import swiftWasm from "@elementary-swift/vite-plugin-swift-wasm";
import wasmSplit from "./vite-plugin-wasm-split.js";

export default defineConfig({
  plugins: [
    swiftWasm({
      useEmbeddedSDK: true,
      // wasm-opt drops the relocations wasm-split needs; it runs wasm-opt itself, after splitting.
      useWasmOpt: false,
      js: { wasiRuntime: "uwasi" },
    }),
    wasmSplit(),
  ],
});
