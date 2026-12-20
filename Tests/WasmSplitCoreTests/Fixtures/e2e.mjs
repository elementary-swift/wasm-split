// End-to-end harness: instantiates <dir>/<main> with the loader and drives the fixture's split points through its
// manually drained executor.
// usage: node e2e.mjs <dir> <main.wasm> [loader|package]
// - loader: createSplitLoader(), configured with a fetchModule that records fetches and can fail one.
// - package: <dir>/instantiate.js as wrapped by `wasm-split package`, with the shared `split` loader and its default
//   fetch (files, in node).
import { readFile } from "node:fs/promises";
import { pathToFileURL } from "node:url";

const [dir, mainFile, mode = "loader"] = process.argv.slice(2);
const wasmImports = () => ({ wasi_snapshot_preview1: new Proxy({}, { get: () => () => 0 }) });

const PENDING = -2147483648; // Int.min (wasm32)
const FAILED = -2147483647;

const fetched = [];
let failNextFetch = false;
let loader, instance;
if (mode === "package") {
  const { instantiate } = await import(pathToFileURL(`${dir}/instantiate.js`).href);
  ({ instance } = await instantiate({ module: await readFile(`${dir}/${mainFile}`) }));
  ({ split: loader } = await import(pathToFileURL(`${dir}/wasm-split.js`).href));
} else {
  const { createSplitLoader } = await import(pathToFileURL(`${dir}/wasm-split.js`).href);
  loader = createSplitLoader();
  loader.configure({
    fetchModule: async (url, file) => {
      if (failNextFetch) {
        failNextFetch = false;
        fetched.push(`!${file}`);
        throw new Error(`simulated network error for ${file}`);
      }
      fetched.push(file);
      return readFile(url);
    },
  });
  const imports = wasmImports();
  loader.addToCoreImports(imports);
  ({ instance } = await WebAssembly.instantiate(await readFile(`${dir}/${mainFile}`), imports));
  loader.instrumentInstance(instance);
}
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
failNextFetch = mode === "loader";
result.profileAfterFailedFetch = await run(1, 5); // throws WasmSplitLoadError in Swift; the next call retries
await Promise.all([loader.load("profile"), loader.load("profile")]);
result.profile = [];
for (const n of inputs) result.profile.push(await run(1, n));
result.report = [];
for (const n of inputs) result.report.push(await run(2, n));
result.reportFactory = [];
for (const n of inputs) result.reportFactory.push(await run(3, n));
result.loaded = ["settings", "profile", "Report"].map((name) => loader.isLoaded(name));
result.fetched = fetched;

// A failed prefetch isn't retried by the next prefetch (e.g. hovering while offline), only by a load.
const { createSplitLoader: createProbe } = await import(pathToFileURL(`${dir}/wasm-split.js`).href);
let probeFetches = 0;
const probe = createProbe();
probe.configure({ fetchModule: async () => { probeFetches++; throw new Error("offline"); } });
await probe.prefetch("Report").catch(() => {});
const afterFirstPrefetch = probeFetches;
await probe.prefetch("Report");
result.prefetchRefetchesAfterFailure = probeFetches - afterFirstPrefetch;
result.reportFiles = probe.files("Report");

console.error = originalError;
console.log(JSON.stringify(result));
