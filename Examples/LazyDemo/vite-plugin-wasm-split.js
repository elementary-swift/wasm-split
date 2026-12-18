// Runs `swift package wasm-split` on the package that vite-plugin-swift-wasm's `virtual:swift-wasm?js` re-exports, and
// points the module at the split copy. Vite then emits every split .wasm as a hashed asset. Use with
// `swiftWasm({ useWasmOpt: false, preloadWasm: false })`: wasm-split runs wasm-opt itself, after splitting.
//
// Dev builds use full Swift, which can't be split: they get `--no-split` (same loader, one wasm file), and the copy's
// wasm links to the original so the swift-wasm plugin's rebuilds show up on reload. Restart the dev server after
// adding or removing a @WasmSplit declaration: the copied loader still lists the old ones.
import { execFile } from "node:child_process";
import { readdir, rm, symlink } from "node:fs/promises";
import path from "node:path";
import { promisify } from "node:util";

const run = promisify(execFile);

/** @returns {import("vite").Plugin} */
export default function wasmSplit() {
  let isDev = false;

  return {
    name: "wasm-split",

    configResolved(config) {
      isDev = config.command === "serve";
    },

    async transform(code, id) {
      if (!id.startsWith("\0virtual:swift-wasm?js")) return;

      // The package's path, relative to the working directory.
      const specifier = path.dirname(code.match(/from "(.+?\/index\.js)"/)[1]);
      const input = path.resolve(specifier);
      // In wasm-split's plugin work directory, which SwiftPM's sandbox lets it write to.
      const output = input.replace("/plugins/PackageToJS/", "/plugins/WasmSplitPlugin/");

      const args = ["package", "wasm-split", "--input", input, "--output", output];
      if (isDev) args.push("--no-split", "--no-optimize");
      const { stdout } = await run("swift", args);
      if (isDev) {
        const wasm = (await readdir(output)).find((file) => file.endsWith(".wasm"));
        await rm(path.join(output, wasm));
        await symlink(path.join(input, wasm), path.join(output, wasm));
      } else {
        process.stdout.write(stdout);
      }

      return code.replaceAll(`${specifier}/`, `${output}/`);
    },
  };
}
