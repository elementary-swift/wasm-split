// End-to-end harness: instantiates <dir>/App.wasm with WasmSplit's loader, as PackageToJS does, and drives the
// fixture's split points through its manually drained executor.
// usage: node e2e.mjs <dir>
import fs from "node:fs/promises";
import { syncBuiltinESMExports } from "node:module";
import path from "node:path";
import { pathToFileURL } from "node:url";

const dir = process.argv[2];
const loaderDir = pathToFileURL(`${dir}/bridge-js-modules/WasmSplit/JavaScript/`);
const mainBytes = await fs.readFile(`${dir}/App.wasm`);

const PENDING = -2147483648; // Int.min (wasm32)
const FAILED = -2147483647;

// Log what the loader reads (in node, it reads files instead of fetching), and fail some of it.
const fetched = [];
let shouldFail = () => false;
const readFile = fs.readFile;
fs.readFile = async (url) => {
  const file = path.basename(url.pathname);
  const fails = shouldFail();
  fetched.push(fails ? `!${file}` : file);
  if (fails) throw new Error(`simulated network error for ${file}`);
  return readFile(url);
};
syncBuiltinESMExports();

const { addToCoreImports } = await import(new URL("hooks.js", loaderDir).href);
const { default: manifest } = await import(new URL("manifest.js", loaderDir).href);

let instance;
/** Loads started by this harness rather than by Swift, by their context. */
const ownLoads = new Map();
const imports = { wasi_snapshot_preview1: new Proxy({}, { get: () => () => 0 }) };
addToCoreImports(imports, {
  getInstance: () => ({
    exports: {
      ...instance.exports,
      __wasm_split_resume: (context, ok) =>
        ownLoads.has(context) ? ownLoads.get(context)(ok) : instance.exports.__wasm_split_resume(context, ok),
    },
  }),
});
const { load } = imports.__wasm_split;
let lastName; // pointer and length of the module name Swift loaded last
const wasmImports = {
  ...imports,
  __wasm_split: new Proxy(
    {},
    {
      get: (_, name) =>
        name === "load"
          ? (pointer, length, context) => load(...(lastName = [pointer, length]), context)
          : imports.__wasm_split[name],
    },
  ),
};
({ instance } = await WebAssembly.instantiate(mainBytes, wasmImports));
instance.exports._initialize();

/** Starts a split point (see `start` in the fixture) in a Swift task and drains jobs until it finishes. */
async function run(kind, n) {
  instance.exports.start(kind, n);
  for (let i = 0; i < 1000; i++) {
    const value = instance.exports.drain();
    if (value !== PENDING) return value === FAILED ? "failed" : value;
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
  throw new Error("task did not finish");
}

const originalError = console.error;
console.error = () => {}; // the loader logs the simulated failure

const inputs = [0, 1, 2, 5, 12, 33];
const result = { main: inputs.map((n) => instance.exports.runMain(n)) };
// What the host reads through an exported data address, before any split module is loaded.
result.exportedTable = [...new Int32Array(instance.exports.memory.buffer, instance.exports.ws_exported_table.value, 4)];
result.settings = [];
for (const n of inputs) result.settings.push(await run(0, n));
shouldFail = () => ((shouldFail = () => false), true); // once
result.profileAfterFailedFetch = await run(1, 5); // throws WasmSplitLoadError in Swift; the next call retries
shouldFail = () => false;
const profileName = lastName;
result.concurrentLoads = await Promise.all(
  [-1, -2].map((context) => new Promise((resolve) => (ownLoads.set(context, resolve), load(...profileName, context)))),
);
result.profile = [];
for (const n of inputs) result.profile.push(await run(1, n));
result.report = [];
for (const n of inputs) result.report.push(await run(2, n));
result.reportFactory = [];
for (const n of inputs) result.reportFactory.push(await run(3, n));
result.fetched = [...fetched];
result.reportFiles = (manifest.Report ?? []).map((url) => path.basename(url.pathname));

// A failed prefetch isn't retried by the next prefetch (e.g. hovering while offline), only by a load.
const memory = new WebAssembly.Memory({ initial: 1 });
const { written } = new TextEncoder().encodeInto("Report", new Uint8Array(memory.buffer));
const probe = {};
addToCoreImports(probe, { getInstance: () => ({ exports: { memory } }) });
shouldFail = () => true;
/** Prefetches, and returns how many files that read. */
async function prefetch() {
  const before = fetched.length;
  probe.__wasm_split.prefetch(0, written);
  await new Promise((resolve) => setTimeout(resolve, 20));
  return fetched.length - before;
}
result.failedPrefetchReads = [await prefetch(), await prefetch()];

// A module that isn't in the manifest (none is, in an unsplit build) has no files, even if `Object.prototype` has its name.
result.loadsInheritedName = await new Promise((resolve) => {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const { written } = new TextEncoder().encodeInto("toString", new Uint8Array(memory.buffer));
  const unlisted = {};
  addToCoreImports(unlisted, {
    getInstance: () => ({ exports: { memory, __wasm_split_resume: (_, ok) => resolve(ok) } }),
  });
  unlisted.__wasm_split.load(0, written, 0);
});

console.error = originalError;
console.log(JSON.stringify(result));
