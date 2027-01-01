// Production builds: runs `swift package wasm-split` on the package that vite-plugin-swift-wasm's
// `virtual:swift-wasm?js` re-exports, and points the module at the split copy. Vite then emits every split .wasm as a
// hashed asset. Dev builds need nothing: unsplit packages run as they are.
import { execFileSync } from "node:child_process";
import path from "node:path";

/** @returns {import("vite").Plugin} */
export default function wasmSplit() {
  return {
    name: "wasm-split",
    apply: "build",
    transform(code, id) {
      if (!id.startsWith("\0virtual:swift-wasm?js")) return;
      const input = path.dirname(code.match(/from "(.+?\/index\.js)"/)[1]);
      // In wasm-split's plugin work directory, which SwiftPM's sandbox lets it write to.
      const output = input.replace("/plugins/PackageToJS/", "/plugins/WasmSplitPlugin/");
      execFileSync("swift", ["package", "wasm-split", "--input", input, "--output", output], { stdio: "inherit" });
      return code.replaceAll(`${input}/`, `${output}/`);
    },
  };
}
